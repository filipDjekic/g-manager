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
        if (access.Status == "LOCKING" || trusted.Now() >= lease.ExpiresAt || trusted.Now() >= access.ExpiresAt
            || (!environment.Development && !desktopOpen && !policy.EnforcementVerified) || administrativeRecoveryRequired
            || access.Status == "ACTIVE" && credentialedAccess != access.AccessId)
        {
            LockLocal("Administratorski pristup je zaključan.");
            return true;
        }
        bool active = access.Status == "ACTIVE";
        var deadline = lease.ExpiresAt < access.ExpiresAt ? lease.ExpiresAt : access.ExpiresAt;
        if (desktopOpen) administrativeDesktop.Arm(deadline);
        var view = new AdministrativeView(access.StationName, access.AdministratorName, access.Reason, deadline,
            access.SystemOperations, administrativeDesktop.Configured, administrativeMaintenance, policy.EnforcementVerified,
            environment.Version, access.AvailableVersion, UpdateStatus(), Identity is not null, ErrorCode);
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
            || State.EndsAt is not DateTimeOffset end || trusted.Now() >= end || (!environment.Development && !desktopOpen && !policy.EnforcementVerified) || ServerConnected == false
            || State.Mode == ClientMode.AdministrativeSession && !ShellIsAlive(administrativeShell))
            LockLocal("Istekla je administratorska dozvola ili Windows zaštita nije potvrđena.");
        else State = State with { Administrative = view with { Warning = ErrorCode, UpdateStatus = UpdateStatus() } };
        return true;
    }

    void CloseAdministration(bool verifyDesktop = false)
    {
        bool preserveSession = desktopOpen && ShellIsAlive(administrativeShell);
        credentialedAccess = null;
        administrativeShell = default;
        administrativeMaintenance = false;
        if (!desktopOpen && !verifyDesktop && !administrativeRecoveryRequired) return;
        desktopOpen = false;
        try
        {
            if(administrativeDesktop.Pending)
            {
                policy.ReapplyLocked();
                policy.StopCustomerProcesses();
                policy.VerifyDesktopClosed();
            }
            administrativeDesktop.Close(preserveSession);
            administrativeRecoveryRequired = false;
        }
        catch (Exception ex) when (ex is IOException or InvalidOperationException or UnauthorizedAccessException or System.Security.Principal.IdentityNotMappedException)
        {
            administrativeRecoveryRequired = true;
            if (!environment.Development && environment.PlayerSid != null)
                WindowsSessionPrivacy.LogOffPlayer(environment.PlayerSid);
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
        if (shell.Pid <= 0 || request.SessionId is not Guid accessId || (!environment.Development && !desktopOpen && !policy.EnforcementVerified))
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
                if (State.Mode == ClientMode.AdministrativeSession && State.SessionId == accessId) return new(true, null, State);
            }
            catch
            {
                LockLocal("Administratorska prijava nije potvrđena.");
                throw;
            }
            LockLocal("Administratorska prijava nije potvrđena.");
            return new(false, "Administratorska prijava nije potvrđena.", State);
        }
        if (request.Type != "administrative-operation" || request.AdministrativeAction is not AdministrativeAction action
            || !Enum.IsDefined(action) || !Guid.TryParse(request.RequestId, out var requestId)
            || shell != administrativeShell || State.Mode != ClientMode.AdministrativeSession || State.SessionId != accessId)
            return new(false, "Administratorska sesija nije aktivna u ovom Shell-u.", State);
        if (action == AdministrativeAction.DESKTOP && (!administrativeDesktop.Configured || desktopOpen))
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
            if (action is AdministrativeAction.END or AdministrativeAction.LOCK) return new(true, null, State);
            if (administrativeRecoveryRequired) return new(false, "Zaključavanje još nije potvrđeno.", State);
            // The existing deployment runner takes the installation and recovery locks before modifying files.
            return StartManagement(action, requestId);
        }
        lock (stateSync)
        {
            TickAdministrative();
            if (State.Mode != ClientMode.AdministrativeSession || State.Administrative is not { } view)
                return new(false, "Administratorska dozvola je istekla.", State);
            switch (action)
            {
                case AdministrativeAction.DESKTOP:
                    administrativeDesktop.Arm(view.LeaseDeadline!.Value);
                    try
                    {
                        policy.ReleaseDesktop();
                        if (trusted.Now() >= view.LeaseDeadline.Value)
                            throw new InvalidOperationException("Dozvola je istekla tokom otvaranja Windows radne površine.");
                        desktopOpen = true;
                    }
                    catch
                    {
                        administrativeRecoveryRequired = true;
                        LockLocal("Otvaranje Windows radne površine nije potvrđeno.");
                        throw;
                    }
                    administrativeMaintenance = true;
                    break;
                case AdministrativeAction.MAINTENANCE_START:
                    if(desktopOpen) CloseDesktop();
                    policy.ReapplyLocked();
                    policy.StopCustomerProcesses();
                    administrativeMaintenance = true;
                    break;
                case AdministrativeAction.MAINTENANCE_END:
                    CloseDesktop();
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
        if(desktopOpen) { policy.ReapplyLocked(); policy.StopCustomerProcesses(); policy.VerifyDesktopClosed(); }
        administrativeDesktop.Close(preserveSession: desktopOpen && ShellIsAlive(administrativeShell));
        desktopOpen = false;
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
