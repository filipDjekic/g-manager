ALTER TABLE notifications MODIFY COLUMN body LONGTEXT NOT NULL;

UPDATE notification_templates
SET title_template = 'Nova rezervacija', body_template = '{{details}}',
    updated_at = CURRENT_TIMESTAMP(6), version = version + 1
WHERE type = 'RESERVATION_CREATED' AND locale = 'sr';

UPDATE notification_templates
SET title_template = 'Nova narudžbina', body_template = '{{details}}',
    updated_at = CURRENT_TIMESTAMP(6), version = version + 1
WHERE type = 'ORDER_CREATED' AND locale = 'sr';
