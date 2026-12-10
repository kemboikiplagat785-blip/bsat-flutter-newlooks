// BSAT Admin API: one place to watch and manage BSAT, BSAT Airtime and RemoteClone.
// Mounted in server.js as  app.use('/api/admin', require('./admin')(db));
// Setup and the list of endpoints: admin/README.md.
'use strict';

const express = require('express');
const crypto = require('crypto');
const fs = require('fs');
const os = require('os');
const path = require('path');
const jwt = require('jsonwebtoken');
const bcrypt = require('bcrypt');
const mysql = require('mysql2/promise');
const { SUBSCRIPTION_PLANS, TOKEN_PACKS } = require('../mpesa/plans');
const logs = require('./logs');

const DAY = 24 * 60 * 60 * 1000;
const ADMIN_TOKEN_HOURS = 12;
const FREE_RENEW_BEFORE = 3 * DAY; // a free owner's plan is topped up this long before it ends
const FREE_CHECK_EVERY = 60 * 60 * 1000;

module.exports = (db) => {
  const router = express.Router();
  const APP_ROOT = path.join(__dirname, '..');

  const adminEmails = () => String(process.env.ADMIN_EMAILS || '')
    .split(',').map((e) => e.trim().toLowerCase()).filter(Boolean);
  const isAdminEmail = (email) => adminEmails().includes(String(email || '').toLowerCase());
  // A separate secret: BSAT app tokens never expire, so they must never open the admin API.
  const SECRET = process.env.ADMIN_JWT_SECRET || '';
  const configured = SECRET.length >= 32 && adminEmails().length > 0;
  if (!configured) {
    console.error('[admin] Disabled: set ADMIN_EMAILS and ADMIN_JWT_SECRET (32+ characters) in .env');
  }

  // The other two apps' databases on the same MySQL server, reached with BSAT's database user.
  const pool = (name) => (name ? mysql.createPool({
    host: process.env.MYSQL_DEV_DB_HOST,
    user: process.env.MYSQL_DEV_DB_USER,
    password: process.env.MYSQL_DEV_DB_PASSWORD,
    database: name,
    connectionLimit: 3,
    dateStrings: true,
  }) : null);
  const airtimeDb = pool(process.env.ADMIN_AIRTIME_DB);
  const rcDb = pool(process.env.ADMIN_REMOTECLONE_DB);

  // ------------------------------------------------------------------ tables
  let ready = null;
  function ensureTables() {
    if (!ready) {
      ready = (async () => {
        await db.query(`CREATE TABLE IF NOT EXISTS admin_audit (
          id INT AUTO_INCREMENT PRIMARY KEY,
          admin_email VARCHAR(191) NOT NULL,
          action VARCHAR(64) NOT NULL,
          app VARCHAR(20) NOT NULL,
          target VARCHAR(191) NULL,
          detail TEXT NULL,
          ip VARCHAR(64) NULL,
          created_at_millis BIGINT NOT NULL,
          INDEX idx_created (created_at_millis)
        )`);
        await db.query(`CREATE TABLE IF NOT EXISTS admin_free_owners (
          user_id INT PRIMARY KEY,
          plan_id INT NOT NULL,
          note VARCHAR(255) NULL,
          added_by VARCHAR(191) NOT NULL,
          created_at_millis BIGINT NOT NULL,
          FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
        )`);
        // Filled by admin/versions.js (BSAT 4.2.67+).
        await db.query(`ALTER TABLE devices
          ADD COLUMN IF NOT EXISTS app_version VARCHAR(20) NULL,
          ADD COLUMN IF NOT EXISTS last_seen_millis BIGINT NULL`);
      })().catch((e) => { ready = null; throw e; });
    }
    return ready;
  }

  async function audit(req, action, app, target, detail) {
    try {
      await db.query(
        'INSERT INTO admin_audit (admin_email, action, app, target, detail, ip, created_at_millis) VALUES (?, ?, ?, ?, ?, ?, ?)',
        [req.admin.email, action, app, target == null ? null : String(target).slice(0, 191),
          detail == null ? null : JSON.stringify(detail), clientIp(req), Date.now()]
      );
    } catch (e) {
      console.error('[admin] audit failed:', e.message);
    }
  }

  const clientIp = (req) => String(req.headers['x-forwarded-for'] || req.socket.remoteAddress || '').split(',')[0].trim();
  const wrap = (fn) => (req, res) => fn(req, res).catch((e) => {
    console.error('[admin]', req.method, req.path, e.message);
    res.status(e.status || 500).json({ success: false, message: e.status ? e.message : 'Server error: ' + e.message });
  });
  const fail = (status, message) => Object.assign(new Error(message), { status });
  const int = (v, def) => { const n = parseInt(v, 10); return Number.isFinite(n) ? n : def; };

  // ------------------------------------------------------------------- login
  const attempts = new Map(); // ip -> [millis]
  router.post('/login', wrap(async (req, res) => {
    if (!configured) throw fail(503, 'Admin is not set up on the server (see admin/README.md)');
    const ip = clientIp(req);
    const now = Date.now();
    const recent = (attempts.get(ip) || []).filter((t) => now - t < 15 * 60 * 1000);
    if (recent.length >= 10) throw fail(429, 'Too many attempts. Wait 15 minutes.');
    recent.push(now);
    attempts.set(ip, recent);
    if (attempts.size > 1000) for (const [k, v] of attempts) if (!v.some((t) => now - t < 15 * 60 * 1000)) attempts.delete(k);

    const email = String(req.body?.email || '').trim().toLowerCase();
    const password = String(req.body?.password || '');
    const [rows] = await db.query('SELECT id, email, password, name FROM users WHERE email = ?', [email]);
    const user = rows[0];
    const ok = user && isAdminEmail(user.email) && await bcrypt.compare(password, user.password);
    if (!ok) throw fail(401, 'Wrong email or password, or this account is not an admin');
    attempts.delete(ip);
    const token = jwt.sign({ id: user.id, email: user.email, adm: true }, SECRET, { expiresIn: `${ADMIN_TOKEN_HOURS}h` });
    await ensureTables();
    req.admin = { id: user.id, email: user.email };
    await audit(req, 'login', 'admin', user.email, null);
    res.json({ success: true, token, expiresInHours: ADMIN_TOKEN_HOURS, admin: { email: user.email, name: user.name } });
  }));

  // Every other admin route needs a fresh admin token from an email still in ADMIN_EMAILS.
  router.use((req, res, next) => {
    if (!configured) return res.status(503).json({ success: false, message: 'Admin is not set up on the server' });
    const token = String(req.headers.authorization || '').replace(/^Bearer\s+/i, '');
    try {
      const p = jwt.verify(token, SECRET);
      if (!p.adm || !isAdminEmail(p.email)) throw new Error('not admin');
      req.admin = { id: p.id, email: p.email };
    } catch (e) {
      return res.status(401).json({ success: false, message: 'Please log in again' });
    }
    ensureTables().then(() => next(), (e) => res.status(500).json({ success: false, message: e.message }));
  });

  router.get('/me', (req, res) => res.json({ success: true, admin: req.admin }));

  // --------------------------------------------------------------- dashboard
  const startOfKenyanDay = (now = Date.now()) => {
    const eat = 3 * 60 * 60 * 1000;
    return Math.floor((now + eat) / DAY) * DAY - eat;
  };
  const startOfKenyanMonth = () => {
    const d = new Date(Date.now() + 3 * 60 * 60 * 1000);
    return Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), 1) - 3 * 60 * 60 * 1000;
  };
  const toDb = (ms) => new Date(ms).toISOString().slice(0, 23).replace('T', ' '); // RemoteClone DATETIME(3), UTC

  async function section(fn) {
    try { return await fn(); } catch (e) { return { error: e.message }; }
  }

  async function bsatStats() {
    const today = startOfKenyanDay();
    const month = startOfKenyanMonth();
    const one = async (sql, p = []) => (await db.query(sql, p))[0][0];
    const users = await one(`SELECT COUNT(*) AS total,
        SUM(created_at_millis >= ?) AS today, SUM(created_at_millis >= ?) AS week, SUM(created_at_millis >= ?) AS month
      FROM users`, [today, Date.now() - 7 * DAY, month]);
    const devices = await one('SELECT COUNT(*) AS total, SUM(created_at_millis >= ?) AS week FROM devices', [Date.now() - 7 * DAY]);
    const pay = async (from) => one(`SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS count FROM mpesa_payments
      WHERE status = 'paid' AND amount > 0 AND purpose IN ('subscription','tokens','sms') AND created_at_millis >= ?`, [from]);
    const shop = async (from) => one(`SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS count FROM mpesa_payments
      WHERE status = 'paid' AND purpose = 'shop' AND created_at_millis >= ?`, [from]);
    const [ents] = await db.query('SELECT plans FROM device_entitlements WHERE moved_out_transfer_id IS NULL').catch(() => [[]]);
    const now = Date.now();
    const byTier = {};
    let activeDevices = 0;
    for (const e of ents) {
      const plans = parsePlans(e.plans).filter((p) => Number(p.till) > now);
      if (plans.length) activeDevices++;
      for (const p of plans) byTier[p.tier] = (byTier[p.tier] || 0) + 1;
    }
    const free = await one('SELECT COUNT(*) AS n FROM admin_free_owners');
    const [versions] = await db.query(`SELECT app_version AS v, COUNT(*) AS n FROM devices
      WHERE app_version IS NOT NULL GROUP BY app_version`).catch(() => [[]]);
    const newest = versions.map((x) => x.v).sort(compareVersions).pop() || null;
    const [daily] = await db.query(`SELECT FLOOR((created_at_millis + 10800000) / 86400000) AS d, COALESCE(SUM(amount),0) AS amount
      FROM mpesa_payments WHERE status = 'paid' AND amount > 0 AND purpose IN ('subscription','tokens','sms')
        AND created_at_millis >= ? GROUP BY d ORDER BY d`, [today - 29 * DAY]);
    return {
      users: numify(users), devices: numify(devices),
      income: { today: numify(await pay(today)), month: numify(await pay(month)) },
      shopSales: { today: numify(await shop(today)), month: numify(await shop(month)) },
      activePlans: { devices: activeDevices, byTier },
      freeOwners: Number(free.n),
      versions: {
        newest,
        onNewest: Number(versions.find((x) => x.v === newest)?.n || 0),
        reported: versions.reduce((a, x) => a + Number(x.n), 0),
      },
      dailyIncome: daily.map((r) => ({ day: new Date(Number(r.d) * DAY).toISOString().slice(0, 10), amount: Number(r.amount) })),
    };
  }

  async function airtimeStats() {
    if (!airtimeDb) return { error: 'Set ADMIN_AIRTIME_DB in .env' };
    const today = startOfKenyanDay();
    const month = startOfKenyanMonth();
    const sales = async (from) => numify((await airtimeDb.query(`SELECT COALESCE(SUM(pay_amount),0) AS paid,
        COALESCE(SUM(airtime_amount),0) AS airtime, COUNT(*) AS count FROM airtime_orders
      WHERE status = 'delivered' AND created_at_millis >= ?`, [from]))[0][0]);
    const [byStatus] = await airtimeDb.query(`SELECT status, COUNT(*) AS n FROM airtime_orders
      WHERE created_at_millis >= ? GROUP BY status`, [today - 6 * DAY]);
    const [toSend] = await airtimeDb.query(`SELECT COUNT(*) AS n FROM airtime_orders WHERE status IN ('paid','sending','delivery_failed')`);
    const [settings] = await airtimeDb.query('SELECT stock_balance, settings_json FROM airtime_settings WHERE id = 1');
    let s = {};
    try { s = JSON.parse(settings[0]?.settings_json || '{}'); } catch (e) { /* ignore */ }
    const [buyers] = await airtimeDb.query(`SELECT COUNT(DISTINCT user_id) AS n FROM airtime_orders
      WHERE status = 'delivered' AND created_at_millis >= ?`, [month]);
    return {
      today: await sales(today), month: await sales(month),
      buyersThisMonth: Number(buyers[0].n),
      last7DaysByStatus: Object.fromEntries(byStatus.map((r) => [r.status, Number(r.n)])),
      waitingToSend: Number(toSend[0].n),
      stock: settings[0] ? Number(settings[0].stock_balance) : null,
      salesOpen: s.salesOpen ?? s.sales_open ?? null,
      deliveryMode: s.deliveryMode ?? s.delivery_mode ?? null,
      adminPage: process.env.ADMIN_AIRTIME_URL || 'https://airtime.bsat.co.ke/admin',
    };
  }

  async function rcStats() {
    if (!rcDb) return { error: 'Set ADMIN_REMOTECLONE_DB in .env' };
    const now = toDb(Date.now());
    const today = toDb(startOfKenyanDay());
    const month = toDb(startOfKenyanMonth());
    const one = async (sql, p = []) => numify((await rcDb.query(sql, p))[0][0]);
    return {
      users: await one('SELECT COUNT(*) AS total, SUM(created_at >= ?) AS today, SUM(created_at >= ?) AS month FROM users', [today, month]),
      devices: await one(`SELECT COUNT(*) AS total, SUM(online = 1 AND last_seen_at > ?) AS online,
        SUM(last_seen_at > ?) AS seenToday FROM devices`, [toDb(Date.now() - 5 * 60 * 1000), today]),
      plans: await one(`SELECT SUM(status <> 'canceled' AND current_period_end > ?) AS paid,
        SUM(status <> 'canceled' AND trial_ends_at > ? AND (current_period_end IS NULL OR current_period_end <= ?)) AS trial
        FROM subscriptions`, [now, now, now]),
      income: {
        today: await one(`SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS count FROM mpesa_transactions
          WHERE status = 'success' AND created_at >= ?`, [today]),
        month: await one(`SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS count FROM mpesa_transactions
          WHERE status = 'success' AND created_at >= ?`, [month]),
      },
      sessionsToday: (await one('SELECT COUNT(*) AS n FROM remote_sessions WHERE created_at >= ?', [today])).n,
    };
  }

  router.get('/dashboard', wrap(async (req, res) => {
    const [bsat, airtime, remoteclone, server] = await Promise.all([
      section(bsatStats), section(airtimeStats), section(rcStats), section(serverStatus),
    ]);
    res.json({ success: true, bsat, airtime, remoteclone, server });
  }));

  // The page behind each dashboard figure (admin/details.js).
  router.get('/details/:key', wrap(require('./details')({
    db, airtimeDb, rcDb, plans: SUBSCRIPTION_PLANS, toDb, fail, compareVersions,
  })));

  // -------------------------------------------------------------------- BSAT
  router.get('/bsat/plans', (req, res) => res.json({ success: true, plans: SUBSCRIPTION_PLANS, tokenPacks: TOKEN_PACKS }));

  router.get('/bsat/users', wrap(async (req, res) => {
    const q = String(req.query.q || '').trim();
    const page = Math.max(0, int(req.query.page, 0));
    const filter = String(req.query.filter || '');
    const where = [];
    const params = [];
    if (q) {
      where.push('(u.email LIKE ? OR u.name LIKE ? OR u.link_extension LIKE ? OR u.id = ? OR u.id IN (SELECT user_id FROM devices WHERE device_name LIKE ?))');
      params.push(`%${q}%`, `%${q}%`, `%${q}%`, int(q, -1), `%${q}%`);
    }
    if (filter === 'free') where.push('f.user_id IS NOT NULL');
    const [rows] = await db.query(
      `SELECT u.id, u.email, u.name, u.link_extension, u.created_at_millis,
         (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.id) AS devices,
         (SELECT MAX(created_at_millis) FROM mpesa_payments p WHERE p.user_id = u.id AND p.status = 'paid' AND p.amount > 0
            AND p.purpose IN ('subscription','tokens')) AS last_paid_millis,
         f.plan_id AS free_plan_id
       FROM users u LEFT JOIN admin_free_owners f ON f.user_id = u.id
       ${where.length ? 'WHERE ' + where.join(' AND ') : ''}
       ORDER BY u.id DESC LIMIT 50 OFFSET ?`,
      [...params, page * 50]
    );
    res.json({ success: true, users: rows.map(numify) });
  }));

  router.get('/bsat/users/:id', wrap(async (req, res) => {
    const id = int(req.params.id, 0);
    const [users] = await db.query('SELECT * FROM users WHERE id = ?', [id]);
    if (!users.length) throw fail(404, 'User not found');
    const user = { ...users[0] };
    delete user.password;
    const [devices] = await db.query(
      `SELECT d.*, e.plans, e.tokens, e.reported_at_millis FROM devices d
       LEFT JOIN device_entitlements e ON e.device_id = d.id WHERE d.user_id = ? ORDER BY d.id`, [id]
    ).catch(() => db.query('SELECT * FROM devices WHERE user_id = ? ORDER BY id', [id]));
    const [payments] = await db.query(
      `SELECT id, public_id, purpose, plan_id, tier, days, tokens, amount, payer_phone, recipient_phone, status,
         mpesa_receipt, result_desc, for_device_id, claimed_at_millis, created_at_millis
       FROM mpesa_payments WHERE user_id = ? OR for_user_id = ? ORDER BY id DESC LIMIT 100`, [id, id]
    );
    const [free] = await db.query('SELECT * FROM admin_free_owners WHERE user_id = ?', [id]);
    const [sms] = await db.query('SELECT * FROM sms_wallets WHERE user_id = ?', [id]).catch(() => [[]]);
    res.json({
      success: true,
      user: numify(user),
      devices: devices.map((d) => {
        const out = { ...d, plans: parsePlans(d.plans) };
        delete out.fcm_token;
        out.canPush = !!d.fcm_token;
        return numify(out);
      }),
      payments: payments.map(numify),
      free: free[0] ? numify(free[0]) : null,
      smsWallet: sms[0] ? numify(sms[0]) : null,
    });
  }));

  // A plan or token pack for one phone, for free. The phone collects it like a plan another
  // phone paid for (/api/mpesa/subscription/unclaimed), so every app version already in use applies it.
  async function giftToDevice(device, { planId, days, packId, tokens, note }) {
    const now = Date.now();
    let row;
    if (planId != null) {
      const plan = SUBSCRIPTION_PLANS[planId];
      if (!plan) throw fail(400, 'Unknown plan');
      const d = days != null ? int(days, 0) : plan.days;
      if (d < 1 || d > 366) throw fail(400, 'Days must be 1 to 366');
      row = { purpose: 'subscription', plan_id: planId, tier: plan.tier, days: d, tokens: null };
    } else {
      const pack = packId != null ? TOKEN_PACKS[packId] : null;
      const t = tokens != null ? int(tokens, 0) : pack?.tokens;
      if (!t || t < 1 || t > 100000) throw fail(400, 'Choose a plan, or a number of tokens');
      row = { purpose: 'tokens', plan_id: packId != null ? int(packId, -1) : -1, tier: null, days: null, tokens: t };
    }
    const publicId = crypto.randomUUID();
    await db.query(
      `INSERT INTO mpesa_payments (public_id, purpose, user_id, for_device_id, for_user_id, plan_id, tier, days, tokens,
         amount, payer_phone, status, result_desc, mpesa_receipt, created_at_millis, updated_at_millis)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 'admin', 'paid', ?, 'GIFT', ?, ?)`,
      [publicId, row.purpose, device.user_id, device.id, device.user_id, row.plan_id, row.tier, row.days, row.tokens,
        String(note || 'Free from BSAT').slice(0, 255), now, now]
    );
    const pushed = await push(device.fcm_token, { type: 'subscription_gift' });
    return { publicId, ...row, pushed };
  }

  async function deviceById(id) {
    const [rows] = await db.query('SELECT * FROM devices WHERE id = ?', [int(id, 0)]);
    if (!rows.length) throw fail(404, 'Phone not found');
    return rows[0];
  }

  router.post('/bsat/devices/:id/gift', wrap(async (req, res) => {
    const device = await deviceById(req.params.id);
    const b = req.body || {};
    const gift = await giftToDevice(device, {
      planId: b.planId != null ? int(b.planId, -1) : null, days: b.days,
      packId: b.packId != null ? int(b.packId, -1) : null, tokens: b.tokens, note: b.note,
    });
    await audit(req, 'gift', 'bsat', `device ${device.id} (${device.device_name})`, { userId: device.user_id, ...gift });
    res.json({ success: true, gift });
  }));

  // An unclaimed gift can be taken back (once claimed, it lives on the phone).
  router.post('/bsat/gifts/:publicId/cancel', wrap(async (req, res) => {
    const [r] = await db.query(
      `UPDATE mpesa_payments SET status = 'cancelled', updated_at_millis = ?
       WHERE public_id = ? AND mpesa_receipt = 'GIFT' AND claimed_at_millis IS NULL AND status = 'paid'`,
      [Date.now(), req.params.publicId]
    );
    if (!r.affectedRows) throw fail(400, 'Not found, or the phone already applied it');
    await audit(req, 'gift_cancel', 'bsat', req.params.publicId, null);
    res.json({ success: true });
  }));

  router.post('/bsat/users/:id/free', wrap(async (req, res) => {
    const id = int(req.params.id, 0);
    const [users] = await db.query('SELECT id, email FROM users WHERE id = ?', [id]);
    if (!users.length) throw fail(404, 'User not found');
    const enabled = !!req.body?.enabled;
    if (enabled) {
      const planId = int(req.body?.planId, 8);
      const plan = SUBSCRIPTION_PLANS[planId];
      if (!plan || plan.days < 30) throw fail(400, 'Choose a 30-day plan');
      await db.query(
        `INSERT INTO admin_free_owners (user_id, plan_id, note, added_by, created_at_millis) VALUES (?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE plan_id = VALUES(plan_id), note = VALUES(note)`,
        [id, planId, String(req.body?.note || '').slice(0, 255) || null, req.admin.email, Date.now()]
      );
    } else {
      await db.query('DELETE FROM admin_free_owners WHERE user_id = ?', [id]);
    }
    await audit(req, enabled ? 'free_on' : 'free_off', 'bsat', users[0].email, req.body);
    const given = enabled ? await topUpFreeOwners(id) : [];
    res.json({ success: true, enabled, giftsSent: given.length });
  }));

  router.post('/bsat/devices/:id/push', wrap(async (req, res) => {
    const device = await deviceById(req.params.id);
    const title = String(req.body?.title || '').slice(0, 100);
    const body = String(req.body?.body || '').slice(0, 500);
    if (!title || !body) throw fail(400, 'Title and message are needed');
    const ok = await push(device.fcm_token, { type: 'admin_message' }, { title, body });
    if (!ok) throw fail(400, 'This phone cannot get notifications (no FCM token or Firebase not ready)');
    await audit(req, 'push', 'bsat', `device ${device.id} (${device.device_name})`, { title, body });
    res.json({ success: true });
  }));

  // Deletes phones of one owner for good. Unlinking in the BSAT app only removes pairings
  // (device_pairs), so unlinked phones stay in `devices` and keep counting. This removes the
  // phone, its pairings and its reported plans. Payments stay (money history); a phone that is
  // still in use simply registers again next time it logs in.
  const idList = (v, max = 1000) => {
    const ids = [...new Set((Array.isArray(v) ? v : []).map((x) => int(x, 0)).filter((x) => x > 0))];
    if (!ids.length) throw fail(400, 'Choose at least one phone');
    if (ids.length > max) throw fail(400, `At most ${max} at a time`);
    return ids;
  };

  /**
   * Deletes phones with their pairings and reported plans, in one transaction.
   * [where] limits which of [ids] may go (e.g. 'user_id = ?'); if any id fails it, nothing is deleted.
   */
  async function deleteDevices(ids, where, params) {
    const conn = await db.getConnection();
    try {
      await conn.beginTransaction();
      const [phones] = await conn.query(
        `SELECT d.id, d.device_name, d.user_id, u.email FROM devices d LEFT JOIN users u ON u.id = d.user_id
         WHERE d.id IN (?) AND ${where} FOR UPDATE`, [ids, ...params]);
      if (phones.length !== ids.length) throw fail(400, 'Some of these phones changed since the list was loaded. Refresh and try again.');
      await conn.query('DELETE FROM device_pairs WHERE requester_device_id IN (?) OR recipient_device_id IN (?)', [ids, ids]);
      await conn.query('DELETE FROM device_entitlements WHERE device_id IN (?)', [ids]).catch((e) => {
        if (e.code !== 'ER_NO_SUCH_TABLE') throw e;
      });
      await conn.query('DELETE FROM devices WHERE id IN (?)', [ids]);
      await conn.commit();
      return phones;
    } catch (e) {
      await conn.rollback().catch(() => {});
      throw e;
    } finally {
      conn.release();
    }
  }

  router.post('/bsat/users/:id/devices/delete', wrap(async (req, res) => {
    const userId = int(req.params.id, 0);
    const ids = idList(req.body?.ids);
    const [users] = await db.query('SELECT id, email FROM users WHERE id = ?', [userId]);
    if (!users.length) throw fail(404, 'User not found');
    const phones = await deleteDevices(ids, 'd.user_id = ?', [userId]);
    await audit(req, 'device_delete', 'bsat', `${users[0].email}: ${phones.length} phone(s)`,
      { userId, phones: phones.map((p) => ({ id: p.id, name: p.device_name })) });
    res.json({ success: true, deleted: phones.length });
  }));

  // ------------------------------------------------------------- owner tools
  async function userById(id) {
    const [rows] = await db.query('SELECT id, email, name FROM users WHERE id = ?', [int(id, 0)]);
    if (!rows.length) throw fail(404, 'User not found');
    return rows[0];
  }

  router.post('/bsat/users/:id/password', wrap(async (req, res) => {
    const user = await userById(req.params.id);
    const password = String(req.body?.password || '');
    if (password.length < 6) throw fail(400, 'The password needs at least 6 characters');
    await db.query('UPDATE users SET password = ? WHERE id = ?', [await bcrypt.hash(password, 10), user.id]);
    await audit(req, 'password_reset', 'bsat', user.email, null); // never the password itself
    res.json({ success: true });
  }));

  router.post('/bsat/users/:id/email', wrap(async (req, res) => {
    const user = await userById(req.params.id);
    const email = String(req.body?.email || '').trim().toLowerCase();
    if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email)) throw fail(400, 'That is not an email address');
    const [taken] = await db.query('SELECT id FROM users WHERE email = ? AND id <> ?', [email, user.id]);
    if (taken.length) throw fail(400, 'Another owner already uses that email');
    await db.query('UPDATE users SET email = ? WHERE id = ?', [email, user.id]);
    await audit(req, 'email_change', 'bsat', user.email, { from: user.email, to: email });
    res.json({ success: true });
  }));

  // Moves a phone (with its reported plans) to another owner, found by email.
  router.post('/bsat/devices/:id/move', wrap(async (req, res) => {
    const device = await deviceById(req.params.id);
    const email = String(req.body?.email || '').trim().toLowerCase();
    const [to] = await db.query('SELECT id, email FROM users WHERE email = ?', [email]);
    if (!to.length) throw fail(404, 'No BSAT owner has that email');
    if (to[0].id === device.user_id) throw fail(400, 'The phone already belongs to that owner');
    const [from] = await db.query('SELECT email FROM users WHERE id = ?', [device.user_id]);
    await db.query('UPDATE devices SET user_id = ? WHERE id = ?', [to[0].id, device.id]);
    await db.query('UPDATE device_entitlements SET user_id = ? WHERE device_id = ?', [to[0].id, device.id]).catch(() => {});
    await audit(req, 'device_move', 'bsat', `device ${device.id} (${device.device_name})`, { from: from[0]?.email, to: to[0].email });
    res.json({ success: true, toUserId: to[0].id });
  }));

  // The same plan or tokens to every phone of an owner (or only the logged-in ones).
  router.post('/bsat/users/:id/gift-all', wrap(async (req, res) => {
    const user = await userById(req.params.id);
    const b = req.body || {};
    const [devices] = await db.query(
      `SELECT * FROM devices WHERE user_id = ? ${b.loggedInOnly ? "AND status = 'loggedIn'" : ''}`, [user.id]);
    if (!devices.length) throw fail(400, 'This owner has no phones to give to');
    const gifts = [];
    for (const d of devices) {
      gifts.push(await giftToDevice(d, {
        planId: b.planId != null ? int(b.planId, -1) : null, days: b.days,
        packId: b.packId != null ? int(b.packId, -1) : null, tokens: b.tokens, note: b.note,
      }));
    }
    await audit(req, 'gift_all', 'bsat', user.email, { phones: devices.length, ...gifts[0], publicId: undefined });
    res.json({ success: true, phones: devices.length, pushed: gifts.filter((g) => g.pushed).length });
  }));

  // A message to every phone of one or more owners.
  async function pushOwners(userIds, title, body) {
    const [rows] = await db.query(
      "SELECT DISTINCT fcm_token FROM devices WHERE user_id IN (?) AND fcm_token IS NOT NULL AND fcm_token <> ''", [userIds]);
    let sent = 0;
    for (const r of rows) if (await push(r.fcm_token, { type: 'admin_message' }, { title, body })) sent++;
    return { phones: rows.length, sent };
  }
  const message = (b) => {
    const title = String(b?.title || '').slice(0, 100);
    const body = String(b?.body || '').slice(0, 500);
    if (!title || !body) throw fail(400, 'Title and message are needed');
    return { title, body };
  };

  router.post('/bsat/users/:id/push', wrap(async (req, res) => {
    const user = await userById(req.params.id);
    const m = message(req.body);
    const r = await pushOwners([user.id], m.title, m.body);
    if (!r.sent) throw fail(400, 'None of this owner\'s phones can get notifications');
    await audit(req, 'push_owner', 'bsat', user.email, { ...m, ...r });
    res.json({ success: true, ...r });
  }));

  router.post('/bsat/push-owners', wrap(async (req, res) => {
    const ids = idList(req.body?.userIds, 5000);
    const m = message(req.body);
    const r = await pushOwners(ids, m.title, m.body);
    await audit(req, 'push_owners', 'bsat', `${ids.length} owners`, { ...m, ...r });
    res.json({ success: true, owners: ids.length, ...r });
  }));

  // -------------------------------------------------------------- follow-up
  // ending: owners with a phone whose plan ends within ?days (default 3).
  // stopped: owners who paid before but not in the last ?days (default 30), up to 180 days back.
  router.get('/bsat/followups', wrap(async (req, res) => {
    const kind = req.query.kind === 'stopped' ? 'stopped' : 'ending';
    const now = Date.now();
    const owners = [];
    if (kind === 'ending') {
      const days = Math.min(30, Math.max(1, int(req.query.days, 3)));
      const [ents] = await db.query(
        `SELECT e.plans, d.device_name, d.user_id, u.email, u.name FROM device_entitlements e
         JOIN devices d ON d.id = e.device_id JOIN users u ON u.id = d.user_id WHERE e.moved_out_transfer_id IS NULL`);
      const by = new Map();
      for (const e of ents) {
        const active = parsePlans(e.plans).filter((p) => Number(p.till) > now);
        if (!active.length) continue;
        const ends = Math.max(...active.map((p) => Number(p.till))); // the phone is covered until its last plan ends
        if (ends - now > days * DAY) continue;
        const o = by.get(e.user_id) || { userId: e.user_id, email: e.email, name: e.name, phones: [], ends };
        o.phones.push(`${e.device_name} (${active.map((p) => p.tier).join(' + ')})`);
        o.ends = Math.min(o.ends, ends);
        by.set(e.user_id, o);
      }
      owners.push(...[...by.values()].sort((a, b) => a.ends - b.ends));
    } else {
      const days = Math.min(365, Math.max(7, int(req.query.days, 30)));
      const [rows] = await db.query(
        `SELECT p.user_id AS userId, u.email, u.name, MAX(p.created_at_millis) AS lastPaid, SUM(p.amount) AS total, COUNT(*) AS payments,
           (SELECT COUNT(*) FROM devices d WHERE d.user_id = p.user_id) AS phoneCount
         FROM mpesa_payments p JOIN users u ON u.id = p.user_id
         WHERE p.status = 'paid' AND p.amount > 0 AND p.purpose IN ('subscription','tokens') AND p.created_at_millis > ?
           AND p.user_id NOT IN (SELECT user_id FROM admin_free_owners)
         GROUP BY p.user_id, u.email, u.name HAVING lastPaid < ? ORDER BY total DESC LIMIT 500`,
        [now - 180 * DAY, now - days * DAY]);
      owners.push(...rows.map(numify));
    }
    res.json({ success: true, kind, owners });
  }));

  // ---------------------------------------------------------------- cleanup
  // Phones logged out and not seen for ?days (default 90). last_seen_millis is filled by
  // admin/versions.js from BSAT 4.2.67 on; before that, the date the phone was added counts.
  const CLEANUP_WHERE = `d.status = 'loggedOut' AND COALESCE(d.last_seen_millis, d.created_at_millis) < ?`;
  router.get('/bsat/cleanup', wrap(async (req, res) => {
    const days = Math.min(3650, Math.max(30, int(req.query.days, 90)));
    const cutoff = Date.now() - days * DAY;
    const [rows] = await db.query(
      `SELECT d.id, d.device_name, d.model, d.user_id, d.created_at_millis, d.last_seen_millis, d.app_version, u.email
       FROM devices d LEFT JOIN users u ON u.id = d.user_id WHERE ${CLEANUP_WHERE} ORDER BY d.id LIMIT 2000`, [cutoff]
    ).catch(() => db.query( // before versions.js added last_seen_millis
      `SELECT d.id, d.device_name, d.model, d.user_id, d.created_at_millis, u.email FROM devices d
       LEFT JOIN users u ON u.id = d.user_id WHERE d.status = 'loggedOut' AND d.created_at_millis < ? ORDER BY d.id LIMIT 2000`, [cutoff]));
    res.json({ success: true, days, phones: rows.map(numify) });
  }));

  router.post('/bsat/cleanup', wrap(async (req, res) => {
    const days = Math.min(3650, Math.max(30, int(req.body?.days, 90)));
    const ids = idList(req.body?.ids, 2000);
    const phones = await deleteDevices(ids, CLEANUP_WHERE, [Date.now() - days * DAY]);
    await audit(req, 'cleanup', 'bsat', `${phones.length} phone(s) logged out over ${days} days`,
      { phones: phones.map((p) => ({ id: p.id, name: p.device_name, owner: p.email })) });
    res.json({ success: true, deleted: phones.length });
  }));

  // ----------------------------------------------------------------- alerts
  const alerts = require('./alerts')({ db, airtimeDb, adminEmails, push, logs, APP_ROOT, fs });
  if (configured) alerts.start();
  router.get('/alerts', wrap(async (req, res) => res.json({ success: true, ...(await alerts.list(Math.max(0, int(req.query.page, 0)))) })));
  router.post('/alerts/settings', wrap(async (req, res) => {
    const s = await alerts.saveSettings(req.body || {});
    await audit(req, 'alert_settings', 'admin', null, s);
    res.json({ success: true, settings: s });
  }));
  router.post('/alerts/check', wrap(async (req, res) => res.json({ success: true, raised: await alerts.checkNow() })));
  router.post('/alerts/test', wrap(async (req, res) => {
    const phones = await alerts.test();
    if (!phones) throw fail(400, 'No admin phone can get notifications. Log in to BSAT on your phone with an admin email.');
    res.json({ success: true, phones });
  }));

  router.post('/bsat/broadcast', wrap(async (req, res) => {
    const title = String(req.body?.title || '').slice(0, 100);
    const body = String(req.body?.body || '').slice(0, 500);
    if (!title || !body) throw fail(400, 'Title and message are needed');
    const admin = firebase();
    if (!admin) throw fail(503, 'Firebase is not ready on the server');
    const [rows] = await db.query("SELECT DISTINCT fcm_token FROM devices WHERE fcm_token IS NOT NULL AND fcm_token <> ''");
    const tokens = rows.map((r) => r.fcm_token);
    let sent = 0;
    let failed = 0;
    for (let i = 0; i < tokens.length; i += 500) {
      const messages = tokens.slice(i, i + 500).map((token) => ({ token, notification: { title, body }, data: { type: 'admin_message' } }));
      const m = admin.messaging();
      if (m.sendEach) {
        const r = await m.sendEach(messages);
        sent += r.successCount;
        failed += r.failureCount;
      } else { // firebase-admin older than 11.7
        const r = await Promise.allSettled(messages.map((msg) => m.send(msg)));
        sent += r.filter((x) => x.status === 'fulfilled').length;
        failed += r.filter((x) => x.status === 'rejected').length;
      }
    }
    await audit(req, 'broadcast', 'bsat', `${tokens.length} phones`, { title, body, sent, failed });
    res.json({ success: true, phones: tokens.length, sent, failed });
  }));

  router.get('/bsat/payments', wrap(async (req, res) => {
    const where = ['1=1'];
    const p = [];
    if (req.query.purpose) { where.push('purpose = ?'); p.push(String(req.query.purpose)); }
    if (req.query.status) { where.push('status = ?'); p.push(String(req.query.status)); }
    const q = String(req.query.q || '').trim();
    if (q) {
      where.push('(payer_phone LIKE ? OR recipient_phone LIKE ? OR mpesa_receipt = ? OR user_id IN (SELECT id FROM users WHERE email LIKE ?))');
      p.push(`%${q}%`, `%${q}%`, q, `%${q}%`);
    }
    const [rows] = await db.query(
      `SELECT p.id, p.public_id, p.purpose, p.user_id, u.email, p.plan_id, p.tier, p.days, p.tokens, p.amount,
         p.payer_phone, p.recipient_phone, p.status, p.mpesa_receipt, p.result_desc, p.claimed_at_millis, p.created_at_millis
       FROM mpesa_payments p LEFT JOIN users u ON u.id = p.user_id
       WHERE ${where.join(' AND ')} ORDER BY p.id DESC LIMIT 100 OFFSET ?`,
      [...p, Math.max(0, int(req.query.page, 0)) * 100]
    );
    res.json({ success: true, payments: rows.map(numify) });
  }));

  // ------------------------------------------------------- free owners: auto top-up
  // Each phone of a free owner gets the owner's 30-day plan for free when its last free plan is
  // about to end. No new gift while one is waiting to be applied, so a phone that is never opened
  // does not pile them up.
  async function topUpFreeOwners(onlyUserId) {
    await ensureTables();
    const [owners] = await db.query(
      `SELECT f.user_id, f.plan_id FROM admin_free_owners f ${onlyUserId ? 'WHERE f.user_id = ?' : ''}`,
      onlyUserId ? [onlyUserId] : []
    );
    const given = [];
    const now = Date.now();
    for (const o of owners) {
      const plan = SUBSCRIPTION_PLANS[o.plan_id];
      if (!plan) continue;
      const [devices] = await db.query('SELECT * FROM devices WHERE user_id = ?', [o.user_id]);
      for (const d of devices) {
        const [gifts] = await db.query(
          `SELECT days, claimed_at_millis FROM mpesa_payments
           WHERE for_device_id = ? AND mpesa_receipt = 'GIFT' AND purpose = 'subscription' AND status = 'paid'
           ORDER BY id DESC LIMIT 1`, [d.id]
        );
        const last = gifts[0];
        if (last && last.claimed_at_millis == null) continue; // still waiting on the phone
        if (last && Number(last.claimed_at_millis) + last.days * DAY - FREE_RENEW_BEFORE > now) continue;
        // Newer apps report what the phone holds: skip while the plan still has time left.
        const [ent] = await db.query('SELECT plans FROM device_entitlements WHERE device_id = ?', [d.id]).catch(() => [[]]);
        const till = Math.max(0, ...parsePlans(ent[0]?.plans).filter((p) => p.tier === plan.tier).map((p) => Number(p.till) || 0));
        if (till - FREE_RENEW_BEFORE > now) continue;
        try {
          given.push(await giftToDevice(d, { planId: o.plan_id, note: 'Free owner plan' }));
        } catch (e) {
          console.error('[admin] free plan for device', d.id, 'failed:', e.message);
        }
      }
    }
    if (given.length) console.log(`[admin] free owners: ${given.length} plan(s) given`);
    return given;
  }
  if (configured) {
    setTimeout(() => topUpFreeOwners().catch((e) => console.error('[admin] free owners:', e.message)), 30 * 1000);
    setInterval(() => topUpFreeOwners().catch((e) => console.error('[admin] free owners:', e.message)), FREE_CHECK_EVERY).unref();
  }

  // ----------------------------------------------------------------- Airtime
  router.get('/airtime/orders', wrap(async (req, res) => {
    if (!airtimeDb) throw fail(503, 'Set ADMIN_AIRTIME_DB in .env');
    const where = ['1=1'];
    const p = [];
    if (req.query.status) { where.push('status = ?'); p.push(String(req.query.status)); }
    const q = String(req.query.q || '').trim();
    if (q) {
      where.push('(user_email LIKE ? OR payer_phone LIKE ? OR recipient_phone LIKE ? OR mpesa_receipt = ?)');
      p.push(`%${q}%`, `%${q}%`, `%${q}%`, q);
    }
    const [rows] = await airtimeDb.query(
      `SELECT id, public_id, user_id, user_email, pay_amount, airtime_amount, percent, payer_phone, recipient_phone, status,
         mpesa_receipt, result_desc, delivery_mode, delivery_message, delivered_at_millis, created_at_millis
       FROM airtime_orders WHERE ${where.join(' AND ')} ORDER BY id DESC LIMIT 100 OFFSET ?`,
      [...p, Math.max(0, int(req.query.page, 0)) * 100]
    );
    res.json({ success: true, orders: rows.map(numify) });
  }));

  router.get('/airtime/stock-log', wrap(async (req, res) => {
    if (!airtimeDb) throw fail(503, 'Set ADMIN_AIRTIME_DB in .env');
    const [rows] = await airtimeDb.query('SELECT * FROM airtime_stock_log ORDER BY id DESC LIMIT 100');
    res.json({ success: true, log: rows.map(numify) });
  }));

  // ------------------------------------------------------------- RemoteClone
  router.get('/remoteclone/users', wrap(async (req, res) => {
    if (!rcDb) throw fail(503, 'Set ADMIN_REMOTECLONE_DB in .env');
    const q = String(req.query.q || '').trim();
    const [rows] = await rcDb.query(
      `SELECT u.id, u.email, u.created_at, p.display_name, p.phone_number,
         s.status, s.trial_ends_at, s.current_period_end,
         (SELECT COUNT(*) FROM devices d WHERE d.owner_id = u.id) AS devices,
         (SELECT MAX(last_seen_at) FROM devices d WHERE d.owner_id = u.id) AS last_seen_at
       FROM users u LEFT JOIN profiles p ON p.id = u.id LEFT JOIN subscriptions s ON s.owner_id = u.id
       ${q ? 'WHERE u.email LIKE ? OR p.display_name LIKE ? OR p.phone_number LIKE ?' : ''}
       ORDER BY u.created_at DESC LIMIT 50 OFFSET ?`,
      [...(q ? [`%${q}%`, `%${q}%`, `%${q}%`] : []), Math.max(0, int(req.query.page, 0)) * 50]
    );
    res.json({ success: true, users: rows.map(numify) });
  }));

  router.get('/remoteclone/users/:id', wrap(async (req, res) => {
    if (!rcDb) throw fail(503, 'Set ADMIN_REMOTECLONE_DB in .env');
    const id = String(req.params.id);
    const [users] = await rcDb.query(
      `SELECT u.id, u.email, u.created_at, p.display_name, p.phone_number FROM users u
       LEFT JOIN profiles p ON p.id = u.id WHERE u.id = ?`, [id]);
    if (!users.length) throw fail(404, 'User not found');
    const [sub] = await rcDb.query('SELECT * FROM subscriptions WHERE owner_id = ?', [id]);
    const [devices] = await rcDb.query(
      `SELECT id, name, model, manufacturer, os_version, app_version, online, broadcasting, blocked, unattended,
         battery_level, charging, network_type, last_seen_at, created_at FROM devices WHERE owner_id = ? ORDER BY created_at`, [id]);
    const [payments] = await rcDb.query(
      'SELECT id, phone_number, amount, status, result_desc, created_at FROM mpesa_transactions WHERE owner_id = ? ORDER BY created_at DESC LIMIT 50', [id]);
    const [sessions] = await rcDb.query(
      'SELECT id, mode, status, end_reason, started_at, created_at FROM remote_sessions WHERE owner_id = ? ORDER BY created_at DESC LIMIT 20', [id]);
    res.json({ success: true, user: users[0], subscription: sub[0] || null, devices: devices.map(numify), payments: payments.map(numify), sessions });
  }));

  // Adds days to a RemoteClone plan, the same way rcapi/lib/mpesa.php does after a payment.
  router.post('/remoteclone/users/:id/extend', wrap(async (req, res) => {
    if (!rcDb) throw fail(503, 'Set ADMIN_REMOTECLONE_DB in .env');
    const id = String(req.params.id);
    const days = int(req.body?.days, 0);
    if (days < 1 || days > 366) throw fail(400, 'Days must be 1 to 366');
    const conn = await rcDb.getConnection();
    let end;
    try {
      await conn.beginTransaction();
      const [users] = await conn.query('SELECT email FROM users WHERE id = ?', [id]);
      if (!users.length) throw fail(404, 'User not found');
      const [subs] = await conn.query('SELECT trial_ends_at, current_period_end FROM subscriptions WHERE owner_id = ? FOR UPDATE', [id]);
      let from = Date.now();
      for (const f of ['trial_ends_at', 'current_period_end']) {
        const t = subs[0]?.[f] ? Date.parse(subs[0][f].replace(' ', 'T') + 'Z') : 0;
        if (t > from) from = t;
      }
      end = toDb(from + days * DAY);
      if (!subs.length) {
        await conn.query("INSERT INTO subscriptions (id, owner_id, status, current_period_end, updated_at) VALUES (?, ?, 'active', ?, ?)",
          [crypto.randomUUID(), id, end, toDb(Date.now())]);
      } else {
        await conn.query("UPDATE subscriptions SET status = 'active', current_period_end = ?, updated_at = ? WHERE owner_id = ?",
          [end, toDb(Date.now()), id]);
      }
      await conn.commit();
      await audit(req, 'extend', 'remoteclone', users[0].email, { days, until: end });
    } catch (e) {
      await conn.rollback().catch(() => {});
      throw e;
    } finally {
      conn.release();
    }
    res.json({ success: true, until: end.replace(' ', 'T') + 'Z' });
  }));

  // ------------------------------------------------------------------ server
  async function serverStatus() {
    const mem = process.memoryUsage();
    let disk = null;
    try {
      if (fs.statfsSync) {
        const s = fs.statfsSync(APP_ROOT);
        disk = { totalBytes: s.blocks * s.bsize, freeBytes: s.bavail * s.bsize };
      }
    } catch (e) { /* cPanel may hide it */ }
    return {
      node: process.version,
      uptimeSeconds: Math.round(process.uptime()),
      memoryMb: Math.round(mem.rss / 1048576),
      systemMemory: { totalMb: Math.round(os.totalmem() / 1048576), freeMb: Math.round(os.freemem() / 1048576) },
      load: os.loadavg(),
      disk,
      logs: logs.list(APP_ROOT),
      logCapMb: logs.capMb(),
    };
  }

  router.get('/server/status', wrap(async (req, res) => res.json({ success: true, ...(await serverStatus()) })));

  router.get('/server/logs/:key/tail', wrap(async (req, res) => {
    const text = logs.tail(APP_ROOT, req.params.key, Math.min(int(req.query.kb, 64), 512) * 1024);
    if (text == null) throw fail(404, 'Log not found');
    res.json({ success: true, text });
  }));

  router.post('/server/logs/:key/clear', wrap(async (req, res) => {
    const before = logs.clear(APP_ROOT, req.params.key);
    if (before == null) throw fail(404, 'Log not found');
    await audit(req, 'log_clear', 'server', req.params.key, { bytesBefore: before });
    res.json({ success: true, freedBytes: before });
  }));

  // Passenger (cPanel) restarts the app on the next request after tmp/restart.txt changes.
  router.post('/server/restart', wrap(async (req, res) => {
    await audit(req, 'restart', 'server', 'bsat-server', null);
    const tmp = path.join(APP_ROOT, 'tmp');
    fs.mkdirSync(tmp, { recursive: true });
    const now = new Date();
    fs.writeFileSync(path.join(tmp, 'restart.txt'), now.toISOString());
    fs.utimesSync(path.join(tmp, 'restart.txt'), now, now);
    res.json({ success: true, message: 'Restarting. Refresh in about 10 seconds.' });
    setTimeout(() => process.exit(0), 1000);
  }));

  // ------------------------------------------------------- agent referrals
  require('../referrals')(db).adminRoutes(router, { wrap, audit, fail, int });

  router.get('/audit', wrap(async (req, res) => {
    const [rows] = await db.query('SELECT * FROM admin_audit ORDER BY id DESC LIMIT 200 OFFSET ?', [Math.max(0, int(req.query.page, 0)) * 200]);
    res.json({ success: true, entries: rows.map(numify) });
  }));

  logs.startCap(APP_ROOT);
  return router;
};

// ------------------------------------------------------------------ helpers
/** "4.2.9" < "4.2.10". */
function compareVersions(a, b) {
  const pa = String(a).split(/[.+-]/).map((x) => parseInt(x, 10) || 0);
  const pb = String(b).split(/[.+-]/).map((x) => parseInt(x, 10) || 0);
  for (let i = 0; i < Math.max(pa.length, pb.length); i++) {
    if ((pa[i] || 0) !== (pb[i] || 0)) return (pa[i] || 0) - (pb[i] || 0);
  }
  return 0;
}

function parsePlans(v) {
  if (!v) return [];
  if (Array.isArray(v)) return v;
  try { const p = JSON.parse(v); return Array.isArray(p) ? p : []; } catch (e) { return []; }
}

// MySQL SUM()/COUNT() and BIGINT come back as strings; numbers read better in the app.
function numify(row) {
  const out = {};
  for (const [k, v] of Object.entries(row)) {
    out[k] = typeof v === 'string' && /^-?\d+(\.\d+)?$/.test(v) && v.length < 16 && !/phone|receipt|_id$|^id$/.test(k) ? Number(v) : v;
  }
  return out;
}

function firebase() {
  try {
    const admin = require('firebase-admin');
    return admin.apps.length ? admin : null;
  } catch (e) {
    return null;
  }
}

async function push(token, data, notification) {
  const admin = firebase();
  if (!token || !admin) return false;
  try {
    await admin.messaging().send({ token, data, ...(notification ? { notification } : {}) });
    return true;
  } catch (e) {
    console.error('[admin] push failed:', e.message);
    return false;
  }
}
