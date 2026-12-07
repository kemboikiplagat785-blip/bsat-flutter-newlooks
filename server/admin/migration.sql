-- BSAT Admin tables (BSAT database). The admin module also creates them by itself on first use.

CREATE TABLE IF NOT EXISTS admin_audit (
  id INT AUTO_INCREMENT PRIMARY KEY,
  admin_email VARCHAR(191) NOT NULL,
  action VARCHAR(64) NOT NULL,             -- login, gift, gift_cancel, free_on, free_off, push, broadcast, log_clear, restart, extend
  app VARCHAR(20) NOT NULL,                -- bsat, airtime, remoteclone, server, admin
  target VARCHAR(191) NULL,
  detail TEXT NULL,                        -- JSON
  ip VARCHAR(64) NULL,
  created_at_millis BIGINT NOT NULL,
  INDEX idx_created (created_at_millis)
);

-- Owners who do not pay: each of their phones gets plan_id for free, renewed before it ends.
CREATE TABLE IF NOT EXISTS admin_free_owners (
  user_id INT PRIMARY KEY,
  plan_id INT NOT NULL,                    -- server/mpesa/plans.js, a 30-day plan
  note VARCHAR(255) NULL,
  added_by VARCHAR(191) NOT NULL,
  created_at_millis BIGINT NOT NULL,
  FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);
