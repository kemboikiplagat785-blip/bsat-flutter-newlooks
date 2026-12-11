-- BSAT online customer rewards. Run in phpMyAdmin on the api.bsat.co.ke database.
-- Safe to run again.

-- Each agent phone's rewards settings, as it last sent them. The shop page uses the newest
-- phone that has rewards on (an agent may have several phones; one with rewards off does not
-- switch the page off for the others).
CREATE TABLE IF NOT EXISTS reward_devices (
  user_id INT NOT NULL,
  device_name VARCHAR(120) NOT NULL,
  enabled TINYINT(1) NOT NULL DEFAULT 0,
  redeem_threshold INT NOT NULL DEFAULT 50,
  points_per_referral INT NOT NULL DEFAULT 10,
  points_per_purchase INT NOT NULL DEFAULT 1,
  min_referral_amount INT NOT NULL DEFAULT 0,
  offer_name VARCHAR(120) NULL,           -- the free bundle, as the agent named it
  updated_at_millis BIGINT NOT NULL,
  PRIMARY KEY (user_id, device_name),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- Each customer's balance and code, a copy of what the agent's phones hold. The phones are
-- the authority: they send changes, the page only reads them.
CREATE TABLE IF NOT EXISTS reward_customers (
  user_id INT NOT NULL,
  phone CHAR(12) NOT NULL,                -- 2547XXXXXXXX / 2541XXXXXXXX
  points INT NOT NULL DEFAULT 0,
  code VARCHAR(12) NULL,                  -- BS4821
  updated_at_millis BIGINT NOT NULL,
  PRIMARY KEY (user_id, phone),
  INDEX idx_code (user_id, code),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- What customers asked for on the shop page: a free bundle (redeem) or a friend's code.
-- One of the agent's phones claims it, does it, and reports the answer shown on the page.
CREATE TABLE IF NOT EXISTS reward_requests (
  id INT AUTO_INCREMENT PRIMARY KEY,
  public_id CHAR(36) NOT NULL,
  user_id INT NOT NULL,
  phone CHAR(12) NOT NULL,
  kind ENUM('redeem', 'code') NOT NULL,
  code VARCHAR(12) NULL,
  status ENUM('pending', 'claimed', 'done', 'failed') NOT NULL DEFAULT 'pending',
  claim_token CHAR(36) NULL,
  lease_until_millis BIGINT NULL,
  claims INT NOT NULL DEFAULT 0,
  message VARCHAR(500) NULL,
  created_at_millis BIGINT NOT NULL,
  updated_at_millis BIGINT NOT NULL,
  UNIQUE KEY uniq_public (public_id),
  INDEX idx_open (user_id, status),
  INDEX idx_phone (user_id, phone, kind, status),
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
