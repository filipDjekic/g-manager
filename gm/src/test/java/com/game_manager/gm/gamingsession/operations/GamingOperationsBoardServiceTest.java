package com.game_manager.gm.gamingsession.operations;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.Mockito.*;
import com.game_manager.gm.common.security.*;
import com.game_manager.gm.gamingsession.*;
import com.game_manager.gm.gamingsession.command.*;
import com.game_manager.gm.station.*;
import com.game_manager.gm.station.dto.StationResponses.StationOverview;
import com.game_manager.gm.user.*;
import java.time.*;
import java.util.*;
import org.junit.jupiter.api.Test;

class GamingOperationsBoardServiceTest {
    private static final Instant NOW = Instant.parse("2026-08-15T12:00:00Z");

    @Test void employeeReceivesOnlyAssignedLocationWithBackendDerivedActions() {
        StationReadinessService readiness=mock(StationReadinessService.class);GamingSessionRepository sessions=mock(GamingSessionRepository.class);
        StationCommandRepository commands=mock(StationCommandRepository.class);UserRepository users=mock(UserRepository.class);
        GamingSessionLocationPolicy locations=mock(GamingSessionLocationPolicy.class);CurrentUserProvider current=mock(CurrentUserProvider.class);
        AuthenticatedUser actor=new AuthenticatedUser(UUID.randomUUID(),"employee@example.test",Role.EMPLOYEE);
        StationOverview assigned=station(UUID.randomUUID(),UUID.randomUUID()), hidden=station(UUID.randomUUID(),UUID.randomUUID());
        when(current.requireCurrentUser()).thenReturn(actor);when(readiness.overview()).thenReturn(List.of(assigned,hidden));
        when(locations.assignedResources(actor)).thenReturn(Set.of(assigned.resourceId()));
        when(sessions.findLatestCandidates(List.of(assigned.resourceId()))).thenReturn(List.of());
        when(commands.findLatestSummariesByStationIdIn(List.of(assigned.resourceId()))).thenReturn(List.of(
                new StationCommandSummary(assigned.resourceId(),5000L,StationCommandType.SESSION_EXTENDED,NOW,null)));
        var enforcement=mock(com.game_manager.gm.common.scheduling.ClientStatePort.class);
        when(enforcement.states(any())).thenReturn(Map.of(assigned.resourceId(),new com.game_manager.gm.common.scheduling.ClientStatePort.State(null,"LOCKED",NOW)));
        var preparation=mock(StationPreparationService.class);when(preparation.ready(any())).thenReturn(true);
        GamingOperationsBoardService service=new GamingOperationsBoardService(preparation,readiness,sessions,commands,users,locations,current,Clock.fixed(NOW,ZoneOffset.UTC),mock(StationCommandWriter.class),enforcement);

        var time=timeMock();
        org.springframework.test.util.ReflectionTestUtils.setField(service,"time",time);
        var response=service.board(null);

        assertThat(response.serverTime()).isEqualTo(NOW);assertThat(response.stations()).singleElement().satisfies(card->{
            assertThat(card.locationId()).isEqualTo(assigned.locationId());assertThat(card.status()).isEqualTo(GamingStationBoardStatus.AVAILABLE);
            assertThat(card.allowedActions()).containsExactly(GamingStationAction.START);
            assertThat(card.commandSequence()).isEqualTo(5000L);
            assertThat(card.commandType()).isEqualTo("SESSION_EXTENDED");
            assertThat(card.commandAvailableAt()).isEqualTo(NOW);
            assertThat(card.commandAcknowledgedAt()).isNull();});
        verify(commands).findLatestSummariesByStationIdIn(List.of(assigned.resourceId()));
        when(time.reservedStations(List.of(assigned.resourceId()),NOW)).thenReturn(Set.of(assigned.resourceId()));
        var reserved=service.board(null).stations().getFirst();
        assertThat(reserved.status()).isEqualTo(GamingStationBoardStatus.RESERVED);
        assertThat(reserved.allowedActions()).doesNotContain(GamingStationAction.START);
    }

    @Test void availableStationRequiresConfirmedEnforcementAndHealthyClientBeforeOfferingStart() {
        var readiness=mock(StationReadinessService.class);var sessions=mock(GamingSessionRepository.class);
        var commands=mock(StationCommandRepository.class);var users=mock(UserRepository.class);
        var locations=mock(GamingSessionLocationPolicy.class);var current=mock(CurrentUserProvider.class);
        var actor=new AuthenticatedUser(UUID.randomUUID(),"owner@example.test",Role.OWNER);
        var station=station(UUID.randomUUID(),UUID.randomUUID());
        var enforcement=mock(com.game_manager.gm.common.scheduling.ClientStatePort.class);
        when(current.requireCurrentUser()).thenReturn(actor);when(readiness.overview()).thenReturn(List.of(station));
        var service=new GamingOperationsBoardService(mock(StationPreparationService.class),
                readiness,sessions,commands,users,locations,current,Clock.fixed(NOW,ZoneOffset.UTC),mock(StationCommandWriter.class),enforcement);
        org.springframework.test.util.ReflectionTestUtils.setField(service,"time",timeMock());
        var missing=service.board(null).stations().getFirst();
        assertThat(missing.status()).isEqualTo(GamingStationBoardStatus.CLIENT_ERROR);
        assertThat(missing.allowedActions()).doesNotContain(GamingStationAction.START);
        when(enforcement.states(any())).thenReturn(Map.of(station.resourceId(),new com.game_manager.gm.common.scheduling.ClientStatePort.State(null,"UNKNOWN",null)));
        assertThat(service.board(null).stations().getFirst().allowedActions()).doesNotContain(GamingStationAction.START);
        org.springframework.test.util.ReflectionTestUtils.setField(service,"time",timeMock());
        when(enforcement.states(any())).thenReturn(Map.of(station.resourceId(),new com.game_manager.gm.common.scheduling.ClientStatePort.State(null,"LOCKED",NOW)));
        assertThat(service.board(null).stations().getFirst().allowedActions()).contains(GamingStationAction.START);
        when(enforcement.heartbeats(any())).thenReturn(Map.of(station.resourceId(),new com.game_manager.gm.common.scheduling.ClientStatePort.Heartbeat("1.0",NOW,"INSTALLED","FAILED",false,"RECOVERY_FAILED")));
        var failed=service.board(null).stations().getFirst();
        assertThat(failed.status()).isEqualTo(GamingStationBoardStatus.CLIENT_ERROR);
        assertThat(failed.clientErrorCode()).isEqualTo("RECOVERY_FAILED");assertThat(failed.updateStatus()).isEqualTo("FAILED");
        assertThat(failed.allowedActions()).doesNotContain(GamingStationAction.START);
        when(enforcement.heartbeats(any())).thenReturn(Map.of(station.resourceId(),new com.game_manager.gm.common.scheduling.ClientStatePort.Heartbeat("1.0",NOW,"INSTALLED",null,true,null)));
        var maintenance=service.board(null).stations().getFirst();
        assertThat(maintenance.status()).isEqualTo(GamingStationBoardStatus.MAINTENANCE);
        assertThat(maintenance.allowedActions()).doesNotContain(GamingStationAction.START);
    }

    @Test void activeProjectionContainsCustomerCountdownVersionAndSessionActions() {
        StationReadinessService readiness=mock(StationReadinessService.class);GamingSessionRepository sessions=mock(GamingSessionRepository.class);
        StationCommandRepository commands=mock(StationCommandRepository.class);UserRepository users=mock(UserRepository.class);
        GamingSessionLocationPolicy locations=mock(GamingSessionLocationPolicy.class);CurrentUserProvider current=mock(CurrentUserProvider.class);
        AuthenticatedUser actor=new AuthenticatedUser(UUID.randomUUID(),"employee@example.test",Role.EMPLOYEE);StationOverview station=station(UUID.randomUUID(),UUID.randomUUID());
        GamingSession session=new GamingSession();session.setId(UUID.randomUUID());session.setResourceId(station.resourceId());session.setCustomerId(UUID.randomUUID());
        session.setStatus(GamingSessionStatus.ACTIVE);session.setStartedAt(NOW.minusSeconds(1800));session.setEndsAt(NOW.plusSeconds(3600));session.setVersion(7L);
        User customer=new User();customer.setId(session.getCustomerId());customer.setName("Milica Manager");
        when(current.requireCurrentUser()).thenReturn(actor);when(readiness.overview()).thenReturn(List.of(station));when(locations.assignedResources(actor)).thenReturn(Set.of(station.resourceId()));
        when(sessions.findLatestCandidates(List.of(station.resourceId()))).thenReturn(List.of(session));when(commands.findLatestSummariesByStationIdIn(any())).thenReturn(List.of());
        when(users.findAllById(List.of(customer.getId()))).thenReturn(List.of(customer));
        var enforcement=mock(com.game_manager.gm.common.scheduling.ClientStatePort.class);when(enforcement.states(any())).thenReturn(Map.of());
        var preparation=mock(StationPreparationService.class);when(preparation.ready(any())).thenReturn(true);
        GamingOperationsBoardService service=new GamingOperationsBoardService(preparation,readiness,sessions,commands,users,locations,current,Clock.fixed(NOW,ZoneOffset.UTC),mock(StationCommandWriter.class),enforcement);

        org.springframework.test.util.ReflectionTestUtils.setField(service,"time",timeMock());
        var card=service.board(null).stations().getFirst();

        assertThat(card.status()).isEqualTo(GamingStationBoardStatus.ACTIVE);assertThat(card.customerDisplayName()).isEqualTo("Milica Manager");
        assertThat(card.remainingSeconds()).isEqualTo(3600);assertThat(card.sessionVersion()).isEqualTo(7L);
        assertThat(card.allowedActions()).containsExactlyInAnyOrder(GamingStationAction.EXTEND,GamingStationAction.TERMINATE);
    }

    private static com.game_manager.gm.gamingsession.billing.GamingTimeService timeMock() {
        var time=mock(com.game_manager.gm.gamingsession.billing.GamingTimeService.class);
        when(time.waiting(any())).thenReturn(null);return time;
    }
    private static StationOverview station(UUID resourceId,UUID locationId){return new StationOverview(UUID.randomUUID(),resourceId,"PC-01","PC 01",UUID.randomUUID(),locationId,
            StationOperationalStatus.AVAILABLE,StationEffectiveStatus.AVAILABLE,UUID.randomUUID(),"Gaming",1,true,10,60,NOW,"1.0",null,0L);}
}
