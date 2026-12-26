using System.Security.Cryptography;
using System.Text.Json;
using GManager.Client.Domain;
using GManager.Client.Protocol;

namespace GManager.Client.Service;

public sealed partial class ClientRuntime(ProtectedIdentityStore store, IMachineProtocolClient protocol, StationPolicyEnforcer policy,
    SessionLeaseVerifier leases, OperationalEventWriter events, ClientEnvironment environment,TimeProvider? timeProvider=null)
{
    readonly SemaphoreSlim gate = new(1,1);
    readonly object stateSync = new();
    public ClientViewState State { get; private set; } = ClientViewState.Locked();
    // UI telemetry only. Never used for lease validity, authorization or Windows enforcement.
    int serverConnection;
    long acknowledgedHeartbeatUtcTicks;
    (int Pid,long StartTicks) gamingShell;
    (int Pid,long StartTicks) observedShell;
    int observedWindowsSession;
    DateTimeOffset lastShellReport;
    DateTimeOffset gamingShellContact;
    SessionLease? authorizedGamingLease;
    Guid? pendingPrivacySession;
    bool recoveryCompleted, leaseReconciled, recoveryStorageHealthy = true;
    readonly TaskCompletionSource recoveryReady = new(TaskCreationOptions.RunContinuationsAsynchronously);
    string recoveryStatus = "STARTING";
    string snapshotStatus = "NOT_READ";
    readonly DateTimeOffset startedAt = DateTimeOffset.UtcNow;
    static readonly TimeSpan ShellContactLimit = TimeSpan.FromSeconds(45);
    int playerPipeListening, adminPipeListening;
    long playerPipeFailures, adminPipeFailures;
    volatile bool processTraceConnected;
    (DateTimeOffset Timestamp,int? Unavailable,long Dropped)? processInventory;
    internal void SetPipeListening(bool admin,bool listening)
    {
        if(admin) Volatile.Write(ref adminPipeListening,listening?1:0);
        else Volatile.Write(ref playerPipeListening,listening?1:0);
    }
    internal void RecordPipeFailure(bool admin)
    {
        if(admin) Interlocked.Increment(ref adminPipeFailures);
        else Interlocked.Increment(ref playerPipeFailures);
    }
    internal void SetProcessTraceConnected(bool connected) => processTraceConnected=connected;
    internal void ReportProcessInventory(int? unavailable,long dropped)
    {
        lock(stateSync) processInventory=(DateTimeOffset.UtcNow,unavailable,dropped);
    }
    string OperationalMode => maintenance ? "MAINTENANCE" : State.Mode switch
    {
        ClientMode.Active => "GAMING",
        ClientMode.AdministrativeSession => "ADMINISTRATIVE",
        _ => "LOCKED"
    };
    bool stationShellReported;
    bool customShellEntry;
    string? reportedHook;
    private bool ShellProfileActive()
    {
        try
        {
            using var journal = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(environment.StateDirectory, "station-shell.json")));
            var root = journal.RootElement;
            return root.GetProperty("phase").GetString() == "Active" && root.GetProperty("sid").GetString() == environment.PlayerSid &&
                root.GetProperty("entries").EnumerateArray().Any(entry => entry.GetProperty("feature").GetString() == "Shell");
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException or KeyNotFoundException)
        { return false; }
    }
    long? hookCallbackAge;
    public bool? ServerConnected => Volatile.Read(ref serverConnection) switch { 1 => true, -1 => false, _ => null };
    void ObserveServerConnection(bool connected)
    {
        int previous=Interlocked.Exchange(ref serverConnection,connected?1:-1);
        if(previous!=0 && previous!=(connected?1:-1))
            WriteRecoveryEvent(connected?"BACKEND_RECONNECTED":"BACKEND_DISCONNECTED",OperationalMode);
    }
    readonly (StoredIdentity? Identity,string? Failure) identity=ReadIdentity(store);
    public StoredIdentity? Identity => identity.Identity;
    string? token;
    DateTimeOffset tokenExpiry, preparingUntil;
    ClientRecoveryState? recovery;
    TrustedLeaseClock trusted = new((timeProvider??TimeProvider.System).GetUtcNow(),timeProvider);
    bool maintenance, locallyLocked, commandGap, initialized;
    public string? ErrorCode { get; private set; }
    // The primary refresh failure stays visible even if the error-reporting heartbeat succeeds or fails.
    public MachineApiFailure? DevelopmentFailure { get; private set; }
    string DevelopmentError => DevelopmentFailure?.Summary ?? ErrorCode ?? "";
    string MaintenancePath => Path.Combine(environment.StateDirectory,"maintenance.json");

    internal ProcessVerdict EvaluateProcess(PlayerProcess instance, Action<ProcessVerdict>? commit = null)
    {
        if (!Monitor.TryEnter(stateSync)) return new("Unknown", "StateTransition");
        try
        {
            if (maintenance || desktopOpen || administrativeMaintenance ||
                State.Mode is ClientMode.AdministrativeSession or ClientMode.Maintenance)
                return new("Exempt", "Administration");
            if (State.SessionState == GamingClientState.LOCKING || !recoveryCompleted || administrativeRecoveryRequired)
                return new("Unknown", "RecoveryOrTransition");
            if (locallyLocked && State.Mode is (ClientMode.Locked or ClientMode.Login or ClientMode.AdministrativeLogin))
                return policy.EvaluateInstance(instance, null, commit);
            if (!locallyLocked && !commandGap && State.Mode == ClientMode.Active && State.SessionId is Guid session &&
                authorizedGamingLease is { } lease && lease.SessionId == session && lease.ConfigurationVersion == policy.CurrentVersion &&
                !LeaseDeadlinePolicy.MustLock(lease, trusted.Now()))
                return policy.EvaluateInstance(instance, session, commit);
            return new("Unknown", "NoConfirmedSessionState");
        }
        finally { Monitor.Exit(stateSync); }
    }

    public async Task Recover(CancellationToken ct)
    {
        WriteRecoveryEvent("RECOVERY_STARTED","LOCKED");
        WriteHealth();
        // Apply-policy also reads this lease. Expire it before any Windows policy recovery.
        if(!environment.Development) File.Delete(MaintenancePath);
        lock (stateSync) CloseAdministration(verifyDesktop: true);
        if(identity.Failure is string identityFailure)
        {
            ErrorCode="IDENTITY_INVALID";
            WriteRecoveryEvent("RECOVERY_IDENTITY_REJECTED",identityFailure);
        }
        var cryptographicPhase=CryptographicFailurePhase.Recovery;
        try
        {
            if(Identity is not null)
            {
                var saved = store.LoadSnapshot<ClientRecoveryState>(out bool legacy);
                snapshotStatus = saved is null ? "MISSING" : legacy ? "LEGACY" : "VERIFIED";
                if(saved is not null)
                {
                    cryptographicPhase=CryptographicFailurePhase.SessionLeaseVerification;
                    if(saved.Envelope is not { Payload.Length: > 0, Signature.Length: > 0 })
                        throw new InvalidDataException("Recovery snapshot has no signed lease");
                    var verified = leases.Verify(saved.Envelope,Identity.StationId);
                    LeaseRecoveryPolicy.ValidateSnapshot(saved,verified);
                    trusted = new(saved.TrustedUtcFloor,timeProvider);
                    recovery = saved with { Lease=verified,LocallyLocked=true,
                        BlockedSessionId=!environment.Development && verified.Directive=="ACTIVE" ? verified.SessionId : saved.BlockedSessionId };
                }
            }
        }
        catch(Exception ex) when(IsRecoveryDataFailure(ex))
        {
            if(ex is CryptographicException cryptographicFailure)events.WriteDevelopmentCryptographicFailure("recovery",cryptographicPhase,cryptographicFailure);
            snapshotStatus="REJECTED";
            ErrorCode="RECOVERY_FAILED";
            WriteRecoveryEvent("RECOVERY_REJECTED",ex.GetType().Name);
        }
        try
        {
            if(Identity is not null && store.LoadPolicy<SignedStationPolicy>() is { } cached)
                await policy.ApplyAsync(cached,Identity.StationId,ct);
        }
        catch(Exception ex) when(IsRecoveryDataFailure(ex))
        {
            ErrorCode="RECOVERY_FAILED";
            WriteRecoveryEvent("RECOVERY_POLICY_REJECTED",ex.GetType().Name);
        }
        try { LockLocal("Service restart"); }
        catch(Exception ex) when(IsRecoveryDataFailure(ex))
        {
            recoveryStatus="LOCK_FAILED";
            ErrorCode="WINDOWS_ENFORCEMENT_UNAVAILABLE";
            WriteRecoveryEvent("RECOVERY_LOCK_FAILED",ex.GetType().Name);
            WriteHealth();
            throw;
        }
        if(!environment.Development)
        {
            if(recovery?.Lease.SessionId is Guid interrupted) ReviewAndLogoff(interrupted,"Service restart");
            else if(snapshotStatus=="REJECTED" || snapshotStatus=="MISSING" || Identity is null)
                WindowsSessionPrivacy.LogOffPlayer(environment.PlayerSid!);
        }
        TrySaveRecovery();
        recoveryCompleted=true;
        recoveryStatus=administrativeRecoveryRequired || pendingPrivacySession.HasValue || !recoveryStorageHealthy ||
            (!environment.Development && !policy.LockedVerified) || ErrorCode is not null
            ? "DEGRADED" : "LOCKED";
        WriteRecoveryEvent("RECOVERY_APPLIED",recoveryStatus);
        WriteHealth();
        recoveryReady.TrySetResult();
    }
    internal Task WaitForRecovery(CancellationToken ct) => recoveryReady.Task.WaitAsync(ct);
    static bool IsRecoveryDataFailure(Exception ex) => ex is JsonException or CryptographicException or IOException or
        InvalidDataException or InvalidOperationException or FormatException or UnauthorizedAccessException or KeyNotFoundException;
    static (StoredIdentity?,string?) ReadIdentity(ProtectedIdentityStore store)
    {
        try
        {
            var stored=store.Load();
            if(stored is not null && (stored.IdentityId==Guid.Empty || stored.StationId==Guid.Empty || stored.PrivateKey is not { Length:32 }))
                throw new InvalidDataException("Machine identity is incomplete.");
            return (stored,null);
        }
        catch(Exception ex) when(IsRecoveryDataFailure(ex)) { return (null,ex.GetType().Name); }
    }
    void WriteRecoveryEvent(string code,string state)
    {
        try { events.Write(code,state); }
        catch(Exception ex) when(ex is IOException or UnauthorizedAccessException) { }
    }
    public void Tick()
    {
        lock(stateSync) TickCore();
    }
    void TickCore()
    {
        if (!environment.Development && State.Mode==ClientMode.Active &&
            (!AuthorizedShell(gamingShell,out _) || trusted.Now()-gamingShellContact>=ShellContactLimit))
        {
            LockLocal("Shell ili lokalna veza više nisu aktivni.");
            WriteRecoveryEvent("GAMING_SHELL_CONTACT_LOST","LOCKED");
        }
        if(State.Mode==ClientMode.Active &&
            (authorizedGamingLease is not { } active || active.ConfigurationVersion!=policy.CurrentVersion || LeaseDeadlinePolicy.MustLock(active,trusted.Now())))
            LockLocal("Lease deadline or configuration change");
        if(pendingPrivacySession is Guid pending) ReviewAndLogoff(pending,"Retry after interrupted session");
        bool enabled=false;
        if(!environment.Development && File.Exists(MaintenancePath))
        {
            try
            {
                var value=JsonSerializer.Deserialize<MaintenanceLease>(File.ReadAllBytes(MaintenancePath),new JsonSerializerOptions { PropertyNameCaseInsensitive=true });
                enabled=value is not null && value.ExpiresAt>trusted.Now();
            }
            catch(JsonException) { ErrorCode="MAINTENANCE_STATE_INVALID"; }
            catch(IOException) { ErrorCode="MAINTENANCE_STATE_UNAVAILABLE"; }
        }
        if(enabled)
        {
            if(!policy.CheckApplicationIdentity()) { ErrorCode="WINDOWS_ENFORCEMENT_UNAVAILABLE"; policy.ReapplyLocked(); }
            if(!maintenance) { CloseAdministration(); policy.StopCustomerProcesses(); events.Write("MAINTENANCE_ENTER","LOCAL_ADMIN"); }
            maintenance=true;
            State=ClientViewState.Locked("Lokalni Windows administrator održava računar") with { Mode=ClientMode.Maintenance,Heading="Održavanje stanice" };
        }
        else
        {
            if(!policy.CheckApplicationIdentity()) { ErrorCode="WINDOWS_ENFORCEMENT_UNAVAILABLE"; LockLocal("Application Identity unavailable"); }
            if(maintenance) {
                maintenance=false;
                ProtectedIdentityStore.AtomicWrite(MaintenancePath,JsonSerializer.SerializeToUtf8Bytes(new { ExpiresAt=DateTimeOffset.MinValue }));
                policy.ReapplyLocked();
                events.Write("MAINTENANCE_EXIT","LOCKED");
            }
            if (!TickAdministrative())
            {
                if(locallyLocked && State.Mode==ClientMode.Login && (recovery is null || !CanUseAssignment(recovery.Lease)) &&
                    (State.EndsAt is null || recovery is null || LeaseDeadlinePolicy.MustLock(recovery.Lease,trusted.Now())))
                    LockLocal("Lease deadline");
                if(leaseReconciled && recovery is not null && CanUseAssignment(recovery.Lease) && locallyLocked) ShowAssignment(recovery.Lease);
            }
        }
        WriteHealth();
    }
    bool healthWriteFailed;
    void WriteHealth()
    {
        bool shellAlive=observedShell.Pid>0 && WindowsProcessOwner.WTSGetActiveConsoleSessionId()==observedWindowsSession && ShellIsAlive(observedShell);
        long heartbeatTicks=Interlocked.Read(ref acknowledgedHeartbeatUtcTicks);
        byte[] report=JsonSerializer.SerializeToUtf8Bytes(new {
            timestamp=DateTimeOffset.UtcNow, mode=State.Mode.ToString(), sessionState=State.SessionState.ToString(), version=environment.Version, initialized,
            servicePid=Environment.ProcessId, startedAt, operationalMode=OperationalMode, lockedVerified=policy.LockedVerified && !administrativeRecoveryRequired && pendingPrivacySession is null,
            recovery=new { status=recoveryStatus, snapshot=snapshotStatus, storageHealthy=recoveryStorageHealthy, privacyPending=pendingPrivacySession.HasValue },
            ipc=new { playerListening=Volatile.Read(ref playerPipeListening)==1, adminListening=Volatile.Read(ref adminPipeListening)==1,
                playerFailures=Interlocked.Read(ref playerPipeFailures), adminFailures=Interlocked.Read(ref adminPipeFailures) },
            processSupervisor=new { enabled=!environment.Development, traceConnected=processTraceConnected,
                inventoryAt=processInventory?.Timestamp, unavailable=processInventory?.Unavailable, dropped=processInventory?.Dropped },
            businessSession=new { present=recovery?.Lease is { Directive:"ACTIVE", SessionId:not null }, deadline=recovery?.Lease.GraceEndsAt },
            offlineContinuation=State.Mode==ClientMode.Active && ServerConnected==false,
            shell = new { pid=observedShell.Pid, windowsSession=observedWindowsSession, lastReport=lastShellReport, custom=stationShellReported, customEntry=customShellEntry,
                alive=shellAlive, responsive=shellAlive && DateTimeOffset.UtcNow-lastShellReport < ShellContactLimit,
                hook=reportedHook, callbackAgeAtReportSeconds=hookCallbackAge },
            development=environment.Development, enforcementVerified=policy.EnforcementVerified, appLockerVerified=policy.AppLockerVerified, errorCode=ErrorCode, serverConnected=ServerConnected,
            apiFailure=environment.Development?DevelopmentFailure:null,
            stationId=environment.Development?Identity?.StationId:null, clientMode=environment.Development?"DEVELOPMENT":"PRODUCTION",
            installationHeartbeat=!environment.Development && heartbeatTicks>0 && Identity is { } installed
                ? new { installed.StationId, installed.IdentityId, acknowledgedAt=new DateTimeOffset(heartbeatTicks,TimeSpan.Zero) } : null,
            deadline=recovery?.Lease.GraceEndsAt
        });
        try
        {
            ProtectedIdentityStore.AtomicWrite(Path.Combine(environment.StateDirectory,"health.json"),report);
            healthWriteFailed=false;
        }
        catch(Exception ex) when(ex is IOException or UnauthorizedAccessException)
        {
            if(!healthWriteFailed) WriteRecoveryEvent("HEALTH_WRITE_FAILED",ex.GetType().Name);
            healthWriteFailed=true;
        }
    }
    public async Task Refresh(CancellationToken ct)
    {
        if(Identity is null) { ErrorCode=identity.Failure is null?"ENROLLMENT_REQUIRED":"IDENTITY_INVALID"; initialized=true; Tick(); return; }
        await gate.WaitAsync(ct);
        var cryptographicPhase=CryptographicFailurePhase.Authentication;
        DevelopmentFailure=null;
        try
        {
            Tick();
            await EnsureToken(ct);
            if(!maintenance)
            {
                cryptographicPhase=CryptographicFailurePhase.ConfigurationSignature;
                await policy.ApplyAsync(await protocol.ConfigurationAsync(token!,ct),Identity.StationId,ct);
                cryptographicPhase=CryptographicFailurePhase.SessionLeaseVerification;
                // A restarted/locked Service must settle old access, never renew it while awaiting login.
                if(State.Mode!=ClientMode.Active && recovery?.Lease.BillingMode=="TIME_BALANCE" && recovery.Lease.Directive=="ACTIVE" && recovery.Lease.SessionId is Guid interrupted)
                {
                    await protocol.RecoverSessionAsync(token!,interrupted,ct);
                    WriteRecoveryEvent("SESSION_RECOVERY_ACCEPTED","LOCKED");
                }
                var envelope=await FetchLease(ct);
                var lease=leases.Verify(envelope,Identity.StationId);
                if(State.Mode!=ClientMode.Active && lease.BillingMode=="TIME_BALANCE" && lease.Directive=="ACTIVE" && lease.SessionId is Guid orphaned) {
                    await protocol.RecoverSessionAsync(token!,orphaned,ct);
                    envelope=await FetchLease(ct);lease=leases.Verify(envelope,Identity.StationId);
                    if(lease.Directive!="LOCK")throw new InvalidOperationException("Backend has not confirmed session recovery");
                    WriteRecoveryEvent("SESSION_RECOVERY_ACCEPTED","LOCKED");
                }
                LeaseRecoveryPolicy.Validate(recovery,lease);
                trusted.Observe(lease.IssuedAt);
                cryptographicPhase=CryptographicFailurePhase.ConfigurationVersion;
                if(lease.ConfigurationVersion!=policy.CurrentVersion) {
                    var exception=new CryptographicException("Lease/configuration version mismatch");
                    if(environment.Development){exception.Data[OperationalEventWriter.CurrentVersionKey]=policy.CurrentVersion;exception.Data[OperationalEventWriter.ReceivedVersionKey]=lease.ConfigurationVersion;}
                    throw exception;
                }
                PersistUpdateDirective(lease.ClientUpdate);
                cryptographicPhase=CryptographicFailurePhase.LocalAction;
                lock(stateSync)
                {
                    if(State.Mode==ClientMode.Active && (lease.SessionId!=State.SessionId || LeaseDeadlinePolicy.MustLock(lease,trusted.Now())))
                        LockLocal("Backend lock/deadline");
                    leaseReconciled=false;
                    recovery=new(envelope,lease,recovery?.AppliedSequence??0,trusted.Now(),recovery?.PendingLockSequence,recovery?.PendingLockSessionId,recovery?.LocallyLocked??true,recovery?.BlockedSessionId,recovery?.PendingCommandAckSequence);
                }
                await ReconcileCommands(ct);
                ApplyLease(lease);
                await AckPendingLock(ct);
                await AckAdministrativeLock(ct);
                SaveRecovery();
            }
            ErrorCode=administrativeRecoveryRequired ? "ADMIN_DESKTOP_LOCK_FAILED" : recovery?.BlockedSessionId is Guid blocked && blocked==recovery.Lease.SessionId && recovery.Lease.Directive=="ACTIVE" ? "SESSION_RECONCILIATION_REQUIRED" : null;
            await protocol.HeartbeatAsync(token!,Heartbeat(),ct);
            if(ErrorCode is null && !maintenance)
                Interlocked.Exchange(ref acknowledgedHeartbeatUtcTicks,DateTimeOffset.UtcNow.UtcTicks);
            ObserveServerConnection(true);
            DevelopmentFailure=null;
        }
        catch(HttpRequestException ex)
        {
            ObserveServerConnection(ex.StatusCode is not null);
            lock (stateSync)
                if (DesktopTransition) LockLocal("Obnova dozvole za Windows radnu površinu nije potvrđena.");
            if(ex.StatusCode is System.Net.HttpStatusCode.Unauthorized or System.Net.HttpStatusCode.Forbidden)
            {
                token=null;
                LockLocal("Machine authorization rejected");
            }
            DevelopmentFailure=environment.Development && ex is MachineApiException api ? api.Failure : null;
            ErrorCode=ex is MachineApiException failure ? failure.Failure.ErrorCode : ex.StatusCode is not null ? "API_HTTP_"+(int)ex.StatusCode.Value : "BACKEND_UNAVAILABLE";
            Tick(); TrySaveRecovery();
        }
        catch(OperationCanceledException) when(!ct.IsCancellationRequested) { ObserveServerConnection(false); ErrorCode="BACKEND_TIMEOUT"; Tick(); TrySaveRecovery(); }
        catch(ServerStateRollbackException) { ErrorCode="SERVER_STATE_ROLLBACK"; LockLocal("Server recovery requires reconciliation"); TrySaveRecovery(); events.Write("SERVER_STATE_ROLLBACK","LOCKED"); }
        catch(CryptographicException ex) { events.WriteDevelopmentCryptographicFailure("refresh",cryptographicPhase,ex); ErrorCode="SIGNATURE_REJECTED"; LockLocal("Invalid signed lease/policy"); TrySaveRecovery(); }
        catch(Exception ex) when(IsRecoveryDataFailure(ex)) { ErrorCode="POLICY_FAILED"; LockLocal("Policy failed"); TrySaveRecovery(); }
        finally {
            initialized=true;
            try {
                if(ErrorCode is not null && token is not null)
                    try { await protocol.HeartbeatAsync(token,Heartbeat(),ct); ObserveServerConnection(true); }
                    catch(HttpRequestException ex) { ObserveServerConnection(ex.StatusCode is not null); }
                    catch(OperationCanceledException) { ObserveServerConnection(false); }
                    catch(JsonException) { }
            } finally { try { Tick(); } finally { gate.Release(); } }
        }
    }
    public async Task<LocalResponse> Handle(LocalRequest request,bool administrator,CancellationToken ct,(int Pid,long StartTicks) shell=default)
    {
        Tick();
        if(request.Type=="status")
        {
            lock (stateSync)
            {
                bool stationPeer = false;
                if (!environment.Development && !administrator && shell.Pid > 0)
                {
                    using var handle = WindowsProcessOwner.OpenForAudit(shell.Pid);
                    if (WindowsProcessOwner.CreationTime(handle) is long born && DateTime.FromFileTimeUtc(born).Ticks == shell.StartTicks &&
                        WindowsProcessOwner.TokenSession(handle) is int session && session > 0 && session == WindowsProcessOwner.WTSGetActiveConsoleSessionId() &&
                        WindowsProcessOwner.OwnerSid(handle) == environment.PlayerSid)
                    {
                        stationPeer = true;
                        if(observedShell!=shell) WriteRecoveryEvent("SHELL_CONNECTED",OperationalMode);
                        observedShell = shell;
                        observedWindowsSession = session;
                        lastShellReport = DateTimeOffset.UtcNow;
                        if(shell==gamingShell) gamingShellContact=trusted.Now();
                        if(shell==administrativeShell) administrativeShellContact=trusted.Now();
                        stationShellReported = request.StationShell;
                        customShellEntry = request.CustomShellEntry;
                        reportedHook = request.HookStatus is "Inactive" or "InstallFailed" or "Installed" or "CallbackObserved" ? request.HookStatus : "Unknown";
                        hookCallbackAge = request.HookCallbackAgeSeconds is >= 0 ? request.HookCallbackAgeSeconds : null;
                    }
                }
                if (desktopOpen && stationPeer && BoundAdministrativeShell(shell) && explorer is { } instance &&
                    request.DesktopPid == instance.Pid && request.DesktopCreated == instance.Created)
                    lastDesktopReport = trusted.Now();
                if (State.Mode == ClientMode.AdministrativeSession && (shell.Pid <= 0 || shell != administrativeShell))
                {
                    var redacted = ClientViewState.Locked("Stanica je rezervisana za održavanje.");
                    return new(true, null, administrator ? redacted with { Mode = ClientMode.AdministrativeSession } : redacted);
                }
                return new(true, environment.Development && ErrorCode is not null ? DevelopmentError : null, State,
                    policy.VisibleApplications, AdministrativeResult: State.Mode == ClientMode.AdministrativeSession ? management.Result : null,
                    StationShortcutsEnabled: stationPeer && request.StationShell && ShellProfileActive());
            }
        }
        if(request.Type=="development-reset" && environment.Development)
        {
            await gate.WaitAsync(ct);
            try
            {
                if(Identity is null) return new(false,"ENROLLMENT_REQUIRED",State);
                await EnsureToken(ct);
                var envelope=await protocol.LeaseAsync(token!,ct);
                var lease=leases.Verify(envelope,Identity.StationId);
                var snapshot=await protocol.SnapshotAsync(token!,ct);
                if(lease.SessionId is not null || lease.Directive=="ACTIVE" || snapshot.SessionId is not null)
                    return new(false,"Active server session: reset refused.",State);
                string archive=Path.Combine(environment.StateDirectory,"archives",DateTimeOffset.UtcNow.ToString("yyyyMMddTHHmmssfffffffZ"));
                Directory.CreateDirectory(archive);
                foreach(string name in new[]{"snapshot.dpapi","snapshot.json","station-policy.json","health.json","client.json"})
                {
                    string source=Path.Combine(environment.StateDirectory,name);
                    if(File.Exists(source)) File.Copy(source,Path.Combine(archive,name));
                }
                policy.ResetDevelopmentCache();
                lock(stateSync) recovery=new(envelope,lease,snapshot.CommandCursor,lease.IssuedAt,null,null,true);
                trusted=new(lease.IssuedAt,timeProvider);
                SaveRecovery(); ErrorCode=null;
                events.Write("DEVELOPMENT_STATE_RESET","SIMULATED");
                return new(true,null,State);
            }
            catch(MachineApiException ex) { return new(false,ex.Failure.Summary,State); }
            finally { gate.Release(); }
        }
        if((request.Type is "prepare-maintenance" or "prepare-update") && administrator)
        {
            await gate.WaitAsync(ct);
            try {
                if(request.Type=="prepare-update" && (DesktopTransition || administrativeRecoveryRequired ||
                    recovery?.Lease.AdministrativeAccess is { Status: "ACTIVE" or "ASSIGNED" }))
                    return new(false,"Administratorski pristup mora biti završen pre ažuriranja.",State);
                if(request.Type=="prepare-update" && !maintenance && recovery is not null && !LeaseDeadlinePolicy.MustLock(recovery.Lease,trusted.Now())) return new(false,"Aktivna gaming sesija mora biti završena pre ažuriranja.",State);
                if(request.Type=="prepare-update" && !environment.Development) {
                    if(Identity is null)return new(false,"Stanica nije registrovana.",State);
                    try {
                        await EnsureToken(ct);
                        var intent=recovery?.Lease.ClientUpdate;
                        await protocol.ClaimUpdateAsync(token!,intent is not null && intent.ExpiresAt>trusted.Now()?intent.Id:null,ct);
                    } catch(HttpRequestException) {return new(false,"Server nije odobrio instalaciju. Proverite sesije i vezu pre ponovnog pokušaja.",State);}
                }
                preparingUntil=trusted.Now().AddSeconds(30);
                LockLocal("Local administrator");
                if(request.Type=="prepare-maintenance" && recovery?.Lease.SessionId is Guid sessionId) {
                    lock(stateSync) recovery=recovery with { BlockedSessionId=sessionId,LocallyLocked=true };
                    SaveRecovery();
                    ErrorCode="SESSION_RECONCILIATION_REQUIRED";
                }
                events.Write("MAINTENANCE_PREPARE","LOCAL_ADMIN"); return new(true,null,State);
            }
            finally { gate.Release(); }
        }
        if(Identity is null) return new(false,"Stanica nije registrovana.",State);
        await gate.WaitAsync(ct);
        var cryptographicPhase=CryptographicFailurePhase.Authentication;
        try
        {
            Tick();
            if(maintenance || trusted.Now()<preparingUntil) return new(false,"Stanica je u režimu održavanja.",State);
            if(administrativeRecoveryRequired || pendingPrivacySession.HasValue || !environment.Development && !recoveryCompleted)
                return new(false,"Windows servis još nije potvrdio zaključavanje.",State);
            if (request.Type is "administrative-login" or "administrative-operation" or "desktop-confirm") return await HandleAdministrative(request,shell,ct);
            var logoutSession = request.Type == "logout" && State.Mode == ClientMode.Active && request.SessionId == State.SessionId
                ? request.SessionId : null;
            if (logoutSession.HasValue) { LockLocal("Customer logout"); SaveRecovery(); }
            await EnsureToken(ct);
            cryptographicPhase=CryptographicFailurePhase.LocalAction;
            if (request.Type is "order-products" or "order" or "order-history")
            {
                if (State.Mode != ClientMode.Active || request.SessionId is not Guid orderSession
                    || orderSession != State.SessionId)
                    return new(false, "Sesija više nije aktivna.", State, OrderOutcomeUnknown: request.Type == "order");
                if (request.Type == "order-products")
                {
                    var products = await protocol.OrderProductsAsync(token!, orderSession, ct);
                    ObserveServerConnection(true);
                    return new(true, null, State, OrderProducts: products);
                }
                if (request.Type == "order-history")
                {
                    if (request.OrderHistoryQuery is not { Page: >= 0, Size: >= 1 and <= 20, Statuses: { Count: <= 5 } } query
                        || query.Statuses.Any(status => !Enum.IsDefined(status)))
                        return new(false, "Proverite filtere narudžbina.", State);
                    var history = await protocol.OrderHistoryAsync(token!, orderSession, query, ct);
                    ObserveServerConnection(true);
                    Tick();
                    var stateAfterRead = State;
                    return stateAfterRead.Mode == ClientMode.Active && stateAfterRead.SessionId == orderSession
                        ? new(true, null, stateAfterRead, OrderHistory: history)
                        : new(false, "Sesija više nije aktivna.", stateAfterRead);
                }
                if (request.OrderItems is not { Count: > 0 and <= 100 } items
                    || request.ExpectedOrderTotal is not decimal expectedTotal
                    || !Guid.TryParse(request.RequestId, out var orderKey))
                    return new(false, "Proverite stavke narudžbine.", State);
                var receipt = await protocol.OrderAsync(token!, orderSession, items, expectedTotal, orderKey, ct);
                ObserveServerConnection(true);
                return new(true, null, State, OrderReceipt: receipt);
            }
            if((request.Type=="login" && request.Email is not null && request.Password is not null) && recovery is not null && leaseReconciled && !commandGap && recovery.AppliedSequence>=recovery.Lease.CommandCursor &&
               (CanUseAssignment(recovery.Lease) || recovery.Lease.Directive=="ACTIVE" && recovery.BlockedSessionId!=recovery.Lease.SessionId && !LeaseDeadlinePolicy.MustLock(recovery.Lease,trusted.Now())))
            {
                var result=await protocol.LoginAsync(token!,request.Email!,request.Password!,ct);
                ObserveServerConnection(true); trusted.Observe(result.ServerTime);
                // Credentials alone never unlock Windows: fetch and verify the new signed entitlement and ordered command.
                cryptographicPhase=CryptographicFailurePhase.SessionLeaseVerification;
                var envelope=await protocol.LeaseAsync(token!,ct);
                var lease=leases.Verify(envelope,Identity!.StationId);
                LeaseRecoveryPolicy.Validate(recovery,lease);
                if(lease.ConfigurationVersion!=policy.CurrentVersion) throw new CryptographicException("Lease/configuration version mismatch");
                trusted.Observe(lease.IssuedAt);
                lock(stateSync)
                {
                    leaseReconciled=false;
                    recovery=new(envelope,lease,recovery.AppliedSequence,trusted.Now(),recovery.PendingLockSequence,recovery.PendingLockSessionId,true,recovery.BlockedSessionId,recovery.PendingCommandAckSequence);
                }
                await ReconcileCommands(ct); ApplyLease(lease);
                lock(stateSync)
                {
                    if(result.SessionId!=lease.SessionId || !leaseReconciled || commandGap || recovery.AppliedSequence<lease.CommandCursor || recovery.BlockedSessionId==lease.SessionId || trusted.Now()>=result.EndsAt || LeaseDeadlinePolicy.MustLock(lease,trusted.Now()) || maintenance || administrativeRecoveryRequired || pendingPrivacySession.HasValue) return new(false,"Sesija više nije aktivna.",State);
                    if(!environment.Development && (!AuthorizedShell(shell,out _) || !policy.LockedVerified))
                        return new(false,"Identitet Shell-a ili zaključana politika nisu potvrđeni.",State);
                    gamingShell=shell;
                    gamingShellContact=trusted.Now();
                    policy.SetSessionActive(true);
                    if(LeaseDeadlinePolicy.MustLock(lease,trusted.Now())) { locallyLocked=false; LockLocal("Login deadline"); return new(false,"Sesija je istekla.",State); }
                    locallyLocked=false; recovery=recovery with { LocallyLocked=false };
                    authorizedGamingLease=lease;
                    State=State with { SessionId=result.SessionId,EndsAt=lease.SessionEndsAt,ServerOffset=lease.IssuedAt-DateTimeOffset.UtcNow,BalanceSeconds=lease.BalanceSeconds,AccessUntil=lease.AccessUntil };
                    State=State.Welcome(result.CustomerName);SaveRecovery();
                    if (!environment.Development) policy.Games.Begin(result.SessionId, shell);
                    return new(true,null,State,policy.VisibleApplications,policy.AutoApplications());
                }
            }
            if(request.Type=="launch" && request.ApplicationCode is not null)
            {
                lock (stateSync)
                {
                    if (State.Mode != ClientMode.Active || (!environment.Development && (shell.Pid <= 0 || shell != gamingShell)))
                        return new(false,"Pokretanje zahteva aktivnu sesiju igrača.",State);
                }
                var launch = policy.Launch(request.ApplicationCode);
                lock (stateSync)
                    return State.Mode == ClientMode.Active && (environment.Development || shell == gamingShell)
                        ? new(true,null,State,policy.VisibleApplications,[launch])
                        : new(false,"Sesija više nije aktivna.",State);
            }
            if (logoutSession is Guid sessionId)
            {
                LockLocal("Customer logout");
                await protocol.LogoutAsync(token!,sessionId,ct); ObserveServerConnection(true);
                var envelope=await protocol.LeaseAsync(token!,ct);var lease=leases.Verify(envelope,Identity!.StationId);
                LeaseRecoveryPolicy.Validate(recovery,lease);
                if(lease.Directive!="LOCK" || lease.SessionId is not null) return new(false,"Server još nije potvrdio završetak igranja.",State);
                trusted.Observe(lease.IssuedAt);
                lock(stateSync) recovery=new(envelope,lease,recovery?.AppliedSequence??0,trusted.Now(),recovery?.PendingLockSequence,recovery?.PendingLockSessionId,true,recovery?.BlockedSessionId,recovery?.PendingCommandAckSequence);
                await ReconcileCommands(ct);ApplyLease(lease);await AckPendingLock(ct);
                SaveRecovery();
                return new(true,null,State);
            }
            return new(false,"Zahtev nije dozvoljen u trenutnom lease stanju.",State);
        }
        catch (MachineApiException ex) when (request.Type is "order-products" or "order" or "order-history")
        {
            ObserveServerConnection(ex.StatusCode is not null);
            Tick();
            var status = ex.Failure.StatusCode;
            if (request.Type == "order-history")
                return new(false, status == 409 ? "Sesija više nije aktivna."
                    : "Narudžbine trenutno nisu dostupne. Pokušajte ponovo.", State);
            bool unknown = request.Type == "order" && status is not (400 or 404 or 409 or 422);
            string message = unknown ? "Ishod narudžbine nije potvrđen. Ponovite istu narudžbinu."
                : status switch
                {
                    400 or 422 => "Proverite stavke i količine u korpi.",
                    404 => "Proizvod ili katalog više nije dostupan. Osvežite ponudu.",
                    409 when ex.Failure.ErrorCode == "ORDER_PRICE_CHANGED" => "Cena narudžbine je promenjena. Osvežite ponudu.",
                    409 => "Narudžbina nije prihvaćena. Proverite dostupnost i stanje sesije.",
                    429 => "Sačekajte trenutak i pokušajte ponovo.",
                    _ => "Ponuda trenutno nije dostupna. Pokušajte ponovo."
                };
            return new(false, message, State, OrderOutcomeUnknown: unknown);
        }
        catch(HttpRequestException ex) { ObserveServerConnection(ex.StatusCode is not null); Tick(); return new(false,environment.Development && ex is MachineApiException api ? api.Failure.Summary : "Server nije dostupan ili je odbio zahtev.",State,OrderOutcomeUnknown:request.Type=="order"); }
        catch(OperationCanceledException) when(!ct.IsCancellationRequested) { ObserveServerConnection(false); Tick(); return new(false,"Server nije odgovorio na vreme.",State,OrderOutcomeUnknown:request.Type=="order"); }
        catch(Exception ex) when(ex is IOException or CryptographicException or InvalidOperationException or UnauthorizedAccessException)
        { if(ex is CryptographicException cryptographicFailure)events.WriteDevelopmentCryptographicFailure("local-action",cryptographicPhase,cryptographicFailure); LockLocal("Action rejected"); return new(false,"Akcija nije bezbedno izvršena. Pozovite administratora.",State); }
        finally { gate.Release(); }
    }
    async Task ReconcileCommands(CancellationToken ct)
    {
        if(recovery is null) return;
        commandGap=false;
        // The server may have committed an ACK whose response was lost. Its endpoint is idempotent.
        await AckPendingCommand(ct);
        foreach(var command in (await protocol.CommandsAsync(token!,recovery.AppliedSequence,ct)).OrderBy(x=>x.Sequence))
        {
            var decision=CommandSequenceReducer.Decide(recovery.AppliedSequence,command.Sequence);
            if(decision==SequenceDecision.Duplicate) continue;
            if(decision==SequenceDecision.Gap) { commandGap=true; LockLocal("Command sequence gap"); break; }
            Guid sessionId=MachineCommandValidation.Validate(command,Identity!.StationId);
            if(command.Sequence>recovery.Lease.CommandCursor) { commandGap=true; LockLocal("Waiting for matching signed lease"); break; }
            if(command.Expired) {
                // Expired commands still occupy a sequence position. Never replay their side effects.
                lock(stateSync) recovery=recovery with { AppliedSequence=command.Sequence,PendingCommandAckSequence=command.Sequence };
                SaveRecovery();
                await AckPendingCommand(ct);
                continue;
            }
            if(command.Type is "SESSION_TERMINATED" or "FORCE_LOCK")
            {
                LockLocal(command.Type);
                lock(stateSync) recovery=recovery with { PendingLockSequence=command.Sequence,PendingLockSessionId=sessionId,LocallyLocked=true,BlockedSessionId=sessionId };
            }
            else if(command.Type=="SESSION_STARTED" && recovery.Lease.SessionId==sessionId && recovery.Lease.Directive=="ACTIVE" && command.Sequence<=recovery.Lease.CommandCursor)
                lock(stateSync) recovery=recovery.AcceptStarted(sessionId,command.Sequence);
            else if(command.Type == "ADMIN_ACCESS_LOCK" && State.SessionId == sessionId) LockLocal("Administratorski pristup je opozvan.");
            else if(command.Type is not ("SESSION_STARTED" or "SESSION_EXTENDED" or "ADMIN_ACCESS_GRANTED" or "ADMIN_ACCESS_STARTED" or "ADMIN_ACCESS_LOCK")) { commandGap=true; LockLocal("Unknown command"); break; }
            lock(stateSync) recovery=recovery with { AppliedSequence=command.Sequence,PendingCommandAckSequence=command.Sequence };
            SaveRecovery();
            await AckPendingCommand(ct);
        }
    }
    async Task AckPendingCommand(CancellationToken ct)
    {
        if(recovery?.PendingCommandAckSequence is not long sequence)return;
        try { await protocol.AckAsync(token!,sequence,ct); }
        catch(HttpRequestException ex) when(ex.StatusCode==System.Net.HttpStatusCode.NotFound && sequence<=recovery.AppliedSequence && sequence<=recovery.Lease.CommandCursor)
        {
            // An already-acknowledged command may have passed server retention while this Client was offline.
            // Retire only the ordinary ACK; a physical lock acknowledgement remains a separate barrier.
            events.Write("COMMAND_ACK_PRUNED","RECONCILING");
        }
        lock(stateSync) recovery=recovery with { PendingCommandAckSequence=null };
        SaveRecovery();
    }
    async Task AckPendingLock(CancellationToken ct)
    {
        if(environment.Development || maintenance || desktopOpen || administrativeRecoveryRequired || pendingPrivacySession.HasValue || !policy.LockedVerified || recovery?.PendingLockSequence is not long sequence || recovery.PendingLockSessionId is not Guid sessionId || !recovery.LocallyLocked) return;
        if(recovery.Lease.Directive=="ACTIVE" && recovery.Lease.SessionId!=sessionId) { lock(stateSync) recovery=recovery with { PendingLockSequence=null,PendingLockSessionId=null }; return; }
        policy.ReapplyLocked();
        if (!policy.LockedVerified) return;
        policy.VerifyDesktopClosed();
        await protocol.LockAckAsync(token!,sessionId,sequence,recovery.Lease.LeaseId,"Client locally locked",ct);
        lock(stateSync) recovery=recovery with { PendingLockSequence=null,PendingLockSessionId=null };
    }
    bool CanUseAssignment(SessionLease lease) => !maintenance && !administrativeRecoveryRequired && pendingPrivacySession is null &&
        lease.ConfigurationVersion==policy.CurrentVersion && (environment.Development || policy.LockedVerified) &&
        lease.Directive=="LOCK" && lease.AssignmentId is not null && lease.AssignmentExpiresAt is DateTimeOffset expiry && trusted.Now()<expiry && trusted.Now()<lease.ExpiresAt;
    void ShowAssignment(SessionLease lease)
    {
        if(!CanUseAssignment(lease) || commandGap || recovery is null || recovery.AppliedSequence<lease.CommandCursor) return;
        policy.SetSessionActive(false);
        State=new(ClientMode.Login,"Online","Računar je dodeljen — prijavite se",lease.AssignmentId,null,null,lease.IssuedAt-DateTimeOffset.UtcNow,BillingMode:"TIME_BALANCE") { SessionState=GamingClientState.ASSIGNED };
    }
    void ApplyLease(SessionLease lease)
    {
        lock(stateSync)
        {
        if(maintenance) return;
        if(administrativeRecoveryRequired || pendingPrivacySession.HasValue) { LockLocal("Potrebna je potvrda odjave Windows naloga."); return; }
        if(recovery is not null && recovery.AppliedSequence<lease.CommandCursor) { LockLocal("Waiting for ordered commands"); return; }
        if(commandGap || recovery?.BlockedSessionId==lease.SessionId && lease.SessionId is not null) { LockLocal("Local lock command"); return; }
        if(ApplyAdministrative(lease) || administrativeRecoveryRequired) return;
        leaseReconciled=true;
        if(CanUseAssignment(lease)) { if(!locallyLocked)LockLocal("Waiting for customer login"); ShowAssignment(lease); return; }
        if(LeaseDeadlinePolicy.MustLock(lease,trusted.Now())) { LockLocal("Backend lock/deadline"); return; }
        if (State.Mode==ClientMode.Active && State.SessionId!=lease.SessionId)
        {
            LockLocal("Signed lease session changed");
            return;
        }
        if(State.Mode==ClientMode.Active && (authorizedGamingLease is null || LeaseDeadlinePolicy.MustLock(authorizedGamingLease,trusted.Now())))
        {
            LockLocal("Lease deadline");
            return;
        }
        if(State.Mode!=ClientMode.Active)
            State=State.Apply(new(lease.StationId,lease.SessionId,lease.SessionEndsAt,lease.IssuedAt,lease.CommandCursor,"AVAILABLE"),DateTimeOffset.UtcNow);
        else
        {
            authorizedGamingLease=lease;
            State=State with { EndsAt=lease.SessionEndsAt,ServerOffset=lease.IssuedAt-DateTimeOffset.UtcNow };
        }
        State=State with { BillingMode=lease.BillingMode, StartedAt=lease.StartedAt, AccessEndReason=lease.AccessEndReason, BalanceSeconds=State.Mode==ClientMode.Active?lease.BalanceSeconds:null, AccessUntil=State.Mode==ClientMode.Active?lease.AccessUntil:null };
        }
    }
    void LockLocal(string reason)
    {
        lock(stateSync)
        {
            CloseAdministration();
            policy.Games.End();
            authorizedGamingLease=null;
            gamingShell=default;
            if(locallyLocked && State.Mode==ClientMode.Locked && !administrativeRecoveryRequired && State.SessionState!=GamingClientState.LOCKING)
            { policy.SetSessionActive(false); return; }
            bool transitioned=State.Mode!=ClientMode.Locked;
            Guid? endedSession=State.Mode==ClientMode.Active ? State.SessionId : null;
            locallyLocked=true;
            State=ClientViewState.Locked("Zaključano · "+reason) with { SessionState=GamingClientState.LOCKING };
            if(recovery is not null)
                recovery=recovery with { LocallyLocked=true,BlockedSessionId=endedSession??recovery.BlockedSessionId };
            if(endedSession.HasValue && !environment.Development) pendingPrivacySession=endedSession;
            try
            {
                if(!administrativeRecoveryRequired) policy.SetSessionActive(false);
            }
            finally
            {
                if(endedSession is Guid previous)
                {
                    if(!environment.Development) ReviewAndLogoff(previous,reason);
                    TrySaveRecovery();
                }
            }
            if(!administrativeRecoveryRequired && pendingPrivacySession is null)
                State=State with { SessionState=GamingClientState.LOCKED_FREE };
            if(transitioned) WriteRecoveryEvent("LOCAL_LOCK",reason);
        }
    }
    void ReviewAndLogoff(Guid sessionId,string reason)
    {
        bool firstAttempt=pendingPrivacySession!=sessionId || reason!="Retry after interrupted session";
        pendingPrivacySession=sessionId;
        try { WindowsSessionPrivacy.LogOffPlayer(environment.PlayerSid!); }
        catch (InvalidOperationException)
        {
            if(firstAttempt) WriteRecoveryEvent("RECOVERY_PLAYER_LOGOFF","RETRY");
            return;
        }
        pendingPrivacySession=null;
        if(!administrativeRecoveryRequired && policy.LockedVerified && State.Mode==ClientMode.Locked)
            State=State with { SessionState=GamingClientState.LOCKED_FREE };
        try
        {
            ProtectedIdentityStore.AtomicWrite(Path.Combine(environment.StateDirectory,"privacy-review.json"),
                JsonSerializer.SerializeToUtf8Bytes(new { sessionId,status="REVIEW_REQUIRED",reason,at=DateTimeOffset.UtcNow }));
        }
        catch(Exception ex) when(ex is IOException or UnauthorizedAccessException)
        {
            WriteRecoveryEvent("RECOVERY_PRIVACY_JOURNAL_FAILED",ex.GetType().Name);
        }
        WriteRecoveryEvent("RECOVERY_PLAYER_LOGOFF","COMPLETED");
    }
    string DevelopmentEnforcementStatus()
    {
        if(ErrorCode is not null || recovery is null || commandGap || recovery.AppliedSequence<recovery.Lease.CommandCursor)
            return "UNKNOWN";
        // A session observation is simulation too. It must never be reported as a physical lock.
        if(recovery.Lease.Directive=="ACTIVE" && recovery.Lease.SessionId is not null)return "DEV_ACTIVE";
        return State.Mode!=ClientMode.Active?"DEV_READY":"UNKNOWN";
    }
    Heartbeat Heartbeat()=>new(environment.Version,maintenance?"MAINTENANCE":State.Mode==ClientMode.Active?"SESSION_ACTIVE":"LOCKED",recovery?.AppliedSequence??0,
        environment.Development?DevelopmentEnforcementStatus():maintenance || administrativeRecoveryRequired || pendingPrivacySession.HasValue || !policy.EnforcementVerified || State.SessionState==GamingClientState.LOCKING || State.Mode!=ClientMode.Active && !policy.LockedVerified?"UNKNOWN":State.Mode==ClientMode.Active?"UNLOCKED":"LOCKED",recovery?.Lease.SessionId,recovery?.Lease.LeaseId,policy.CurrentVersion,
        environment.Development?"DEVELOPMENT":"INSTALLED",UpdateStatus(),maintenance,ErrorCode,UpdateRequestId(),administrativeRuntimeId,WindowsStatus());
    WindowsDiagnostics WindowsStatus()
    {
        var os = Environment.OSVersion.Version;
        var architecture = System.Runtime.InteropServices.RuntimeInformation.OSArchitecture.ToString();
        if (environment.Development)
            return new(os.ToString(), null, architecture, os.Build, null, null, "SIMULATED", "SIMULATED", null);
        try
        {
            using var json = JsonDocument.Parse(File.ReadAllBytes(Path.Combine(environment.StateDirectory, "windows-capabilities.json")));
            var root = json.RootElement;
            string? Field(string key) => root.TryGetProperty(key, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
            var missing = new List<string>();
            foreach (string name in new[] { "MissingCommands", "MissingLogs" })
                if (root.TryGetProperty(name, out var items) && items.ValueKind == JsonValueKind.Array)
                    missing.AddRange(items.EnumerateArray().Select(x => x.GetString() ?? ""));
            if (root.TryGetProperty("ApplicationIdentityAvailable", out var appId) && appId.ValueKind == JsonValueKind.False)
                missing.Add("AppIDSvc");
            bool verified = !maintenance && !DesktopTransition && !administrativeRecoveryRequired && policy.AppLockerVerified
                && root.TryGetProperty("EnforcementVerified", out var proof) && proof.ValueKind == JsonValueKind.True;
            var reason = string.Join(", ", missing);
            if (policy.AppLockerConfigured && !verified && !desktopOpen && reason.Length == 0)
            {
                var path = Path.Combine(environment.StateDirectory, "enforcement-verification.json");
                if (File.Exists(path))
                {
                    using var result = JsonDocument.Parse(File.ReadAllBytes(path));
                    if (result.RootElement.TryGetProperty("reason", out var failure)) reason = failure.GetString() ?? "";
                }
            }
            return new(Field("WindowsVersion") ?? os.ToString(), Field("Edition"), architecture, os.Build,
                root.TryGetProperty("Revision", out var revision) && revision.TryGetInt32(out int n) ? n : null,
                policy.AppLockerConfigured ? Field("SelectedProvider") : "Basic",
                desktopOpen ? "DESKTOP" : !policy.AppLockerConfigured ? (policy.Basic?.Enforcing == true ? "BASIC_ENFORCE" : "BASIC_AUDIT") : verified ? "VERIFIED" : "UNVERIFIED",
                administrativeRecoveryRequired ? "REQUIRED" : Field("RecoveryStatus") ?? "UNVERIFIED",
                reason.Length == 0 ? ErrorCode : reason[..Math.Min(500, reason.Length)]);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException or InvalidOperationException)
        {
            return new(os.ToString(), null, architecture, os.Build, null, null, "UNVERIFIED", "UNVERIFIED", "Dijagnostika Windows zaštite nije dostupna.");
        }
    }
    void PersistUpdateDirective(ClientUpdateDirective? value)
    {
        if(value is not null && (value.Id==Guid.Empty || !Version.TryParse(value.Version,out _) || value.NotBefore>=value.ExpiresAt))
            throw new InvalidDataException("Invalid signed update request");
        if(environment.Development)return;
        ProtectedIdentityStore.AtomicWrite(Path.Combine(environment.StateDirectory,"update-request.json"),JsonSerializer.SerializeToUtf8Bytes(value));
    }
    Guid? UpdateRequestId()
    {
        try {using var status=JsonDocument.Parse(File.ReadAllBytes(Path.Combine(environment.StateDirectory,"update-status.json")));return status.RootElement.TryGetProperty("requestId",out var id)&&id.TryGetGuid(out var value)?value:null;}
        catch(Exception ex) when(ex is IOException or JsonException or InvalidOperationException or FormatException){return null;}
    }
    string? UpdateStatus()
    {
        try { using var status=JsonDocument.Parse(File.ReadAllBytes(Path.Combine(environment.StateDirectory,"update-status.json"))); return status.RootElement.GetProperty("status").GetString(); }
        catch(IOException) { return null; } catch(JsonException) { return "UNKNOWN"; } catch(KeyNotFoundException) { return "UNKNOWN"; } catch(InvalidOperationException) { return "UNKNOWN"; }
    }
    void SaveRecovery()
    {
        lock(stateSync)
        {
            if(recovery is null) return;
            recovery=recovery with { TrustedUtcFloor=trusted.Now() };
            try { store.SaveSnapshot(recovery); recoveryStorageHealthy=true; }
            catch(Exception ex) when(IsRecoveryDataFailure(ex))
            {
                recoveryStorageHealthy=false;
                throw;
            }
        }
    }
    void TrySaveRecovery()
    {
        try { SaveRecovery(); }
        catch(Exception ex) when(IsRecoveryDataFailure(ex)) { WriteRecoveryEvent("RECOVERY_WRITE_FAILED",ex.GetType().Name); }
    }
    async Task EnsureToken(CancellationToken ct)
    {
        if(token is not null && tokenExpiry>DateTimeOffset.UtcNow.AddMinutes(1)) return;
        using var signer=new Ed25519Signer(Identity!.PrivateKey);
        var value=await protocol.AuthenticateAsync(Identity.IdentityId,signer,ct); token=value.Token; tokenExpiry=value.ExpiresAt;
    }
    sealed record MaintenanceLease(DateTimeOffset ExpiresAt);
    public void Shutdown()
    {
        if(!maintenance) LockLocal("Service stopping");
        else lock(stateSync) CloseAdministration();
        events.Write("SERVICE_STOP","LOCAL");
    }
}
