// BSAT online customer rewards: customers see their points and code, redeem a free bundle
// and enter a friend's code on the agent's shop page (bingwa.bsat.co.ke/<agent>), instead of
// texting the agent's phone.
//
// The agent's phones stay the authority for points (they earn them from sales):
//  * they send each customer's balance and code here (POST /rewards/sync), only what changed;
//  * the page reads that copy and files requests (redeem / friend's code);
//  * one of the agent's phones claims a request, does it exactly as it does a texted REDEEM or
//    code, and sends back the answer, which the page shows.
//
// Mounted by server/mpesa/index.js:
//   require('../rewards')(db, router, { auth, throttled, normalizePhone, userByLink });
// See README.md.
'use strict';

const crypto = require('crypto');

const LEASE_MS = 15 * 60 * 1000; // a claimed request comes back if its phone does not answer
const MAX_CLAIMS = 2; // then it fails: never dialed a third time
const ANSWER_WITHIN_MS = 60 * 60 * 1000; // unclaimed this long: no phone is taking requests
const DEVICE_FRESH_MS = 3 * 24 * 3600 * 1000; // a phone silent this long no longer speaks for the shop
const MAX_SYNC_ROWS = 500;

module.exports = (db, router, { auth, throttled, normalizePhone, userByLink }) => {
  const now = () => Date.now();
  const local = (p) => (p ? '0' + String(p).slice(3) : null); // 2547... -> 07...
  const clientIp = (req) => String(req.headers['x-forwarded-for'] || '').split(',')[0].trim() || req.ip;

  // BS4821, bs 4821, BS-4821 -> BS4821; null if not a code.
  function normalizeCode(v) {
    const m = String(v || '').trim().match(/^BS\s?-?(\d{4,5})$/i);
    return m ? `BS${m[1]}` : null;
  }

  function setupProblem(res, e, what) {
    if (e && (e.code === 'ER_NO_SUCH_TABLE' || e.code === 'ER_BAD_FIELD_ERROR')) {
      console.error('[rewards] run server/rewards/migration.sql', e.code, e.message);
      return res.status(503).json({ success: false, message: 'Rewards are not available on this shop yet.' });
    }
    console.error(`[rewards] ${what} failed`, e && e.code, e && e.message);
    return res.status(500).json({ success: false, message: 'Something went wrong. Please try again.' });
  }

  // The shop's rewards settings: the newest phone that has rewards on.
  async function shopSettings(userId) {
    const [rows] = await db.query(
      `SELECT * FROM reward_devices WHERE user_id = ? AND enabled = 1 AND updated_at_millis > ?
        ORDER BY updated_at_millis DESC LIMIT 1`,
      [userId, now() - DEVICE_FRESH_MS]
    );
    return rows[0] || null;
  }

  function settingsView(s) {
    return {
      enabled: true,
      redeemThreshold: s.redeem_threshold,
      pointsPerReferral: s.points_per_referral,
      pointsPerPurchase: s.points_per_purchase,
      minReferralAmount: s.min_referral_amount,
      offerName: s.offer_name || null,
    };
  }

  function requestView(r) {
    if (!r) return null;
    return {
      id: r.public_id,
      kind: r.kind,
      code: r.code,
      // claimed: a phone is working on it; the page shows both as "being processed".
      status: r.status,
      message: r.message,
      createdAt: Number(r.created_at_millis),
    };
  }

  // Requests nobody claimed in time fail with a message the page shows.
  async function expireUnanswered(userId) {
    await db.query(
      `UPDATE reward_requests
          SET status = 'failed', updated_at_millis = ?,
              message = 'The shop could not answer right now. Your points are safe; please try again later.'
        WHERE user_id = ? AND status = 'pending' AND created_at_millis < ?`,
      [now(), userId, now() - ANSWER_WITHIN_MS]
    );
  }

  async function shopFor(req, res) {
    const user = await userByLink(String(req.params.link || ''));
    if (!user) {
      res.status(404).json({ success: false, message: 'Shop not found' });
      return null;
    }
    return user;
  }

  // ================================================================ agent phone

  // {deviceName, settings: {enabled, redeemThreshold, pointsPerReferral, pointsPerPurchase,
  //  minReferralAmount, offerName}, customers: [{phone, points, code}]}
  // A customer with no points and no code is removed.
  router.post('/rewards/sync', auth, async (req, res) => {
    const b = req.body || {};
    const device = String(b.deviceName || '').trim().slice(0, 120) || 'phone';
    const customers = Array.isArray(b.customers) ? b.customers : [];
    if (customers.length > MAX_SYNC_ROWS) {
      return res.status(400).json({ success: false, message: `At most ${MAX_SYNC_ROWS} customers per call` });
    }
    const int = (v, d) => (Number.isInteger(Number(v)) ? Number(v) : d);
    try {
      if (b.settings && typeof b.settings === 'object') {
        const s = b.settings;
        await db.query(
          `INSERT INTO reward_devices
             (user_id, device_name, enabled, redeem_threshold, points_per_referral, points_per_purchase,
              min_referral_amount, offer_name, updated_at_millis)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
           ON DUPLICATE KEY UPDATE enabled = VALUES(enabled), redeem_threshold = VALUES(redeem_threshold),
             points_per_referral = VALUES(points_per_referral), points_per_purchase = VALUES(points_per_purchase),
             min_referral_amount = VALUES(min_referral_amount), offer_name = VALUES(offer_name),
             updated_at_millis = VALUES(updated_at_millis)`,
          [
            req.user.id, device, s.enabled ? 1 : 0,
            Math.max(1, int(s.redeemThreshold, 50)), Math.max(0, int(s.pointsPerReferral, 10)),
            Math.max(0, int(s.pointsPerPurchase, 1)), Math.max(0, int(s.minReferralAmount, 0)),
            s.offerName ? String(s.offerName).slice(0, 120) : null, now(),
          ]
        );
      }
      let saved = 0;
      for (const c of customers) {
        const phone = normalizePhone(c && c.phone);
        if (!phone) continue;
        const points = int(c.points, 0);
        const code = normalizeCode(c.code);
        if (points <= 0 && !code) {
          await db.query('DELETE FROM reward_customers WHERE user_id = ? AND phone = ?', [req.user.id, phone]);
        } else {
          await db.query(
            `INSERT INTO reward_customers (user_id, phone, points, code, updated_at_millis)
             VALUES (?, ?, ?, ?, ?)
             ON DUPLICATE KEY UPDATE points = VALUES(points), code = VALUES(code),
               updated_at_millis = VALUES(updated_at_millis)`,
            [req.user.id, phone, points, code, now()]
          );
        }
        saved++;
      }
      res.json({ success: true, saved });
    } catch (e) {
      setupProblem(res, e, 'sync');
    }
  });

  // Claims up to 10 open requests for this phone to do. A request whose phone went quiet
  // (lease over) is handed out again, at most MAX_CLAIMS times in all.
  // ?wait=N (seconds, at most 25): when nothing is open, the answer waits until a customer
  // asks (checked every second), so the phone answers the shop page at once instead of on
  // its next background round.
  router.get('/rewards/requests', auth, async (req, res) => {
    const token = crypto.randomUUID();
    try {
      const wait = Math.min(25, Math.max(0, Number(req.query.wait) || 0)) * 1000;
      if (wait > 0) {
        let gone = false;
        req.on('close', () => { gone = true; });
        const until = Date.now() + wait;
        while (!gone && Date.now() < until) {
          const [open] = await db.query(
            `SELECT 1 FROM reward_requests
              WHERE user_id = ? AND (status = 'pending' OR (status = 'claimed' AND lease_until_millis < ?))
              LIMIT 1`,
            [req.user.id, now()]
          );
          if (open.length) break;
          await new Promise((r) => setTimeout(r, 1000));
        }
        if (gone) return;
      }
      const t = now();
      await expireUnanswered(req.user.id);
      await db.query(
        `UPDATE reward_requests
            SET status = 'failed', updated_at_millis = ?,
                message = 'The shop could not finish this request. Please contact the agent.'
          WHERE user_id = ? AND status = 'claimed' AND lease_until_millis < ? AND claims >= ?`,
        [t, req.user.id, t, MAX_CLAIMS]
      );
      await db.query(
        `UPDATE reward_requests
            SET status = 'claimed', claim_token = ?, lease_until_millis = ?, claims = claims + 1,
                updated_at_millis = ?
          WHERE user_id = ? AND (status = 'pending' OR (status = 'claimed' AND lease_until_millis < ?))
          ORDER BY id LIMIT 10`,
        [token, t + LEASE_MS, t, req.user.id, t]
      );
      const [rows] = await db.query(
        'SELECT * FROM reward_requests WHERE claim_token = ? AND user_id = ? ORDER BY id',
        [token, req.user.id]
      );
      res.json({
        success: true,
        requests: rows.map((r) => ({
          id: r.public_id, claimToken: token, kind: r.kind, phone: r.phone, code: r.code,
          createdAt: Number(r.created_at_millis),
        })),
      });
    } catch (e) {
      setupProblem(res, e, 'requests');
    }
  });

  // {claimToken, status: 'done' | 'failed', message, customer?: {points, code}}
  router.post('/rewards/requests/:id/result', auth, async (req, res) => {
    const b = req.body || {};
    const status = b.status === 'failed' ? 'failed' : 'done';
    const message = b.message ? String(b.message).slice(0, 500) : null;
    try {
      const [r] = await db.query(
        `UPDATE reward_requests SET status = ?, message = ?, lease_until_millis = NULL, updated_at_millis = ?
          WHERE public_id = ? AND user_id = ? AND claim_token = ? AND status = 'claimed'`,
        [status, message, now(), req.params.id, req.user.id, String(b.claimToken || '')]
      );
      // The new balance, so the page shows it at once.
      if (r.affectedRows === 1 && b.customer && typeof b.customer === 'object') {
        const [rows] = await db.query('SELECT phone FROM reward_requests WHERE public_id = ?', [req.params.id]);
        const points = Number(b.customer.points);
        if (rows[0] && Number.isInteger(points)) {
          await db.query(
            `INSERT INTO reward_customers (user_id, phone, points, code, updated_at_millis) VALUES (?, ?, ?, ?, ?)
             ON DUPLICATE KEY UPDATE points = VALUES(points), code = COALESCE(VALUES(code), code),
               updated_at_millis = VALUES(updated_at_millis)`,
            [req.user.id, rows[0].phone, points, normalizeCode(b.customer.code), now()]
          );
        }
      }
      res.json({ success: true, updated: r.affectedRows === 1 });
    } catch (e) {
      setupProblem(res, e, 'result');
    }
  });

  // ================================================================ shop page (public)

  // ?phone=07... -> the shop's rewards and that customer's points, code and open request.
  router.get('/sitelink/rewards/:link', async (req, res) => {
    const raw = String(req.query.phone || '').trim();
    const phone = raw ? normalizePhone(raw) : null;
    if (raw && !phone) return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number, e.g. 0712 345 678.' });
    if (phone && throttled(`rewards:look:${clientIp(req)}`, 30, 10 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Please wait a few minutes and try again.' });
    }
    try {
      const user = await shopFor(req, res);
      if (!user) return;
      const s = await shopSettings(user.id);
      if (!s) return res.json({ success: true, enabled: false });
      const out = { success: true, ...settingsView(s) };
      if (phone) {
        await expireUnanswered(user.id);
        const [c] = await db.query('SELECT * FROM reward_customers WHERE user_id = ? AND phone = ?', [user.id, phone]);
        const points = c[0] ? c[0].points : 0;
        out.customer = {
          phone: local(phone),
          known: !!c[0],
          points,
          code: c[0] ? c[0].code : null,
          need: Math.max(0, s.redeem_threshold - points),
        };
        // The latest request still open, or answered in the last 10 minutes.
        const [r] = await db.query(
          `SELECT * FROM reward_requests WHERE user_id = ? AND phone = ?
             AND (status IN ('pending', 'claimed') OR updated_at_millis > ?)
           ORDER BY id DESC LIMIT 1`,
          [user.id, phone, now() - 10 * 60 * 1000]
        );
        out.request = requestView(r[0]);
      }
      res.json(out);
    } catch (e) {
      setupProblem(res, e, 'lookup');
    }
  });

  // {phone}: a free bundle for that number, paid with its points. It is always sent to the
  // number that owns the points, so nobody can take another customer's points.
  router.post('/sitelink/rewards/:link/redeem', async (req, res) => {
    const phone = normalizePhone(req.body && req.body.phone);
    if (!phone) return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number, e.g. 0712 345 678.' });
    if (throttled(`rewards:ask:${clientIp(req)}`, 10, 10 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Please wait a few minutes and try again.' });
    }
    try {
      const user = await shopFor(req, res);
      if (!user) return;
      const s = await shopSettings(user.id);
      if (!s) return res.status(404).json({ success: false, message: 'This shop has no rewards right now.' });
      const [open] = await db.query(
        `SELECT * FROM reward_requests WHERE user_id = ? AND phone = ? AND kind = 'redeem'
           AND status IN ('pending', 'claimed') ORDER BY id DESC LIMIT 1`,
        [user.id, phone]
      );
      if (open[0]) return res.json({ success: true, request: requestView(open[0]) });
      const [c] = await db.query('SELECT points FROM reward_customers WHERE user_id = ? AND phone = ?', [user.id, phone]);
      const points = c[0] ? c[0].points : 0;
      if (points < s.redeem_threshold) {
        return res.status(400).json({
          success: false,
          message: `You have ${points} points. You need ${s.redeem_threshold} for a free bundle (${s.redeem_threshold - points} more).`,
        });
      }
      if (throttled(`rewards:redeem:${phone}`, 3, 60 * 60 * 1000)) {
        return res.status(429).json({ success: false, message: 'Too many attempts. Please try again later.' });
      }
      const request = await insertRequest(user.id, phone, 'redeem', null);
      res.json({ success: true, request });
    } catch (e) {
      setupProblem(res, e, 'redeem');
    }
  });

  // {phone, code}: a new customer's friend's code. The friend earns points after the new
  // customer's first purchase (the phone decides, as for a texted code).
  router.post('/sitelink/rewards/:link/code', async (req, res) => {
    const phone = normalizePhone(req.body && req.body.phone);
    const code = normalizeCode(req.body && req.body.code);
    if (!phone) return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number, e.g. 0712 345 678.' });
    if (!code) return res.status(400).json({ success: false, message: 'Enter the code as your friend got it, e.g. BS4821.' });
    if (throttled(`rewards:ask:${clientIp(req)}`, 10, 10 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Please wait a few minutes and try again.' });
    }
    try {
      const user = await shopFor(req, res);
      if (!user) return;
      const s = await shopSettings(user.id);
      if (!s) return res.status(404).json({ success: false, message: 'This shop has no rewards right now.' });
      const [owner] = await db.query(
        'SELECT phone FROM reward_customers WHERE user_id = ? AND code = ? LIMIT 1', [user.id, code]
      );
      if (!owner[0]) return res.status(404).json({ success: false, message: `Code ${code} was not found. Check it with your friend and try again.` });
      if (owner[0].phone === phone) {
        return res.status(400).json({ success: false, message: 'That is your own code. Share it with friends: you earn points when they buy.' });
      }
      const [earlier] = await db.query(
        `SELECT * FROM reward_requests WHERE user_id = ? AND phone = ? AND kind = 'code'
           AND status IN ('pending', 'claimed', 'done') ORDER BY id DESC LIMIT 1`,
        [user.id, phone]
      );
      if (earlier[0]) return res.json({ success: true, request: requestView(earlier[0]) });
      const request = await insertRequest(user.id, phone, 'code', code);
      res.json({ success: true, request });
    } catch (e) {
      setupProblem(res, e, 'code');
    }
  });

  router.get('/sitelink/rewards/request/:id', async (req, res) => {
    try {
      const [rows] = await db.query('SELECT * FROM reward_requests WHERE public_id = ?', [req.params.id]);
      if (!rows[0]) return res.status(404).json({ success: false, message: 'Request not found' });
      await expireUnanswered(rows[0].user_id);
      const [again] = await db.query('SELECT * FROM reward_requests WHERE public_id = ?', [req.params.id]);
      res.json({ success: true, request: requestView(again[0]) });
    } catch (e) {
      setupProblem(res, e, 'request status');
    }
  });

  async function insertRequest(userId, phone, kind, code) {
    const t = now();
    const publicId = crypto.randomUUID();
    await db.query(
      `INSERT INTO reward_requests (public_id, user_id, phone, kind, code, status, created_at_millis, updated_at_millis)
       VALUES (?, ?, ?, ?, ?, 'pending', ?, ?)`,
      [publicId, userId, phone, kind, code, t, t]
    );
    const [rows] = await db.query('SELECT * FROM reward_requests WHERE public_id = ?', [publicId]);
    return requestView(rows[0]);
  }

  return { normalizeCode };
};
