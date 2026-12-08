CREATE TABLE station_administrative_access (
    id CHAR(36) NOT NULL PRIMARY KEY,
    station_id CHAR(36) NOT NULL,
    administrator_id CHAR(36) NOT NULL,
    granted_by CHAR(36) NOT NULL,
    reason VARCHAR(500) NOT NULL,
    status VARCHAR(12) NOT NULL CHECK (status IN ('ASSIGNED','ACTIVE','LOCKING','ENDED')),
    granted_at TIMESTAMP(6) NOT NULL,
    expires_at TIMESTAMP(6) NOT NULL,
    logged_in_at TIMESTAMP(6) NULL,
    ended_at TIMESTAMP(6) NULL,
    runtime_id CHAR(36) NULL,
    identity_id CHAR(36) NULL,
    lease_until TIMESTAMP(6) NULL,
    lock_lease_id CHAR(36) NULL,
    lock_sequence BIGINT NULL,
    CONSTRAINT fk_admin_access_station FOREIGN KEY (station_id) REFERENCES physical_resources(id),
    CONSTRAINT fk_admin_access_user FOREIGN KEY (administrator_id) REFERENCES users(id),
    CONSTRAINT fk_admin_access_grantor FOREIGN KEY (granted_by) REFERENCES users(id)
);
CREATE INDEX idx_admin_access_current ON station_administrative_access (station_id, status);
CREATE INDEX idx_admin_access_expiry ON station_administrative_access (status, expires_at, lease_until);

CREATE TABLE station_administrative_action (
    request_id CHAR(36) NOT NULL PRIMARY KEY,
    access_id CHAR(36) NOT NULL,
    action VARCHAR(24) NOT NULL,
    CONSTRAINT fk_admin_action_access FOREIGN KEY (access_id) REFERENCES station_administrative_access(id)
);

ALTER TABLE station_heartbeats ADD COLUMN administrative_runtime_id CHAR(36) NULL;
ALTER TABLE station_commands MODIFY COLUMN session_id CHAR(36) NULL;
ALTER TABLE station_commands ADD COLUMN administrative_access_id CHAR(36) NULL;
ALTER TABLE station_commands ADD CONSTRAINT fk_command_admin_access
    FOREIGN KEY (administrative_access_id) REFERENCES station_administrative_access(id);
ALTER TABLE station_commands DROP CONSTRAINT chk_station_command_type;
ALTER TABLE station_commands ADD CONSTRAINT chk_station_command_type CHECK (
    (command_type IN ('SESSION_STARTED','SESSION_EXTENDED','SESSION_TERMINATED','FORCE_LOCK')
        AND session_id IS NOT NULL AND administrative_access_id IS NULL)
    OR (command_type IN ('ADMIN_ACCESS_GRANTED','ADMIN_ACCESS_STARTED','ADMIN_ACCESS_LOCK')
        AND session_id IS NULL AND administrative_access_id IS NOT NULL)
);
