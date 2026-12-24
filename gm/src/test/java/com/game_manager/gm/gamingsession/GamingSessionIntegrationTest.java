package com.game_manager.gm.gamingsession;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.patch;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.put;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.delete;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;

import com.game_manager.gm.catalog.*;
import com.game_manager.gm.common.security.Role;
import com.game_manager.gm.resource.*;
import com.game_manager.gm.station.*;
import com.game_manager.gm.gamingsession.command.*;
import com.game_manager.gm.machine.MachineIdentityStatus;
import com.game_manager.gm.machine.StationMachineIdentity;
import com.game_manager.gm.machine.StationMachineIdentityRepository;
import com.game_manager.gm.security.JwtService;
import com.game_manager.gm.user.*;
import java.math.BigDecimal;
import java.security.GeneralSecurityException;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.*;
import java.util.concurrent.*;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.security.crypto.password.PasswordEncoder;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.*;
import tools.jackson.databind.*;

@SpringBootTest(properties = {
        "spring.jpa.properties.hibernate.generate_statistics=true",
        "logging.level.org.hibernate.engine.internal.StatisticalLoggingSessionEventListener=ERROR"
})
@AutoConfigureMockMvc
@ActiveProfiles("test")
@org.springframework.test.annotation.DirtiesContext(classMode = org.springframework.test.annotation.DirtiesContext.ClassMode.AFTER_CLASS)
class GamingSessionIntegrationTest {
    static final KeyPair POLICY_KEY = keyPair();
    static final String POLICY_KEY_ID = "ephemeral-protocol-test";

    @Autowired MockMvc mvc; @Autowired UserRepository users; @Autowired PasswordEncoder encoder;
    @Autowired CatalogRepository catalog; @Autowired LocationRepository locations; @Autowired AreaRepository areas;
    @Autowired PhysicalResourceRepository resources; @Autowired ApplicationProfileRepository profiles;
    @Autowired GamingStationProfileRepository stations; @Autowired GamingSessionRepository sessions;
    @Autowired StationCommandRepository stationCommands;
    @Autowired StationMachineIdentityRepository machineIdentities;
    @Autowired JwtService jwt;
    @Autowired jakarta.persistence.EntityManagerFactory entityManagerFactory;
    @Autowired org.springframework.scheduling.annotation.ScheduledAnnotationBeanPostProcessor scheduler;
    @Autowired JdbcTemplate jdbc; private final ObjectMapper json = new ObjectMapper();

    @org.springframework.test.context.DynamicPropertySource
    static void signingKey(org.springframework.test.context.DynamicPropertyRegistry registry) {
        registry.add("app.gaming-client.policy-signing-private-key", () -> Base64.getEncoder().encodeToString(POLICY_KEY.getPrivate().getEncoded()));
        registry.add("app.gaming-client.policy-signing-key-id", () -> POLICY_KEY_ID);
    }

    static KeyPair keyPair() {
        try {
            return KeyPairGenerator.getInstance("Ed25519").generateKeyPair();
        } catch (GeneralSecurityException exception) {
            throw new ExceptionInInitializerError(exception);
        }
    }

    @org.junit.jupiter.api.BeforeEach void clean() {
        // This context is isolated by its statistics properties and closed after the class.
        // Keep scheduled enforcement writes out of fixture truncation and SQL-count assertions.
        scheduler.getScheduledTasks().forEach(task -> task.cancel());
        testsupport.DatabaseCleaner.clean(jdbc);
    }

    @Test void administrativeAccessIsScopedAndKeepsStationOccupiedUntilMachineConfirmsLock() throws Exception {
        User owner = user(Role.OWNER), recipient = user(Role.ADMIN), otherAdmin = user(Role.ADMIN), customer = user(Role.CUSTOMER);
        Station station = station();
        UUID stationId = station.resource().getId(), runtime = UUID.randomUUID(), accessId = UUID.randomUUID();
        String machine = prepareAdministrativeStation(stationId, owner, runtime);
        String ownerToken = login(owner), otherToken = login(otherAdmin), recipientToken = login(recipient);
        String accessPath = "/api/v1/stations/" + stationId + "/administrative-access";
        var grant = Map.of("requestId", accessId, "administratorId", recipient.getId(), "minutes", 30, "reason", "Provera računara");
        mvc.perform(post(accessPath).header("Authorization", bearer(ownerToken)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(grant))).andExpect(status().isForbidden());
        mvc.perform(put("/api/v1/stations/{station}/administrative-scope/{administrator}", stationId, recipient.getId())
                .header("Authorization", bearer(ownerToken)).contentType(MediaType.APPLICATION_JSON).content("true")).andExpect(status().isNoContent());
        mvc.perform(post(accessPath).header("Authorization", bearer(otherToken)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(grant))).andExpect(status().isForbidden());
        mvc.perform(post(accessPath).header("Authorization", bearer(recipientToken)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(grant))).andExpect(status().isForbidden());

        GamingSession active = activeOrderSession(station, owner, customer);
        mvc.perform(post(accessPath).header("Authorization", bearer(ownerToken)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(grant))).andExpect(status().isConflict());
        sessions.deleteById(active.getId());
        for (int replay = 0; replay < 2; replay++)
            mvc.perform(post(accessPath).header("Authorization", bearer(ownerToken)).contentType(MediaType.APPLICATION_JSON)
                    .content(json.writeValueAsString(grant))).andExpect(status().isOk()).andExpect(jsonPath("$.status").value("ASSIGNED"));
        assertThat(stationCommands.currentCursor(stationId.toString())).isEqualTo(1);
        assertThat(administrativeLease(machine, runtime, null).path("administrativeAccess").path("status").asText()).isEqualTo("ASSIGNED");
        jdbc.update("INSERT INTO gaming_time_accounts(customer_id,balance_seconds) VALUES (?,?)", customer.getId().toString(), 1800);
        mvc.perform(post("/api/v1/gaming-billing/assignments").header("Authorization", bearer(ownerToken))
                .header("Idempotency-Key", UUID.randomUUID().toString())
                .contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsString(Map.of("customerId", customer.getId(), "resourceId", stationId))))
                .andExpect(status().isConflict());

        for (User denied : List.of(otherAdmin, customer))
            mvc.perform(post("/api/v1/machine/administrative-access/login").header("Authorization", bearer(machine))
                    .contentType(MediaType.APPLICATION_JSON).content(administrativeLogin(denied, accessId, runtime)))
                    .andExpect(status().isUnauthorized());
        mvc.perform(post("/api/v1/machine/administrative-access/login").header("Authorization", bearer(machine))
                .contentType(MediaType.APPLICATION_JSON).content(administrativeLogin(recipient, accessId, runtime))).andExpect(status().isNoContent());
        var lease = administrativeLease(machine, runtime, accessId);
        assertThat(lease.path("administrativeAccess").path("status").asText()).isEqualTo("ACTIVE");
        assertThat(lease.path("expiresAt")).isEqualTo(lease.path("graceEndsAt"));
        assertThat(lease.path("sessionId").isNull()).isTrue();

        var unsafe = Map.of("accessId", accessId, "runtimeId", runtime, "requestId", UUID.randomUUID(), "action", "REPAIR", "confirmed", false);
        mvc.perform(post("/api/v1/machine/administrative-access/operation").header("Authorization", bearer(machine))
                .contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsString(unsafe))).andExpect(status().isForbidden());
        var diagnostic = Map.of("accessId", accessId, "runtimeId", runtime, "requestId", UUID.randomUUID(),
                "action", "DIAGNOSTICS", "confirmed", false);
        for (boolean execute : List.of(true, false))
            mvc.perform(post("/api/v1/machine/administrative-access/operation").header("Authorization", bearer(machine))
                    .contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsString(diagnostic)))
                    .andExpect(status().isOk()).andExpect(jsonPath("$").value(execute));
        mvc.perform(delete(accessPath + "/" + accessId).header("Authorization", bearer(otherToken))).andExpect(status().isForbidden());
        mvc.perform(delete(accessPath + "/" + accessId).header("Authorization", bearer(ownerToken))).andExpect(status().isNoContent());
        var lock = administrativeLease(machine, runtime, accessId);
        assertThat(lock.path("administrativeAccess").path("status").asText()).isEqualTo("LOCKING");
        assertThat(jdbc.queryForObject("SELECT status FROM station_administrative_access WHERE id=?", String.class, accessId.toString())).isEqualTo("LOCKING");
        long sequence = lock.path("administrativeAccess").path("lockSequence").asLong();
        mvc.perform(post("/api/v1/machine/commands/{sequence}/ack", sequence).header("Authorization", bearer(machine)))
                .andExpect(status().isOk());
        var ack = Map.of("accessId", accessId, "leaseId", lock.path("leaseId").asText(), "commandSequence", sequence);
        mvc.perform(post("/api/v1/machine/administrative-access/lock-ack").header("Authorization", bearer(machine))
                .contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsString(ack))).andExpect(status().isNoContent());
        assertThat(jdbc.queryForObject("SELECT status FROM station_administrative_access WHERE id=?", String.class, accessId.toString())).isEqualTo("ENDED");
        assertThat(sessions.findAll()).isEmpty();
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM gaming_time_ledger", Integer.class)).isZero();
        assertThat(jdbc.queryForList("SELECT action FROM audit_events WHERE resource_id=? AND action LIKE 'ADMIN_ACCESS_%'",
                String.class, stationId.toString())).containsExactlyInAnyOrder("ADMIN_ACCESS_GRANTED", "ADMIN_ACCESS_LOGIN",
                        "ADMIN_ACCESS_OPERATION", "ADMIN_ACCESS_REVOKED", "ADMIN_ACCESS_ENDED");
    }

    @org.springframework.test.context.bean.override.mockito.MockitoSpyBean
    com.game_manager.gm.machine.DevelopmentStations developmentStations;

    @org.junit.jupiter.params.ParameterizedTest
    @org.junit.jupiter.params.provider.CsvSource({"true, false", "false, true", "true, true"})
    void administrativeLockRecoveryResumesProductionSynchronization(boolean expired, boolean offline) throws Exception {
        User owner = user(Role.OWNER), recipient = user(Role.ADMIN);
        UUID stationId = station().resource().getId(), runtime = UUID.randomUUID(), accessId = UUID.randomUUID();
        String oldMachine = prepareAdministrativeStation(stationId, owner, runtime);
        String ownerToken = login(owner);
        assign(recipient, stationId);
        String accessPath = "/api/v1/stations/" + stationId + "/administrative-access";
        mvc.perform(post(accessPath).header("Authorization", bearer(ownerToken)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(Map.of("requestId", accessId, "administratorId", recipient.getId(),
                        "minutes", 15, "reason", "Lock recovery")))).andExpect(status().isOk());
        mvc.perform(delete(accessPath + "/" + accessId).header("Authorization", bearer(ownerToken)))
                .andExpect(status().isNoContent());
        jdbc.update("UPDATE station_heartbeats SET client_version='0.1.0-dev',installation_status='DEVELOPMENT' WHERE station_id=?",
                stationId.toString());

        String machine = machineToken(stationId, owner.getId(), 2);
        var lock = administrativeLease(machine, runtime, null);
        String leaseId = lock.path("leaseId").asText();
        long sequence = lock.path("administrativeAccess").path("lockSequence").asLong();
        assertThat(lock.path("directive").asText()).isEqualTo("LOCK");
        assertThat(lock.path("administrativeAccess").path("systemOperations").asBoolean()).isFalse();
        assertThat(administrativeLease(machine, runtime, null).path("leaseId").asText()).isEqualTo(leaseId);
        mvc.perform(post("/api/v1/machine/commands/{sequence}/ack", sequence).header("Authorization", bearer(machine)))
                .andExpect(status().isOk());
        String previous = offline ? "OFFLINE" : "LOCK_PENDING";
        jdbc.update("UPDATE station_client_enforcement SET enforcement_status=?,last_lease_expires_at=? WHERE station_id=?",
                previous, Timestamp.from(Instant.now().plusSeconds(expired ? -1 : 60)), stationId.toString());

        String ack = json.writeValueAsString(Map.of("accessId", accessId, "leaseId", leaseId, "commandSequence", sequence));
        String ackPath = "/api/v1/machine/administrative-access/lock-ack";
        for (String wrongMachine : List.of(oldMachine, machineToken(station().resource().getId(), owner.getId())))
            mvc.perform(post(ackPath).header("Authorization", bearer(wrongMachine)).contentType(MediaType.APPLICATION_JSON)
                    .content(ack)).andExpect(status().isForbidden());
        mvc.perform(post(ackPath).header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(Map.of("accessId", accessId, "leaseId", leaseId, "commandSequence", sequence - 1))))
                .andExpect(status().isForbidden());
        mvc.perform(post(ackPath).header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(Map.of("accessId", accessId, "leaseId", UUID.randomUUID(), "commandSequence", sequence))))
                .andExpect(status().isForbidden());
        assertThat(jdbc.queryForObject("SELECT status FROM station_administrative_access WHERE id=?", String.class, accessId.toString()))
                .isEqualTo("LOCKING");
        assertThat(jdbc.queryForObject("SELECT enforcement_status FROM station_client_enforcement WHERE station_id=?",
                String.class, stationId.toString())).isEqualTo(previous);

        mvc.perform(post(ackPath).header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(ack)).andExpect(status().isNoContent());
        var heartbeat = Map.of("clientVersion", "2.0.0", "status", "LOCKED", "lastCommandSequence", sequence,
                "enforcementStatus", "LOCKED", "installationStatus", "INSTALLED", "administrativeRuntimeId", runtime,
                "leaseId", leaseId, "configurationVersion", lock.path("configurationVersion").asLong());
        mvc.perform(post("/api/v1/machine/heartbeat").header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(heartbeat))).andExpect(status().isNoContent());
        var normalLease = administrativeLease(machine, runtime, null);
        assertThat(normalLease.path("administrativeAccess").isNull()).isTrue();
        assertThat(normalLease.path("directive").asText()).isEqualTo("LOCK");
        assertThat(normalLease.path("leaseId").asText()).isNotEqualTo(leaseId);
        mvc.perform(post(ackPath).header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(ack)).andExpect(status().isNoContent());
        assertThat(jdbc.queryForObject("SELECT status FROM station_administrative_access WHERE id=?", String.class, accessId.toString()))
                .isEqualTo("ENDED");
        assertThat(jdbc.queryForObject("SELECT COUNT(*) FROM audit_events WHERE resource_id=? AND action='ADMIN_ACCESS_ENDED'",
                Integer.class, stationId.toString())).isEqualTo(1);
        var audit = jdbc.queryForMap("SELECT previous_status,resulting_status,command_sequence,details FROM station_reconciliation_audit "
                + "WHERE station_id=? AND action='LOCK_ACK'", stationId.toString());
        assertThat(audit).containsEntry("previous_status", previous).containsEntry("resulting_status", "LOCKED")
                .containsEntry("command_sequence", sequence);
        assertThat(audit.get("details").toString().contains("expired lock lease")).isEqualTo(expired);

        assertThat(jdbc.queryForObject("SELECT client_version FROM station_heartbeats WHERE station_id=?", String.class, stationId.toString()))
                .isEqualTo("2.0.0");
        assertThat(jdbc.queryForObject("SELECT enforcement_status FROM station_client_enforcement WHERE station_id=?",
                String.class, stationId.toString())).isEqualTo("LOCKED");
        mvc.perform(get("/api/v1/machine/commands").param("afterSequence", Long.toString(sequence))
                .header("Authorization", bearer(machine))).andExpect(status().isOk()).andExpect(content().json("[]"));
    }

    @Test void administrativeSimulationEndsWithoutPhysicalLockAndPersistsWindowsStatus() throws Exception {
        User owner = user(Role.OWNER), recipient = user(Role.ADMIN);
        UUID stationId = station().resource().getId(), runtime = UUID.randomUUID(), accessId = UUID.randomUUID();
        String machine = prepareAdministrativeStation(stationId, owner, runtime), ownerToken = login(owner);
        org.mockito.Mockito.doReturn(true).when(developmentStations).localEnvironment();
        org.mockito.Mockito.doReturn(true).when(developmentStations).enabled(stationId);
        var initialLease = administrativeLease(machine, runtime, null);
        var windows = Map.of("version","10.0","edition","Core","architecture","X64","build",19045,
                "verification","SIMULATED","recovery","SIMULATED");
        var heartbeat = Map.of("clientVersion","4.0.0","status","LOCKED","lastCommandSequence",0,
                "enforcementStatus","DEV_READY","installationStatus","DEVELOPMENT","administrativeRuntimeId",runtime,"windows",windows,
                "leaseId",initialLease.path("leaseId").asText(),"configurationVersion",initialLease.path("configurationVersion").asLong());
        mvc.perform(post("/api/v1/machine/heartbeat").header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(heartbeat))).andExpect(status().isNoContent());
        assertThat(jdbc.queryForObject("SELECT windows_verification FROM station_heartbeats WHERE station_id=?",
                String.class, stationId.toString())).isEqualTo("SIMULATED");
        assign(recipient, stationId);
        String access = "/api/v1/stations/" + stationId + "/administrative-access";
        mvc.perform(post(access).header("Authorization", bearer(ownerToken)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(Map.of("requestId",accessId,"administratorId",recipient.getId(),
                        "minutes",15,"reason","Simulacija")))).andExpect(status().isOk());
        mvc.perform(post("/api/v1/machine/administrative-access/login").header("Authorization", bearer(machine))
                .contentType(MediaType.APPLICATION_JSON).content(administrativeLogin(recipient,accessId,runtime))).andExpect(status().isNoContent());
        mvc.perform(delete(access + "/" + accessId).header("Authorization", bearer(ownerToken))).andExpect(status().isNoContent());
        var lease = administrativeLease(machine, runtime, accessId);
        var ack = Map.of("accessId",accessId,"leaseId",lease.path("leaseId").asText(),
                "commandSequence",lease.path("administrativeAccess").path("lockSequence").asLong());
        for (String route : List.of("lock-ack", "simulation-ended"))
            mvc.perform(post("/api/v1/machine/administrative-access/" + route).header("Authorization", bearer(machine))
                    .contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsString(ack)))
                    .andExpect(route.equals("lock-ack") ? status().isForbidden() : status().isNoContent());
        assertThat(jdbc.queryForObject("SELECT status FROM station_administrative_access WHERE id=?",
                String.class, accessId.toString())).isEqualTo("ENDED");
    }

    @Test void administrativeLeaseCannotResumeAfterRuntimeChangeOrExpiry() throws Exception {
        User owner = user(Role.OWNER), recipient = user(Role.ADMIN);
        String ownerToken = login(owner);
        for (boolean expired : List.of(false, true)) {
            UUID stationId = station().resource().getId(), runtime = UUID.randomUUID(), accessId = UUID.randomUUID();
            String machine = prepareAdministrativeStation(stationId, owner, runtime);
            assign(recipient, stationId);
            var grant = Map.of("requestId", accessId, "administratorId", recipient.getId(), "minutes", 30, "reason", "Održavanje");
            mvc.perform(post("/api/v1/stations/{station}/administrative-access", stationId).header("Authorization", bearer(ownerToken))
                    .contentType(MediaType.APPLICATION_JSON).content(json.writeValueAsString(grant))).andExpect(status().isOk());
            mvc.perform(post("/api/v1/machine/administrative-access/login").header("Authorization", bearer(machine))
                    .contentType(MediaType.APPLICATION_JSON).content(administrativeLogin(recipient, accessId, runtime))).andExpect(status().isNoContent());
            if (expired) jdbc.update("UPDATE station_administrative_access SET lease_until=? WHERE id=?",
                    Timestamp.from(Instant.now().minusSeconds(1)), accessId.toString());
            var lock = administrativeLease(machine, expired ? runtime : UUID.randomUUID(), accessId);
            assertThat(lock.path("administrativeAccess").path("status").asText()).isEqualTo("LOCKING");
        }
    }

    private String prepareAdministrativeStation(UUID stationId, User owner, UUID runtime) throws Exception {
        var profile = stations.findByResourceId(stationId).orElseThrow();
        profile.setClientEnabled(true);
        stations.saveAndFlush(profile);
        String machine = machineToken(stationId, owner.getId());
        var heartbeat = Map.of("clientVersion", "4.0.0", "status", "LOCKED", "lastCommandSequence", 0,
                "enforcementStatus", "LOCKED", "installationStatus", "INSTALLED", "administrativeRuntimeId", runtime);
        mvc.perform(post("/api/v1/machine/heartbeat").header("Authorization", bearer(machine)).contentType(MediaType.APPLICATION_JSON)
                .content(json.writeValueAsString(heartbeat))).andExpect(status().isNoContent());
        return machine;
    }

    private String administrativeLogin(User user, UUID accessId, UUID runtimeId) {
        return json.writeValueAsString(Map.of("email", user.getEmail(), "password", "StrongPass1!", "accessId", accessId, "runtimeId", runtimeId));
    }

    private JsonNode administrativeLease(String machine, UUID runtime, UUID accessId) throws Exception {
        var request = get("/api/v1/machine/lease").header("Authorization", bearer(machine)).param("runtimeId", runtime.toString());
        if (accessId != null) request.param("administrativeAccessId", accessId.toString());
        var envelope = node(mvc.perform(request).andExpect(status().isOk()).andReturn());
        return json.readTree(Base64.getUrlDecoder().decode(envelope.path("payload").asText()));
    }







    @Test void stationCartCountsOrdersOnceAndRefreshesWhenStaffAct() throws Exception {
        User owner = user(Role.OWNER), customer = user(Role.CUSTOMER), otherCustomer = user(Role.CUSTOMER);
        Station station = station();
        UUID stationId = station.resource().getId();
        UUID sessionId = activeOrderSession(station, owner, customer).getId();
        String machineToken = machineToken(stationId, owner.getId());
        String ordersPath = "/api/v1/machine/orders";
        String countPath = "/api/v1/orders/unclaimed-count";
        String staffToken = login(owner);
        String employeeToken = login(user(Role.EMPLOYEE));
        mvc.perform(get(countPath)).andExpect(status().isUnauthorized());
        mvc.perform(get(countPath).header("Authorization", bearer(login(customer)))).andExpect(status().isForbidden());
        expectUnclaimedCount(countPath, staffToken, 0);

        CatalogItem tea = orderProduct("Čaj", 100), water = orderProduct("Voda", 150);
        String items = """
                {"items":[{"productId":"%s","quantity":2},{"productId":"%s","quantity":1}]}
                """.formatted(tea.getId(), water.getId());
        String request = """
                {"sessionId":"%s","expectedTotal":350,"order":%s}
                """.formatted(sessionId, items);
        UUID idempotencyKey = UUID.randomUUID();
        String stationOrderId = node(mvc.perform(post(ordersPath).header("Authorization", bearer(machineToken))
                .header("Idempotency-Key", idempotencyKey).contentType(MediaType.APPLICATION_JSON).content(request))
                .andExpect(status().isCreated()).andExpect(jsonPath("$.totalPrice").value(350)).andReturn()).get("id").asText();
        mvc.perform(post(ordersPath).header("Authorization", bearer(machineToken))
                .header("Idempotency-Key", idempotencyKey).contentType(MediaType.APPLICATION_JSON).content(request))
                .andExpect(status().isCreated()).andExpect(jsonPath("$.id").value(stationOrderId));
        assertThat(jdbc.queryForList("select payload from outbox_events where aggregate_id=? and event_type='ORDER_CREATED'",
                String.class, stationOrderId)).singleElement().satisfies(payload ->
                assertThat(json.readTree(payload).path("payload").path("details").asText())
                        .contains("#" + stationOrderId.substring(0, 8), "Stavke: 2", "Količina: 3",
                                "350.00 RSD", "Status: primljena"));
        expectUnclaimedCount(countPath, employeeToken, 1);

        String webOrderId = createWebOrder(login(otherCustomer), items);
        expectUnclaimedCount(countPath, employeeToken, 2);
        expectUnclaimedCount(countPath, login(user(Role.ADMIN)), 2);

        mvc.perform(patch("/api/v1/orders/{id}/status", stationOrderId).header("Authorization", bearer(staffToken))
                .contentType(MediaType.APPLICATION_JSON).content("""
                        {"status":"IN_PROGRESS","version":0}
                        """)).andExpect(status().isOk());
        expectUnclaimedCount(countPath, employeeToken, 1);
        mvc.perform(patch("/api/v1/orders/{id}/status", webOrderId).header("Authorization", bearer(staffToken))
                .contentType(MediaType.APPLICATION_JSON).content("""
                        {"status":"CANCELLED","version":0}
                        """)).andExpect(status().isOk());
        expectUnclaimedCount(countPath, employeeToken, 0);
    }

    @Test void machineHistoryUsesTheActiveStationCustomerAndPagesFilteredStatuses() throws Exception {
        User owner = user(Role.OWNER), customer = user(Role.CUSTOMER), other = user(Role.CUSTOMER);
        Station first = station(), second = station();
        GamingSession active = activeOrderSession(first, owner, customer);
        GamingSession foreign = activeOrderSession(second, owner, other);
        String machine = machineToken(first.resource().getId(), owner.getId());
        String customerToken = login(customer), staffToken = login(owner);
        String historyPath = "/api/v1/machine/orders";
        CatalogItem tea = orderProduct("Čaj", 100);
        String items = """
                {"items":[{"productId":"%s","quantity":2}]}
                """.formatted(tea.getId());
        String received = createWebOrder(customerToken, items);
        String ready = createWebOrder(customerToken, items);
        String preparing = createWebOrder(customerToken, items);
        createWebOrder(login(other), items);
        updateOrderStatus(staffToken, ready, "IN_PROGRESS", 0);
        updateOrderStatus(staffToken, ready, "READY", 1);
        updateOrderStatus(staffToken, preparing, "IN_PROGRESS", 0);

        mvc.perform(get(historyPath).param("sessionId", active.getId().toString())).andExpect(status().isUnauthorized());
        mvc.perform(get(historyPath).header("Authorization", bearer(staffToken))
                .param("sessionId", active.getId().toString())).andExpect(status().isForbidden());
        mvc.perform(get(historyPath).header("Authorization", bearer(machine))
                .param("sessionId", foreign.getId().toString())).andExpect(status().isConflict());
        mvc.perform(get(historyPath).header("Authorization", bearer(machine))
                .param("sessionId", active.getId().toString()).param("customerId", other.getId().toString()))
                .andExpect(status().isOk()).andExpect(jsonPath("$.totalElements").value(3))
                .andExpect(jsonPath("$.content[*].id", org.hamcrest.Matchers.containsInAnyOrder(received, ready, preparing)))
                .andExpect(jsonPath("$.content[0].customerId").doesNotExist())
                .andExpect(jsonPath("$.content[0].items[0].productName").value("Čaj"))
                .andExpect(jsonPath("$.content[0].items[0].quantity").value(2))
                .andExpect(jsonPath("$.content[0].items[0].unitPrice").value(100))
                .andExpect(jsonPath("$.content[0].items[0].lineTotal").value(200));

        Set<String> filteredIds = new HashSet<>();
        for (int page = 0; page < 2; page++) {
            var result = mvc.perform(get(historyPath).header("Authorization", bearer(machine))
                    .param("sessionId", active.getId().toString()).param("status", "CREATED,READY")
                    .param("size", "1").param("page", Integer.toString(page)))
                    .andExpect(status().isOk()).andExpect(jsonPath("$.totalPages").value(2))
                    .andExpect(jsonPath("$.content.length()").value(1)).andReturn();
            filteredIds.add(node(result).path("content").get(0).path("id").asText());
        }
        assertThat(filteredIds).containsExactlyInAnyOrder(received, ready);

		active.setStatus(GamingSessionStatus.TERMINATED);
		active.setEndedAt(Instant.now());
		active.setTerminationReason("Test session terminated");
		sessions.saveAndFlush(active);
        mvc.perform(get(historyPath).header("Authorization", bearer(machine))
                .param("sessionId", active.getId().toString())).andExpect(status().isConflict());
    }

    private GamingSession activeOrderSession(Station station, User owner, User customer) {
        Instant now = Instant.now();
        GamingSession session = new GamingSession();
        session.setResourceId(station.resource().getId());
        session.setLocationId(station.locationId());
        session.setCustomerId(customer.getId());
        session.setStartedBy(owner.getId());
        session.setStartedAt(now.minusSeconds(60));
        session.setEndsAt(now.plusSeconds(3600));
        session.setAccessUntil(session.getEndsAt());
        session.setLastBilledAt(session.getStartedAt());
        session.setMeteredLeaseUntil(now.plusSeconds(300));
        session.setStatus(GamingSessionStatus.ACTIVE);
        return sessions.saveAndFlush(session);
    }

    private void updateOrderStatus(String token, String id, String status, int version) throws Exception {
        mvc.perform(patch("/api/v1/orders/{id}/status", id).header("Authorization", bearer(token))
                .contentType(MediaType.APPLICATION_JSON).content("""
                        {"status":"%s","version":%d}
                        """.formatted(status, version))).andExpect(status().isOk());
    }

    private String machineToken(UUID stationId, UUID enrollerId) {
        return machineToken(stationId, enrollerId, 1);
    }

    private String machineToken(UUID stationId, UUID enrollerId, long keyVersion) {
        StationMachineIdentity identity = new StationMachineIdentity();
        identity.setStationId(stationId);
        identity.setPublicKeyBase64("unused-by-token-filter");
        identity.setPublicKeyFingerprint(UUID.randomUUID().toString());
        identity.setKeyVersion(keyVersion);
        identity.setStatus(MachineIdentityStatus.ACTIVE);
        identity.setEnrolledAt(Instant.now());
        identity.setEnrolledBy(enrollerId);
        return jwt.issueMachine(machineIdentities.saveAndFlush(identity).getId(), stationId, keyVersion).value();
    }

    private void expectUnclaimedCount(String path, String token, int count) throws Exception {
        mvc.perform(get(path).header("Authorization", bearer(token)))
                .andExpect(status().isOk()).andExpect(jsonPath("$.unclaimedCount").value(count));
    }

    private CatalogItem orderProduct(String name, int price) {
        CatalogItem product = new CatalogItem();
        product.setName(name);
        product.setPrice(BigDecimal.valueOf(price));
        product.setType(ItemType.PRODUCT);
        product.setActive(true);
        return catalog.saveAndFlush(product);
    }

    private String createWebOrder(String token, String items) throws Exception {
        return node(mvc.perform(post("/api/v1/orders").header("Authorization", bearer(token))
                .header("Idempotency-Key", UUID.randomUUID()).contentType(MediaType.APPLICATION_JSON).content(items))
                .andExpect(status().isCreated()).andReturn()).get("id").asText();
    }

    // Inherited by GamingSessionConcurrencyIT so this regression runs on H2 and MySQL.
    @Test void latestCommandSummariesAreBoundedScopedAndIndependentOfTheDurableCursor() throws Exception {
        User employee=user(Role.EMPLOYEE), owner=user(Role.OWNER), customer=user(Role.CUSTOMER);
        Station busy=station(), other=station(), empty=station(), hidden=station();
        for (Station value:List.of(busy,other,empty)) assign(employee,value.resource().getId());
        Instant now=Instant.now().truncatedTo(java.time.temporal.ChronoUnit.MICROS);
        GamingSession session=new GamingSession();session.setResourceId(busy.resource().getId());
        session.setLocationId(busy.locationId());session.setCustomerId(customer.getId());session.setStartedBy(owner.getId());
        session.setStartedAt(now.minusSeconds(60));session.setEndsAt(now.plusSeconds(3600));
        session.setAccessUntil(now.plusSeconds(7200));session.setLastBilledAt(session.getStartedAt());session.setMeteredLeaseUntil(now.plusSeconds(30));
        session.setStatus(GamingSessionStatus.ACTIVE);session=sessions.saveAndFlush(session);
        UUID sessionId=session.getId();
        jdbc.batchUpdate("""
                INSERT INTO station_commands (id,station_id,session_id,sequence,command_type,payload_version,
                    payload,correlation_id,available_at,acknowledged_at,expires_at,created_at,updated_at,version)
                VALUES (?,?,?,?,'SESSION_EXTENDED',1,?,'backlog',?,?,?,?,?,0)
                """, java.util.stream.IntStream.rangeClosed(1,5004).boxed().toList(),250,(statement,index)->{
                    boolean backlog=index<=5000;
                    UUID resourceId=backlog?busy.resource().getId():index<=5002?other.resource().getId():hidden.resource().getId();
                    statement.setString(1,UUID.randomUUID().toString());statement.setString(2,resourceId.toString());
                    statement.setString(3,sessionId.toString());statement.setLong(4,backlog?index:(index-5001)%2+1);
                    statement.setString(5,"{\"data\":\""+"x".repeat(4096)+"\"}");
                    statement.setTimestamp(6,Timestamp.from(now));
                    statement.setTimestamp(7,backlog?null:Timestamp.from(now));
                    statement.setTimestamp(8,Timestamp.from(now.plusSeconds(86400)));
                    statement.setTimestamp(9,Timestamp.from(now.minusSeconds(60)));statement.setTimestamp(10,Timestamp.from(now));
                });
        // The cursor survives retention and is not necessarily the latest retained command.
        jdbc.update("INSERT INTO station_command_sequences (station_id,last_sequence,updated_at) VALUES (?,?,?)",
                other.resource().getId().toString(),3L,Timestamp.from(now));
        List<UUID> visible=List.of(busy.resource().getId(),other.resource().getId(),empty.resource().getId());
        var statistics=entityManagerFactory.unwrap(org.hibernate.SessionFactory.class).getStatistics();
        boolean statisticsEnabled=statistics.isStatisticsEnabled();statistics.setStatisticsEnabled(true);statistics.clear();
        try {
            var summaries=stationCommands.findLatestSummariesByStationIdIn(visible);
            assertThat(statistics.getPrepareStatementCount()).isEqualTo(1);
            assertThat(statistics.getEntityLoadCount()).isZero();
            assertThat(summaries).containsExactlyInAnyOrder(
                    new StationCommandSummary(busy.resource().getId(),5000L,StationCommandType.SESSION_EXTENDED,now,null),
                    new StationCommandSummary(other.resource().getId(),2L,StationCommandType.SESSION_EXTENDED,now,now),
                    new StationCommandSummary(empty.resource().getId(),null,null,null,null));
            assertThat(stationCommands.findLatestSummariesByStationIdIn(List.of())).isEmpty();
        } finally { statistics.setStatisticsEnabled(statisticsEnabled); }
        JsonNode board=node(mvc.perform(get("/api/v1/gaming-operations/board").header("Authorization",bearer(login(employee))))
                .andExpect(status().isOk()).andReturn()).get("stations");
        assertThat(board.size()).isEqualTo(3);
        for (JsonNode card:board) {
            UUID resourceId=UUID.fromString(card.get("resourceId").asText());
            assertThat(resourceId).isIn(visible);
            if (resourceId.equals(empty.resource().getId())) {
                assertThat(card.get("commandSequence").isNull()).isTrue();
                assertThat(card.get("commandType").isNull()).isTrue();
                assertThat(card.get("status").asText()).isEqualTo("AVAILABLE");
            } else {
                assertThat(card.get("commandSequence").asLong()).isEqualTo(resourceId.equals(busy.resource().getId())?5000:2);
                assertThat(card.get("commandType").asText()).isEqualTo("SESSION_EXTENDED");
                assertThat(card.get("commandAcknowledgedAt").isNull()).isEqualTo(resourceId.equals(busy.resource().getId()));
            }
        }
        jdbc.update("DELETE FROM station_commands WHERE station_id=? AND sequence=2",other.resource().getId().toString());
        assertThat(stationCommands.findLatestSummariesByStationIdIn(List.of(other.resource().getId())))
                .singleElement().extracting(StationCommandSummary::sequence).isEqualTo(1L);
        jdbc.update("DELETE FROM station_commands WHERE station_id=?",other.resource().getId().toString());
        assertThat(stationCommands.findLatestSummariesByStationIdIn(List.of(other.resource().getId())))
                .containsExactly(new StationCommandSummary(other.resource().getId(),null,null,null,null));
        assertThat(stationCommands.currentCursor(other.resource().getId().toString())).isEqualTo(3L);
    }

    private List<Integer> race(String token,String first,String second)throws Exception {CountDownLatch ready=new CountDownLatch(2),go=new CountDownLatch(1);
        try(ExecutorService pool=Executors.newFixedThreadPool(2)){Future<Integer>a=pool.submit(()->start(token,first,ready,go));Future<Integer>b=pool.submit(()->start(token,second,ready,go));ready.await();go.countDown();return List.of(a.get(),b.get());}}
    private int start(String token,String body,CountDownLatch ready,CountDownLatch go)throws Exception{ready.countDown();go.await();return mvc.perform(post("/api/v1/gaming-sessions").header("Authorization",bearer(token)).header("Idempotency-Key",UUID.randomUUID()).contentType(MediaType.APPLICATION_JSON).content(body)).andReturn().getResponse().getStatus();}
    Station station(){CatalogItem service=new CatalogItem();service.setName("Gaming "+shortId());service.setType(ItemType.SERVICE);service.setPrice(BigDecimal.TEN);service.setDurationMinutes(60);service.setActive(true);service=catalog.saveAndFlush(service);
        Location location=new Location();location.setCode("L-"+shortId());location.setName("Location");location.setAddress("Address");location.setTimezone("Europe/Belgrade");location.setActive(true);location=locations.saveAndFlush(location);
        Area area=new Area();area.setLocationId(location.getId());area.setCode("A-"+shortId());area.setName("Area");area.setActive(true);area=areas.saveAndFlush(area);
        PhysicalResource resource=new PhysicalResource();resource.setAreaId(area.getId());resource.setServiceId(service.getId());resource.setCode("PC-"+shortId());resource.setName("Gaming PC");resource.setType(ResourceType.GAMING_PC);resource.setActive(true);resource.setBookable(true);resource=resources.saveAndFlush(resource);
        ApplicationProfile profile=new ApplicationProfile();profile.setCode("P-"+shortId());profile.setName("Profile");profile.setActive(true);profile=profiles.saveAndFlush(profile);
        GamingStationProfile station=new GamingStationProfile();station.setResourceId(resource.getId());station.setApplicationProfileId(profile.getId());station.setOperationalStatus(StationOperationalStatus.AVAILABLE);stations.saveAndFlush(station);return new Station(resource,location.getId());}
    private void assign(User user,UUID resource){Instant now=Instant.now();jdbc.update("INSERT INTO user_resource_assignments (id,user_id,resource_id,active,created_at,updated_at,version) VALUES (?,?,?,?,?,?,?)",UUID.randomUUID().toString(),user.getId().toString(),resource.toString(),true,Timestamp.from(now),Timestamp.from(now),0);}
    User user(Role role){User value=new User();value.setName(role.name());value.setEmail(role+"-gaming-"+UUID.randomUUID()+"@example.test");value.setPasswordHash(encoder.encode("StrongPass1!"));value.setRole(role);value.setActive(true);return users.saveAndFlush(value);}
    private String login(User user)throws Exception{return node(mvc.perform(post("/api/v1/auth/login").contentType(MediaType.APPLICATION_JSON).content("{\"email\":\"%s\",\"password\":\"StrongPass1!\"}".formatted(user.getEmail()))).andExpect(status().isOk()).andReturn()).get("token").asText();}
    private JsonNode node(MvcResult result){return json.readTree(result.getResponse().getContentAsByteArray());}
    private static String bearer(String token){return "Bearer "+token;}private static String shortId(){return UUID.randomUUID().toString().substring(0,8);}record Station(PhysicalResource resource,UUID locationId){}
}
