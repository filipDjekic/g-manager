package com.game_manager.gm.reservation; import java.util.UUID;
public record ReservationNotificationContext(UUID customerId,UUID employeeId,ReservationStatus status, java.util.Set<UUID> staffIds) {
    public ReservationNotificationContext(UUID customerId,UUID employeeId,ReservationStatus status) {
        this(customerId, employeeId, status, employeeId == null ? java.util.Set.of() : java.util.Set.of(employeeId));
    }
}
