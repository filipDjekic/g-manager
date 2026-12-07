package com.game_manager.gm.reservation;

import java.util.Set;
import java.util.UUID;

public record ReservationNotificationContext(UUID customerId, Set<UUID> staffIds) {}
