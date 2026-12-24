using System.Management;
using System.Security.Principal;
using System.Threading.Channels;

namespace GManager.Client.Service;

internal sealed class ProcessSupervisor(ClientEnvironment environment, StationPolicyEnforcer policy, ClientRuntime runtime,
    ILogger<ProcessSupervisor> logger) : BackgroundService
{
    private sealed record Notice(int Pid, int? ParentPid, int SessionId, long Time, byte[]? Sid, string? Name, bool Stop = false);
    private readonly record struct AuditKey(int Pid, long Time, string Source);
    private readonly Channel<Notice> incoming = Channel.CreateBounded<Notice>(new BoundedChannelOptions(2048)
    {
        SingleReader = true,
        FullMode = BoundedChannelFullMode.Wait
    });
    private readonly HashSet<AuditKey> seen = [];
    private readonly Queue<AuditKey> history = new();
    private readonly Dictionary<AuditKey, (ProcessVerdict Verdict, string Action)> lastDecision = [];
    private readonly HashSet<string> essentials = StationPolicyEnforcer.LockedExecutables();
    private readonly string shellPath = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "shell", "GManager.Client.Shell.exe"));
    private long dropped;

    protected override async Task ExecuteAsync(CancellationToken token)
    {
        await runtime.WaitForRecovery(token);
        while(!token.IsCancellationRequested)
        {
            using var cycle=CancellationTokenSource.CreateLinkedTokenSource(token);
            var watcher=WatchAsync(cycle.Token);
            var inventory=ConsumeAsync(cycle.Token);
            await Task.WhenAny(watcher,inventory);
            cycle.Cancel();
            try { await Task.WhenAll(watcher,inventory); }
            catch(OperationCanceledException) when(token.IsCancellationRequested) { return; }
            catch(Exception ex) { logger.LogWarning(ex,"Process supervisor interrupted. Restarting the trace and inventory."); }
            runtime.ReportProcessInventory(null,0);
            await Task.Delay(TimeSpan.FromSeconds(5),token);
        }
    }

    private async Task WatchAsync(CancellationToken token)
    {
        // Let the reader start its baseline inventory even if WMI is slow to connect.
        await Task.Yield();
        while (!token.IsCancellationRequested)
        {
            try
            {
                var stopped = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                using var starts = new ManagementEventWatcher("SELECT * FROM Win32_ProcessStartTrace");
                using var stops = new ManagementEventWatcher("SELECT * FROM Win32_ProcessStopTrace");
                starts.EventArrived += (_, args) => Receive(args, false);
                stops.EventArrived += (_, args) => Receive(args, true);
                starts.Stopped += (_, _) => stopped.TrySetResult();
                stops.Stopped += (_, _) => stopped.TrySetResult();
                try
                {
                    starts.Start();
                    stops.Start();
                    runtime.SetProcessTraceConnected(true);
                    await stopped.Task.WaitAsync(token);
                }
                finally
                {
                    runtime.SetProcessTraceConnected(false);
                    try { starts.Stop(); }
                    finally { stops.Stop(); }
                }
                logger.LogWarning("WMI process trace stopped. Reconnecting in 5 seconds.");
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (Exception ex)
            {
                logger.LogWarning(ex, "WMI process trace unavailable. Reconnecting in 5 seconds.");
            }
            await Task.Delay(TimeSpan.FromSeconds(5), token);
        }
    }

    private void Receive(EventArrivedEventArgs args, bool stop)
    {
        try
        {
            using var item = args.NewEvent;
            var notice = new Notice(checked((int)(uint)item["ProcessID"]),
                stop ? null : checked((int)(uint)item["ParentProcessID"]), checked((int)(uint)item["SessionID"]),
                checked((long)(ulong)item["TIME_CREATED"]), item["Sid"] as byte[], item["ProcessName"] as string, stop);
            if (!incoming.Writer.TryWrite(notice)) Interlocked.Increment(ref dropped);
        }
        catch (Exception) { Interlocked.Increment(ref dropped); }
    }

    private async Task ConsumeAsync(CancellationToken token)
    {
        using var log = new ProcessAuditLog(environment.StateDirectory);
        using var timer = new PeriodicTimer(TimeSpan.FromSeconds(30));
        Task<bool> tick = Task.FromResult(true);
        Task<bool> ready = incoming.Reader.WaitToReadAsync(token).AsTask();
        while (!token.IsCancellationRequested)
        {
            await Task.WhenAny(tick, ready);
            if (tick.IsCompleted && await tick)
            {
                int? unavailable = null;
                try { unavailable = await ReconcileAsync(log, token); }
                catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
                catch (Exception ex) { logger.LogWarning(ex, "Process audit reconciliation failed."); }
                long missed = Interlocked.Exchange(ref dropped, 0);
                runtime.ReportProcessInventory(unavailable,missed);
                try
                {
                    log.Write(new { kind = "Inventory", utc = DateTime.UtcNow, unavailable, dropped = missed });
                    log.Flush();
                }
                catch (Exception ex)
                {
                    Interlocked.Add(ref dropped, missed);
                    logger.LogWarning(ex, "Could not write process audit statistics.");
                }
                tick = timer.WaitForNextTickAsync(token).AsTask();
            }
            if (ready.IsCompleted && await ready)
            {
                // Bound each batch so a continuous stream cannot starve reconciliation.
                for (int i = 0; i < 128 && incoming.Reader.TryRead(out var notice); i++)
                {
                    try { Observe(notice, log, snapshot: false); }
                    catch (Exception) { Interlocked.Increment(ref dropped); }
                }
                ready = incoming.Reader.WaitToReadAsync(token).AsTask();
            }
        }
    }

    private Task<int> ReconcileAsync(ProcessAuditLog log, CancellationToken token) =>
        Task.Run(() => ReadInventory(log, token), token);

    private int ReadInventory(ProcessAuditLog log, CancellationToken token)
    {
        policy.Games.Prune();
        // A process born after this boundary cannot safely be joined to this inventory row.
        long boundary = DateTime.UtcNow.ToFileTimeUtc();
        using var query = new ManagementObjectSearcher("SELECT ProcessId, ParentProcessId, SessionId, Name FROM Win32_Process");
        query.Options.Timeout = TimeSpan.FromSeconds(10);
        using var rows = query.Get();
        int unavailable = 0;
        foreach (ManagementObject row in rows)
        {
            using (row)
            {
                token.ThrowIfCancellationRequested();
                var notice = new Notice(checked((int)(uint)row["ProcessId"]), checked((int)(uint)row["ParentProcessId"]),
                    checked((int)(uint)row["SessionId"]), boundary, null, row["Name"] as string);
                if (!Observe(notice, log, snapshot: true)) unavailable++;
            }
        }
        return unavailable;
    }

    private bool Observe(Notice notice, ProcessAuditLog log, bool snapshot)
    {
        var eventKey = new AuditKey(notice.Pid, notice.Time, notice.Stop ? "Stop" : "Start");
        if (!snapshot && seen.Contains(eventKey)) return true;
        if (notice.Stop)
        {
            // StopTrace has no creation time. Do not attach it to a possibly reused PID.
            log.Write(new { kind = "Stop", notice.Pid, notice.Name, notice.SessionId, eventSid = TraceSid(notice), eventUtc = DateTime.FromFileTimeUtc(notice.Time) });
            Remember(eventKey);
            return true;
        }

        using var handle = WindowsProcessOwner.OpenForAudit(notice.Pid);
        long? creation = WindowsProcessOwner.CreationTime(handle);
        if (creation > notice.Time) creation = null;
        if (snapshot && creation is null) return false;
        var instance = new AuditKey(notice.Pid, creation ?? notice.Time, creation.HasValue ? "Instance" : "Start");
        bool first = !seen.Contains(instance);
        bool checkLaunch = creation is long born && notice.ParentPid is int parent && policy.Games.MayHaveChild(parent, notice.Pid, born);
        if (first || checkLaunch || snapshot)
        {
            string? sid = creation.HasValue ? WindowsProcessOwner.OwnerSid(handle) : null;
            if (!first && !checkLaunch && sid != environment.PlayerSid) return true;
            string? path = creation.HasValue ? WindowsProcessOwner.ImagePath(handle) : null;
            var (category, decision, reason) = Classify(path, sid, notice.SessionId);
            GameProcessLink? launch = null;
            if (checkLaunch && path != null && sid != null)
            {
                try { launch = policy.Games.Observe(notice.Pid, notice.ParentPid!.Value, creation!.Value, path, sid, notice.SessionId); }
                catch (Exception ex) when (ex is System.Security.Cryptography.CryptographicException or IOException or UnauthorizedAccessException
                    or InvalidDataException or FormatException or System.ComponentModel.Win32Exception)
                {
                    decision = "Unknown";
                    reason = "ManifestIdentityUnverified";
                }
            }
            string action = "Observe";
            ProcessVerdict? verdict = null;
            bool hadPrevious = lastDecision.TryGetValue(instance, out var previous);
            if (category == "User" && sid == environment.PlayerSid && sid != null && path != null && creation.HasValue &&
                notice.SessionId > 0 && policy.Basic is { } basic)
            {
                var player = new PlayerProcess(notice.Pid, creation.Value, notice.SessionId, sid, path);
                verdict = WindowsProcessOwner.WTSGetActiveConsoleSessionId() == (uint)notice.SessionId
                    ? runtime.EvaluateProcess(player) : new("OutsideScope", "OtherConsoleSession");
                decision = verdict.Decision;
                reason = verdict.Reason;
                if (decision == "Deny")
                    action = !basic.Enforcing && hadPrevious && previous.Verdict == verdict && previous.Action == "AuditOnlyWouldStop"
                        ? previous.Action : basic.HandleDenial(player, verdict, runtime, log);
            }
            bool attempted = action is "StopRequested" or "StopFailed" or "IdentityChangedOrProtected" or "DecisionChanged";
            if (!first && launch == null && !attempted && (verdict == null || hadPrevious && previous == (verdict, action))) return true;
            log.Write(new { kind = !first ? (launch == null ? "DecisionChanged" : "LaunchLinked") : snapshot ? "Discovered" : "Start", notice.Pid, notice.ParentPid, notice.Name, notice.SessionId,
                createdUtc = creation.HasValue ? DateTime.FromFileTimeUtc(creation.Value) : (DateTime?)null,
                observedUtc = DateTime.FromFileTimeUtc(notice.Time), processedUtc = DateTime.UtcNow, sid, eventSid = TraceSid(notice),
                administrativeAccessId = runtime.AdministrativeProcessAccess(notice.SessionId, sid ?? TraceSid(notice), creation ?? notice.Time),
                path, category, decision, reason, action, enforcement = policy.Basic?.Enforcing == true,
                policyVersion = verdict?.Version, businessSession = verdict?.Session, launch });
            Remember(instance);
            if (verdict != null) lastDecision[instance] = (verdict, action);
        }
        if (!snapshot) Remember(eventKey);
        return true;
    }

    private static string? TraceSid(Notice notice) =>
        notice.Sid is { Length: > 0 } bytes ? new SecurityIdentifier(bytes, 0).Value : null;

    private (string Category, string Decision, string Reason) Classify(string? path, string? sid, int session)
    {
        if (sid is null) return ("Unknown", "Unknown", "MissingOwner");
        if (sid == "S-1-5-18" && session == 0 && path != null && string.Equals(path, Environment.ProcessPath, StringComparison.OrdinalIgnoreCase))
            return ("GManager", "WouldAllow", "InstalledService");
        if (sid is "S-1-5-18" or "S-1-5-19" or "S-1-5-20") return ("System", "WouldAllow", "SystemAccount");
        if (sid != environment.PlayerSid) return ("User", "OutsideScope", "OtherAccount");
        if (session == 0 || path is null) return ("User", "Unknown", "MissingInteractiveIdentity");
        if (string.Equals(path, shellPath, StringComparison.OrdinalIgnoreCase)) return ("GManager", "WouldAllow", "InstalledShell");
        if (essentials.Contains(path)) return ("System", "WouldAllow", "EssentialPath");
        if (BasicRestrictionEnforcer.ExcludedPath(path)) return ("System", "Exempt", "ProtectedLocation");
        return ("User", "Unknown", "UnverifiedInstance");
    }

    private void Remember(AuditKey key)
    {
        if (!seen.Add(key)) return;
        history.Enqueue(key);
        if (history.Count > 16384)
        {
            var oldest = history.Dequeue();
            seen.Remove(oldest);
            lastDecision.Remove(oldest);
        }
    }
}
