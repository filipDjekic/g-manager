using System.Security.Cryptography;
using GManager.Client.Domain;
using GManager.Client.Protocol;

namespace GManager.Client.Service;

public sealed partial class ClientRuntime
{
    readonly Guid administrativeRuntimeId = Guid.NewGuid();
    readonly AdministrativeWindowsSession administrativeDesktop = new(environment);
    readonly AdministrativeManagement management = new(environment, events);
    Guid? credentialedAccess;
    (int Pid, long StartTicks) administrativeShell;
    bool desktopOpen, administrativeMaintenance, administrativeRecoveryRequired;

    Guid? desktopTicket;
    DateTimeOffset confirmationDeadline, lastDesktopReport;
    PlayerProcess? explorer;
    bool DesktopTransition => desktopTicket.HasValue || desktopOpen;

    // WMI events can arrive after logoff. Attribute by creation time and console, not receipt time.
    sealed record AuditInterval(Guid Access, int Session, long From, long Until);
    readonly List<AuditInterval> administrativeIntervals = [];

    internal Guid? AdministrativeProcessAccess(int session, string? sid, long created)
    {
        if (sid == null || sid != environment.PlayerSid) return null;
        lock (stateSync)
            return administrativeIntervals.FindLast(i => i.Session == session && i.From <= created && created <= i.Until)?.Access;
    }

    PlayerProcess? InteractiveProcess(int pid, long created, string path)
    {
        if (pid <= 0 || environment.PlayerSid is not string sid) return null;
        using var handle = WindowsProcessOwner.OpenForAudit(pid);
        if (WindowsProcessOwner.TokenSession(handle) is not int session) return null;
        var instance = new PlayerProcess(pid, created, session, sid, path);
        return WindowsProcessOwner.MatchesPlayer(handle, instance, sid) &&
            WindowsProcessOwner.AliveAt(handle, DateTime.UtcNow.ToFileTimeUtc()) ? instance : null;
    }

    bool AuthorizedShell((int Pid, long StartTicks) shell)
    {
        if (shell.Pid <= 0 || !ShellIsAlive(shell)) return false;
        if (environment.Development) return true;
        var path = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "shell", "GManager.Client.Shell.exe"));
        return InteractiveProcess(shell.Pid, new DateTime(shell.StartTicks, DateTimeKind.Utc).ToFileTimeUtc(), path) != null;
    }

    Task<SignedSessionLease> FetchLease(CancellationToken ct)
    {
        lock (stateSync)
            return protocol.AdministrativeLeaseAsync(token!, administrativeRuntimeId, credentialedAccess, ct);
    }

    bool ApplyAdministrative(SessionLease lease)
    {
        if (lease.AdministrativeAccess is not { } access)
        {
            if (credentialedAccess is not null || State.Administrative is not null) LockLocal("Administratorski pristup je završen.");
            return false;
        }
        if (access.RuntimeId != administrativeRuntimeId || access.IdentityId != Identity?.IdentityId)
            throw new CryptographicException("Administratorska dozvola pripada drugom servisu ili identitetu stanice.");
        if (!locallyLocked || State.Mode == ClientMode.Active) LockLocal("Povratak u zaključanu Windows politiku.");
        if (DesktopTransition && (access.Status != "ACTIVE" || !access.SystemOperations)
            || access.Status == "LOCKING" || trusted.Now() >= lease.ExpiresAt || trusted.Now() >= access.ExpiresAt
            || (!environment.Development && !DesktopTransition && !policy.EnforcementVerified) || administrativeRecoveryRequired
            || access.Status == "ACTIVE" && credentialedAccess != access.AccessId)
        {
            LockLocal("Administratorski pristup je zaključan.");
            return true;
        }
        bool active = access.Status == "ACTIVE";
        var deadline = lease.ExpiresAt < access.ExpiresAt ? lease.ExpiresAt : access.ExpiresAt;
        if (desktopOpen) administrativeDesktop.Arm(deadline);
        var view = new AdministrativeView(access.StationName, access.AdministratorName, access.Reason, deadline,
            access.SystemOperations, administrativeDesktop.Configured && !DesktopTransition, administrativeMaintenance, policy.EnforcementVerified,
            environment.Version, access.AvailableVersion, UpdateStatus(), Identity is not null, ErrorCode, desktopOpen);
        State = new(active ? ClientMode.AdministrativeSession : ClientMode.AdministrativeLogin, "Online",
            "Administratorski pristup", access.AccessId, null, access.ExpiresAt, trusted.Now() - DateTimeOffset.UtcNow)
            { Administrative = view };
        return true;
    }

    bool TickAdministrative()
    {
        if (administrativeRecoveryRequired)
        {
            LockLocal("Provera zaključavanja Windows sesije.");
            if (administrativeRecoveryRequired) return true;
        }
        if (recovery?.Lease.AdministrativeAccess is null) return false;
        // Never reopen or extend a Windows logon from the deadline timer or persisted journal.
        if (State.Administrative is not { } view) return true;
        if (view.LeaseDeadline is not DateTimeOffset deadline || trusted.Now() >= deadline
            || State.EndsAt is not DateTimeOffset end || trusted.Now() >= end || (!environment.Development && !DesktopTransition && !policy.EnforcementVerified) || ServerConnected == false
            || desktopTicket.HasValue && trusted.Now() >= confirmationDeadline
            || desktopOpen && (trusted.Now() - lastDesktopReport >= TimeSpan.FromSeconds(12) || explorer is null || InteractiveProcess(explorer.Pid, explorer.Created, explorer.Path) == null)
            || State.Mode == ClientMode.AdministrativeSession && !AuthorizedShell(administrativeShell))
            LockLocal("Istekla je administratorska dozvola ili Windows zaštita nije potvrđena.");
        else State = State with { Administrative = view with { Warning = ErrorCode, UpdateStatus = UpdateStatus() } };
        return true;
    }

    void CloseAdministration(bool verifyDesktop = false)
    {
        if (administrativeIntervals.Count > 0 && administrativeIntervals[^1].Until == long.MaxValue)
            administrativeIntervals[^1] = administrativeIntervals[^1] with { Until = DateTime.UtcNow.ToFileTimeUtc() };
        credentialedAccess = null;
        administrativeShell = default;
        administrativeMaintenance = false;
        if (!DesktopTransition && !verifyDesktop && !administrativeRecoveryRequired) return;
        desktopOpen = false;
        explorer = null;
        desktopTicket = null;
        try
        {
            if(administrativeDesktop.Pending)
            {
                policy.ReapplyLocked();
                policy.StopCustomerProcesses();
                administrativeDesktop.Close(policy.VerifyDesktopClosed);
            }
            else if (administrativeRecoveryRequired)
            {
                policy.ReapplyLocked();
                policy.VerifyDesktopClosed();
            }
            administrativeRecoveryRequired = false;
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or UnauthorizedAccessException or System.Security.Principal.IdentityNotMappedException or System.Text.Json.JsonException)
        {
            administrativeRecoveryRequired = true;
            if (!environment.Development && environment.PlayerSid != null)
            {
                try { AdministrativeWindowsSession.LogOffPlayer(environment.PlayerSid); }
                catch (InvalidOperationException) { events.Write("ADMIN_LOGOFF_PENDING", "RETRY"); }
            }
            ErrorCode = "ADMIN_DESKTOP_LOCK_FAILED";
            events.Write("ADMIN_DESKTOP_LOCK_FAILED", ex.GetType().Name);
        }
    }

    async Task AckAdministrativeLock(CancellationToken ct)
    {
        if (recovery?.Lease is not { AdministrativeAccess: { Status: "LOCKING", LockSequence: long sequence } access } lease
            || commandGap || recovery.AppliedSequence < sequence || !locallyLocked || maintenance
            || (!environment.Development && !policy.LockedVerified) || management.Running || trusted.Now() >= lease.ExpiresAt) return;

        lock (stateSync) CloseAdministration(verifyDesktop: true);
        if (administrativeRecoveryRequired) return;
        if (environment.Development)
            await protocol.EndAdministrativeSimulationAsync(token!, access.AccessId, lease.LeaseId, sequence, ct);
        else
        {
            policy.ReapplyLocked();
            policy.VerifyDesktopClosed();
            await protocol.AdministrativeLockAckAsync(token!, access.AccessId, lease.LeaseId, sequence, ct);
        }

    }

    async Task<LocalResponse> HandleAdministrative(LocalRequest request, (int Pid,long StartTicks) shell, CancellationToken ct)
    {
        if (!AuthorizedShell(shell) || request.SessionId is not Guid accessId || (!environment.Development && !DesktopTransition && !policy.EnforcementVerified))
            return new(false, "Administratorski pristup nije potvrđen.", State);
        await EnsureToken(ct);
        if (request.Type == "administrative-login" && State.Mode == ClientMode.AdministrativeLogin && State.SessionId == accessId
            && request.Email is { Length: > 0 and <= 180 } email && request.Password is { Length: > 0 and <= 200 } password)
        {
            await protocol.AdministrativeLoginAsync(token!, accessId, administrativeRuntimeId, email, password, ct);
            lock (stateSync)
            {
                credentialedAccess = accessId;
                administrativeShell = shell;
                management.Clear();
            }
            try
            {
                await UpdateAdministrativeLease(ct);
                lock (stateSync)
                {
                    if (State.Mode == ClientMode.AdministrativeSession && State.SessionId == accessId && AuthorizedShell(shell))
                    {
                        if (!environment.Development)
                        {
                            if (administrativeIntervals.Count == 64) administrativeIntervals.RemoveAt(0);
                            administrativeIntervals.Add(new(accessId, checked((int)WindowsProcessOwner.WTSGetActiveConsoleSessionId()),
                                DateTime.UtcNow.ToFileTimeUtc(), long.MaxValue));
                        }
                        return new(true, null, State);
                    }
                }
            }
            catch
            {
                LockLocal("Administratorska prijava nije potvrđena.");
                throw;
            }
            LockLocal("Administratorska prijava nije potvrđena.");
            return new(false, "Administratorska prijava nije potvrđena.", State);
        }
        if (request.Type == "desktop-confirm")
        {
            lock (stateSync)
            {
                TickAdministrative();
                if (desktopTicket is not Guid ticket || !Guid.TryParse(request.RequestId, out var supplied) || ticket != supplied ||
                    shell != administrativeShell || credentialedAccess != accessId || State.SessionId != accessId ||
                    State.Mode != ClientMode.AdministrativeSession || State.Administrative is not { SystemOperations: true } current)
                    return new(false, "Zahtev za radnu površinu više nije aktivan.", State);

                var path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
                explorer = InteractiveProcess(request.DesktopPid, request.DesktopCreated, path);
                if (explorer == null)
                {
                    LockLocal("Windows radna površina nije potvrđena. Potrebna je nova prijava.");
                    return new(false, "Windows radna površina nije potvrđena.", State);
                }
                administrativeDesktop.Arm(current.LeaseDeadline!.Value);
                lastDesktopReport = trusted.Now();
                desktopOpen = administrativeMaintenance = true;
                desktopTicket = null;
                State = State with { Administrative = current with { DesktopActive = true, MaintenanceActive = true } };
                events.Write("ADMIN_DESKTOP_CONFIRMED", accessId.ToString());
                return new(true, null, State);
            }
        }
        if (request.Type != "administrative-operation" || request.AdministrativeAction is not AdministrativeAction action
            || !Enum.IsDefined(action) || !Guid.TryParse(request.RequestId, out var requestId)
            || shell != administrativeShell || State.Mode != ClientMode.AdministrativeSession || State.SessionId != accessId)
            return new(false, "Administratorska sesija nije aktivna u ovom Shell-u.", State);
        if (action == AdministrativeAction.DESKTOP && (!request.SupportsDesktopConfirmation || !administrativeDesktop.Configured || DesktopTransition || State.Administrative?.SystemOperations != true))
            return new(false, "Otvaranje radne površine trenutno nije dostupno.", State);
        if (action == AdministrativeAction.UPDATE && !NewerVersion(State.Administrative?.AvailableVersion))
            return new(false, "Novije odobreno izdanje nije dostupno.", State);
        if (!await protocol.AdministrativeOperationAsync(token!, accessId, administrativeRuntimeId, requestId, action, request.Confirmed, ct))
            return new(false, "Zahtev je već evidentiran. Proverite ishod operacije.", State);
        ObserveServerConnection(true);

        bool ending = action is AdministrativeAction.END or AdministrativeAction.LOCK or AdministrativeAction.RESTART
            or AdministrativeAction.UPDATE or AdministrativeAction.REPAIR;
        if (ending)
        {
            LockLocal("Administratorski pristup je završen.");
            SaveRecovery();
            if (administrativeRecoveryRequired) return new(false, "Zaključavanje još nije potvrđeno.", State);
            if (action is AdministrativeAction.END or AdministrativeAction.LOCK) return new(true, null, State);
            // The existing deployment runner takes the installation and recovery locks before modifying files.
            return StartManagement(action, requestId);
        }
        lock (stateSync)
        {
            TickAdministrative();
            if (!AuthorizedShell(shell) || administrativeShell != shell || State.SessionId != accessId || State.Mode != ClientMode.AdministrativeSession || State.Administrative is not { } view)
                return new(false, "Administratorska dozvola je istekla.", State);
            switch (action)
            {
                case AdministrativeAction.DESKTOP:
                    confirmationDeadline = view.LeaseDeadline!.Value;
                    administrativeDesktop.Arm(confirmationDeadline);
                    desktopTicket = Guid.NewGuid();
                    try
                    {
                        policy.ReleaseDesktop();
                        if (trusted.Now() >= view.LeaseDeadline.Value)
                            throw new InvalidOperationException("Dozvola je istekla tokom otvaranja Windows radne površine.");
                        var window = trusted.Now().AddSeconds(8);
                        if (window < confirmationDeadline) confirmationDeadline = window;
                        administrativeDesktop.Arm(confirmationDeadline);
                        State = State with { Administrative = view with { DesktopAvailable = false, ProtectionVerified = false } };
                        return new(true, null, State, DesktopTicket: desktopTicket);
                    }
                    catch
                    {
                        administrativeRecoveryRequired = true;
                        LockLocal("Otvaranje Windows radne površine nije potvrđeno.");
                        throw;
                    }
                case AdministrativeAction.MAINTENANCE_START:
                    if (DesktopTransition) return new(false, "Prvo završite pristup radnoj površini.", State);
                    policy.ReapplyLocked();
                    policy.StopCustomerProcesses();
                    administrativeMaintenance = true;
                    break;
                case AdministrativeAction.MAINTENANCE_END:
                    CloseDesktop();
                    if (State.Mode != ClientMode.AdministrativeSession) return new(true, null, State);
                    break;
                case AdministrativeAction.DIAGNOSTICS:
                case AdministrativeAction.SUPPORT_BUNDLE:
                    return StartManagement(action, requestId);
            }
            State = State with { Administrative = view with { MaintenanceActive = administrativeMaintenance, ProtectionVerified = policy.EnforcementVerified } };
            events.Write("ADMIN_OPERATION", action.ToString());
            return new(true, null, State, AdministrativeResult: management.Result);
        }
    }

    void CloseDesktop()
    {
        if (DesktopTransition)
        {
            LockLocal("Odjava Windows naloga posle održavanja.");
            if (administrativeRecoveryRequired) throw new InvalidOperationException("Zaključavanje još nije potvrđeno.");
        }
        administrativeMaintenance = false;
    }

    LocalResponse StartManagement(AdministrativeAction action, Guid requestId) => management.Start(action, requestId)
        ? new(true, null, State, AdministrativeResult: environment.Development ? management.Result : "Operacija je pokrenuta…")
        : new(false, "Druga operacija održavanja je već u toku.", State);

    static bool ShellIsAlive((int Pid,long StartTicks) shell)
    {
        try
        {
            using var process = System.Diagnostics.Process.GetProcessById(shell.Pid);
            return !process.HasExited && process.StartTime.ToUniversalTime().Ticks == shell.StartTicks;
        }
        catch (Exception ex) when (ex is ArgumentException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            return false;
        }
    }

    bool NewerVersion(string? version) => Version.TryParse(version, out var available)
        && Version.TryParse(environment.Version, out var installed) && available > installed;

    async Task UpdateAdministrativeLease(CancellationToken ct)
    {
        var envelope = await FetchLease(ct);
        var lease = leases.Verify(envelope, Identity!.StationId);
        LeaseRecoveryPolicy.Validate(recovery, lease);
        if (lease.ConfigurationVersion != policy.CurrentVersion) throw new CryptographicException("Lease/configuration version mismatch");
        trusted.Observe(lease.IssuedAt);
        PersistUpdateDirective(lease.ClientUpdate);
        lock (stateSync)
            recovery = new(envelope, lease, recovery?.AppliedSequence ?? 0, trusted.Now(), recovery?.PendingLockSequence,
                recovery?.PendingLockSessionId, true, recovery?.BlockedSessionId, recovery?.PendingCommandAckSequence);
        await ReconcileCommands(ct);
        ApplyLease(lease);
        SaveRecovery();
    }
}
