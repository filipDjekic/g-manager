using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using GManager.Client.Protocol;
using Microsoft.Win32.SafeHandles;

namespace GManager.Client.Service;

internal sealed record GameProcessLink(Guid SessionId, Guid LaunchId, string RootCode, string ApplicationCode, bool JobAssigned);

// The WPF shell starts the process. Only a signed catalog entry AND attributable parentage
// can associate an observed instance with one of its launch requests.
internal sealed class GameLaunchTracker(ClientEnvironment environment, IConfiguration configuration) : IDisposable
{
    private sealed record Intent(Guid Id, PolicyApplication Root, long Issued);
    private sealed record Member(Intent Launch, PolicyApplication Rule, long Created, SafeProcessHandle Handle, SafeFileHandle? Job);
    private readonly object gate = new();
    private readonly List<Intent> pending = [];
    private readonly Dictionary<int, Member> members = [];
    private ILookup<string, PolicyApplication> manifest = Array.Empty<PolicyApplication>().ToLookup(x => x.ExecutablePath);
    private SafeProcessHandle? shell;
    private int shellPid, windowsSession;
    private Guid sessionId;
    private long resumeExpectationsAfter;
    private static readonly long Window = TimeSpan.FromMinutes(2).Ticks;

    internal void SetManifest(IReadOnlyList<PolicyApplication> applications)
    {
        var next = applications.ToLookup(x => x.ExecutablePath, StringComparer.OrdinalIgnoreCase);
        lock (gate)
        {
            manifest = next;
            pending.RemoveAll(p => !Listed(p.Root));
            foreach (var (pid, member) in members.ToArray())
                if (!Listed(member.Rule) || !Listed(member.Launch.Root)) Forget(pid);
        }
    }

    private bool Listed(PolicyApplication app) => manifest[app.ExecutablePath].Contains(app);

    internal void Begin(Guid businessSession, (int Pid, long StartTicks) peer)
    {
        lock (gate)
        {
            if (shellPid == peer.Pid && sessionId == businessSession && shell != null &&
                WindowsProcessOwner.CreationTime(shell) == new DateTime(peer.StartTicks, DateTimeKind.Utc).ToFileTimeUtc()) return;
            Reset();
            var handle = WindowsProcessOwner.OpenForAudit(peer.Pid);
            int? session = WindowsProcessOwner.TokenSession(handle);
            if (session is null or <= 0 || WindowsProcessOwner.OwnerSid(handle) != environment.PlayerSid ||
                WindowsProcessOwner.CreationTime(handle) != new DateTime(peer.StartTicks, DateTimeKind.Utc).ToFileTimeUtc())
            {
                handle.Dispose();
                throw new UnauthorizedAccessException("Interactive player shell identity changed.");
            }
            shell = handle;
            shellPid = peer.Pid;
            windowsSession = session.Value;
            sessionId = businessSession;
        }
    }

    internal void Expect(PolicyApplication app)
    {
        lock (gate)
        {
            if (shell is null) return;
            long now = DateTime.UtcNow.ToFileTimeUtc();
            if (now < resumeExpectationsAfter)
            {
                resumeExpectationsAfter = now + Window;
                return;
            }
            pending.RemoveAll(p => now - p.Issued > Window);
            if (pending.Count >= 256)
            {
                // Without a complete set of outstanding requests attribution is ambiguous.
                // Suspend attribution, but allow the normal authorized WPF launch to proceed.
                pending.Clear();
                resumeExpectationsAfter = now + Window;
                return;
            }
            pending.Add(new(Guid.NewGuid(), app, now));
        }
    }

    internal bool MayHaveChild(int parent, int pid, long created)
    {
        lock (gate) return shell != null && (parent == shellPid || members.ContainsKey(parent)) &&
            (!members.TryGetValue(pid, out var known) || known.Created != created);
    }

    internal bool? Owns(Guid businessSession, int session, int pid, long created)
    {
        lock (gate)
        {
            if (sessionId != businessSession || windowsSession != session || shell == null) return null;
            return members.TryGetValue(pid, out var member) && member.Created == created;
        }
    }

    private (Intent Launch, PolicyApplication Rule)? Match(int parent, long born, string path)
    {
        if (shell is null) return null;
        if (parent == shellPid && WindowsProcessOwner.AliveAt(shell, born))
        {
            var roots = pending.Where(p => born >= p.Issued && born - p.Issued <= Window &&
                string.Equals(p.Root.ExecutablePath, path, StringComparison.OrdinalIgnoreCase)).Take(2).ToArray();
            return roots.Length == 1 ? (roots[0], roots[0].Root) : null;
        }
        if (!members.TryGetValue(parent, out var ancestor) || !WindowsProcessOwner.AliveAt(ancestor.Handle, born) ||
            string.IsNullOrEmpty(ancestor.Launch.Root.DependencyGroup)) return null;
        var rules = manifest[path].Where(rule => rule.DependencyGroup == ancestor.Launch.Root.DependencyGroup &&
            (rule.Type == "HELPER" || ancestor.Rule.Type == "LAUNCHER" && rule.Type is ("GAME" or "LAUNCHER"))).Take(2).ToArray();
        return rules.Length == 1 ? (ancestor.Launch, rules[0]) : null;
    }

    internal GameProcessLink? Observe(int pid, int parent, long born, string path, string sid, int session)
    {
        (Intent Launch, PolicyApplication Rule)? candidate;
        lock (gate)
        {
            if (sid != environment.PlayerSid || session != windowsSession || session <= 0) return null;
            candidate = Match(parent, born, path);
        }
        if (candidate is not { } match) return null;
        // Hashing/signature verification can take time. Never hold the session lock over it.
        StationPolicyEnforcer.ValidateApplication(match.Rule);
        lock (gate)
        {
            if (Match(parent, born, path) != candidate || session != windowsSession) return null;
            var handle = WindowsProcessOwner.OpenForAudit(pid);
            bool retained = false;
            try
            {
                if (WindowsProcessOwner.CreationTime(handle) != born || WindowsProcessOwner.TokenSession(handle) != session ||
                    WindowsProcessOwner.OwnerSid(handle) != sid || !string.Equals(WindowsProcessOwner.ImagePath(handle), path, StringComparison.OrdinalIgnoreCase))
                    return null;
                if (members.TryGetValue(pid, out var previous))
                {
                    if (previous.Created == born) return null;
                    Forget(pid);
                }
                if (members.Count >= 1024) return null;
                bool root = parent == shellPid;
                SafeFileHandle? job = root && match.Rule.Type is ("GAME" or "LAUNCHER") &&
                    bool.TryParse(configuration["Games:JobEnabled:" + match.Rule.Code], out bool enabled) && enabled
                    ? TryAssignJob(pid, born) : null;
                members.Add(pid, new(match.Launch, match.Rule, born, handle, job));
                retained = true;
                if (root) pending.Remove(match.Launch);
                return new(sessionId, match.Launch.Id, match.Launch.Root.Code, match.Rule.Code, job != null);
            }
            finally { if (!retained) handle.Dispose(); }
        }
    }

    internal void Prune()
    {
        lock (gate)
        {
            long cutoff = DateTime.UtcNow.ToFileTimeUtc() - Window;
            pending.RemoveAll(p => p.Issued < cutoff);
            foreach (var (pid, member) in members.ToArray())
                if (member.Created < cutoff && !WindowsProcessOwner.AliveAt(member.Handle, cutoff)) Forget(pid);
        }
    }

    internal void End()
    {
        lock (gate)
        {
            try
            {
                foreach (var (pid, member) in members)
                {
                    if (member.Rule.Type != "GAME" || BasicRestrictionEnforcer.ExcludedPath(member.Rule.ExecutablePath) || environment.PlayerSid is not string player ||
                        !WindowsProcessOwner.MatchesPlayer(member.Handle,
                            new(pid, member.Created, windowsSession, player, member.Rule.ExecutablePath), player)) continue;
                    try
                    {
                        using var process = Process.GetProcessById(pid);
                        if (process.StartTime.ToUniversalTime().ToFileTimeUtc() == member.Created &&
                            WindowsProcessOwner.OwnerSid(member.Handle) == environment.PlayerSid && process.SessionId == windowsSession)
                            process.CloseMainWindow();
                    }
                    catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or Win32Exception) { }
                }
            }
            finally { Reset(); }
        }
    }

    private void Forget(int pid)
    {
        var member = members[pid];
        members.Remove(pid);
        member.Job?.Dispose();
        member.Handle.Dispose();
    }

    private void Reset()
    {
        foreach (int pid in members.Keys.ToArray()) Forget(pid);
        pending.Clear();
        shell?.Dispose();
        shell = null;
        shellPid = windowsSession = 0;
        sessionId = default;
        resumeExpectationsAfter = 0;
    }

    public void Dispose() { lock (gate) Reset(); }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern SafeFileHandle CreateJobObject(IntPtr attributes, string? name);
    [DllImport("kernel32.dll")]
    private static extern bool AssignProcessToJobObject(SafeFileHandle job, SafeProcessHandle process);
    [DllImport("kernel32.dll")]
    private static extern bool IsProcessInJob(SafeProcessHandle process, IntPtr job, out bool inJob);

    private static SafeFileHandle? TryAssignJob(int pid, long born)
    {
        using var process = WindowsProcessOwner.OpenForJob(pid);
        if (WindowsProcessOwner.CreationTime(process) != born || !IsProcessInJob(process, IntPtr.Zero, out bool inJob) || inJob) return null;
        var job = CreateJobObject(IntPtr.Zero, null);
        if (!job.IsInvalid && AssignProcessToJobObject(job, process)) return job;
        job.Dispose();
        return null;
    }
}
