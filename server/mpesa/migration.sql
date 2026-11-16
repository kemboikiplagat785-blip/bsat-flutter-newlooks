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
  MODIFY purpose ENUM('subscription', 'shop', 'tokens') NOT NULL,
  ADD COLUMN IF NOT EXISTS tokens INT NULL AFTER days;  -- tokens: how many were bought
