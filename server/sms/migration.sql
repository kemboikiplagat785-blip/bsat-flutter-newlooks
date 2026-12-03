-- BSAT bulk SMS tables. Run in phpMyAdmin on the api.bsat.co.ke database, AFTER server/mpesa/migration.sql.
-- Safe to run again.

-- Top-ups are M-Pesa payments with purpose = 'sms'; `tokens` holds the SMS units bought.
ALTER TABLE mpesa_payments
  MODIFY purpose ENUM('subscription', 'shop', 'tokens', 'sms') NOT NULL;

-- Each agent's SMS balance (1 unit = 1 SMS part to 1 number).
CREATE TABLE IF NOT EXISTS sms_wallets (
  user_id INT PRIMARY KEY,
  balance INT NOT NULL DEFAULT 0,
  sender_id VARCHAR(11) NULL,             -- the agent's own approved Sender ID; NULL = AT_SENDER_ID
  suspended TINYINT(1) NOT NULL DEFAULT 0,
  daily_limit INT NULL,                   -- units per Kenyan day; NULL = SMS_DAILY_LIMIT
  updated_at_millis BIGINT NOT NULL,
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- Every change to a balance. SUM(units) per user = sms_wallets.balance.
CREATE TABLE IF NOT EXISTS sms_ledger (
  id INT AUTO_INCREMENT PRIMARY KEY,
  user_id INT NOT NULL,
  units INT NOT NULL,                     -- + top-up / refund / admin, - send
  kind ENUM('topup', 'send', 'refund', 'admin') NOT NULL,
  payment_id INT NULL,                    -- mpesa_payments.id of a top-up (unique: credited once)
  campaign_id INT NULL,
  note VARCHAR(255) NULL,
  created_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_payment (payment_id),
  INDEX idx_user (user_id, id)
);

-- One message sent to many numbers.
CREATE TABLE IF NOT EXISTS sms_campaigns (
  id INT AUTO_INCREMENT PRIMARY KEY,
  public_id CHAR(36) NOT NULL,
  user_id INT NOT NULL,
  client_ref VARCHAR(64) NULL,            -- from the app, so a retried send goes out once
  sender_id VARCHAR(11) NULL,
  message TEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL, -- utf8mb4: emoji
  encoding ENUM('gsm7', 'unicode') NOT NULL,
  parts INT NOT NULL,                     -- SMS per recipient
  recipient_count INT NOT NULL,
  units_charged INT NOT NULL,
  units_refunded INT NOT NULL DEFAULT 0,
  status ENUM('queued', 'sending', 'done', 'cancelled') NOT NULL DEFAULT 'queued',
  created_at_millis BIGINT NOT NULL,
  updated_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_public_id (public_id),
  UNIQUE KEY uniq_client_ref (user_id, client_ref),
  INDEX idx_status (status),
  INDEX idx_user_created (user_id, created_at_millis),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- Emoji need utf8mb4 even when the database default is latin1/utf8 (common on cPanel).
ALTER TABLE sms_campaigns
  MODIFY message TEXT CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci NOT NULL;

CREATE TABLE IF NOT EXISTS sms_recipients (
  id BIGINT AUTO_INCREMENT PRIMARY KEY,
  campaign_id INT NOT NULL,
  phone VARCHAR(15) NOT NULL,             -- 2547XXXXXXXX / 2541XXXXXXXX
  -- queued -> sending -> sent -> delivered | failed
  -- rejected = AT refused it (refunded); cancelled = agent stopped it (refunded);
  -- unknown = no answer from AT (not refunded: it may have gone out)
  status ENUM('queued', 'sending', 'sent', 'delivered', 'failed', 'rejected', 'cancelled', 'unknown') NOT NULL,
  batch_id CHAR(36) NULL,
  message_id VARCHAR(64) NULL,            -- AT messageId, matches delivery reports
  at_status_code INT NULL,
  dlr_status VARCHAR(30) NULL,
  failure_reason VARCHAR(100) NULL,
  cost_kes DECIMAL(10, 4) NULL,           -- what AT charged BSAT
  refunded TINYINT(1) NOT NULL DEFAULT 0,
  updated_at_millis BIGINT NOT NULL,
  INDEX idx_campaign_status (campaign_id, status),
  INDEX idx_batch (batch_id),
  INDEX idx_message (message_id),
  INDEX idx_status_updated (status, updated_at_millis),
  FOREIGN KEY (campaign_id) REFERENCES sms_campaigns(id) ON DELETE CASCADE
);

-- Numbers that must not be texted. user_id 0 = nobody may text it (opted out with the network).
CREATE TABLE IF NOT EXISTS sms_optouts (
  id INT AUTO_INCREMENT PRIMARY KEY,
  user_id INT NOT NULL,
  phone VARCHAR(15) NOT NULL,
  source ENUM('agent', 'provider') NOT NULL,
  created_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_user_phone (user_id, phone)
);
