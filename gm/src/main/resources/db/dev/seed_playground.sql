-- G-MANAGER DEVELOPMENT/TEST DATA ONLY.
-- This script deliberately requires @gmanager_allow_dev_seed = 1 in the same session.
-- It is not a Flyway migration and must never be executed against production.

SET NAMES utf8mb4;
SET SESSION time_zone = '+00:00';

DELIMITER $$

DROP PROCEDURE IF EXISTS seed_gmanager_playground$$
CREATE PROCEDURE seed_gmanager_playground()
BEGIN
    DECLARE v_password_hash VARCHAR(100);
    DECLARE v_i INT DEFAULT 0;
    DECLARE v_j INT DEFAULT 0;
    DECLARE v_sequence INT DEFAULT 0;
    DECLARE v_daily_count INT;
    DECLARE v_day_offset INT;
    DECLARE v_date DATE;
    DECLARE v_start TIMESTAMP(6);
    DECLARE v_end TIMESTAMP(6);
    DECLARE v_status VARCHAR(20);
    DECLARE v_employee INT;
    DECLARE v_customer INT;
    DECLARE v_service INT;
    DECLARE v_duration INT;
    DECLARE v_order_total DECIMAL(12,2);
    DECLARE v_owner_email VARCHAR(255);
    DECLARE v_today DATE;
    DECLARE v_next_monday DATE;
    DECLARE v_lock_name VARCHAR(64);
    DECLARE v_has_lock INT DEFAULT 0;
    DECLARE v_cleanup_stage VARCHAR(40);
    DECLARE EXIT HANDLER FOR 1451
    BEGIN
        ROLLBACK;
        DO RELEASE_LOCK(v_lock_name);
        SELECT CONCAT('Seed rollback during ', v_cleanup_stage,
                      ': a dependent record is outside the cleanup scope.') AS seed_diagnostic;
        RESIGNAL;
    END;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        IF v_has_lock = 1 THEN
            DO RELEASE_LOCK(v_lock_name);
        END IF;
        RESIGNAL;
    END;

    IF COALESCE(@gmanager_allow_dev_seed, 0) <> 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Refusing to seed: set @gmanager_allow_dev_seed = 1 in this development session';
    END IF;

    IF @@SESSION.foreign_key_checks <> 1 OR @@SESSION.unique_checks <> 1
       OR FIND_IN_SET('STRICT_TRANS_TABLES', @@SESSION.sql_mode) + FIND_IN_SET('STRICT_ALL_TABLES', @@SESSION.sql_mode) = 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Development seed requires strict SQL mode, foreign_key_checks=1 and unique_checks=1';
    END IF;

    SET v_owner_email = COALESCE(NULLIF(TRIM(@gmanager_seed_owner_email), ''), 'owner@elitegaming.com');
    SET v_lock_name = CONCAT('gmanager:dev-seed:', LEFT(DATABASE(), 46));
    SELECT GET_LOCK(v_lock_name, 15) INTO v_has_lock;
    IF COALESCE(v_has_lock, 0) <> 1 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Could not acquire development seed lock; another seed may be running';
    END IF;
    SET v_today = UTC_DATE();
    START TRANSACTION;

    SELECT password_hash INTO v_password_hash
    FROM users
    WHERE email = v_owner_email AND role = 'OWNER' AND active = TRUE AND deleted_at IS NULL;

    IF v_password_hash IS NULL OR v_password_hash NOT LIKE '$2%' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'An active bootstrap OWNER with BCrypt is required; check INITIAL_OWNER_EMAIL or @gmanager_seed_owner_email';
    END IF;

    -- Make the cash gaming-time purchase flow available when no local price is configured yet.
    UPDATE gaming_time_price SET minute_price=2.50,time_price_version=time_price_version+1
    WHERE id=1 AND minute_price IS NULL;

    -- The stable fixtures (users, catalog, locations, areas, resources and CRM profiles)
    -- keep their keys. App sessions, orders, floor plans, identities, and other records
    -- can safely keep their references, including orders.station_id (ON DELETE SET NULL).
    -- Transient fixtures are reset using their exact allocated IDs, never a location
    -- or resource prefix as a proxy for ownership.

    -- Waitlist offers and timeline events are private children of a fixture entry
    -- only when their optional links also stay inside the demo set.
    SET v_cleanup_stage = 'waitlist cleanup';
    DROP TEMPORARY TABLE IF EXISTS seed_demo_offers;
    CREATE TEMPORARY TABLE seed_demo_offers (id CHAR(36) PRIMARY KEY) ENGINE=InnoDB;
    INSERT INTO seed_demo_offers (id)
    SELECT o.id
    FROM waitlist_offers o
    WHERE o.entry_id BETWEEN '84000000-0000-0000-0000-000000000001' AND '84000000-0000-0000-0000-000000000008'
      AND (o.employee_id IS NULL OR o.employee_id BETWEEN '10000000-0000-0000-0000-000000000003' AND '10000000-0000-0000-0000-000000000007')
      AND (o.reservation_id IS NULL
           OR (o.reservation_id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208'
               AND RIGHT(o.reservation_id,12) REGEXP '^[0-9]{12}$')
           OR o.reservation_id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004')
      AND (o.resource_id IS NULL
           OR (o.resource_id BETWEEN '28200000-0000-0000-0000-000000000001' AND '28200000-0000-0000-0000-000000000012'
               AND RIGHT(o.resource_id,12) REGEXP '^[0-9]{12}$')
           OR o.resource_id BETWEEN '28200000-0000-0000-0000-000000000101' AND '28200000-0000-0000-0000-000000000103'
           OR o.resource_id = '28200000-0000-0000-0000-000000000201')
    FOR UPDATE;

    DELETE e FROM waitlist_events e
    LEFT JOIN seed_demo_offers o ON o.id = e.offer_id
    WHERE e.entry_id BETWEEN '84000000-0000-0000-0000-000000000001' AND '84000000-0000-0000-0000-000000000008'
      AND (e.offer_id IS NULL OR o.id IS NOT NULL)
      AND (e.actor_id IS NULL
           OR e.actor_id BETWEEN '10000000-0000-0000-0000-000000000001' AND '10000000-0000-0000-0000-000000000007'
           OR (e.actor_id BETWEEN '10000000-0000-0000-0000-000000000101' AND '10000000-0000-0000-0000-000000000136'
               AND RIGHT(e.actor_id,12) REGEXP '^[0-9]{12}$'));
    DELETE o FROM waitlist_offers o JOIN seed_demo_offers d ON d.id = o.id;
    DELETE FROM waitlist_entries
    WHERE id BETWEEN '84000000-0000-0000-0000-000000000001' AND '84000000-0000-0000-0000-000000000008';
    DROP TEMPORARY TABLE seed_demo_offers;

    -- Clean completed demo administrative runs. Live access, command sequences,
    -- and access involving a non-fixture administrator or grantor stay in place.
    SET v_cleanup_stage = 'station administrative access cleanup';
    DROP TEMPORARY TABLE IF EXISTS seed_demo_admin_access;
    CREATE TEMPORARY TABLE seed_demo_admin_access (id CHAR(36) PRIMARY KEY, station_id CHAR(36) NOT NULL) ENGINE=InnoDB;
    INSERT INTO seed_demo_admin_access (id, station_id)
    SELECT a.id, a.station_id
    FROM station_administrative_access a
    WHERE a.status = 'ENDED'
      AND a.administrator_id IN ('10000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000002')
      AND a.granted_by IN ('10000000-0000-0000-0000-000000000001', '10000000-0000-0000-0000-000000000002')
      AND ((a.station_id BETWEEN '28200000-0000-0000-0000-000000000001' AND '28200000-0000-0000-0000-000000000012'
            AND RIGHT(a.station_id,12) REGEXP '^[0-9]{12}$')
           OR a.station_id BETWEEN '28200000-0000-0000-0000-000000000101' AND '28200000-0000-0000-0000-000000000103'
           OR a.station_id = '28200000-0000-0000-0000-000000000201')
    FOR UPDATE;

    DELETE c FROM station_commands c
    JOIN seed_demo_admin_access d ON d.id = c.administrative_access_id AND d.station_id = c.station_id;
    DELETE a FROM station_administrative_action a JOIN seed_demo_admin_access d ON d.id = a.access_id;
    DELETE a FROM station_administrative_access a JOIN seed_demo_admin_access d ON d.id = a.id AND a.status = 'ENDED';
    DROP TEMPORARY TABLE seed_demo_admin_access;

    -- Notification deliveries exist only for their parent notification.
    SET v_cleanup_stage = 'notification and fixture cleanup';
    DELETE a FROM notification_delivery_attempts a JOIN notifications n ON n.id = a.notification_id
    WHERE n.id BETWEEN '70000000-0000-0000-0000-000000000001' AND '70000000-0000-0000-0000-000000000024'
      AND RIGHT(n.id,12) REGEXP '^[0-9]{12}$';
    DELETE FROM notifications
    WHERE id BETWEEN '70000000-0000-0000-0000-000000000001' AND '70000000-0000-0000-0000-000000000024'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$';
    DELETE FROM notification_preferences
    WHERE id BETWEEN '71000000-0000-0000-0000-000000000001' AND '71000000-0000-0000-0000-000000000002';
    DELETE FROM search_preferences
    WHERE id BETWEEN '85000000-0000-0000-0000-000000000001' AND '85000000-0000-0000-0000-000000000002';
    DELETE FROM dashboard_widget_preferences
    WHERE id BETWEEN '85100000-0000-0000-0000-000000000001' AND '85100000-0000-0000-0000-000000000003';
    DELETE FROM saved_views
    WHERE id BETWEEN '85200000-0000-0000-0000-000000000001' AND '85200000-0000-0000-0000-000000000002';
    DELETE FROM employee_time_off
    WHERE id BETWEEN '83000000-0000-0000-0000-000000000001' AND '83000000-0000-0000-0000-000000000003';
    DELETE FROM report_schedules
    WHERE id = '86000000-0000-0000-0000-000000000001';
    DELETE FROM report_templates
    WHERE id BETWEEN '86100000-0000-0000-0000-000000000001' AND '86100000-0000-0000-0000-000000000002';
    DELETE FROM audit_events
    WHERE id BETWEEN '60000000-0000-0000-0000-000000000001' AND '60000000-0000-0000-0000-000000000208'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$';
    DELETE FROM security_events
    WHERE id BETWEEN '62000000-0000-0000-0000-000000000001' AND '62000000-0000-0000-0000-000000000002';
    SET v_cleanup_stage = 'order cleanup';
    DELETE FROM order_items
    WHERE id BETWEEN '51000000-0000-0000-0000-000000000011' AND '51000000-0000-0000-0000-000000001202'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$'
      AND (RIGHT(id,1) = '1' OR (RIGHT(id,1) = '2' AND SUBSTRING(id,35,1) IN ('0','2','4','6','8')));
    DELETE FROM orders
    WHERE id BETWEEN '50000000-0000-0000-0000-000000000001' AND '50000000-0000-0000-0000-000000000120'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$';
    SET v_cleanup_stage = 'reservation and recurrence cleanup';
    DELETE FROM reservations
    WHERE (id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$')
       OR id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004';
    DELETE FROM reservation_recurrence_series
    WHERE id = '30000000-0000-0000-0000-000000000001';
    DELETE FROM working_hours_exceptions
    WHERE id BETWEEN '22000000-0000-0000-0000-000000000001' AND '22000000-0000-0000-0000-000000000002';

    -- CRM profiles may already contain app-created notes and tags.
    DELETE FROM customer_crm_notes
    WHERE id BETWEEN '82000000-0000-0000-0000-000000000003' AND '82000000-0000-0000-0000-000000000036'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$'
      AND RIGHT(id,2) IN ('03','06','09','12','15','18','21','24','27','30','33','36');

    INSERT INTO users (id,name,email,password_hash,role,active,avatar_url,created_at,updated_at,version,deleted_at,deleted_by,deletion_reason) VALUES
    ('10000000-0000-0000-0000-000000000001','Miloš Jovanović','owner.demo@gmanager.test',v_password_hash,'OWNER',TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 400 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('10000000-0000-0000-0000-000000000002','Ana Petrović','admin.demo@gmanager.test',v_password_hash,'ADMIN',TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 360 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('10000000-0000-0000-0000-000000000003','Marko Ilić - menadžer smene','marko.employee@gmanager.test',v_password_hash,'EMPLOYEE',TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 330 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('10000000-0000-0000-0000-000000000004','Jelena Nikolić','jelena.employee@gmanager.test',v_password_hash,'EMPLOYEE',TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 300 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('10000000-0000-0000-0000-000000000005','Stefan Savić','stefan.employee@gmanager.test',v_password_hash,'EMPLOYEE',TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 270 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('10000000-0000-0000-0000-000000000006','Milica Ristić','milica.employee@gmanager.test',v_password_hash,'EMPLOYEE',TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 240 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('10000000-0000-0000-0000-000000000007','Bivši zaposleni','inactive.employee@gmanager.test',v_password_hash,'EMPLOYEE',FALSE,NULL,UTC_TIMESTAMP(6)-INTERVAL 220 DAY,UTC_TIMESTAMP(6)-INTERVAL 20 DAY,0,NULL,NULL,NULL)
    AS fixture
    -- Strict mode rejects NULL on a primary key. An email collision must never
    -- turn an existing account with a different ID into a demo account.
    ON DUPLICATE KEY UPDATE id=IF(users.id=fixture.id AND users.email=fixture.email, users.id, NULL),
        name=fixture.name,role=fixture.role,active=fixture.active,deleted_at=NULL,deleted_by=NULL,deletion_reason=NULL,updated_at=UTC_TIMESTAMP(6);

    SET v_i = 1;
    WHILE v_i <= 36 DO
        INSERT INTO users (id,name,email,password_hash,role,active,avatar_url,created_at,updated_at,version,deleted_at,deleted_by,deletion_reason)
        VALUES (CONCAT('10000000-0000-0000-0000-',LPAD(100+v_i,12,'0')),
                CONCAT(ELT(1+MOD(v_i-1,12),'Nikola','Sara','Luka','Teodora','Vuk','Mina','Aleksa','Una','Filip','Iva','Pavle','Nina'),' ',
                       ELT(1+MOD(v_i*5,12),'Marković','Đorđević','Pavlović','Stojanović','Milošević','Lukić','Kostić','Tomić','Popović','Matić','Živković','Radić')),
                CONCAT('kupac',LPAD(v_i,2,'0'),'@demo.gmanager.test'),v_password_hash,'CUSTOMER',
                IF(v_i=36,FALSE,TRUE),NULL,UTC_TIMESTAMP(6)-INTERVAL (20+v_i*7) DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL)
        AS fixture
        ON DUPLICATE KEY UPDATE id=IF(users.id=fixture.id AND users.email=fixture.email, users.id, NULL),
            name=fixture.name,role=fixture.role,active=fixture.active,deleted_at=NULL,deleted_by=NULL,deletion_reason=NULL,updated_at=UTC_TIMESTAMP(6);
        SET v_i = v_i + 1;
    END WHILE;

    INSERT INTO catalog_items (id,name,description,type,price,duration_minutes,active,image_url,created_at,updated_at,version,deleted_at,deleted_by,deletion_reason) VALUES
    ('20000000-0000-0000-0000-000000000001','PC Arena - 60 min','Gaming PC termin sa 240 Hz monitorom i periferijama.','SERVICE',450.00,60,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 300 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000002','PlayStation 5 - 60 min','PS5 stanica za do četiri igrača.','SERVICE',600.00,60,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 290 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000003','Racing simulator - 90 min','Volan, pedale i ultrawide ekran.','SERVICE',950.00,90,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 250 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000004','VIP soba - 120 min','Privatna zona sa dve konzole i velikim ekranom.','SERVICE',1800.00,120,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 230 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000005','Turnirski PC - 60 min','Rezervacija turnirske stanice.','SERVICE',550.00,60,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 180 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000006','VR Arena - 120 min','VR zona trenutno nije dostupna za nove rezervacije.','SERVICE',1400.00,120,FALSE,NULL,UTC_TIMESTAMP(6)-INTERVAL 150 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000101','Coca-Cola 0.33l','Rashlađeno gazirano piće.','PRODUCT',220.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 300 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000102','Voda 0.5l','Negazirana voda.','PRODUCT',140.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 300 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000103','Energetsko piće','Energetsko piće 0.25l.','PRODUCT',280.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 280 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000104','Gaming meni','Sendvič, pomfrit i piće.','PRODUCT',690.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 220 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000105','Nachos','Nachos sa dva sosa.','PRODUCT',420.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 200 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000106','Espresso','Dupli espresso.','PRODUCT',190.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 180 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000107','USB-C kabl','Kabl za punjenje, 1m.','PRODUCT',900.00,NULL,TRUE,NULL,UTC_TIMESTAMP(6)-INTERVAL 120 DAY,UTC_TIMESTAMP(6),0,NULL,NULL,NULL),
    ('20000000-0000-0000-0000-000000000108','Stari promo paket','Arhivirana promotivna stavka.','PRODUCT',350.00,NULL,FALSE,NULL,UTC_TIMESTAMP(6)-INTERVAL 200 DAY,UTC_TIMESTAMP(6)-INTERVAL 30 DAY,0,NULL,NULL,NULL)
    ON DUPLICATE KEY UPDATE name=VALUES(name),description=VALUES(description),type=VALUES(type),price=VALUES(price),duration_minutes=VALUES(duration_minutes),active=VALUES(active),deleted_at=NULL,deleted_by=NULL,deletion_reason=NULL,updated_at=UTC_TIMESTAMP(6);

    UPDATE catalog_items SET requires_resource=TRUE
      WHERE id IN ('20000000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000002',
                   '20000000-0000-0000-0000-000000000003','20000000-0000-0000-0000-000000000004',
                   '20000000-0000-0000-0000-000000000005','20000000-0000-0000-0000-000000000006');

    INSERT INTO locations (id,code,name,address,description,timezone,active,created_at,updated_at,version) VALUES
    ('28000000-0000-0000-0000-000000000001','NOVI-BEOGRAD','G-Manager Arena Novi Beograd','Bulevar umetnosti 12, Beograd','Glavna igraonica sa PC, konzolnom i simulator zonom.','Europe/Belgrade',TRUE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('28000000-0000-0000-0000-000000000002','ZEMUN','G-Manager Arena Zemun','Glavna 88, Zemun','Kompaktna lokacija za konzole i timske sesije.','Europe/Belgrade',TRUE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0) AS fixture
    ON DUPLICATE KEY UPDATE id=IF(locations.id=fixture.id, locations.id, NULL);
    INSERT INTO working_hours (id,location_id,day_of_week,open_time,close_time,active,created_at,updated_at,version)
    SELECT CONCAT('28500000-0000-0000-0000-', LPAD(l.location_number * 10 + d.day_number,12,'0')),
           l.id, d.day_of_week,
           IF(d.day_number >= 6, '10:00:00', '12:00:00'),
           IF(d.day_number IN (5,6), '01:00:00', '23:00:00'),
           TRUE, UTC_TIMESTAMP(6), UTC_TIMESTAMP(6), 0
    FROM (
        SELECT '28000000-0000-0000-0000-000000000001' AS id, 1 AS location_number
        UNION ALL SELECT '28000000-0000-0000-0000-000000000002', 2
    ) l
    CROSS JOIN (
        SELECT 'MONDAY' AS day_of_week, 1 AS day_number
        UNION ALL SELECT 'TUESDAY', 2 UNION ALL SELECT 'WEDNESDAY', 3
        UNION ALL SELECT 'THURSDAY', 4 UNION ALL SELECT 'FRIDAY', 5
        UNION ALL SELECT 'SATURDAY', 6 UNION ALL SELECT 'SUNDAY', 7
    ) d
    WHERE NOT EXISTS (
        SELECT 1 FROM working_hours h WHERE h.location_id=l.id AND h.day_of_week=d.day_of_week
    );
    INSERT INTO areas (id,location_id,code,name,description,active,display_order,map_width,map_height,created_at,updated_at,version) VALUES
    ('28100000-0000-0000-0000-000000000001','28000000-0000-0000-0000-000000000001','PC-ARENA','PC Arena','Glavna sala sa 240 Hz stanicama.',TRUE,1,1200,700,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('28100000-0000-0000-0000-000000000002','28000000-0000-0000-0000-000000000001','CONSOLE','Console Lounge','PS5 i VIP deo.',TRUE,2,900,600,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('28100000-0000-0000-0000-000000000003','28000000-0000-0000-0000-000000000002','ZEMUN-LOUNGE','Zemun Lounge','Konzolna zona.',TRUE,1,900,520,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0) AS fixture
    ON DUPLICATE KEY UPDATE id=IF(areas.id=fixture.id, areas.id, NULL);
    SET v_i=1;
    WHILE v_i<=12 DO
      INSERT INTO physical_resources (id,area_id,service_id,code,name,resource_type,description,active,bookable,capacity,display_order,map_x,map_y,map_width,map_height,rotation,created_at,updated_at,version)
      VALUES (CONCAT('28200000-0000-0000-0000-',LPAD(v_i,12,'0')),'28100000-0000-0000-0000-000000000001','20000000-0000-0000-0000-000000000001',CONCAT('PC-',LPAD(v_i,2,'0')),CONCAT('Gaming PC ',LPAD(v_i,2,'0')),'GAMING_PC','Ryzen 7, RTX grafika, 240 Hz monitor',TRUE,TRUE,1,v_i,40+MOD(v_i-1,6)*185,60+FLOOR((v_i-1)/6)*260,150,100,0,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0) AS fixture
      ON DUPLICATE KEY UPDATE id=IF(physical_resources.id=fixture.id, physical_resources.id, NULL);
      SET v_i=v_i+1;
    END WHILE;
    INSERT INTO physical_resources (id,area_id,service_id,code,name,resource_type,description,active,bookable,capacity,display_order,map_x,map_y,map_width,map_height,rotation,created_at,updated_at,version) VALUES
    ('28200000-0000-0000-0000-000000000101','28100000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000002','PS5-01','PlayStation 5 Sofa 1','PLAYSTATION','PS5, OLED ekran i četiri kontrolera',TRUE,TRUE,4,1,60,80,240,140,0,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('28200000-0000-0000-0000-000000000102','28100000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000003','SIM-01','Racing Simulator 1','SIMULATOR','Direct-drive volan i ultrawide ekran',TRUE,TRUE,1,2,390,80,180,260,0,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('28200000-0000-0000-0000-000000000103','28100000-0000-0000-0000-000000000002','20000000-0000-0000-0000-000000000004','VIP-01','VIP soba Alpha','VIP_ROOM','Privatna soba za tim i goste',TRUE,TRUE,8,3,620,70,230,300,0,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('28200000-0000-0000-0000-000000000201','28100000-0000-0000-0000-000000000003','20000000-0000-0000-0000-000000000002','PS5-Z01','PlayStation Zemun 1','PLAYSTATION','PS5 stanica za četiri igrača',TRUE,TRUE,4,1,80,80,240,140,0,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0) AS fixture
    ON DUPLICATE KEY UPDATE id=IF(physical_resources.id=fixture.id, physical_resources.id, NULL);
    INSERT INTO user_location_assignments (id,user_id,location_id,active,created_at,updated_at,version)
    SELECT f.id,f.user_id,f.location_id,TRUE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0
    FROM (
        SELECT '28300000-0000-0000-0000-000000000001' AS id,
               '10000000-0000-0000-0000-000000000003' AS user_id,
               '28000000-0000-0000-0000-000000000001' AS location_id
        UNION ALL SELECT '28300000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000004','28000000-0000-0000-0000-000000000001'
        UNION ALL SELECT '28300000-0000-0000-0000-000000000003','10000000-0000-0000-0000-000000000005','28000000-0000-0000-0000-000000000002'
    ) f
    WHERE NOT EXISTS (
        SELECT 1 FROM user_location_assignments a WHERE a.user_id=f.user_id AND a.location_id=f.location_id
    );

    INSERT INTO user_resource_assignments (id,user_id,resource_id,active,created_at,updated_at,version)
    SELECT CONCAT('28400000-0000-0000-0000-',RIGHT(r.id,12)),
           '10000000-0000-0000-0000-000000000003',r.id,TRUE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0
    FROM physical_resources r
    WHERE r.id BETWEEN '28200000-0000-0000-0000-000000000001' AND '28200000-0000-0000-0000-000000000012'
      AND RIGHT(r.id,12) REGEXP '^[0-9]{12}$'
      AND NOT EXISTS (
        SELECT 1 FROM user_resource_assignments a
        WHERE a.resource_id=r.id AND a.user_id='10000000-0000-0000-0000-000000000003'
      );

    INSERT INTO working_hours_exceptions (id,location_id,exception_date,description,full_day_closed,override_open_time,override_close_time,created_at,updated_at,version) VALUES
    ('22000000-0000-0000-0000-000000000001','28000000-0000-0000-0000-000000000001',v_today+INTERVAL 35 DAY,'Planirano održavanje',TRUE,NULL,NULL,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('22000000-0000-0000-0000-000000000002','28000000-0000-0000-0000-000000000001',v_today+INTERVAL 42 DAY,'Produženo radno vreme za turnir',FALSE,'10:00:00','02:00:00',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);

    -- 208 non-overlapping reservations over 16 weeks. Weekend/evening demand is intentionally higher.
    SET v_day_offset = -90;
    SET v_sequence = 1;
    WHILE v_day_offset <= 21 DO
        SET v_date = v_today + INTERVAL v_day_offset DAY;
        SET v_daily_count = CASE DAYOFWEEK(v_date) WHEN 7 THEN 4 WHEN 6 THEN 3 WHEN 1 THEN 2 ELSE 1 END;
        SET v_j = 0;
        WHILE v_j < v_daily_count DO
            SET v_employee = 3 + MOD(v_day_offset + 900 + v_j,3);
            SET v_customer = 1 + MOD(v_sequence*7 + v_j*3,36);
            SET v_service = 1 + MOD(v_sequence + v_j,5);
            SET v_duration = CASE v_service WHEN 3 THEN 90 WHEN 4 THEN 120 ELSE 60 END;
            SET v_start = TIMESTAMP(v_date) + INTERVAL (13 + v_j*2) HOUR;
            SET v_end = v_start + INTERVAL v_duration MINUTE;
            SET v_status = CASE
                WHEN v_date < v_today THEN CASE WHEN v_service=1 AND MOD(v_day_offset,7)=0 THEN 'NO_SHOW'
                    ELSE CASE MOD(v_sequence,10) WHEN 8 THEN 'CANCELLED' WHEN 9 THEN 'REJECTED' ELSE 'COMPLETED' END END
                WHEN v_date = v_today THEN CASE WHEN v_end <= UTC_TIMESTAMP() THEN 'COMPLETED' WHEN v_j=0 THEN 'PENDING' ELSE 'CONFIRMED' END
                ELSE CASE WHEN MOD(v_sequence,10)<2 THEN 'PENDING' WHEN MOD(v_sequence,10)=9 THEN 'CANCELLED' ELSE 'CONFIRMED' END END;
            INSERT INTO reservations (id,customer_id,employee_id,service_id,start_time,end_time,status,note,created_at,updated_at,version,recurrence_series_id)
            VALUES (CONCAT('40000000-0000-0000-0000-',LPAD(v_sequence,12,'0')),
                    CONCAT('10000000-0000-0000-0000-',LPAD(100+v_customer,12,'0')),
                    CONCAT('10000000-0000-0000-0000-',LPAD(v_employee,12,'0')),
                    CONCAT('20000000-0000-0000-0000-',LPAD(v_service,12,'0')),
                    v_start,v_end,v_status,
                    CASE MOD(v_sequence,7) WHEN 0 THEN 'Rođendanska ekipa' WHEN 1 THEN 'Redovni termin' WHEN 2 THEN 'Molimo susedne stanice' ELSE NULL END,
                    LEAST(UTC_TIMESTAMP(6),v_start-INTERVAL (2+MOD(v_sequence,12)) DAY),UTC_TIMESTAMP(6),0,NULL);
            IF v_service=1 THEN
                UPDATE reservations SET employee_id=NULL,location_id='28000000-0000-0000-0000-000000000001',
                    resource_id=CONCAT('28200000-0000-0000-0000-',LPAD(v_j+1,12,'0'))
                WHERE id=CONCAT('40000000-0000-0000-0000-',LPAD(v_sequence,12,'0'));
            END IF;
            SET v_sequence = v_sequence + 1;
            SET v_j = v_j + 1;
        END WHILE;
        SET v_day_offset = v_day_offset + 1;
    END WHILE;

    INSERT INTO reservation_recurrence_series (id,customer_id,frequency,interval_value,requested_occurrences,conflict_policy,created_at,updated_at,version)
    VALUES ('30000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000101','WEEKLY',1,4,'ALL_OR_NOTHING',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);
    SET v_next_monday = v_today+INTERVAL (CASE WHEN MOD(9-DAYOFWEEK(v_today),7)=0 THEN 7 ELSE MOD(9-DAYOFWEEK(v_today),7) END) DAY;
    SET v_i=0;
    WHILE v_i<4 DO
        SET v_start=TIMESTAMP(v_next_monday+INTERVAL (v_i*7) DAY)+INTERVAL 12 HOUR;
        INSERT INTO reservations (id,customer_id,employee_id,service_id,start_time,end_time,status,note,created_at,updated_at,version,recurrence_series_id)
        VALUES (CONCAT('40000000-0000-0000-0001-',LPAD(v_i+1,12,'0')),'10000000-0000-0000-0000-000000000101','10000000-0000-0000-0000-000000000006',
                '20000000-0000-0000-0000-000000000001',v_start,v_start+INTERVAL 60 MINUTE,'CONFIRMED','Nedeljni trening',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0,'30000000-0000-0000-0000-000000000001');
        SET v_i=v_i+1;
    END WHILE;

    INSERT INTO audit_events (id,actor_id,actor_role,action,resource_type,resource_id,before_data,after_data,reason,visibility,created_at,updated_at,version)
    SELECT CONCAT('60000000-0000-0000-0000-',RIGHT(id,12)),'10000000-0000-0000-0000-000000000001','OWNER','RESERVATION_STATUS_CHANGED','RESERVATION',id,
           '{"status":"CONFIRMED"}',CONCAT('{"status":"',status,'"}'),IF(status IN ('CANCELLED','REJECTED'),'Promena evidentirana u demo scenariju',NULL),'MANAGEMENT',updated_at,updated_at,0
    FROM reservations WHERE id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$' AND status IN ('COMPLETED','CANCELLED','REJECTED','NO_SHOW');

    -- 120 orders with non-uniform historic/current status and exact line totals.
    SET v_i=1;
    WHILE v_i<=120 DO
        SET v_day_offset=-89+MOD(v_i*17,90);
        SET v_customer=1+MOD(v_i*11,36);
        SET v_status=CASE WHEN v_day_offset<-2 THEN IF(MOD(v_i,11)=0,'CANCELLED','COMPLETED') ELSE ELT(1+MOD(v_i,5),'CREATED','IN_PROGRESS','READY','COMPLETED','CANCELLED') END;
        SET v_order_total=(1+MOD(v_i,3))*220.00 + IF(MOD(v_i,2)=0,(1+MOD(v_i,2))*420.00,0);
        INSERT INTO orders (id,customer_id,handled_by,status,total_price,created_at,updated_at,version)
        VALUES (CONCAT('50000000-0000-0000-0000-',LPAD(v_i,12,'0')),
                CONCAT('10000000-0000-0000-0000-',LPAD(100+v_customer,12,'0')),
                IF(v_status='CREATED',NULL,CONCAT('10000000-0000-0000-0000-',LPAD(3+MOD(v_i,3),12,'0'))),v_status,v_order_total,
                TIMESTAMP(v_today+INTERVAL v_day_offset DAY)+INTERVAL (10+MOD(v_i,10)) HOUR,UTC_TIMESTAMP(6),0);
        INSERT INTO order_items (id,order_id,product_id,quantity,unit_price,line_total)
        VALUES (CONCAT('51000000-0000-0000-0000-',LPAD(v_i*10+1,12,'0')),CONCAT('50000000-0000-0000-0000-',LPAD(v_i,12,'0')),
                '20000000-0000-0000-0000-000000000101',1+MOD(v_i,3),220.00,(1+MOD(v_i,3))*220.00);
        IF MOD(v_i,2)=0 THEN
            INSERT INTO order_items (id,order_id,product_id,quantity,unit_price,line_total)
            VALUES (CONCAT('51000000-0000-0000-0000-',LPAD(v_i*10+2,12,'0')),CONCAT('50000000-0000-0000-0000-',LPAD(v_i,12,'0')),
                    '20000000-0000-0000-0000-000000000105',1+MOD(v_i,2),420.00,(1+MOD(v_i,2))*420.00);
        END IF;
        SET v_i=v_i+1;
    END WHILE;

    INSERT INTO customer_crm_tags (id,name,normalized_name,created_at,updated_at,version) VALUES
    ('81000000-0000-0000-0000-000000000001','Redovan gost','redovan gost',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('81000000-0000-0000-0000-000000000002','Turniri','turniri',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('81000000-0000-0000-0000-000000000003','VIP','vip',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('81000000-0000-0000-0000-000000000004','Novi gost','novi gost',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0)
    AS fixture
    ON DUPLICATE KEY UPDATE id=IF(customer_crm_tags.id=fixture.id, customer_crm_tags.id, NULL),
        name=fixture.name,normalized_name=fixture.normalized_name,updated_at=UTC_TIMESTAMP(6);
    SET v_i=1;
    WHILE v_i<=36 DO
        INSERT INTO customer_crm_profiles (id,customer_id,created_at,updated_at,version)
        VALUES (CONCAT('80000000-0000-0000-0000-',LPAD(v_i,12,'0')),CONCAT('10000000-0000-0000-0000-',LPAD(100+v_i,12,'0')),UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0) AS fixture
        ON DUPLICATE KEY UPDATE id=IF(customer_crm_profiles.id=fixture.id, customer_crm_profiles.id, NULL);
        INSERT INTO customer_crm_profile_tags (profile_id,tag_id)
        VALUES (CONCAT('80000000-0000-0000-0000-',LPAD(v_i,12,'0')),CONCAT('81000000-0000-0000-0000-',LPAD(1+MOD(v_i,4),12,'0')))
        ON DUPLICATE KEY UPDATE tag_id=customer_crm_profile_tags.tag_id;
        IF MOD(v_i,3)=0 THEN
            INSERT INTO customer_crm_notes (id,profile_id,body,created_by,expires_at,created_at,updated_at,version)
            VALUES (CONCAT('82000000-0000-0000-0000-',LPAD(v_i,12,'0')),CONCAT('80000000-0000-0000-0000-',LPAD(v_i,12,'0')),
                    'Gost preferira večernje termine; kontaktirati samo u vezi postojeće rezervacije.','10000000-0000-0000-0000-000000000002',UTC_TIMESTAMP(6)+INTERVAL 700 DAY,UTC_TIMESTAMP(6)-INTERVAL v_i DAY,UTC_TIMESTAMP(6),0);
        END IF;
        SET v_i=v_i+1;
    END WHILE;

    INSERT INTO employee_time_off (id,employee_id,starts_at,ends_at,status,reason,decision_reason,created_at,updated_at,version) VALUES
    ('83000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000003',UTC_TIMESTAMP(6)+INTERVAL 30 DAY,UTC_TIMESTAMP(6)+INTERVAL 32 DAY,'APPROVED','Planirani odmor','Odobreno u demo scenariju',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('83000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000004',UTC_TIMESTAMP(6)+INTERVAL 45 DAY,UTC_TIMESTAMP(6)+INTERVAL 46 DAY,'PENDING','Privatne obaveze',NULL,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('83000000-0000-0000-0000-000000000003','10000000-0000-0000-0000-000000000006',UTC_TIMESTAMP(6)-INTERVAL 50 DAY,UTC_TIMESTAMP(6)-INTERVAL 48 DAY,'APPROVED','Godišnji odmor','Odobreno',UTC_TIMESTAMP(6)-INTERVAL 70 DAY,UTC_TIMESTAMP(6)-INTERVAL 70 DAY,0);

    SET v_i=1;
    WHILE v_i<=8 DO
        INSERT INTO waitlist_entries (id,customer_id,employee_id,service_id,desired_start,status,active_key,created_at,updated_at,version,queue_entered_at,created_by_id,status_changed_at)
        VALUES (CONCAT('84000000-0000-0000-0000-',LPAD(v_i,12,'0')),CONCAT('10000000-0000-0000-0000-',LPAD(100+v_i,12,'0')),
                CONCAT('10000000-0000-0000-0000-',LPAD(3+MOD(v_i,3),12,'0')),'20000000-0000-0000-0000-000000000004',
                TIMESTAMP(v_today+INTERVAL (7+v_i) DAY)+INTERVAL 18 HOUR,IF(v_i<=6,'WAITING','CANCELLED'),IF(v_i<=6,CONCAT('demo-waitlist-',v_i),NULL),UTC_TIMESTAMP(6)-INTERVAL v_i DAY,UTC_TIMESTAMP(6),0,
                UTC_TIMESTAMP(6)-INTERVAL v_i DAY,CONCAT('10000000-0000-0000-0000-',LPAD(100+v_i,12,'0')),UTC_TIMESTAMP(6)-INTERVAL v_i DAY);
        SET v_i=v_i+1;
    END WHILE;

    INSERT INTO notification_preferences (id,recipient_id,type,in_app_enabled,email_enabled,created_at,updated_at,version) VALUES
    ('71000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000101','RESERVATION_STATUS_CHANGED',TRUE,FALSE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('71000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000102','ORDER_STATUS_CHANGED',FALSE,FALSE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);
    SET v_i=1;
    WHILE v_i<=24 DO
        INSERT INTO notifications (id,source_event_id,recipient_id,type,priority,title,body,resource_type,resource_id,deep_link,in_app_visible,read_at,created_at,updated_at,version)
        VALUES (CONCAT('70000000-0000-0000-0000-',LPAD(v_i,12,'0')),CONCAT('70000000-0000-0000-0001-',LPAD(v_i,12,'0')),
                CONCAT('10000000-0000-0000-0000-',LPAD(100+MOD(v_i-1,12)+1,12,'0')),'RESERVATION_STATUS_CHANGED',IF(MOD(v_i,6)=0,'HIGH','NORMAL'),
                'Promenjen status termina',CONCAT('Vaš termin ima status ',IF(MOD(v_i,5)=0,'CANCELLED','COMPLETED'),'.'),'RESERVATION',
                CONCAT('40000000-0000-0000-0000-',LPAD(v_i,12,'0')),CONCAT('/reservations?focus=40000000-0000-0000-0000-',LPAD(v_i,12,'0')),TRUE,
                IF(v_i<=14,UTC_TIMESTAMP(6)-INTERVAL (24-v_i) HOUR,NULL),UTC_TIMESTAMP(6)-INTERVAL (25-v_i) HOUR,UTC_TIMESTAMP(6),0);
        SET v_i=v_i+1;
    END WHILE;

    INSERT INTO dashboard_widget_preferences (id,owner_id,widget_key,widget_position,visible,threshold,created_at,updated_at,version) VALUES
    ('85100000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','trends',0,TRUE,NULL,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('85100000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001','statuses',1,TRUE,NULL,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('85100000-0000-0000-0000-000000000003','10000000-0000-0000-0000-000000000001','workload',2,TRUE,75.00,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);
    INSERT INTO saved_views (id,owner_id,resource_type,name,query_json,created_at,updated_at,version) VALUES
    ('85200000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','RESERVATIONS','Budući potvrđeni','{"status":"CONFIRMED","sort":"startTime","direction":"asc"}',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('85200000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000002','ORDERS','Narudžbine u radu','{"status":"IN_PROGRESS","sort":"createdAt","direction":"desc"}',UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);
    INSERT INTO search_preferences (id,owner_id,resource_type,resource_id,favorite,last_accessed_at,created_at,updated_at,version) VALUES
    ('85000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','CATALOG','20000000-0000-0000-0000-000000000004',TRUE,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('85000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001','USER','10000000-0000-0000-0000-000000000103',TRUE,UTC_TIMESTAMP(6)-INTERVAL 1 HOUR,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);

    INSERT INTO report_templates (id,owner_id,name,definition_key,format,filters_json,created_at,updated_at,version) VALUES
    ('86100000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','Mesečni promet','revenue','CSV',CONCAT(UTC_TIMESTAMP(6)-INTERVAL 30 DAY,'|',UTC_TIMESTAMP(6)),UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0),
    ('86100000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000001','Opterećenje zaposlenih','workload','XLSX',CONCAT(UTC_TIMESTAMP(6)-INTERVAL 14 DAY,'|',UTC_TIMESTAMP(6)),UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);
    INSERT INTO report_schedules (id,owner_id,definition_key,format,filters_json,timezone,local_time,day_of_week,active,next_run_at,last_run_at,created_at,updated_at,version) VALUES
    ('86000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001','revenue','CSV',CONCAT(UTC_TIMESTAMP(6)-INTERVAL 7 DAY,'|',UTC_TIMESTAMP(6)),'Europe/Belgrade','08:00:00',1,TRUE,UTC_TIMESTAMP(6)+INTERVAL 7 DAY,NULL,UTC_TIMESTAMP(6),UTC_TIMESTAMP(6),0);

    INSERT INTO security_events (id,user_id,session_id,event_type,device_label,ip_hash,created_at,updated_at,version) VALUES
    ('62000000-0000-0000-0000-000000000001','10000000-0000-0000-0000-000000000001',NULL,'LOGIN_SUCCESS','Chrome on Windows',REPEAT('a',64),UTC_TIMESTAMP(6)-INTERVAL 2 DAY,UTC_TIMESTAMP(6)-INTERVAL 2 DAY,0),
    ('62000000-0000-0000-0000-000000000002','10000000-0000-0000-0000-000000000002',NULL,'LOGIN_SUCCESS','Firefox on Linux',REPEAT('b',64),UTC_TIMESTAMP(6)-INTERVAL 1 DAY,UTC_TIMESTAMP(6)-INTERVAL 1 DAY,0);

    -- Executable integrity assertions. Any failure rolls the whole transaction back.
    IF (SELECT COUNT(*) FROM reservations WHERE (id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208'
      AND RIGHT(id,12) REGEXP '^[0-9]{12}$') OR id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004') <> v_sequence+3 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seed validation failed: generated reservation count mismatch';
    END IF;
    IF EXISTS (SELECT 1 FROM reservations r JOIN catalog_items c ON c.id=r.service_id WHERE (r.id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208' AND RIGHT(r.id,12) REGEXP '^[0-9]{12}$' OR r.id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004') AND TIMESTAMPDIFF(MINUTE,r.start_time,r.end_time)<>c.duration_minutes) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seed validation failed: reservation duration mismatch';
    END IF;
    IF EXISTS (SELECT 1 FROM reservations a JOIN reservations b ON a.employee_id=b.employee_id AND a.id<b.id AND a.start_time<b.end_time AND a.end_time>b.start_time
               WHERE (a.id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208' AND RIGHT(a.id,12) REGEXP '^[0-9]{12}$' OR a.id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004') AND (b.id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208' AND RIGHT(b.id,12) REGEXP '^[0-9]{12}$' OR b.id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004') AND a.status NOT IN ('CANCELLED','REJECTED') AND b.status NOT IN ('CANCELLED','REJECTED')) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seed validation failed: blocking reservations overlap';
    END IF;
    IF EXISTS (SELECT 1 FROM orders o LEFT JOIN (SELECT order_id,SUM(line_total) total FROM order_items GROUP BY order_id) i ON i.order_id=o.id
               WHERE o.id BETWEEN '50000000-0000-0000-0000-000000000001' AND '50000000-0000-0000-0000-000000000120'
      AND RIGHT(o.id,12) REGEXP '^[0-9]{12}$' AND o.total_price<>COALESCE(i.total,0)) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seed validation failed: order total mismatch';
    END IF;
    IF EXISTS (SELECT 1 FROM reservations r JOIN users c ON c.id=r.customer_id LEFT JOIN users e ON e.id=r.employee_id JOIN catalog_items s ON s.id=r.service_id
               WHERE (r.id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208' AND RIGHT(r.id,12) REGEXP '^[0-9]{12}$' OR r.id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004') AND (c.role<>'CUSTOMER' OR e.role<>'EMPLOYEE' OR s.type<>'SERVICE')) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Seed validation failed: reservation role/type mismatch';
    END IF;

    COMMIT;
    DO RELEASE_LOCK(v_lock_name);
END$$

CALL seed_gmanager_playground()$$
DROP PROCEDURE seed_gmanager_playground$$
DELIMITER ;

SELECT role,COUNT(*) AS users FROM users
WHERE id BETWEEN '10000000-0000-0000-0000-000000000001' AND '10000000-0000-0000-0000-000000000007'
   OR (id BETWEEN '10000000-0000-0000-0000-000000000101' AND '10000000-0000-0000-0000-000000000136'
       AND RIGHT(id,12) REGEXP '^[0-9]{12}$')
GROUP BY role ORDER BY role;
SELECT type,active,COUNT(*) AS catalog_items FROM catalog_items
WHERE id BETWEEN '20000000-0000-0000-0000-000000000001' AND '20000000-0000-0000-0000-000000000006'
   OR id BETWEEN '20000000-0000-0000-0000-000000000101' AND '20000000-0000-0000-0000-000000000108'
GROUP BY type,active ORDER BY type,active;
SELECT status,COUNT(*) AS reservations FROM reservations
WHERE (id BETWEEN '40000000-0000-0000-0000-000000000001' AND '40000000-0000-0000-0000-000000000208'
       AND RIGHT(id,12) REGEXP '^[0-9]{12}$')
   OR id BETWEEN '40000000-0000-0000-0001-000000000001' AND '40000000-0000-0000-0001-000000000004'
GROUP BY status ORDER BY status;
SELECT status,COUNT(*) AS orders FROM orders
WHERE id BETWEEN '50000000-0000-0000-0000-000000000001' AND '50000000-0000-0000-0000-000000000120'
  AND RIGHT(id,12) REGEXP '^[0-9]{12}$'
GROUP BY status ORDER BY status;
