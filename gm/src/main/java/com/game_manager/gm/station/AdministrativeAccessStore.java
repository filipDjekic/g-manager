package com.game_manager.gm.station;

import java.sql.Timestamp;
import java.time.Clock;
import java.time.Instant;
import java.util.Map;
import java.util.UUID;
import lombok.RequiredArgsConstructor;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.stereotype.Repository;

@Repository
@RequiredArgsConstructor
public class AdministrativeAccessStore {
    public enum Status { ASSIGNED, ACTIVE, LOCKING, ENDED }

    public record Access(UUID id, UUID stationId, UUID administratorId, String administratorName, UUID grantedBy,
            String reason, Status status, Instant grantedAt, Instant expiresAt, Instant loggedInAt,
            UUID runtimeId, UUID identityId, Instant leaseUntil, Long lockSequence, UUID lockLeaseId) {}

    private final JdbcTemplate jdbc;
    private final Clock clock;

    public Access current(UUID stationId) {
        return find("a.station_id=? AND a.status<>'ENDED'", stationId, null);
    }

    public Access find(UUID stationId, UUID accessId) {
        return find("a.station_id=? AND a.id=?", stationId, accessId);
    }

    private Access find(String predicate, UUID stationId, UUID accessId) {
        Object[] args = accessId == null ? new Object[]{stationId.toString()}
                : new Object[]{stationId.toString(), accessId.toString()};
        return jdbc.query("SELECT a.*,u.name FROM station_administrative_access a JOIN users u ON u.id=a.administrator_id WHERE " + predicate,
                (row, index) -> new Access(UUID.fromString(row.getString("id")), stationId,
                        UUID.fromString(row.getString("administrator_id")), row.getString("name"),
                        UUID.fromString(row.getString("granted_by")), row.getString("reason"), Status.valueOf(row.getString("status")),
                        instant(row.getTimestamp("granted_at")), instant(row.getTimestamp("expires_at")),
                        instant(row.getTimestamp("logged_in_at")), uuid(row.getString("runtime_id")),
                        uuid(row.getString("identity_id")), instant(row.getTimestamp("lease_until")),
                        row.getObject("lock_sequence", Long.class), uuid(row.getString("lock_lease_id"))), args).stream().findFirst().orElse(null);
    }

    public Map<UUID, Status> occupiedStations() {
        return jdbc.query("SELECT station_id,status,expires_at,lease_until FROM station_administrative_access WHERE status<>'ENDED'", rows -> {
            var statuses = new java.util.HashMap<UUID, Status>();
            Instant now = clock.instant();
            while (rows.next()) {
                Status status = Status.valueOf(rows.getString("status"));
                Instant leaseUntil = instant(rows.getTimestamp("lease_until"));
                if (!instant(rows.getTimestamp("expires_at")).isAfter(now)
                        || status == Status.ACTIVE && (leaseUntil == null || !leaseUntil.isAfter(now))) status = Status.LOCKING;
                statuses.put(UUID.fromString(rows.getString("station_id")), status);
            }
            return statuses;
        });
    }

    public boolean occupied(UUID stationId) {
        return Boolean.TRUE.equals(jdbc.queryForObject("SELECT EXISTS(SELECT 1 FROM station_administrative_access WHERE station_id=? AND status<>'ENDED')",
                Boolean.class, stationId.toString()));
    }

    private static Instant instant(Timestamp timestamp) { return timestamp == null ? null : timestamp.toInstant(); }
    private static UUID uuid(String value) { return value == null ? null : UUID.fromString(value); }
}
