package com.game_manager.gm.migration;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.Test;
import org.springframework.core.io.ClassPathResource;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.jdbc.datasource.SingleConnectionDataSource;
import org.springframework.security.crypto.bcrypt.BCryptPasswordEncoder;
import org.testcontainers.containers.Container.ExecResult;
import org.testcontainers.containers.MySQLContainer;
import org.testcontainers.images.builder.Transferable;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

@Testcontainers
class DevelopmentSeedIT {
    @Container
    static final MySQLContainer<?> MYSQL = new MySQLContainer<>("mysql:8.4")
            .withDatabaseName("development_seed_it")
            .withUsername("root").withPassword("ephemeral-seed-test-password").withEnv("TZ", "UTC")
            .withTmpFs(Map.of("/var/lib/mysql", "rw"))
            .withCommand("--character-set-server=utf8mb4", "--collation-server=utf8mb4_unicode_ci");

    @Test
    void seedsCleanDatabaseAndRepeatsWithApplicationDataThenRollsBackOnFailure() throws Exception {
        var flyway = Flyway.configure()
                .dataSource(MYSQL.getJdbcUrl(), MYSQL.getUsername(), MYSQL.getPassword()).load();
        flyway.migrate();
        flyway.validate();
        var source = new SingleConnectionDataSource(MYSQL.getJdbcUrl(), MYSQL.getUsername(), MYSQL.getPassword(), true);
        try {
            var db = new JdbcTemplate(source);
            String bootstrapHash = new BCryptPasswordEncoder().encode("disposable-test-password");
            db.update("""
                    INSERT INTO users (id,name,email,password_hash,role,active,created_at,updated_at)
                    VALUES ('bootstrap-owner','Bootstrap Owner','custom-owner@example.test',?,'OWNER',TRUE,NOW(6),NOW(6))
                    """, bootstrapHash);
            String seed = new ClassPathResource("db/dev/seed_playground.sql").getContentAsString(StandardCharsets.UTF_8);

            assertThat(runSeed(seed).getExitCode()).isNotZero();
            assertThat(count(db, "users")).isEqualTo(1);
            String enabledSeed = "SET @gmanager_allow_dev_seed=1, @gmanager_seed_owner_email='custom-owner@example.test';\n" + seed;
            assertSuccess(runSeed(enabledSeed));
            var cleanCounts = counts(db);
            assertThat(cleanCounts).containsExactlyInAnyOrderEntriesOf(Map.ofEntries(
                    Map.entry("users", 44), Map.entry("catalog_items", 14), Map.entry("locations", 2),
                    Map.entry("areas", 3), Map.entry("physical_resources", 16), Map.entry("working_hours", 21),
                    Map.entry("working_hours_exceptions", 2), Map.entry("user_location_assignments", 3),
                    Map.entry("user_resource_assignments", 12), Map.entry("reservation_recurrence_series", 1),
                    Map.entry("reservations", 212), Map.entry("orders", 120), Map.entry("order_items", 180),
                    Map.entry("customer_crm_profiles", 36), Map.entry("customer_crm_profile_tags", 36),
                    Map.entry("customer_crm_tags", 4), Map.entry("customer_crm_notes", 12),
                    Map.entry("waitlist_entries", 8), Map.entry("employee_time_off", 3),
                    Map.entry("notifications", 24), Map.entry("notification_preferences", 2),
                    Map.entry("search_preferences", 2), Map.entry("dashboard_widget_preferences", 3),
                    Map.entry("saved_views", 2), Map.entry("report_templates", 2), Map.entry("report_schedules", 1),
                    Map.entry("security_events", 2)));
            assertThat(db.queryForObject("SELECT name FROM users WHERE email='owner.demo@gmanager.test'", String.class))
                    .isEqualTo("Miloš Jovanović");
            assertThat(db.queryForObject("SELECT COUNT(*) FROM users WHERE password_hash=?", Integer.class, bootstrapHash))
                    .isEqualTo(44);
            assertThat(db.queryForMap("SELECT minute_price,time_price_version FROM gaming_time_price WHERE id=1"))
                    .containsEntry("time_price_version", 1L);
            assertThat(count(db, "audit_events")).isEqualTo(db.queryForObject("""
                    SELECT COUNT(*) FROM reservations WHERE status IN ('COMPLETED','CANCELLED','REJECTED','NO_SHOW')
                    """, Integer.class));
            assertThat(db.queryForList("""
                    SELECT CONSTRAINT_NAME FROM information_schema.REFERENTIAL_CONSTRAINTS
                    WHERE CONSTRAINT_SCHEMA=DATABASE() AND DELETE_RULE IN ('CASCADE','SET NULL')
                      AND REFERENCED_TABLE_NAME IN (
                        'waitlist_events','waitlist_offers','waitlist_entries','station_administrative_access',
                        'station_commands','station_administrative_action','notification_delivery_attempts',
                        'notifications','notification_preferences','search_preferences','dashboard_widget_preferences',
                        'saved_views','employee_time_off','report_schedules','report_templates','audit_events',
                        'security_events','order_items','orders','reservations','reservation_recurrence_series',
                        'working_hours_exceptions','customer_crm_notes'
                      )
                    """, String.class)).containsExactly("fk_notification_delivery_notification");

            String changedHash = new BCryptPasswordEncoder().encode("changed-demo-password");
            db.update("UPDATE users SET password_hash=? WHERE email='admin.demo@gmanager.test'", changedHash);
            assertSuccess(runSeed(enabledSeed));
            assertThat(counts(db)).isEqualTo(cleanCounts);
            assertThat(db.queryForObject("SELECT password_hash FROM users WHERE email='admin.demo@gmanager.test'", String.class))
                    .isEqualTo(changedHash);
            addApplicationData(db);
            List<String> preserved = List.of(
                    "SELECT * FROM users WHERE id IN ('bootstrap-owner','regular-customer') ORDER BY id",
                    "SELECT * FROM orders WHERE id='50000000-0000-0000-0000-00000000000a'",
                    "SELECT * FROM reservations WHERE id='40000000-0000-0000-0000-00000000000a'",
                    "SELECT * FROM gaming_sessions", "SELECT * FROM gaming_time_accounts", "SELECT * FROM station_command_sequences",
                    "SELECT * FROM station_administrative_access WHERE id IN ('mixed-access','live-access') ORDER BY id",
                    "SELECT * FROM working_hours WHERE location_id IS NULL ORDER BY id",
                    "SELECT * FROM waitlist_entries WHERE id='regular-waitlist'",
                    "SELECT * FROM waitlist_offers WHERE id='regular-offer'",
                    "SELECT * FROM waitlist_events WHERE id='regular-event'",
                    "SELECT * FROM customer_crm_notes WHERE id='regular-crm-note'",
                    "SELECT * FROM gaming_time_price");
            var externalData = snapshot(db, preserved);
            assertSuccess(runSeed(enabledSeed));
            assertThat(snapshot(db, preserved)).isEqualTo(externalData);
            var countsWithApplicationData = new TreeMap<>(cleanCounts);
            for (String table : List.of("users", "reservations", "orders", "waitlist_entries", "customer_crm_notes")) {
                countsWithApplicationData.compute(table, (key, count) -> count + 1);
            }
            assertThat(counts(db)).isEqualTo(countsWithApplicationData);
            assertThat(count(db, "waitlist_events")).isEqualTo(1);
            assertThat(count(db, "waitlist_offers")).isEqualTo(1);
            assertThat(count(db, "station_administrative_access")).isEqualTo(2);
            assertThat(count(db, "station_administrative_action")).isZero();
            assertThat(count(db, "station_commands")).isZero();
            assertThat(db.queryForObject("SELECT @@foreign_key_checks", Integer.class)).isEqualTo(1);

            db.update("UPDATE gaming_sessions SET reservation_id='40000000-0000-0000-0001-000000000001'");
            var beforeBlockedDelete = snapshot(db, List.of("SELECT * FROM reservations ORDER BY id",
                    "SELECT * FROM waitlist_entries ORDER BY id", "SELECT * FROM orders ORDER BY id", "SELECT * FROM gaming_sessions"));
            var blocked = runSeed(enabledSeed);
            assertThat(blocked.getExitCode()).isNotZero();
            assertThat(blocked.getStdout()).contains("outside the cleanup scope");
            assertThat(blocked.getStderr()).contains("fk_gaming_session_reservation");
            assertThat(snapshot(db, List.copyOf(beforeBlockedDelete.keySet()))).isEqualTo(beforeBlockedDelete);
            db.update("UPDATE gaming_sessions SET reservation_id=NULL");

            // Keep the JDBC session open after CALL fails to prove the handler rolled
            // back before any subsequent DDL or client disconnect.
            db.execute("CREATE TRIGGER seed_test_fail BEFORE INSERT ON orders FOR EACH ROW "
                    + "SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT='deliberate seed rollback test'");
            db.update("UPDATE gaming_time_price SET minute_price=NULL WHERE id=1");
            var beforeFailure = snapshot(db, List.of("SELECT * FROM reservations ORDER BY id",
                    "SELECT * FROM orders ORDER BY id", "SELECT * FROM order_items ORDER BY id",
                    "SELECT * FROM notifications ORDER BY id", "SELECT * FROM users ORDER BY id", "SELECT * FROM gaming_time_price"));
            db.execute("SET @gmanager_allow_dev_seed=1, @gmanager_seed_owner_email='custom-owner@example.test'");
            assertThatThrownBy(() -> db.execute("CALL seed_gmanager_playground()")).hasStackTraceContaining("deliberate seed rollback test");
            assertThat(snapshot(db, List.copyOf(beforeFailure.keySet()))).isEqualTo(beforeFailure);
            assertThat(db.queryForObject("SELECT IS_FREE_LOCK(CONCAT('gmanager:dev-seed:', DATABASE()))", Integer.class))
                    .isEqualTo(1);
            db.execute("DROP TRIGGER seed_test_fail");
            assertSuccess(runSeed(enabledSeed));
            assertThat(db.queryForObject("SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA=DATABASE() "
                    + "AND ROUTINE_NAME='seed_gmanager_playground'", Integer.class)).isZero();
        } finally {
            source.destroy();
        }
    }

    private static void addApplicationData(JdbcTemplate db) {
        db.update("INSERT INTO users (id,name,email,password_hash,role,active,created_at,updated_at) "
                + "VALUES ('regular-customer','Regular customer','regular@example.test','untouched','CUSTOMER',TRUE,NOW(6),NOW(6))");
        db.update("UPDATE working_hours SET open_time='08:00' WHERE location_id IS NULL AND day_of_week='MONDAY'");
        db.update("UPDATE gaming_time_price SET minute_price=4.75,time_price_version=10");
        db.update("""
                INSERT INTO reservations (id,customer_id,service_id,resource_id,start_time,end_time,status,created_at,updated_at)
                VALUES ('40000000-0000-0000-0000-00000000000a','regular-customer','20000000-0000-0000-0000-000000000001',
                    '28200000-0000-0000-0000-000000000001',NOW(6),NOW(6)+INTERVAL 1 HOUR,'CONFIRMED',NOW(6),NOW(6))
                """);
        db.update("""
                INSERT INTO gaming_sessions (id,customer_id,resource_id,location_id,started_by,started_at,ends_at,ended_at,
                    status,billing_mode,created_at,updated_at)
                VALUES ('regular-session','regular-customer','28200000-0000-0000-0000-000000000001',
                    '28000000-0000-0000-0000-000000000001','bootstrap-owner',NOW(6)-INTERVAL 1 HOUR,NOW(6),NOW(6),
                    'EXPIRED','HISTORICAL',NOW(6),NOW(6))
                """);
        db.update("INSERT INTO gaming_time_accounts VALUES ('regular-customer',0)");
        db.update("""
                INSERT INTO orders (id,customer_id,station_id,gaming_session_id,status,total_price,created_at,updated_at)
                VALUES ('50000000-0000-0000-0000-00000000000a','regular-customer','28200000-0000-0000-0000-000000000001',
                    'regular-session','CREATED',0,NOW(6),NOW(6))
                """);
        db.update("""
                INSERT INTO customer_crm_notes (id,profile_id,body,created_by,expires_at,created_at,updated_at,version)
                VALUES ('regular-crm-note','80000000-0000-0000-0000-000000000001','Keep this note','bootstrap-owner',
                    NOW(6)+INTERVAL 1 DAY,NOW(6),NOW(6),0)
                """);
        db.update("""
                INSERT INTO waitlist_entries (id,customer_id,service_id,resource_id,desired_start,status,created_at,updated_at,queue_entered_at)
                VALUES ('regular-waitlist','regular-customer','20000000-0000-0000-0000-000000000001',
                    '28200000-0000-0000-0000-000000000001',NOW(6)+INTERVAL 5 DAY,'WAITING',NOW(6),NOW(6),NOW(6))
                """);
        db.update("""
                INSERT INTO waitlist_offers (id,entry_id,resource_id,expires_at,status,created_at,updated_at)
                VALUES ('demo-offer','84000000-0000-0000-0000-000000000001','28200000-0000-0000-0000-000000000001',
                    NOW(6)+INTERVAL 1 DAY,'OFFERED',NOW(6),NOW(6)),
                    ('regular-offer','regular-waitlist','28200000-0000-0000-0000-000000000001',
                    NOW(6)+INTERVAL 1 DAY,'OFFERED',NOW(6),NOW(6))
                """);
        db.update("""
                INSERT INTO waitlist_events (id,entry_id,offer_id,event_type,occurred_at,actor_id)
                VALUES ('demo-event','84000000-0000-0000-0000-000000000001','demo-offer','OFFER_CREATED',NOW(6),NULL),
                    ('demo-entry-event','84000000-0000-0000-0000-000000000001',NULL,'ENTRY_CREATED',NOW(6),
                        '10000000-0000-0000-0000-000000000101'),
                    ('regular-event','regular-waitlist','regular-offer','OFFER_CREATED',NOW(6),'bootstrap-owner')
                """);
        db.update("""
                INSERT INTO station_administrative_access (id,station_id,administrator_id,granted_by,reason,status,granted_at,expires_at)
                VALUES ('demo-access','28200000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000002',
                    '10000000-0000-0000-0000-000000000001','Test access','ENDED',NOW(6),NOW(6)+INTERVAL 1 HOUR),
                    ('mixed-access','28200000-0000-0000-0000-000000000001','bootstrap-owner',
                    '10000000-0000-0000-0000-000000000001','Mixed access','ENDED',NOW(6),NOW(6)+INTERVAL 1 HOUR),
                    ('live-access','28200000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000002',
                    '10000000-0000-0000-0000-000000000001','Live access','ACTIVE',NOW(6),NOW(6)+INTERVAL 1 HOUR)
                """);
        db.update("INSERT INTO station_administrative_action VALUES ('demo-action','demo-access','FORCE_LOCK')");
        db.update("""
                INSERT INTO station_command_sequences (station_id,last_sequence,updated_at)
                VALUES ('28200000-0000-0000-0000-000000000001',1,NOW(6))
                """);
        db.update("""
                INSERT INTO station_commands (id,station_id,administrative_access_id,sequence,command_type,
                    payload,correlation_id,available_at,expires_at,created_at,updated_at)
                VALUES ('demo-command','28200000-0000-0000-0000-000000000001','demo-access',1,'ADMIN_ACCESS_LOCK',
                    '{}','correlation',NOW(6),NOW(6)+INTERVAL 1 HOUR,NOW(6),NOW(6))
                """);
    }

    private static ExecResult runSeed(String sql) throws Exception {
        MYSQL.copyFileToContainer(Transferable.of(sql.getBytes(StandardCharsets.UTF_8)), "/tmp/development-seed.sql");
        return MYSQL.execInContainer("sh", "-c",
                "MYSQL_PWD=\"$MYSQL_ROOT_PASSWORD\" mysql -uroot --default-character-set=utf8mb4 "
                        + "development_seed_it < /tmp/development-seed.sql");
    }

    private static void assertSuccess(ExecResult result) {
        assertThat(result.getExitCode()).as(result.getStderr()).isZero();
    }

    private static int count(JdbcTemplate db, String table) {
        return db.queryForObject("SELECT COUNT(*) FROM " + table, Integer.class);
    }

    private static Map<String, Integer> counts(JdbcTemplate db) {
        var counts = new TreeMap<String, Integer>();
        for (String table : List.of("users", "catalog_items", "locations", "areas", "physical_resources", "working_hours",
                "working_hours_exceptions", "user_location_assignments", "user_resource_assignments",
                "reservation_recurrence_series", "reservations", "orders", "order_items", "customer_crm_profiles",
                "customer_crm_profile_tags", "customer_crm_tags", "customer_crm_notes", "waitlist_entries",
                "employee_time_off", "notifications", "notification_preferences", "search_preferences",
                "dashboard_widget_preferences", "saved_views", "report_templates", "report_schedules", "security_events")) {
            counts.put(table, count(db, table));
        }
        return counts;
    }

    private static Map<String, List<Map<String, Object>>> snapshot(JdbcTemplate db, List<String> queries) {
        var snapshot = new TreeMap<String, List<Map<String, Object>>>();
        for (String query : queries) {
            snapshot.put(query, db.queryForList(query));
        }
        return snapshot;
    }
}
