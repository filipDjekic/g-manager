package com.game_manager.gm.reservation;

import com.game_manager.gm.audit.AuditVisibility;
import com.game_manager.gm.audit.AuditWriter;
import com.game_manager.gm.common.security.Role;
import com.game_manager.gm.events.DomainEventType;
import com.game_manager.gm.events.OutboxWriter;
import com.game_manager.gm.resource.ResourceManagementService;
import java.sql.Timestamp;
import java.time.Clock;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import lombok.RequiredArgsConstructor;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

@Service
@RequiredArgsConstructor
public class GamingReservationLifecycle {
    private final ReservationRepository reservations;
    private final ResourceManagementService resources;
    private final AuditWriter audit;
    private final OutboxWriter outbox;
    private final JdbcTemplate jdbc;
    private final Clock clock;

    @Value("${app.reservations.arrival-grace-minutes:15}")
    private long graceMinutes = 15;

    public Instant arrivalDeadline(Reservation booking) {
        return booking.getStartTime().plusSeconds(Math.max(0, Math.min(1440, graceMinutes)) * 60);
    }

    public List<Candidate> overdue() {
        return jdbc.query("""
                SELECT r.id, r.resource_id FROM reservations r
                JOIN physical_resources p ON p.id=r.resource_id AND p.resource_type='GAMING_PC'
                WHERE r.status='CONFIRMED' AND (r.start_time<? OR r.end_time<=?)
                  AND NOT EXISTS(SELECT 1 FROM gaming_station_assignments a
                    WHERE a.reservation_id=r.id AND a.status='WAITING_FOR_LOGIN' AND a.expires_at>?)
                ORDER BY r.start_time LIMIT 100
                """, (row,index) -> new Candidate(UUID.fromString(row.getString(1)), UUID.fromString(row.getString(2))),
                Timestamp.from(clock.instant().minusSeconds(Math.max(0, Math.min(1440, graceMinutes)) * 60)),
                Timestamp.from(clock.instant()),Timestamp.from(clock.instant()));
    }

    public record Candidate(UUID reservationId, UUID resourceId) {}

    /** Runs under the reservation edit's station locks, in the same transaction as the edit. */
    void cancelAssignmentsForReschedule(UUID reservationId) {
        var waiting = jdbc.query("""
                SELECT id, resource_id FROM gaming_station_assignments
                WHERE reservation_id=? AND status='WAITING_FOR_LOGIN' FOR UPDATE
                """, (row, index) -> Map.entry(UUID.fromString(row.getString(1)), UUID.fromString(row.getString(2))),
                reservationId.toString());
        if (waiting.isEmpty()) return;
        reservations.cancelWaitingAssignments(reservationId.toString());
        for (var assignment : waiting) {
            audit.write("GAMING_ASSIGNMENT_CANCELLED", "GAMING_ASSIGNMENT", assignment.getKey(), null,
                    Map.of("status", "CANCELLED"), "Reservation rescheduled", AuditVisibility.MANAGEMENT);
            outbox.write(DomainEventType.GAMING_ASSIGNMENT_CHANGED, "GAMING_ASSIGNMENT", assignment.getKey(),
                    Map.of("resourceId", assignment.getValue(), "status", "CANCELLED"));
        }
    }

    @Transactional(isolation = Isolation.READ_COMMITTED)
    public void markNoShow(Candidate candidate) {
        resources.lockResource(candidate.resourceId());
        var booking = reservations.findByIdForUpdate(candidate.reservationId()).orElse(null);
        Instant now = clock.instant();
        if (booking == null || !candidate.resourceId().equals(booking.getResourceId())
                || booking.getStatus() != ReservationStatus.CONFIRMED
                || (!now.isAfter(arrivalDeadline(booking)) && now.isBefore(booking.getEndTime()))) return;
        int waiting = jdbc.queryForObject("""
                SELECT COUNT(*) FROM gaming_station_assignments
                WHERE reservation_id=? AND status='WAITING_FOR_LOGIN' AND expires_at>?
                """, Integer.class, booking.getId().toString(), Timestamp.from(now));
        if (waiting == 0 && reservations.activeSessionCount(booking.getId().toString()) == 0)
            transition(booking, ReservationStatus.NO_SHOW, null, null);
    }

    /** The caller already holds the station mutex and runs within the session transaction. */
    public void started(Reservation booking, UUID actorId, Role role) {
        if (booking != null) transition(booking, ReservationStatus.REALIZED, actorId, role);
    }

    public void ended(UUID id, UUID actorId, Role role) {
        if (id == null) return;
        reservations.findByIdForUpdate(id).filter(booking -> booking.getStatus() == ReservationStatus.REALIZED)
                .ifPresent(booking -> transition(booking, ReservationStatus.COMPLETED, actorId, role));
    }

    private void transition(Reservation booking, ReservationStatus next, UUID actorId, Role role) {
        var before = booking.getStatus();
        booking.setStatus(next);
        reservations.saveAndFlush(booking);
        audit.writeAttributed(actorId, role, "RESERVATION_STATUS_CHANGED", "RESERVATION", booking.getId(),
                Map.of("status",before.name()),Map.of("status",next.name()),null,AuditVisibility.MANAGEMENT);
        outbox.write(DomainEventType.RESERVATION_STATUS_CHANGED,"RESERVATION",booking.getId(),
                Map.of("previousStatus",before.name(),"status",next.name()));
    }
}
