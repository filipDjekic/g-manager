package com.game_manager.gm.reservation;

import com.game_manager.gm.common.error.ApplicationException;
import java.time.Instant;
import java.util.Collection;
import java.util.List;
import java.util.UUID;
import lombok.RequiredArgsConstructor;
import com.game_manager.gm.timeoff.TimeOffAvailabilityPolicy;
import org.springframework.http.HttpStatus;
import org.springframework.stereotype.Component;

@Component
@RequiredArgsConstructor
public class ReservationAvailabilityPolicy implements com.game_manager.gm.common.scheduling.ResourceAvailabilityPort {
    @org.springframework.beans.factory.annotation.Autowired private java.time.Clock clock;
    private static final List<ReservationStatus> NON_BLOCKING =
            List.of(ReservationStatus.CANCELLED, ReservationStatus.REJECTED, ReservationStatus.NO_SHOW);
    public static final List<ReservationStatus> RESOURCE_NON_BLOCKING =
            List.of(ReservationStatus.CANCELLED, ReservationStatus.REJECTED, ReservationStatus.COMPLETED, ReservationStatus.NO_SHOW);
    private static final String RESERVATION_CONFLICT = "Resource has a reservation at this time";
    private final ReservationRepository repository;
    private final TimeOffAvailabilityPolicy timeOffPolicy;
    private final org.springframework.jdbc.core.JdbcTemplate jdbc;

    @Override
    public java.util.Set<UUID> unavailableResources(Collection<UUID> ids, Instant start, Instant end, UUID excludeId) {
        if (ids.isEmpty()) return java.util.Set.of();
        java.util.Set<UUID> result = new java.util.HashSet<>(
                repository.unavailableResources(ids, start, end, RESOURCE_NON_BLOCKING, excludeId));
        activeSessionIntervals(ids, start, end).forEach(interval -> result.add(interval.resourceId()));
        waitingAssignmentIntervals(ids, start, end, excludeId).forEach(interval -> result.add(interval.resourceId()));
        return result;
    }

    public List<ResourceBusyInterval> resourceReservationIntervals(Collection<UUID> ids, Instant from, Instant to) {
        return ids.isEmpty() ? List.of() : repository.resourceIntervals(ids, from, to, RESOURCE_NON_BLOCKING);
    }

    public List<ResourceBusyInterval> resourceSessionIntervals(Collection<UUID> ids, Instant from, Instant to) {
        if (ids.isEmpty()) return List.of();
        var result = new java.util.ArrayList<>(activeSessionIntervals(ids, from, to));
        result.addAll(waitingAssignmentIntervals(ids, from, to, null));
        return result;
    }

    private List<ResourceBusyInterval> activeSessionIntervals(Collection<UUID> ids, Instant from, Instant to) {
        String placeholders=String.join(",",java.util.Collections.nCopies(ids.size(),"?"));
        java.util.Calendar utc=java.util.Calendar.getInstance(java.util.TimeZone.getTimeZone("UTC"));
        return jdbc.query("SELECT resource_id,started_at,CASE WHEN move_target_id IS NOT NULL THEN ? ELSE COALESCE(access_until,ends_at) END FROM gaming_sessions WHERE resource_id IN ("
                +placeholders+") AND status='ACTIVE' AND started_at<? AND (COALESCE(access_until,ends_at)>? OR move_target_id IS NOT NULL)"
                +" UNION ALL SELECT move_target_id,started_at,? FROM gaming_sessions WHERE move_target_id IN ("+placeholders+") AND status='ACTIVE' AND started_at<?", statement->{
                    int index=1;statement.setTimestamp(index++,java.sql.Timestamp.from(to),utc);
                    for(UUID id:ids)statement.setString(index++,id.toString());
                    statement.setTimestamp(index++,java.sql.Timestamp.from(to),utc);statement.setTimestamp(index++,java.sql.Timestamp.from(from),utc);
                    statement.setTimestamp(index++,java.sql.Timestamp.from(to),utc);
                    for(UUID id:ids)statement.setString(index++,id.toString());
                    statement.setTimestamp(index,java.sql.Timestamp.from(to),utc);
                },(row,index)->new ResourceBusyInterval(UUID.fromString(row.getString(1)),row.getTimestamp(2,utc).toInstant(),row.getTimestamp(3,utc).toInstant()));
    }

    private List<ResourceBusyInterval> waitingAssignmentIntervals(Collection<UUID> ids, Instant from, Instant to, UUID excludeId) {
        String placeholders = String.join(",", java.util.Collections.nCopies(ids.size(), "?"));
        var utc = java.util.Calendar.getInstance(java.util.TimeZone.getTimeZone("UTC"));
        String exclusion = excludeId == null ? "" : " AND (reservation_id IS NULL OR reservation_id<>?)";
        return jdbc.query("SELECT resource_id,created_at,access_until FROM gaming_station_assignments WHERE resource_id IN ("
                + placeholders + ") AND status='WAITING_FOR_LOGIN' AND expires_at>? AND created_at<? AND access_until>?"
                + exclusion, statement -> {
                    int index = 1;
                    for (UUID id : ids) statement.setString(index++, id.toString());
                    statement.setTimestamp(index++, java.sql.Timestamp.from(clock.instant()), utc);
                    statement.setTimestamp(index++, java.sql.Timestamp.from(to), utc);
                    statement.setTimestamp(index++, java.sql.Timestamp.from(from), utc);
                    if (excludeId != null) statement.setString(index, excludeId.toString());
                }, (row, index) -> new ResourceBusyInterval(UUID.fromString(row.getString(1)),
                        row.getTimestamp(2, utc).toInstant(), row.getTimestamp(3, utc).toInstant()));
    }

    private String gamingConflictReason(UUID id, Instant start, Instant end, UUID excludeId) {
        List<UUID> ids = List.of(id);
        if (!activeSessionIntervals(ids, start, end).isEmpty()) return "Resource has an active gaming session";
        if (!waitingAssignmentIntervals(ids, start, end, excludeId).isEmpty()) return "Resource is assigned and waiting for login";
        return null;
    }

    public boolean isAvailableForUpdate(UUID employeeId, Instant start, Instant end, UUID excludeId) {
        return repository.findConflictingForUpdate(employeeId,start,end,NON_BLOCKING,excludeId).isEmpty()
                && timeOffPolicy.isAvailable(employeeId,start,end);
    }

    public void requireAvailableForUpdate(UUID employeeId, Instant start, Instant end, UUID excludeId) {
        if (!isAvailableForUpdate(employeeId,start,end,excludeId)) {
            throw new ApplicationException(HttpStatus.CONFLICT, "Employee is unavailable at this time");
        }
    }

    public boolean isResourceAvailableForUpdate(UUID resourceId, Instant start, Instant end, UUID excludeId) {
        return resourceConflictReasonForUpdate(resourceId, start, end, excludeId) == null;
    }

    private String resourceConflictReasonForUpdate(UUID resourceId, Instant start, Instant end, UUID excludeId) {
        if (!repository.findResourceConflictingForUpdate(resourceId,start,end,RESOURCE_NON_BLOCKING,excludeId).isEmpty())
            return RESERVATION_CONFLICT;
        return gamingConflictReason(resourceId, start, end, excludeId);
    }

    public void requireResourceReservationAvailableForUpdate(UUID resourceId,Instant start,Instant end,UUID excludeId) {
        if(!repository.findResourceConflictingForUpdate(resourceId,start,end,RESOURCE_NON_BLOCKING,excludeId).isEmpty())
            throw new ApplicationException(HttpStatus.CONFLICT,"Resource is unavailable at this time");
    }

    public void requireResourceAvailableForUpdate(UUID resourceId, Instant start, Instant end, UUID excludeId) {
        String reason = resourceConflictReasonForUpdate(resourceId, start, end, excludeId);
        if (reason != null) throw new ApplicationException(HttpStatus.CONFLICT, reason);
    }

    public void requireAvailable(UUID employeeId, Instant start, Instant end, UUID excludeId) {
        if (!isAvailable(employeeId, start, end, excludeId)) {
            throw new ApplicationException(HttpStatus.CONFLICT, "Employee is unavailable at this time");
        }
    }

    public boolean isAvailable(UUID employeeId, Instant start, Instant end, UUID excludeId) {
        return repository.findConflicting(employeeId, start, end, NON_BLOCKING, excludeId).isEmpty()
                && timeOffPolicy.isAvailable(employeeId, start, end);
    }

    public void requireResourceAvailable(UUID resourceId, Instant start, Instant end, UUID excludeId) {
        if (!isResourceAvailable(resourceId, start, end, excludeId)) {
            throw new ApplicationException(HttpStatus.CONFLICT, "Resource is unavailable at this time");
        }
    }

    public boolean isResourceAvailable(UUID resourceId, Instant start, Instant end, UUID excludeId) {
        return resourceConflictReason(resourceId, start, end, excludeId) == null;
    }

    @Override
    public String resourceConflictReason(UUID resourceId, Instant start, Instant end, UUID excludeId) {
        if (!repository.findResourceConflicting(resourceId,start,end,RESOURCE_NON_BLOCKING,excludeId).isEmpty())
            return RESERVATION_CONFLICT;
        return gamingConflictReason(resourceId, start, end, excludeId);
    }

    public List<ReservationBusyInterval> busyIntervals(
            Collection<UUID> employeeIds, Instant from, Instant to) {
        if (employeeIds.isEmpty()) return List.of();
        return repository.findBlockingBetween(employeeIds, from, to, NON_BLOCKING);
    }
    public List<ReservationBusyInterval> resourceBusyIntervals(UUID resourceId, Instant from, Instant to) {
        return repository.findResourceBlockingBetween(resourceId, from, to, RESOURCE_NON_BLOCKING);
    }
}
