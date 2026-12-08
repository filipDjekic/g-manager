package com.game_manager.gm.gamingsession;

import static org.assertj.core.api.Assertions.assertThat;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.patch;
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

    @org.junit.jupiter.api.BeforeEach void clean() {
        // This context is isolated by its statistics properties and closed after the class.
        // Keep scheduled enforcement writes out of fixture truncation and SQL-count assertions.
        scheduler.getScheduledTasks().forEach(task -> task.cancel());
        testsupport.DatabaseCleaner.clean(jdbc);
    }







    @Test void stationCartCountsOrdersOnceAndRefreshesWhenStaffAct() throws Exception {
        User owner = user(Role.OWNER), customer = user(Role.CUSTOMER), otherCustomer = user(Role.CUSTOMER);
        Station station = station();
        Instant now = Instant.now();
        UUID stationId = station.resource().getId();
        GamingSession session = new GamingSession();
        session.setResourceId(stationId);
        session.setLocationId(station.locationId());
        session.setCustomerId(customer.getId());
        session.setStartedBy(owner.getId());
        session.setStartedAt(now.minusSeconds(60));
        session.setEndsAt(now.plusSeconds(3600));
        session.setAccessUntil(session.getEndsAt());
        session.setLastBilledAt(session.getStartedAt());
        session.setMeteredLeaseUntil(now.plusSeconds(300));
        session.setStatus(GamingSessionStatus.ACTIVE);
        UUID sessionId = sessions.saveAndFlush(session).getId();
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

    private String machineToken(UUID stationId, UUID enrollerId) {
        StationMachineIdentity identity = new StationMachineIdentity();
        identity.setStationId(stationId);
        identity.setPublicKeyBase64("unused-by-token-filter");
        identity.setPublicKeyFingerprint(UUID.randomUUID().toString());
        identity.setKeyVersion(1L);
        identity.setStatus(MachineIdentityStatus.ACTIVE);
        identity.setEnrolledAt(Instant.now());
        identity.setEnrolledBy(enrollerId);
        return jwt.issueMachine(machineIdentities.saveAndFlush(identity).getId(), stationId, 1).value();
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
