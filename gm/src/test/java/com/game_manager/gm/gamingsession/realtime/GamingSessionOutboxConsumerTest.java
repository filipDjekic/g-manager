package com.game_manager.gm.gamingsession.realtime;

import static org.mockito.Mockito.*;
import com.game_manager.gm.events.*;
import java.time.Instant;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class GamingSessionOutboxConsumerTest {
    @Test void publishesSessionEventsAndIgnoresUnrelatedDelayedOutboxMessages() {
        GamingSessionRealtimeHub hub = mock(GamingSessionRealtimeHub.class);
        GamingSessionOutboxConsumer consumer = new GamingSessionOutboxConsumer(hub,new tools.jackson.databind.ObjectMapper());
        UUID eventId = UUID.randomUUID(), sessionId = UUID.randomUUID(); Instant occurred = Instant.now();
        consumer.consume(new OutboxMessage(eventId, DomainEventType.GAMING_SESSION_EXPIRED.name(), 1,
                "GAMING_SESSION", sessionId, occurred, "correlation", "{}", 3));
        consumer.consume(new OutboxMessage(UUID.randomUUID(), DomainEventType.ORDER_CREATED.name(), 1,
                "ORDER", UUID.randomUUID(), occurred, "correlation", "{}", 1));
        verify(hub).send(new GamingSessionEvent(eventId, DomainEventType.GAMING_SESSION_EXPIRED.name(),
                sessionId, occurred));
        verifyNoMoreInteractions(hub);
    }

    @Test void scopesAssignmentUpdatesByStationWithoutLookingForASession() {
        var hub = mock(GamingSessionRealtimeHub.class);
        var consumer = new GamingSessionOutboxConsumer(hub,new tools.jackson.databind.ObjectMapper());
        var station = UUID.randomUUID();
        var event = new OutboxMessage(UUID.randomUUID(),DomainEventType.GAMING_ASSIGNMENT_CHANGED.name(),1,
                "GAMING_ASSIGNMENT",UUID.randomUUID(),Instant.now(),"correlation",
                "{\"payload\":{\"resourceId\":\""+station+"\"}}",0);
        consumer.consume(event);
        verify(hub).sendToStationScope(new GamingSessionEvent(event.id(),event.eventType(),event.aggregateId(),event.occurredAt()),station);
        verifyNoMoreInteractions(hub);
    }
}
