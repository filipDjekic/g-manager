ALTER TABLE orders ADD COLUMN station_id CHAR(36) NULL;
ALTER TABLE orders ADD COLUMN gaming_session_id CHAR(36) NULL;
ALTER TABLE orders ADD CONSTRAINT fk_order_station
    FOREIGN KEY (station_id) REFERENCES physical_resources(id) ON DELETE SET NULL;
ALTER TABLE orders ADD CONSTRAINT fk_order_gaming_session
    FOREIGN KEY (gaming_session_id) REFERENCES gaming_sessions(id) ON DELETE SET NULL;
