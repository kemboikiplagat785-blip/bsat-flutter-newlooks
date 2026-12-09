// Alerts: every 2 minutes the server checks for trouble and pushes a notification to the
// admins' own BSAT phones (phones registered under an email in ADMIN_EMAILS).
// Every alert is also saved in admin_alerts and shown in the admin app (bell icon).
'use strict';

const DAY = 24 * 60 * 60 * 1000;
const CHECK_EVERY = 2 * 60 * 1000;

const DEFAULTS = {
  enabled: true,
  stockMin: 1000,         // KSh of airtime stock
  waitMinutes: 10,        // an airtime order paid but not delivered this long
  logMb: 500,             // a log file this big
  diskMinMb: 1024,        // free disk below this
  failedPayments: true,   // BSAT payments that failed (not cancelled by the payer)
};

module.exports = ({ db, airtimeDb, adminEmails, push, logs, APP_ROOT, fs }) => {
  let ready = null;
  function ensureTables() {
    if (!ready) {
      ready = (async () => {
        await db.query(`CREATE TABLE IF NOT EXISTS admin_alerts (
          id INT AUTO_INCREMENT PRIMARY KEY,
          kind VARCHAR(32) NOT NULL,
          alert_key VARCHAR(191) NOT NULL,
          title VARCHAR(191) NOT NULL,
          body TEXT NULL,
          pushed INT NOT NULL DEFAULT 0,
          created_at_millis BIGINT NOT NULL,
          INDEX idx_key_created (alert_key, created_at_millis),
          INDEX idx_created (created_at_millis)
        )`);
        await db.query(`CREATE TABLE IF NOT EXISTS admin_settings (
          k VARCHAR(64) PRIMARY KEY,
          v TEXT NOT NULL
        )`);
      })().catch((e) => { ready = null; throw e; });
    }
    return ready;
  }

  async function getSetting(k, def) {
    const [rows] = await db.query('SELECT v FROM admin_settings WHERE k = ?', [k]);
    if (!rows.length) return def;
    try { return JSON.parse(rows[0].v); } catch (e) { return def; }
  }
  const setSetting = (k, v) => db.query(
    'INSERT INTO admin_settings (k, v) VALUES (?, ?) ON DUPLICATE KEY UPDATE v = VALUES(v)', [k, JSON.stringify(v)]);

  async function settings() {
    return { ...DEFAULTS, ...(await getSetting('alerts', {})) };
  }

  async function adminTokens() {
    const emails = adminEmails();
    if (!emails.length) return [];
    const [rows] = await db.query(
      `SELECT DISTINCT d.fcm_token FROM devices d JOIN users u ON u.id = d.user_id
       WHERE LOWER(u.email) IN (?) AND d.fcm_token IS NOT NULL AND d.fcm_token <> ''`, [emails]);
    return rows.map((r) => r.fcm_token);
  }

  /** Saves and pushes an alert, unless one with the same key went out less than [cooldownMs] ago. */
  async function raise(kind, key, title, body, cooldownMs) {
    if (cooldownMs) {
      const [last] = await db.query(
        'SELECT id FROM admin_alerts WHERE alert_key = ? AND created_at_millis > ? LIMIT 1', [key, Date.now() - cooldownMs]);
      if (last.length) return false;
    }
    let pushed = 0;
    for (const token of await adminTokens()) {
      if (await push(token, { type: 'admin_alert', kind }, { title, body: String(body || '').slice(0, 500) })) pushed++;
    }
    await db.query('INSERT INTO admin_alerts (kind, alert_key, title, body, pushed, created_at_millis) VALUES (?, ?, ?, ?, ?, ?)',
      [kind, key.slice(0, 191), title.slice(0, 191), body || null, pushed, Date.now()]);
    return true;
  }

  const kes = (v) => `KSh ${Number(v || 0).toLocaleString('en-KE')}`;

  async function check() {
    await ensureTables();
    const s = await settings();
    if (!s.enabled) return;
    const now = Date.now();

    // Airtime stock and orders waiting.
    if (airtimeDb) {
      try {
        const [st] = await airtimeDb.query('SELECT stock_balance FROM airtime_settings WHERE id = 1');
        const stock = st[0] ? Number(st[0].stock_balance) : null;
        if (stock != null && stock < s.stockMin) {
          await raise('stock', 'stock', `Airtime stock low: ${kes(stock)}`, `Below ${kes(s.stockMin)}. Top up the airtime stock.`, 6 * 60 * 60 * 1000);
        }
        const [waiting] = await airtimeDb.query(
          `SELECT id, airtime_amount, recipient_phone, status, created_at_millis FROM airtime_orders
           WHERE status IN ('paid','sending','delivery_failed') AND created_at_millis < ? ORDER BY id`,
          [now - s.waitMinutes * 60 * 1000]);
        if (waiting.length) {
          const lastId = Number(await getSetting('alerts.waitLastId', 0));
          const maxId = Math.max(...waiting.map((o) => Number(o.id)));
          const isNew = maxId > lastId;
          const body = waiting.slice(0, 5).map((o) => `${kes(o.airtime_amount)} → ${o.recipient_phone} (${o.status}, ${Math.round((now - Number(o.created_at_millis)) / 60000)} min)`).join('\n');
          const title = `${waiting.length} airtime order${waiting.length === 1 ? '' : 's'} waiting over ${s.waitMinutes} min`;
          // New ones at once; the same ones again every hour while they still wait.
          if (await raise('waiting', isNew ? `waiting:${maxId}` : 'waiting', title, body, isNew ? 0 : 60 * 60 * 1000)) {
            await setSetting('alerts.waitLastId', maxId);
          }
        }
      } catch (e) {
        console.error('[alerts] airtime:', e.message);
      }
    }

    // Logs and disk.
    try {
      for (const l of logs.list(APP_ROOT)) {
        if (l.diskBytes > s.logMb * 1024 * 1024) {
          await raise('log', `log:${l.key}`, `Big log: ${l.key} ${(l.diskBytes / 1048576).toFixed(0)} MB`, 'Open Server in the admin app and clear it.', 6 * 60 * 60 * 1000);
        }
      }
      if (fs.statfsSync) {
        const st = fs.statfsSync(APP_ROOT);
        const free = st.bavail * st.bsize;
        if (free < s.diskMinMb * 1024 * 1024) {
          await raise('disk', 'disk', `Server disk almost full: ${(free / 1048576).toFixed(0)} MB free`, 'Clear logs or old files.', 6 * 60 * 60 * 1000);
        }
      }
    } catch (e) { /* cPanel may hide disk figures */ }

    // Failed BSAT payments since the last check.
    if (s.failedPayments) {
      try {
        const since = Number(await getSetting('alerts.failedSince', now - CHECK_EVERY));
        const [failed] = await db.query(
          `SELECT p.amount, p.purpose, p.payer_phone, p.result_desc, p.updated_at_millis, u.email FROM mpesa_payments p
           LEFT JOIN users u ON u.id = p.user_id WHERE p.status = 'failed' AND p.updated_at_millis > ? ORDER BY p.id LIMIT 20`, [since]);
        await setSetting('alerts.failedSince', failed.length ? Math.max(...failed.map((f) => Number(f.updated_at_millis))) : Math.max(since, now - DAY));
        if (failed.length) {
          await raise('payment', `payment:${now}`, `${failed.length} payment${failed.length === 1 ? '' : 's'} failed`,
            failed.slice(0, 5).map((f) => `${kes(f.amount)} ${f.purpose} · ${f.email || f.payer_phone} · ${f.result_desc || ''}`).join('\n'), 0);
        }
      } catch (e) {
        console.error('[alerts] payments:', e.message);
      }
    }
  }

  let running = false;
  const tick = () => {
    if (running) return;
    running = true;
    check().catch((e) => console.error('[alerts]', e.message)).finally(() => { running = false; });
  };

  return {
    start() {
      setTimeout(tick, 60 * 1000);
      setInterval(tick, CHECK_EVERY).unref();
    },
    async list(page) {
      await ensureTables();
      const [rows] = await db.query('SELECT * FROM admin_alerts ORDER BY id DESC LIMIT 100 OFFSET ?', [page * 100]);
      return { alerts: rows, settings: await settings(), phones: (await adminTokens()).length };
    },
    async saveSettings(body) {
      await ensureTables();
      const cur = await settings();
      const num = (v, d, min, max) => { const x = Number(v); return Number.isFinite(x) ? Math.min(max, Math.max(min, Math.round(x))) : d; };
      const next = {
        enabled: body.enabled != null ? !!body.enabled : cur.enabled,
        stockMin: num(body.stockMin, cur.stockMin, 0, 10000000),
        waitMinutes: num(body.waitMinutes, cur.waitMinutes, 1, 1440),
        logMb: num(body.logMb, cur.logMb, 10, 100000),
        diskMinMb: num(body.diskMinMb, cur.diskMinMb, 0, 1000000),
        failedPayments: body.failedPayments != null ? !!body.failedPayments : cur.failedPayments,
      };
      await setSetting('alerts', next);
      return next;
    },
    /** Runs the checks now; returns how many new alerts went out. */
    async checkNow() {
      await ensureTables();
      const [[before]] = await db.query('SELECT COUNT(*) AS c FROM admin_alerts');
      await check();
      const [[after]] = await db.query('SELECT COUNT(*) AS c FROM admin_alerts');
      return Number(after?.c || 0) - Number(before?.c || 0);
    },
    async test() {
      await ensureTables();
      await raise('test', `test:${Date.now()}`, 'Test alert from BSAT Admin', 'If you see this, alerts reach this phone.', 0);
      return (await adminTokens()).length;
    },
  };
};
