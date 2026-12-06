package com.game_manager.gm.gamingsession.realtime;

import com.game_manager.gm.events.*;
import java.util.Set;
import java.util.UUID;
import tools.jackson.databind.ObjectMapper;
import org.springframework.stereotype.Component;

@Component
public class GamingSessionOutboxConsumer implements OutboxConsumer {
    private static final Set<String> TYPES = Set.of(
            DomainEventType.GAMING_SESSION_STARTED.name(), DomainEventType.GAMING_SESSION_EXTENDED.name(),
            DomainEventType.GAMING_SESSION_TERMINATED.name(), DomainEventType.GAMING_SESSION_EXPIRED.name());
    private final GamingSessionRealtimeHub hub;
    private final ObjectMapper json;
    public GamingSessionOutboxConsumer(GamingSessionRealtimeHub hub, ObjectMapper json) {
        this.hub = hub;
        this.json = json;
    }
    @Override public String name() { return "gaming-session-sse"; }
    @Override public void consume(OutboxMessage message) {
        var event = new GamingSessionEvent(message.id(),message.eventType(),message.aggregateId(),message.occurredAt());
        if (TYPES.contains(message.eventType())) hub.send(event);
        else if (DomainEventType.GAMING_ASSIGNMENT_CHANGED.name().equals(message.eventType())) {
            UUID stationId = UUID.fromString(json.readTree(message.payload()).path("payload").path("resourceId").asText());
            hub.sendToStationScope(event,stationId);
        }
    }
}
