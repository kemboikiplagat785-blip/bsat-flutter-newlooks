-- BSAT M-Pesa (Daraja) tables. Run once in phpMyAdmin on the api.bsat.co.ke database.

-- Every STK push: BSAT subscriptions and shop (bingwa.bsat.co.ke) sales.
CREATE TABLE IF NOT EXISTS mpesa_payments (
  id INT AUTO_INCREMENT PRIMARY KEY,
  public_id CHAR(36) NOT NULL,
  purpose ENUM('subscription', 'shop') NOT NULL,
  user_id INT NOT NULL,                   -- subscription: the paying account; shop: the agent
  plan_id INT NULL,                       -- subscription plan (server/mpesa/plans.js)
  tier VARCHAR(50) NULL,
  days INT NULL,
  offer_id INT NULL,                      -- shop: online_offers.id
  offer_snapshot JSON NULL,               -- shop: offer as it was when bought
  amount INT NOT NULL,
  payer_phone VARCHAR(15) NOT NULL,       -- 2547XXXXXXXX that got the PIN prompt
  recipient_phone VARCHAR(15) NULL,       -- shop: number that receives the bundle
  merchant_request_id VARCHAR(64) NULL,
  checkout_request_id VARCHAR(64) NULL,
  status ENUM('pending', 'paid', 'cancelled', 'failed') NOT NULL DEFAULT 'pending',
  result_code INT NULL,
  result_desc VARCHAR(255) NULL,
  mpesa_receipt VARCHAR(32) NULL,
  claimed_at_millis BIGINT NULL,          -- subscription applied in app / shop order delivered
  claim_note VARCHAR(255) NULL,
  last_query_at_millis BIGINT NULL,
  created_at_millis BIGINT NOT NULL,
  updated_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_public_id (public_id),
  UNIQUE KEY uniq_checkout (checkout_request_id),
  INDEX idx_user_purpose_status (user_id, purpose, status),
  INDEX idx_payer_created (payer_phone, created_at_millis),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- Each agent's own Till + Daraja keys for their shop. Secrets are AES-256-GCM encrypted.
CREATE TABLE IF NOT EXISTS agent_mpesa_config (
  user_id INT PRIMARY KEY,
  till_number VARCHAR(20) NOT NULL,       -- PartyB: where customers' money lands
  store_number VARCHAR(20) NOT NULL,      -- BusinessShortCode: the Till's store / head office number
  consumer_key_enc TEXT NOT NULL,
  consumer_secret_enc TEXT NOT NULL,
  passkey_enc TEXT NOT NULL,
  enabled TINYINT(1) NOT NULL DEFAULT 1,
  updated_at_millis BIGINT NOT NULL,
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------------
-- v2: shop payment modes. Safe to run again (MariaDB IF NOT EXISTS).
--   mode 'bsat' : customers pay BSAT's Till; BSAT pays the agent to payout_phone.
--   mode 'own'  : customers pay the agent's own Till with their own Daraja keys.
ALTER TABLE agent_mpesa_config
  ADD COLUMN IF NOT EXISTS mode ENUM('bsat', 'own') NOT NULL DEFAULT 'own' AFTER user_id,
  ADD COLUMN IF NOT EXISTS payout_phone VARCHAR(15) NULL AFTER mode,
  MODIFY till_number VARCHAR(20) NULL,
  MODIFY store_number VARCHAR(20) NULL,
  MODIFY consumer_key_enc TEXT NULL,
  MODIFY consumer_secret_enc TEXT NULL,
  MODIFY passkey_enc TEXT NULL;

-- Which Till received a shop payment ('bsat' rows are what BSAT owes the agent).
ALTER TABLE mpesa_payments
  ADD COLUMN IF NOT EXISTS collected_by ENUM('bsat', 'agent') NULL AFTER purpose;
UPDATE mpesa_payments SET collected_by = 'agent' WHERE purpose = 'shop' AND collected_by IS NULL;

-- ---------------------------------------------------------------------------
-- v3: token packs (offline/online requests) are paid with M-Pesa too.
ALTER TABLE mpesa_payments
  -- 'sms' = bulk SMS top-up (server/sms); listed here too so re-running this file keeps those rows.
  MODIFY purpose ENUM('subscription', 'shop', 'tokens', 'sms') NOT NULL,
  ADD COLUMN IF NOT EXISTS tokens INT NULL AFTER days;  -- tokens: how many were bought

-- ---------------------------------------------------------------------------
-- v4: automatic earnings split (earnings.js). One row per closed week/month.
CREATE TABLE IF NOT EXISTS earnings_periods (
  id INT AUTO_INCREMENT PRIMARY KEY,
  period_key VARCHAR(20) NOT NULL,        -- month:2026-11-01 / week:2026-11-16 (Kenyan dates)
  period ENUM('week', 'month') NOT NULL,
  period_start BIGINT NOT NULL,           -- UTC millis, inclusive
  period_end BIGINT NOT NULL,             -- UTC millis, exclusive
  income_total INT NOT NULL,              -- paid subscriptions + token packs in the period
  income_payments INT NOT NULL,
  carry_in INT NOT NULL DEFAULT 0,        -- carried from the previous period (too small to pay)
  kept INT NOT NULL DEFAULT 0,            -- EARNINGS_KEEP_PERCENT kept back
  split_total INT NOT NULL,               -- what was split between the people
  carry_out INT NOT NULL DEFAULT 0,       -- carried to the next period
  split_rule VARCHAR(255) NOT NULL,       -- phone:share,... as configured then
  status ENUM('dry_run', 'carried', 'paying', 'done') NOT NULL,
  created_at_millis BIGINT NOT NULL,
  updated_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_period_key (period_key)
);

-- One B2C payment per person per period.
CREATE TABLE IF NOT EXISTS earnings_payouts (
  id INT AUTO_INCREMENT PRIMARY KEY,
  period_id INT NOT NULL,
  name VARCHAR(50) NOT NULL,
  phone VARCHAR(15) NOT NULL,
  share INT NOT NULL,
  amount INT NOT NULL,
  -- pending -> sending -> sent -> paid | failed; unknown = accepted but no result (check by hand)
  status ENUM('dry_run', 'pending', 'sending', 'sent', 'paid', 'failed', 'unknown') NOT NULL,
  attempts INT NOT NULL DEFAULT 0,
  originator_conversation_id VARCHAR(64) NOT NULL,
  conversation_id VARCHAR(64) NULL,
  result_code INT NULL,
  result_desc VARCHAR(255) NULL,
  mpesa_receipt VARCHAR(32) NULL,
  receiver_name VARCHAR(100) NULL,
  sent_at_millis BIGINT NULL,
  created_at_millis BIGINT NOT NULL,
  updated_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_period_phone (period_id, phone),
  UNIQUE KEY uniq_originator (originator_conversation_id),
  INDEX idx_status (status),
  FOREIGN KEY (period_id) REFERENCES earnings_periods(id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------------
-- v5: shop delivery results. The agent's phone claims an order when its M-Pesa
-- SMS arrives (so "Buy for another number" goes to the right number) and reports
-- how the purchase went; the shop page shows it to the customer.
ALTER TABLE mpesa_payments
  ADD COLUMN IF NOT EXISTS delivery_status ENUM('processing', 'delivered', 'failed') NULL AFTER claim_note,
  ADD COLUMN IF NOT EXISTS delivery_message VARCHAR(255) NULL AFTER delivery_status,
  ADD COLUMN IF NOT EXISTS delivery_at_millis BIGINT NULL AFTER delivery_message;

-- ---------------------------------------------------------------------------
-- v6: the shop page shows the agent's customer care number. Customers who do
-- not get their bundle call the agent directly (no reversals from the page).
-- Empty care_phone = use the phone number the agent signed up with.
CREATE TABLE IF NOT EXISTS shop_profile (
  user_id INT PRIMARY KEY,
  care_phone VARCHAR(15) NULL,            -- 2547XXXXXXXX / 2541XXXXXXXX
  updated_at_millis BIGINT NOT NULL,
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------------
-- v7: a subscription or token pack paid for ANOTHER phone (one of the payer's
-- Online- or LAN-paired phones). Only that phone applies it; the payer's own
-- phones never do. NULL = for the payer's account, as before.
ALTER TABLE mpesa_payments
  ADD COLUMN IF NOT EXISTS for_device_id INT NULL AFTER user_id,     -- devices.id
  ADD COLUMN IF NOT EXISTS for_user_id INT NULL AFTER for_device_id, -- that phone's account
  ADD INDEX IF NOT EXISTS idx_for_user_status (for_user_id, status);

-- ---------------------------------------------------------------------------
-- v8: daily Till report (daily_report.js). One row per Kenyan day e-mailed.
CREATE TABLE IF NOT EXISTS daily_reports (
  report_date DATE PRIMARY KEY,            -- the Kenyan day reported (00:00-23:59)
  status ENUM('sending', 'sent', 'failed') NOT NULL,
  attempts INT NOT NULL DEFAULT 0,
  claim_id CHAR(36) NOT NULL,              -- the server process sending it
  income_total INT NULL,                   -- plans + token packs
  till_total INT NULL,                     -- plus shop sales collected for agents
  error VARCHAR(255) NULL,
  sent_at_millis BIGINT NULL,
  updated_at_millis BIGINT NOT NULL
);

-- ---------------------------------------------------------------------------
-- v9: moving a subscription to a new phone (transfer.js). Each phone reports the
-- plans and tokens it holds; a phone of the same account can take them over.
CREATE TABLE IF NOT EXISTS subscription_transfers (
  id INT AUTO_INCREMENT PRIMARY KEY,
  public_id CHAR(36) NOT NULL,
  user_id INT NOT NULL,
  from_device_id INT NOT NULL,             -- devices.id of the old phone
  to_device_id INT NOT NULL,               -- devices.id of the new phone
  plans JSON NOT NULL,                     -- [{tier, planId, till}] moved
  tokens INT NOT NULL DEFAULT 0,           -- tokens moved
  created_at_millis BIGINT NOT NULL,
  applied_at_millis BIGINT NULL,           -- the new phone applied it
  source_cleared_at_millis BIGINT NULL,    -- the old phone removed its copy
  UNIQUE KEY uniq_public_id (public_id),
  INDEX idx_user_created (user_id, created_at_millis),
  INDEX idx_to_applied (to_device_id, applied_at_millis),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS device_entitlements (
  device_id INT PRIMARY KEY,               -- devices.id
  user_id INT NOT NULL,
  plans JSON NOT NULL,                     -- [{tier, planId, till}] as last reported
  tokens INT NOT NULL DEFAULT 0,
  reported_at_millis BIGINT NOT NULL,
  moved_out_transfer_id INT NULL,          -- moved away; set until the phone clears its copy
  INDEX idx_user (user_id),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
  FOREIGN KEY (moved_out_transfer_id) REFERENCES subscription_transfers(id) ON DELETE SET NULL
);
