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
    DateTimeOffset administrativeShellContact;
    (int Session, long AuthenticationId)? administrativeLogon;
    bool desktopOpen, administrativeMaintenance, administrativeRecoveryRequired;

    Guid? desktopTicket;
    DateTimeOffset confirmationDeadline, lastDesktopReport;
    long desktopLaunchAfter, desktopPolicyVersion;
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

    PlayerProcess? InteractiveProcess(int pid, long created, string path, out (int Session, long AuthenticationId)? logon)
    {
        logon = null;
        if (pid <= 0 || environment.PlayerSid is not string sid) return null;
        using var handle = WindowsProcessOwner.OpenForAudit(pid);
        if (WindowsProcessOwner.PlayerConsoleLogon(handle, sid) is not { } identity) return null;
        var instance = new PlayerProcess(pid, created, identity.Session, sid, path);
        if (!WindowsProcessOwner.MatchesPlayer(handle, instance, sid) ||
            !WindowsProcessOwner.AliveAt(handle, DateTime.UtcNow.ToFileTimeUtc())) return null;
        logon = identity;
        return instance;
    }

    bool AuthorizedShell((int Pid, long StartTicks) shell, out (int Session, long AuthenticationId)? logon)
    {
        logon = null;
        if (shell.Pid <= 0 || !ShellIsAlive(shell)) return false;
        if (environment.Development) return true;
        var path = Path.GetFullPath(Path.Combine(AppContext.BaseDirectory, "..", "shell", "GManager.Client.Shell.exe"));
        return InteractiveProcess(shell.Pid, new DateTime(shell.StartTicks, DateTimeKind.Utc).ToFileTimeUtc(), path, out logon) != null;
    }

    bool BoundAdministrativeShell((int Pid, long StartTicks) shell) => shell == administrativeShell &&
        AuthorizedShell(shell, out var logon) && logon == administrativeLogon;

    bool MatchesAdministrativeExplorer(int pid, long created, out PlayerProcess? instance)
    {
        instance = null;
        if (created < desktopLaunchAfter) return false;
        var path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
        instance = InteractiveProcess(pid, created, path, out var logon);
        return instance != null && logon == administrativeLogon;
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
        if (DesktopTransition && (access.Status != "ACTIVE" || !access.SystemOperations || desktopPolicyVersion != lease.ConfigurationVersion)
            || access.Status == "LOCKING" || trusted.Now() >= lease.ExpiresAt || trusted.Now() >= access.ExpiresAt
            || (!environment.Development && !DesktopTransition && !policy.EnforcementVerified) || administrativeRecoveryRequired
            || access.Status == "ACTIVE" && (credentialedAccess != access.AccessId || !BoundAdministrativeShell(administrativeShell)))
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
        if (active && State.Mode != ClientMode.AdministrativeSession && administrativeLogon is { } logon)
        {
            if (administrativeIntervals.Count == 64) administrativeIntervals.RemoveAt(0);
            administrativeIntervals.Add(new(access.AccessId, logon.Session, DateTime.UtcNow.ToFileTimeUtc(), long.MaxValue));
        }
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
            || desktopOpen && (trusted.Now() - lastDesktopReport >= TimeSpan.FromSeconds(12) || explorer is null || !MatchesAdministrativeExplorer(explorer.Pid, explorer.Created, out _))
            || State.Mode == ClientMode.AdministrativeSession && (!BoundAdministrativeShell(administrativeShell)
                || !environment.Development && trusted.Now()-administrativeShellContact>=ShellContactLimit))
            LockLocal("Istekla je administratorska dozvola ili Windows zaštita nije potvrđena.");
        else State = State with { Administrative = view with { Warning = ErrorCode, UpdateStatus = UpdateStatus() } };
        return true;
    }

    void CloseAdministration(bool verifyDesktop = false)
    {
        credentialedAccess = null;
        administrativeShell = default;
        administrativeLogon = null;
        administrativeMaintenance = false;
        if (!DesktopTransition && !verifyDesktop && !administrativeRecoveryRequired && !administrativeDesktop.Pending)
        {
            EndAdministrativeAudit();
            return;
        }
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
            EndAdministrativeAudit();
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or UnauthorizedAccessException or System.Security.Principal.IdentityNotMappedException or System.Text.Json.JsonException)
        {
            administrativeRecoveryRequired = true;
            if (!environment.Development && environment.PlayerSid != null)
            {
                try { AdministrativeWindowsSession.LogOffPlayer(environment.PlayerSid); EndAdministrativeAudit(); }
                catch (InvalidOperationException) { events.Write("ADMIN_LOGOFF_PENDING", "RETRY"); }
            }
            ErrorCode = "ADMIN_DESKTOP_LOCK_FAILED";
            events.Write("ADMIN_DESKTOP_LOCK_FAILED", ex.GetType().Name);
        }
    }

    void EndAdministrativeAudit()
    {
        if (administrativeIntervals.Count > 0 && administrativeIntervals[^1].Until == long.MaxValue)
            administrativeIntervals[^1] = administrativeIntervals[^1] with { Until = DateTime.UtcNow.ToFileTimeUtc() };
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
        if (!AuthorizedShell(shell, out var logon) || request.SessionId is not Guid accessId || (!environment.Development && !DesktopTransition && !policy.LockedVerified))
            return new(false, "Administratorski pristup nije potvrđen.", State);
        await EnsureToken(ct);
        if (request.Type == "administrative-login" && State.Mode == ClientMode.AdministrativeLogin && State.SessionId == accessId
            && request.Email is { Length: > 0 and <= 180 } email && request.Password is { Length: > 0 and <= 200 } password)
        {
            await protocol.AdministrativeLoginAsync(token!, accessId, administrativeRuntimeId, email, password, ct);
            ObserveServerConnection(true);
            lock (stateSync)
            {
                if (!AuthorizedShell(shell, out var currentLogon) || currentLogon != logon || State.Mode != ClientMode.AdministrativeLogin || State.SessionId != accessId)
                    return new(false, "Windows prijava se promenila. Zatražite novu dodelu.", State);
                credentialedAccess = accessId;
                administrativeShell = shell;
                administrativeShellContact = trusted.Now();
                administrativeLogon = logon;
                management.Clear();
            }
            try
            {
                await UpdateAdministrativeLease(ct);
                lock (stateSync)
                {
                    if (State.Mode == ClientMode.AdministrativeSession && State.SessionId == accessId && BoundAdministrativeShell(shell))
                        return new(true, null, State);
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
                    !BoundAdministrativeShell(shell) || credentialedAccess != accessId || State.SessionId != accessId ||
                    State.Mode != ClientMode.AdministrativeSession || State.Administrative is not { SystemOperations: true } current)
                    return new(false, "Zahtev za radnu površinu više nije aktivan.", State);

                if (!MatchesAdministrativeExplorer(request.DesktopPid, request.DesktopCreated, out explorer))
                {
                    LockLocal("Windows radna površina nije potvrđena. Potrebna je nova prijava.");
                    events.Write("ADMIN_DESKTOP_UNCONFIRMED", accessId.ToString());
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
            || !BoundAdministrativeShell(shell) || State.Mode != ClientMode.AdministrativeSession || State.SessionId != accessId)
            return new(false, "Administratorska sesija nije aktivna u ovom Shell-u.", State);
        if (action == AdministrativeAction.DESKTOP && (!request.SupportsDesktopConfirmation || !administrativeDesktop.Configured || DesktopTransition || State.Administrative?.SystemOperations != true))
            return new(false, "Otvaranje radne površine trenutno nije dostupno.", State);
        if (action == AdministrativeAction.DESKTOP_LOGOFF && (environment.Development || State.Administrative?.SystemOperations != true))
            return new(false, "Kontrolisana odjava trenutno nije dostupna.", State);
        if (action == AdministrativeAction.UPDATE && !NewerVersion(State.Administrative?.AvailableVersion))
            return new(false, "Novije odobreno izdanje nije dostupno.", State);
        if (!await protocol.AdministrativeOperationAsync(token!, accessId, administrativeRuntimeId, requestId, action, request.Confirmed, ct))
            return new(false, "Zahtev je već evidentiran. Proverite ishod operacije.", State);
        ObserveServerConnection(true);
        if (action == AdministrativeAction.DESKTOP) await UpdateAdministrativeLease(ct);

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
            if (!BoundAdministrativeShell(shell) || State.SessionId != accessId || State.Mode != ClientMode.AdministrativeSession || State.Administrative is not { } view)
                return new(false, "Administratorska dozvola je istekla.", State);
            switch (action)
            {
                case AdministrativeAction.DESKTOP_LOGOFF:
                    if (!administrativeDesktop.Pending) administrativeDesktop.Arm(view.LeaseDeadline!.Value, forLogoff: true);
                    LockLocal("Kontrolisana odjava radi održavanja.");
                    SaveRecovery();
                    return administrativeRecoveryRequired
                        ? new(false, "Odjava i zaključavanje još nisu potvrđeni.", State)
                        : new(true, null, State);
                case AdministrativeAction.DESKTOP:
                    if (!view.SystemOperations || !policy.LockedVerified || DesktopTransition)
                        return new(false, "Windows zaštita ili dozvola za radnu površinu više nije potvrđena.", State);
                    try
                    {
                        var leaseDeadline = view.LeaseDeadline!.Value;
                        confirmationDeadline = leaseDeadline;
                        administrativeDesktop.Arm(confirmationDeadline);
                        desktopTicket = Guid.NewGuid();
                        desktopPolicyVersion = policy.CurrentVersion;
                        policy.ReleaseDesktop();
                        if (ct.IsCancellationRequested || !BoundAdministrativeShell(shell) || trusted.Now() >= confirmationDeadline)
                            throw new InvalidOperationException("Zahtev ili Windows prijava više nisu aktivni.");
                        desktopLaunchAfter = DateTime.UtcNow.ToFileTimeUtc();
                        var window = trusted.Now().AddSeconds(8);
                        confirmationDeadline = window < leaseDeadline ? window : leaseDeadline;
                        administrativeDesktop.Arm(confirmationDeadline);
                        State = State with { Administrative = view with { DesktopAvailable = false, ProtectionVerified = false } };
                        return new(true, null, State, DesktopTicket: desktopTicket, DesktopLaunchDeadline: confirmationDeadline);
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
