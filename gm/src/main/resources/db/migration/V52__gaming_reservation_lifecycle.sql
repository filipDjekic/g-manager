ALTER TABLE reservations MODIFY COLUMN employee_id CHAR(36) NULL;
ALTER TABLE waitlist_entries MODIFY COLUMN employee_id CHAR(36) NULL;
ALTER TABLE waitlist_offers MODIFY COLUMN employee_id CHAR(36) NULL;
ALTER TABLE audit_events MODIFY COLUMN actor_id CHAR(36) NULL;
ALTER TABLE audit_events MODIFY COLUMN actor_role VARCHAR(20) NULL;
ALTER TABLE gaming_station_assignments ADD COLUMN requested_minutes INT NULL;
ALTER TABLE gaming_financial_operations ADD COLUMN assignment_id CHAR(36) NULL;
ALTER TABLE gaming_financial_operations ADD CONSTRAINT fk_fin_assignment
    FOREIGN KEY (assignment_id) REFERENCES gaming_station_assignments(id);
CREATE INDEX idx_fin_assignment ON gaming_financial_operations (assignment_id);
CREATE INDEX idx_assignment_reservation_status ON gaming_station_assignments (reservation_id, status, expires_at);

-- Existing confirmed reservations linked to a live time-balance session already started playing.
UPDATE reservations r
SET status='REALIZED', version=version+1, updated_at=CURRENT_TIMESTAMP(6)
WHERE r.status='CONFIRMED' AND EXISTS (
    SELECT 1 FROM gaming_sessions s WHERE s.reservation_id=r.id
        AND s.billing_mode='TIME_BALANCE' AND s.status='ACTIVE'
);

-- A previously completed time-balance visit must never become a no-show after rollout.
UPDATE reservations r
SET status='COMPLETED', version=version+1, updated_at=CURRENT_TIMESTAMP(6)
WHERE r.status='CONFIRMED' AND EXISTS (
    SELECT 1 FROM gaming_sessions s WHERE s.reservation_id=r.id
        AND s.billing_mode='TIME_BALANCE' AND s.ended_at IS NOT NULL
);
