ALTER TABLE station_heartbeats
    ADD COLUMN windows_version VARCHAR(60) NULL,
    ADD COLUMN windows_edition VARCHAR(60) NULL,
    ADD COLUMN windows_architecture VARCHAR(20) NULL,
    ADD COLUMN windows_build INTEGER NULL,
    ADD COLUMN windows_revision INTEGER NULL,
    ADD COLUMN windows_provider VARCHAR(32) NULL,
    ADD COLUMN windows_verification VARCHAR(24) NULL,
    ADD COLUMN windows_recovery VARCHAR(24) NULL,
    ADD COLUMN windows_limitation VARCHAR(500) NULL;
