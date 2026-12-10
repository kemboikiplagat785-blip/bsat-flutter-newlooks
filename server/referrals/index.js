// Agent referrals: a BSAT agent shares their agent code; a new agent who joins with it and
// pays for their first plan earns the referrer tokens, and the new agent a welcome bonus.
//
// Tokens are given as gifts (a row in mpesa_payments with amount = 0 and mpesa_receipt =
// 'GIFT', like BSAT Admin's gifts), so every BSAT version already in use collects them
// through /api/mpesa/subscription/unclaimed. Gifts are left out of income totals.
//
// Used by:
//   routes/auth.js   - register: records the code a new agent typed
//   mpesa/index.js   - the BSAT app's routes (GET /referrals/me, POST /referrals/apply),
//                      and onPlanPaid when a plan payment is confirmed
//   admin/index.js   - BSAT Admin: list, settings, approve / reject, top referrers
// Setup: referrals/README.md.
'use strict';

const crypto = require('crypto');

const DAY = 24 * 60 * 60 * 1000;

// A new agent can type a code up to this long after signing up, and only before paying.
const APPLY_WITHIN = 7 * DAY;

const DEFAULTS = {
  enabled: true,
  referrerTokens: 250,   // to the agent who shared the code
  refereeTokens: 100,    // welcome bonus to the new agent
  monthlyCap: 20,        // awards per referrer per 30 days; more wait for approval
  autoAward: true,       // false: every referral waits in BSAT Admin for approval
};

// No 0/O or 1/I: codes are read out and typed by hand.
const CODE_CHARS = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';

const instances = new WeakMap();

module.exports = function referrals(db) {
  if (instances.has(db)) return instances.get(db);

  let ready = null;
  function ensureTables() {
    if (!ready) {
      ready = (async () => {
        await db.query('ALTER TABLE users ADD COLUMN IF NOT EXISTS agent_code VARCHAR(16) NULL');
        await db.query('CREATE UNIQUE INDEX IF NOT EXISTS idx_users_agent_code ON users (agent_code)');
        await db.query(`CREATE TABLE IF NOT EXISTS agent_referrals (
          id INT AUTO_INCREMENT PRIMARY KEY,
          referrer_user_id INT NOT NULL,
          referee_user_id INT NOT NULL,
          code VARCHAR(16) NOT NULL,
          -- pending: waiting for the new agent's first paid plan
          -- held: qualified, waiting for an admin (cap reached, manual mode, no phone)
          -- awarded / rejected
          status VARCHAR(16) NOT NULL DEFAULT 'pending',
          note VARCHAR(255) NULL,
          payment_public_id VARCHAR(64) NULL,
          referrer_tokens INT NULL,
          referee_tokens INT NULL,
          referrer_gift_public_id VARCHAR(64) NULL,
          referee_gift_public_id VARCHAR(64) NULL,
          created_at_millis BIGINT NOT NULL,
          qualified_at_millis BIGINT NULL,
          decided_at_millis BIGINT NULL,
          decided_by VARCHAR(191) NULL,
          UNIQUE KEY uniq_referee (referee_user_id),
          INDEX idx_referrer (referrer_user_id, status),
          INDEX idx_status (status, id),
          FOREIGN KEY (referrer_user_id) REFERENCES users(id) ON DELETE CASCADE,
          FOREIGN KEY (referee_user_id) REFERENCES users(id) ON DELETE CASCADE
        )`);
        await db.query(`CREATE TABLE IF NOT EXISTS admin_settings (
          k VARCHAR(64) PRIMARY KEY,
          v TEXT NOT NULL
        )`);
      })().catch((e) => { ready = null; throw e; });
    }
    return ready;
  }

  // ------------------------------------------------------------- settings
  async function settings() {
    await ensureTables();
    const [rows] = await db.query("SELECT v FROM admin_settings WHERE k = 'referrals'");
    let saved = {};
    try { saved = rows.length ? JSON.parse(rows[0].v) : {}; } catch (e) { saved = {}; }
    return { ...DEFAULTS, ...saved };
  }

  async function saveSettings(input) {
    const current = await settings();
    const tokens = (v, def) => {
      const n = parseInt(v, 10);
      return Number.isFinite(n) ? Math.min(100000, Math.max(0, n)) : def;
    };
    const next = {
      enabled: input.enabled == null ? current.enabled : !!input.enabled,
      referrerTokens: tokens(input.referrerTokens, current.referrerTokens),
      refereeTokens: tokens(input.refereeTokens, current.refereeTokens),
      monthlyCap: tokens(input.monthlyCap, current.monthlyCap),
      autoAward: input.autoAward == null ? current.autoAward : !!input.autoAward,
    };
    await db.query(
      "INSERT INTO admin_settings (k, v) VALUES ('referrals', ?) ON DUPLICATE KEY UPDATE v = VALUES(v)",
      [JSON.stringify(next)]);
    return next;
  }

  // ---------------------------------------------------------------- codes
  const normalizeCode = (v) => String(v || '').toUpperCase().replace(/[^A-Z0-9]/g, '');

  function newCode() {
    let s = 'BS';
    for (let i = 0; i < 5; i++) s += CODE_CHARS[crypto.randomInt(CODE_CHARS.length)];
    return s;
  }

  /** The agent's own code, made the first time it is asked for. */
  async function codeFor(userId) {
    await ensureTables();
    const [rows] = await db.query('SELECT agent_code FROM users WHERE id = ?', [userId]);
    if (!rows.length) return null;
    if (rows[0].agent_code) return rows[0].agent_code;
    for (let i = 0; i < 8; i++) {
      const code = newCode();
      try {
        const [r] = await db.query(
          'UPDATE users SET agent_code = ? WHERE id = ? AND agent_code IS NULL', [code, userId]);
        if (r.affectedRows) return code;
        const [again] = await db.query('SELECT agent_code FROM users WHERE id = ?', [userId]);
        return again[0]?.agent_code || null;
      } catch (e) {
        if (e.code !== 'ER_DUP_ENTRY') throw e; // the code is taken: try another
      }
    }
    throw new Error('Could not make an agent code');
  }

  async function hasPaidPlan(userId) {
    const [rows] = await db.query(
      `SELECT 1 FROM mpesa_payments
       WHERE purpose = 'subscription' AND status = 'paid' AND amount > 0
         AND (user_id = ? OR for_user_id = ?) LIMIT 1`, [userId, userId]);
    return rows.length > 0;
  }

  /**
   * Records that [refereeUserId] joined with [rawCode]. Throws an Error with a `status`
   * and a message for the agent when it is refused.
   */
  async function apply(refereeUserId, rawCode, { atSignup = false } = {}) {
    await ensureTables();
    const s = await settings();
    if (!s.enabled) throw refusal(400, 'Agent invites are turned off for now.');
    const code = normalizeCode(rawCode);
    if (!code) throw refusal(400, 'Enter the agent code you were given.');

    const [referrers] = await db.query('SELECT id FROM users WHERE agent_code = ?', [code]);
    if (!referrers.length) throw refusal(404, 'No agent has that code. Check it and try again.');
    const referrerId = referrers[0].id;
    if (referrerId === refereeUserId) throw refusal(400, 'You cannot use your own code.');

    const [me] = await db.query('SELECT created_at_millis FROM users WHERE id = ?', [refereeUserId]);
    if (!me.length) throw refusal(404, 'Account not found.');
    const joined = Number(me[0].created_at_millis) || 0;
    if (!atSignup && joined && Date.now() - joined > APPLY_WITHIN) {
      throw refusal(400, 'An agent code can only be added in the first 7 days after you sign up.');
    }
    if (await hasPaidPlan(refereeUserId)) {
      throw refusal(400, 'An agent code can only be added before your first plan is paid.');
    }
    // The referrer must not have joined through this agent (A invites B, B invites A).
    const [circle] = await db.query(
      'SELECT 1 FROM agent_referrals WHERE referrer_user_id = ? AND referee_user_id = ?',
      [refereeUserId, referrerId]);
    if (circle.length) throw refusal(400, 'That agent joined with your code, so you cannot use theirs.');

    try {
      await db.query(
        `INSERT INTO agent_referrals (referrer_user_id, referee_user_id, code, status, created_at_millis)
         VALUES (?, ?, ?, 'pending', ?)`, [referrerId, refereeUserId, code, Date.now()]);
    } catch (e) {
      if (e.code === 'ER_DUP_ENTRY') throw refusal(409, 'You have already added an agent code.');
      throw e;
    }
    return { code, referrerUserId: referrerId };
  }

  // --------------------------------------------------------------- awards
  async function latestDevice(userId) {
    const [rows] = await db.query(
      `SELECT * FROM devices WHERE user_id = ?
       ORDER BY COALESCE(last_seen_millis, created_at_millis, 0) DESC, id DESC LIMIT 1`, [userId]);
    return rows[0] || null;
  }

  async function giftTokens(device, tokens, note) {
    const now = Date.now();
    const publicId = crypto.randomUUID();
    await db.query(
      `INSERT INTO mpesa_payments (public_id, purpose, user_id, for_device_id, for_user_id, plan_id, tier, days, tokens,
         amount, payer_phone, status, result_desc, mpesa_receipt, created_at_millis, updated_at_millis)
       VALUES (?, 'tokens', ?, ?, ?, -1, NULL, NULL, ?, 0, 'referral', 'paid', ?, 'GIFT', ?, ?)`,
      [publicId, device.user_id, device.id, device.user_id, tokens, String(note).slice(0, 255), now, now]);
    await push(device.fcm_token, { type: 'subscription_gift' });
    return publicId;
  }

  /** Same phone on both accounts: one person with two accounts. */
  async function sharePhone(userA, userB) {
    const [rows] = await db.query(
      `SELECT 1 FROM devices a JOIN devices b ON a.device_id = b.device_id
       WHERE a.user_id = ? AND b.user_id = ? AND a.device_id IS NOT NULL AND a.device_id <> '' LIMIT 1`,
      [userA, userB]);
    return rows.length > 0;
  }

  /** Gives both gifts of a qualified referral. Returns the updated row. */
  async function award(ref, { by = 'auto', paidDeviceId = null } = {}) {
    const s = await settings();
    const referrerDevice = await latestDevice(ref.referrer_user_id);
    if (!referrerDevice) {
      await setStatus(ref.id, ['pending', 'held'], 'held', 'The inviting agent has no phone registered yet');
      return null;
    }
    // Claim it, so two confirmations of one payment never award twice.
    const [claim] = await db.query(
      `UPDATE agent_referrals SET status = 'awarded', decided_at_millis = ?, decided_by = ?,
         referrer_tokens = ?, referee_tokens = ?, note = NULL
       WHERE id = ? AND status IN ('pending', 'held')`,
      [Date.now(), by, s.referrerTokens, s.refereeTokens, ref.id]);
    if (!claim.affectedRows) return null;

    const [names] = await db.query('SELECT id, name, email FROM users WHERE id IN (?, ?)',
      [ref.referrer_user_id, ref.referee_user_id]);
    const nameOf = (id) => {
      const u = names.find((n) => n.id === id);
      return (u?.name || u?.email || 'an agent').toString().slice(0, 60);
    };

    let referrerGift = null;
    let refereeGift = null;
    if (s.referrerTokens > 0) {
      referrerGift = await giftTokens(referrerDevice, s.referrerTokens,
        `Referral: ${nameOf(ref.referee_user_id)} joined with your code`);
    }
    if (s.refereeTokens > 0) {
      let refereeDevice = null;
      if (paidDeviceId != null) {
        const [d] = await db.query('SELECT * FROM devices WHERE id = ? AND user_id = ?',
          [paidDeviceId, ref.referee_user_id]);
        refereeDevice = d[0] || null;
      }
      refereeDevice = refereeDevice || await latestDevice(ref.referee_user_id);
      if (refereeDevice) {
        refereeGift = await giftTokens(refereeDevice, s.refereeTokens,
          `Welcome bonus: you joined with ${nameOf(ref.referrer_user_id)}'s code`);
      }
    }
    await db.query(
      'UPDATE agent_referrals SET referrer_gift_public_id = ?, referee_gift_public_id = ? WHERE id = ?',
      [referrerGift, refereeGift, ref.id]);
    const [rows] = await db.query('SELECT * FROM agent_referrals WHERE id = ?', [ref.id]);
    return rows[0];
  }

  async function setStatus(id, from, to, note) {
    await db.query(
      `UPDATE agent_referrals SET status = ?, note = ? WHERE id = ? AND status IN (?)`,
      [to, note ? String(note).slice(0, 255) : null, id, from]);
  }

  /**
   * A plan payment was confirmed. When it is the new agent's first paid plan and they
   * joined with a code, the referral qualifies: awarded at once, or held for an admin.
   */
  async function onPlanPaid(payment) {
    if (!payment || payment.purpose !== 'subscription' || payment.status !== 'paid') return;
    if (!(Number(payment.amount) > 0)) return; // gifts never qualify
    await ensureTables();
    const userIds = [...new Set([payment.for_user_id, payment.user_id].filter((v) => v != null))];
    for (const userId of userIds) {
      const [refs] = await db.query(
        "SELECT * FROM agent_referrals WHERE referee_user_id = ? AND status = 'pending'", [userId]);
      const ref = refs[0];
      if (!ref) continue;
      await db.query(
        'UPDATE agent_referrals SET qualified_at_millis = ?, payment_public_id = ? WHERE id = ?',
        [Date.now(), payment.public_id || null, ref.id]);

      const s = await settings();
      if (!s.enabled) {
        await setStatus(ref.id, ['pending'], 'held', 'Agent invites were turned off');
        continue;
      }
      if (await sharePhone(ref.referrer_user_id, ref.referee_user_id)) {
        await setStatus(ref.id, ['pending'], 'held', 'Both accounts use the same phone');
        continue;
      }
      if (!s.autoAward) {
        await setStatus(ref.id, ['pending'], 'held', 'Waiting for approval');
        continue;
      }
      const [recent] = await db.query(
        `SELECT COUNT(*) AS n FROM agent_referrals
         WHERE referrer_user_id = ? AND status = 'awarded' AND decided_at_millis >= ?`,
        [ref.referrer_user_id, Date.now() - 30 * DAY]);
      if (Number(recent[0].n) >= s.monthlyCap) {
        await setStatus(ref.id, ['pending'], 'held', `Monthly limit of ${s.monthlyCap} awards reached`);
        continue;
      }
      await award(ref, { paidDeviceId: payment.for_device_id });
    }
  }

  // ------------------------------------------------------------- the app
  /** What the BSAT app shows on "Invite agents". */
  async function summaryFor(userId) {
    const s = await settings();
    const code = await codeFor(userId);
    const [counts] = await db.query(
      `SELECT COUNT(*) AS joined,
         SUM(status = 'awarded') AS awarded,
         SUM(status IN ('pending', 'held')) AS waiting,
         COALESCE(SUM(CASE WHEN status = 'awarded' THEN referrer_tokens END), 0) AS tokens
       FROM agent_referrals WHERE referrer_user_id = ?`, [userId]);
    const [mine] = await db.query(
      'SELECT code, status FROM agent_referrals WHERE referee_user_id = ?', [userId]);
    const [me] = await db.query('SELECT created_at_millis FROM users WHERE id = ?', [userId]);
    const joined = Number(me[0]?.created_at_millis) || 0;
    const canApply = s.enabled && !mine.length && (!joined || Date.now() - joined <= APPLY_WITHIN) &&
      !(await hasPaidPlan(userId));
    const c = counts[0] || {};
    return {
      enabled: s.enabled,
      code,
      referrerTokens: s.referrerTokens,
      refereeTokens: s.refereeTokens,
      joined: Number(c.joined) || 0,
      awarded: Number(c.awarded) || 0,
      waiting: Number(c.waiting) || 0,
      tokensEarned: Number(c.tokens) || 0,
      usedCode: mine[0]?.code || null,
      canApply,
    };
  }

  /** The BSAT app's routes, mounted under /api with the app's auth. */
  function appRoutes(router, auth) {
    router.get('/referrals/me', auth, async (req, res) => {
      try {
        res.json({ success: true, ...(await summaryFor(req.user.id)) });
      } catch (e) {
        console.error('[referrals] me failed', e.message);
        res.status(500).json({ success: false, message: 'Could not load your invites. Try again.' });
      }
    });
    router.post('/referrals/apply', auth, async (req, res) => {
      try {
        await apply(req.user.id, req.body?.code);
        res.json({ success: true, ...(await summaryFor(req.user.id)) });
      } catch (e) {
        if (e.status) return res.status(e.status).json({ success: false, message: e.message });
        console.error('[referrals] apply failed', e.message);
        res.status(500).json({ success: false, message: 'Could not add the code. Try again.' });
      }
    });
  }

  // ----------------------------------------------------------- BSAT Admin
  /** BSAT Admin routes, mounted on the admin router (after its admin check). */
  function adminRoutes(router, { wrap, audit, fail, int }) {
    router.get('/bsat/referrals', wrap(async (req, res) => {
      await ensureTables();
      const status = String(req.query.status || '');
      const q = String(req.query.q || '').trim();
      const page = Math.max(0, int(req.query.page, 0));
      const where = [];
      const args = [];
      if (['pending', 'held', 'awarded', 'rejected'].includes(status)) {
        where.push('r.status = ?');
        args.push(status);
      }
      if (q) {
        where.push('(a.email LIKE ? OR a.name LIKE ? OR b.email LIKE ? OR b.name LIKE ? OR r.code = ?)');
        const like = `%${q}%`;
        args.push(like, like, like, like, normalizeCode(q));
      }
      const [rows] = await db.query(
        `SELECT r.*, a.email AS referrer_email, a.name AS referrer_name,
           b.email AS referee_email, b.name AS referee_name
         FROM agent_referrals r
         JOIN users a ON a.id = r.referrer_user_id
         JOIN users b ON b.id = r.referee_user_id
         ${where.length ? `WHERE ${where.join(' AND ')}` : ''}
         ORDER BY r.id DESC LIMIT 100 OFFSET ?`, [...args, page * 100]);
      const [totals] = await db.query(
        `SELECT COUNT(*) AS total, SUM(status = 'pending') AS pending, SUM(status = 'held') AS held,
           SUM(status = 'awarded') AS awarded, SUM(status = 'rejected') AS rejected,
           COALESCE(SUM(CASE WHEN status = 'awarded' THEN COALESCE(referrer_tokens, 0) + COALESCE(referee_tokens, 0) END), 0) AS tokens_given
         FROM agent_referrals`);
      const [top] = await db.query(
        `SELECT r.referrer_user_id AS user_id, u.email, u.name, u.agent_code,
           COUNT(*) AS joined, SUM(r.status = 'awarded') AS awarded,
           COALESCE(SUM(CASE WHEN r.status = 'awarded' THEN r.referrer_tokens END), 0) AS tokens
         FROM agent_referrals r JOIN users u ON u.id = r.referrer_user_id
         GROUP BY r.referrer_user_id ORDER BY awarded DESC, joined DESC LIMIT 10`);
      const num = (row) => Object.fromEntries(Object.entries(row).map(([k, v]) =>
        [k, typeof v === 'string' && /^\d+$/.test(v) && !/email|name|code|_id$/.test(k) ? Number(v) : v]));
      res.json({
        success: true,
        settings: await settings(),
        totals: num(totals[0] || {}),
        top: top.map(num),
        referrals: rows.map(num),
      });
    }));

    router.post('/bsat/referrals/settings', wrap(async (req, res) => {
      const s = await saveSettings(req.body || {});
      await audit(req, 'referral_settings', 'bsat', null, s);
      res.json({ success: true, settings: s });
    }));

    async function byId(id) {
      await ensureTables();
      const [rows] = await db.query('SELECT * FROM agent_referrals WHERE id = ?', [int(id, 0)]);
      if (!rows.length) throw fail(404, 'Referral not found');
      return rows[0];
    }

    // Approve a held referral (or a pending one, before the new agent pays).
    router.post('/bsat/referrals/:id/approve', wrap(async (req, res) => {
      const ref = await byId(req.params.id);
      if (!['pending', 'held'].includes(ref.status)) throw fail(400, `This referral is already ${ref.status}`);
      const done = await award(ref, { by: req.admin.email });
      if (!done) throw fail(400, 'Not awarded: the inviting agent has no phone registered yet');
      await audit(req, 'referral_award', 'bsat', `referral ${ref.id}`, {
        referrer: ref.referrer_user_id, referee: ref.referee_user_id,
        referrerTokens: done.referrer_tokens, refereeTokens: done.referee_tokens,
      });
      res.json({ success: true, referral: done });
    }));

    router.post('/bsat/referrals/:id/reject', wrap(async (req, res) => {
      const ref = await byId(req.params.id);
      if (!['pending', 'held'].includes(ref.status)) throw fail(400, `This referral is already ${ref.status}`);
      const note = String(req.body?.note || 'Rejected by admin').slice(0, 255);
      await db.query(
        `UPDATE agent_referrals SET status = 'rejected', note = ?, decided_at_millis = ?, decided_by = ?
         WHERE id = ? AND status IN ('pending', 'held')`, [note, Date.now(), req.admin.email, ref.id]);
      await audit(req, 'referral_reject', 'bsat', `referral ${ref.id}`, { note });
      res.json({ success: true });
    }));
  }

  const api = { ensureTables, settings, saveSettings, codeFor, apply, onPlanPaid, summaryFor, appRoutes, adminRoutes };
  instances.set(db, api);
  return api;
};

function refusal(status, message) {
  return Object.assign(new Error(message), { status });
}

async function push(token, data) {
  if (!token) return false;
  try {
    const admin = require('firebase-admin');
    if (!admin.apps.length) return false;
    await admin.messaging().send({ token, data });
    return true;
  } catch (e) {
    console.error('[referrals] push failed:', e.message);
    return false;
  }
}
