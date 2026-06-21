-- +micrate Up
-- SQL in section 'Up' is executed when this migration is applied

ALTER TABLE organizations ADD COLUMN stripe_customer_id TEXT;

-- +micrate Down
-- SQL in section 'Down' is executed when this migration is rolled back
ALTER TABLE organizations DROP COLUMN stripe_customer_id;
