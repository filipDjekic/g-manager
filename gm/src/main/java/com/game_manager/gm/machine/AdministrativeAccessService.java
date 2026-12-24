package com.game_manager.gm.machine;

import static com.game_manager.gm.gamingsession.command.StationCommandType.*;
import static com.game_manager.gm.station.AdministrativeAccessStore.Status.*;

import com.game_manager.gm.audit.*;
import com.game_manager.gm.auth.RateLimitService;
import com.game_manager.gm.common.error.ApplicationException;
import com.game_manager.gm.common.security.*;
import com.game_manager.gm.gamingsession.GamingSessionRepository;
import com.game_manager.gm.gamingsession.GamingSessionStatus;
import com.game_manager.gm.gamingsession.billing.GamingTimeService;
import com.game_manager.gm.gamingsession.command.StationCommandWriter;
import com.game_manager.gm.resource.ResourceAccessService;
import com.game_manager.gm.resource.ResourceManagementService;
import com.game_manager.gm.station.*;
import com.game_manager.gm.station.AdministrativeAccessStore.Access;
import com.game_manager.gm.station.AdministrativeAccessStore.Status;
import com.game_manager.gm.user.User;
import com.game_manager.gm.user.UserRepository;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.*;
import java.sql.Timestamp;
import java.time.*;
import java.util.*;
import java.util.stream.Stream;
import lombok.RequiredArgsConstructor;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

@Service
@RequiredArgsConstructor
@Transactional(isolation = Isolation.READ_COMMITTED)
public class AdministrativeAccessService {
    private static final Duration LEASE_DURATION = Duration.ofSeconds(20);
    private final AdministrativeAccessStore store;
    private final JdbcTemplate jdbc;
    private final Clock clock;
    private final TransactionTemplate transactions;
    private final ResourceManagementService resources;
    private final ResourceAccessService scope;
    private final CurrentUserProvider userProvider;
    private final MachinePrincipalProvider machines;
    private final StationHeartbeatRepository heartbeats;
    private final GamingStationProfileRepository profiles;
    private final StationReadinessService readiness;
    private final GamingSessionRepository gaming;
    private final GamingTimeService time;
    private final StationCommandWriter commands;
    private final StationEnforcementProjectionService enforcement;
    private final DevelopmentStations development;
    private final UserRepository users;
    private final PasswordEncoder passwords;
    private final RateLimitService limits;
    private final AuditWriter audit;
    @Value("${app.gaming-client.version}") private String availableVersion;
    @Value("${app.gaming-client.status}") private String releaseStatus;

    @Schema(name = "AdministrativeAccessGrant")
    public record Grant(@NotNull UUID requestId, @NotNull UUID administratorId, @Min(1) @Max(240) int minutes,
            @NotBlank @Size(max = 500) String reason) {}
    public record Candidate(UUID id, String name, Role role, boolean inScope) {}
    public record Details(UUID id, UUID administratorId, String administratorName, String reason, Status status,
            Instant grantedAt, Instant loggedInAt, Instant expiresAt) {}
    public record Panel(boolean canManage, boolean canGrant, Details access, List<Candidate> candidates) {}
    public record Login(@NotNull UUID accessId, @NotNull UUID runtimeId,
            @NotBlank @Email @Size(max = 180) String email, @NotBlank @Size(max = 200) String password) {
        @Override public String toString() { return "AdministrativeLogin[REDACTED]"; }
    }
    public enum Action {
        MINIMIZE, DESKTOP, PANEL, MAINTENANCE_START, MAINTENANCE_END, RESTART, UPDATE, DIAGNOSTICS, SUPPORT_BUNDLE, REPAIR, END, LOCK, DESKTOP_LOGOFF;

        boolean system() { return switch (this) {
            case DESKTOP, DESKTOP_LOGOFF, MAINTENANCE_START, MAINTENANCE_END, RESTART, UPDATE, SUPPORT_BUNDLE, REPAIR -> true;
            default -> false;
        }; }
        boolean endsAccess() { return switch (this) {
            case RESTART, UPDATE, REPAIR, END, LOCK, DESKTOP_LOGOFF -> true;
            default -> false;
        }; }
    }
    public record Operation(@NotNull UUID accessId, @NotNull UUID runtimeId, @NotNull UUID requestId,
            @NotNull Action action, boolean confirmed) {}
    public record LockConfirmation(@NotNull UUID accessId, @NotNull UUID leaseId, @Positive long commandSequence) {}
    public record Lease(UUID accessId, Status status, String administratorName, String stationName, String reason,
            Instant expiresAt, Instant loggedInAt, UUID runtimeId, UUID identityId, boolean systemOperations,
            Long lockSequence, String availableVersion) {}
    record IssuedLease(UUID leaseId, Lease access) {}

    @Transactional(readOnly = true)
    public Panel panel(UUID stationId) {
        AuthenticatedUser actor = userProvider.requireCurrentUser();
        boolean manage = scope.canAdministerStation(actor, stationId);
        if (!manage) scope.requireManage(actor, stationId, Permission.STATION_READ);
        Access current = store.current(stationId);
        List<Candidate> candidates = manage ? Stream.of(Role.ADMIN, Role.OWNER)
                .flatMap(role -> users.findByRoleAndActiveTrueAndDeletedAtIsNull(role).stream())
                .filter(user -> eligibleTarget(actor, user))
                .map(user -> new Candidate(user.getId(), user.getName(), user.getRole(), scope.canAdministerStation(actor(user), stationId)))
                .filter(candidate -> candidate.inScope() || actor.role() == Role.OWNER)
                .sorted(Comparator.comparing(Candidate::name)).toList() : List.of();
        return new Panel(manage, manage && current == null && readyClient(stationId) && !gamingOccupied(stationId),
                current == null || !manage ? null : details(current), candidates);
    }

    public void setScope(UUID stationId, UUID administratorId, boolean enabled) {
        resources.lockGamingStation(stationId);
        scope.setStationAdministratorScope(stationId, administratorId, enabled);
        Access current = store.current(stationId);
        if (!enabled && current != null && current.administratorId().equals(administratorId))
            beginLock(current, userProvider.requireCurrentUser(), "SCOPE_REVOKED");
    }

    public Details grant(UUID stationId, Grant request) {
        resources.lockGamingStation(stationId);
        AuthenticatedUser actor = requireScope(stationId);
        Access previous = store.find(stationId, request.requestId());
        if (previous != null) {
            if (!actor.id().equals(previous.grantedBy()) || !request.administratorId().equals(previous.administratorId())
                    || !request.reason().strip().equals(previous.reason())
                    || previous.grantedAt().plus(Duration.ofMinutes(request.minutes())).compareTo(previous.expiresAt()) != 0)
                throw conflict("Identifikator zahteva je već upotrebljen.");
            return details(previous);
        }
        User recipient = users.findById(request.administratorId()).orElseThrow(this::forbidden);
        if (!eligibleTarget(actor, recipient) || !scope.canAdministerStation(actor(recipient), stationId)) throw forbidden();
        if (store.occupied(stationId) || gamingOccupied(stationId)) throw conflict("Stanica je već dodeljena ili zauzeta.");
        if (!readyClient(stationId)) throw conflict("Potreban je povezan klijent sa podrškom za administratorski pristup.");
        readiness.requireReadyForSession(stationId);
        Instant now = clock.instant();
        jdbc.update("""
                INSERT INTO station_administrative_access (id,station_id,administrator_id,granted_by,reason,status,granted_at,expires_at)
                VALUES (?,?,?,?,?,'ASSIGNED',?,?)
                """, id(request.requestId()), id(stationId), id(recipient.getId()), id(actor.id()), request.reason().strip(),
                timestamp(now), timestamp(now.plus(Duration.ofMinutes(request.minutes()))));
        commands.writeAdministrative(stationId, request.requestId(), ADMIN_ACCESS_GRANTED);
        Access granted = store.find(stationId, request.requestId());
        audit(actor, granted, "ADMIN_ACCESS_GRANTED", granted.reason());
        return details(granted);
    }

    public void revoke(UUID stationId, UUID accessId) {
        resources.lockResource(stationId);
        AuthenticatedUser actor = requireScope(stationId);
        Access current = requireAccess(stationId, accessId);
        if (actor.role() != Role.OWNER && users.findById(current.administratorId()).map(User::getRole).orElse(Role.OWNER) == Role.OWNER)
            throw forbidden();
        beginLock(current, actor, "REVOKED");
    }

    public void login(Login request) {
        MachinePrincipal machine = machines.require();
        limits.checkMachineCustomerLogin(machine.identityId());
        resources.lockGamingStation(machine.stationId());
        var entry = store.find(machine.stationId(), request.accessId());
        if (entry == null || (entry.status() != ASSIGNED && entry.status() != ACTIVE)
                || !entry.expiresAt().isAfter(clock.instant()) || !supports(machine, request.runtimeId())) throw invalidLogin();
        User recipient = users.findById(entry.administratorId()).orElseThrow(this::invalidLogin);
        if (!validRecipient(recipient, machine.stationId()) || !recipient.getEmail().equalsIgnoreCase(request.email().strip())
                || !passwords.matches(request.password(), recipient.getPasswordHash())) throw invalidLogin();
        if (entry.status() == ACTIVE) {
            if (!bound(entry, machine, request.runtimeId()) || !entry.leaseUntil().isAfter(clock.instant())) throw invalidLogin();
            return;
        }
        if (gamingOccupied(machine.stationId())) throw conflict("Gaming pristup je već aktivan ili dodeljen.");
        Instant now = clock.instant();
        jdbc.update("UPDATE station_administrative_access SET status='ACTIVE',logged_in_at=?,runtime_id=?,identity_id=?,lease_until=? WHERE id=?",
                timestamp(now), id(request.runtimeId()), id(machine.identityId()), timestamp(deadline(entry.expiresAt(), now)), id(entry.id()));
        commands.writeAdministrative(machine.stationId(), entry.id(), ADMIN_ACCESS_STARTED);
        audit(actor(recipient), entry, "ADMIN_ACCESS_LOGIN", null);
    }

    IssuedLease lease(MachinePrincipal machine, UUID runtimeId, UUID activeAccessId, UUID leaseId) {
        if (runtimeId == null || !store.occupied(machine.stationId())) return null;
        var station = resources.lockResource(machine.stationId());
        Access entry = store.current(machine.stationId());
        if (entry == null) return null;
        User recipient = users.findById(entry.administratorId()).orElse(null);
        Instant now = clock.instant();
        if (entry.status() != LOCKING && (!entry.expiresAt().isAfter(now) || !validRecipient(recipient, machine.stationId())
                || entry.status() == ACTIVE && (!bound(entry, machine, runtimeId) || !entry.id().equals(activeAccessId)
                    || !entry.leaseUntil().isAfter(now)))) {
            beginLock(entry, grantor(entry), "AUTHORIZATION_ENDED");
            entry = store.current(machine.stationId());
        }
        if (entry.status() == ACTIVE) jdbc.update("UPDATE station_administrative_access SET lease_until=? WHERE id=?",
                timestamp(deadline(entry.expiresAt(), now)), id(entry.id()));
        if (entry.status() == LOCKING) {
            // Refreshing a lock-only lease must leave an in-flight confirmation valid for this identity.
            if (entry.lockLeaseId() != null && machine.identityId().equals(entry.identityId())) {
                leaseId = entry.lockLeaseId();
            } else {
                jdbc.update("UPDATE station_administrative_access SET lock_lease_id=?,identity_id=? WHERE id=?",
                        id(leaseId), id(machine.identityId()), id(entry.id()));
            }
        }
        return new IssuedLease(leaseId, new Lease(entry.id(), entry.status(), entry.status() == ACTIVE ? entry.administratorName() : null,
                station.getName(), entry.status() == ACTIVE ? entry.reason() : null, entry.expiresAt(), entry.loggedInAt(),
                runtimeId, machine.identityId(), entry.status() == ACTIVE && RolePermissions.has(recipient.getRole(), Permission.STATION_ADMIN_SYSTEM),
                entry.lockSequence(), "RELEASED".equals(releaseStatus) ? availableVersion : null));
    }

    public boolean operate(Operation request) {
        MachinePrincipal machine = machines.require();
        limits.checkMachine(machine.identityId(), "administrative-operation");
        resources.lockResource(machine.stationId());
        Access entry = requireAccess(machine.stationId(), request.accessId());
        User recipient = users.findById(entry.administratorId()).orElseThrow(this::forbidden);
        if (!bound(entry, machine, request.runtimeId()) || !validRecipient(recipient, machine.stationId())) throw forbidden();
        var existing = jdbc.queryForList("SELECT action FROM station_administrative_action WHERE request_id=? AND access_id=?",
                String.class, id(request.requestId()), id(entry.id()));
        if (!existing.isEmpty()) {
            if (!existing.getFirst().equals(request.action().name())) throw conflict("Identifikator zahteva je već upotrebljen.");
            return false;
        }
        Instant now = clock.instant();
        if (entry.status() != ACTIVE || !entry.expiresAt().isAfter(now) || !entry.leaseUntil().isAfter(now)) throw forbidden();
        if (request.action().system() && (!request.confirmed() || !RolePermissions.has(recipient.getRole(), Permission.STATION_ADMIN_SYSTEM)))
            throw forbidden();
        jdbc.update("INSERT INTO station_administrative_action (request_id,access_id,action) VALUES (?,?,?)",
                id(request.requestId()), id(entry.id()), request.action().name());
        AuthenticatedUser actor = actor(recipient);
        audit(actor, entry, "ADMIN_ACCESS_OPERATION", request.action().name());
        if (request.action().endsAccess()) beginLock(entry, actor, request.action().name());
        return true;
    }

    public void finish(LockConfirmation request, boolean simulated) {
        MachinePrincipal machine = machines.require();
        resources.lockResource(machine.stationId());
        Access entry = requireAccess(machine.stationId(), request.accessId());
        if (!Objects.equals(entry.lockSequence(), request.commandSequence()) || !Objects.equals(entry.lockLeaseId(), request.leaseId())
                || !machine.identityId().equals(entry.identityId()) || simulated != development.enabled(machine.stationId())) throw forbidden();
        if (entry.status() == ENDED) return;
        if (entry.status() != LOCKING) throw forbidden();
        if (!simulated) enforcement.administrativeLockAck(machine, request.leaseId(), request.commandSequence());
        jdbc.update("UPDATE station_administrative_access SET status='ENDED',ended_at=? WHERE id=?", timestamp(clock.instant()), id(entry.id()));
        audit(grantor(entry), entry, "ADMIN_ACCESS_ENDED", simulated ? "SIMULACIJA" : null);
    }

    @Scheduled(fixedDelay = 5000)
    @Transactional(propagation = org.springframework.transaction.annotation.Propagation.NOT_SUPPORTED)
    public void expire() {
        Instant now = clock.instant();
        var expired = jdbc.queryForList("SELECT DISTINCT station_id FROM station_administrative_access "
                + "WHERE status IN ('ASSIGNED','ACTIVE') AND (expires_at<=? OR lease_until<=?) ORDER BY station_id LIMIT 100",
                String.class, timestamp(now), timestamp(now));
        for (String station : expired) transactions.executeWithoutResult(transaction -> {
            UUID stationId = UUID.fromString(station);
            resources.lockResource(stationId);
            Access entry = store.current(stationId);
            if (entry != null && (entry.status() == ASSIGNED || entry.status() == ACTIVE)
                    && (!entry.expiresAt().isAfter(now) || entry.leaseUntil() != null && !entry.leaseUntil().isAfter(now)))
                beginLock(entry, grantor(entry), "EXPIRED");
        });
    }

    private void beginLock(Access entry, AuthenticatedUser actor, String reason) {
        if (entry.status() == LOCKING || entry.status() == ENDED) return;
        long sequence = commands.writeAdministrative(entry.stationId(), entry.id(), ADMIN_ACCESS_LOCK);
        jdbc.update("UPDATE station_administrative_access SET status='LOCKING',lock_sequence=? WHERE id=?", sequence, id(entry.id()));
        audit(actor, entry, reason.equals("REVOKED") || reason.equals("SCOPE_REVOKED") ? "ADMIN_ACCESS_REVOKED" : "ADMIN_ACCESS_LOCKING", reason);
    }

    private boolean readyClient(UUID stationId) {
        var profile = profiles.findByResourceId(stationId).orElse(null);
        return profile != null && profile.isClientEnabled()
                && heartbeats.findById(stationId).filter(h -> (development.enabled(stationId) ? "DEVELOPMENT" : "INSTALLED").equals(h.getInstallationStatus())
                    && h.getAdministrativeRuntimeId() != null && h.getLastSeenAt().plusSeconds(25).isAfter(clock.instant())).isPresent();
    }

    private boolean supports(MachinePrincipal machine, UUID runtimeId) {
        return readyClient(machine.stationId()) && heartbeats.findById(machine.stationId())
                .filter(h -> machine.identityId().equals(h.getIdentityId()) && runtimeId.equals(h.getAdministrativeRuntimeId())).isPresent();
    }

    private boolean gamingOccupied(UUID stationId) {
        return gaming.findByResourceIdAndStatus(stationId, GamingSessionStatus.ACTIVE).isPresent()
                || !gaming.findByMoveTargetIdInAndStatus(List.of(stationId), GamingSessionStatus.ACTIVE).isEmpty()
                || time.waiting(stationId) != null;
    }

    private boolean validRecipient(User user, UUID stationId) {
        return user != null && user.isActive() && !user.isDeleted() && scope.canAdministerStation(actor(user), stationId);
    }

    private static boolean eligibleTarget(AuthenticatedUser actor, User user) {
        return user.isActive() && !user.isDeleted() && !actor.id().equals(user.getId())
                && (user.getRole() == Role.ADMIN || actor.role() == Role.OWNER && user.getRole() == Role.OWNER);
    }

    private static boolean bound(Access entry, MachinePrincipal machine, UUID runtimeId) {
        return machine.identityId().equals(entry.identityId()) && runtimeId.equals(entry.runtimeId());
    }

    static Instant deadline(Instant expiresAt, Instant now) {
        return expiresAt.isBefore(now.plus(LEASE_DURATION)) ? expiresAt : now.plus(LEASE_DURATION);
    }

    private Access requireAccess(UUID stationId, UUID accessId) {
        Access entry = store.find(stationId, accessId);
        if (entry == null) throw forbidden();
        return entry;
    }

    private AuthenticatedUser requireScope(UUID stationId) {
        AuthenticatedUser actor = userProvider.requireCurrentUser();
        if (!scope.canAdministerStation(actor, stationId)) throw forbidden();
        return actor;
    }

    private AuthenticatedUser grantor(Access entry) { return actor(users.findById(entry.grantedBy()).orElseThrow()); }
    private static AuthenticatedUser actor(User user) { return new AuthenticatedUser(user.getId(), user.getEmail(), user.getRole()); }
    private void audit(AuthenticatedUser actor, Access entry, String event, String reason) {
        audit.writeAttributed(actor.id(), actor.role(), event, "PHYSICAL_RESOURCE", entry.stationId(), null,
                Map.of("accessId", entry.id(), "administratorId", entry.administratorId()), reason, AuditVisibility.MANAGEMENT);
    }
    private static Details details(Access entry) { return new Details(entry.id(), entry.administratorId(), entry.administratorName(),
            entry.reason(), entry.status(), entry.grantedAt(), entry.loggedInAt(), entry.expiresAt()); }
    private static String id(UUID id) { return id.toString(); }
    private static Timestamp timestamp(Instant instant) { return Timestamp.from(instant); }
    private ApplicationException invalidLogin() { return new ApplicationException(HttpStatus.UNAUTHORIZED, "Prijava za ovu stanicu nije odobrena."); }
    private ApplicationException forbidden() { return new ApplicationException(HttpStatus.FORBIDDEN, "Administratorska akcija za ovu stanicu nije odobrena."); }
    private static ApplicationException conflict(String message) { return new ApplicationException(HttpStatus.CONFLICT, message); }
}
