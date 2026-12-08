package com.game_manager.gm.order.dto;

import com.game_manager.gm.order.OrderStatus;
import java.math.BigDecimal;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

public record StationOrderHistoryResponse(UUID id, OrderStatus status, Instant createdAt,
        BigDecimal totalPrice, List<Item> items) {
    public record Item(UUID productId, String productName, int quantity, BigDecimal unitPrice, BigDecimal lineTotal) {}
}
