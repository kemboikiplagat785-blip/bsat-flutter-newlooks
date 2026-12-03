// Moving a subscription to a new phone (Subscription screen → "Move from my old phone").
//
// Plans and tokens live on the phone once claimed, so each phone reports what it holds
// (POST /mpesa/subscription/entitlement, every 30 minutes and on the Subscription screen).
// A phone of the same account can then take over another phone's last report:
//
//  1. New phone: GET  /mpesa/subscription/movable   -> the account's other phones and what they hold
//  2. New phone: POST /mpesa/subscription/move      -> the old phone's plans and tokens become a move
//  3. New phone: applies it, POST /mpesa/subscription/moves/:id/applied
//     (GET /mpesa/subscription/moves/pending recovers one if the app closed mid-way)
//  4. Old phone: its next report is answered with movedOut; it clears what was moved and
//     confirms with POST /mpesa/subscription/entitlement/cleared. Until then its reports are
//     not stored, so its old plans cannot be moved twice.
//
// Limits: same account only, one move per account every MOVE_COOLDOWN_DAYS, and nothing more
// than the account has paid for (plan days per tier in the last MAX_REMAINING_DAYS, tokens
// bought). A phone that never goes online again keeps its local copy; the move does not depend
// on it. See README.md, "Moving a subscription to a new phone".
'use strict';

const crypto = require('crypto');

const DAY_MS = 24 * 3600 * 1000;
const MOVE_COOLDOWN_DAYS = 30;
const MAX_REMAINING_DAYS = 400; // same bound as the app (payments.dart, _maxPlausibleRemaining)
const TIERS = new Set(['Offline', 'Online', 'Online +']);

function parseJson(raw, fallback) {
  let v = raw;
  for (let i = 0; i < 3 && typeof v === 'string'; i++) {
    try { v = JSON.parse(v); } catch (_) { return fallback; }
  }
  return v == null ? fallback : v;
}

/** Plans still running at [now], one per tier (the latest end), cleaned. */
function activePlans(raw, now) {
  const byTier = new Map();
  for (const p of Array.isArray(raw) ? raw : []) {
    const tier = String(p?.tier || '');
    const till = Math.floor(Number(p?.till));
    const planId = Math.floor(Number(p?.planId));
    if (!TIERS.has(tier) || !Number.isFinite(till) || till <= now) continue;
    const capped = Math.min(till, now + MAX_REMAINING_DAYS * DAY_MS);
    const prev = byTier.get(tier);
    if (!prev || capped > prev.till) {
      byTier.set(tier, { tier, planId: Number.isFinite(planId) ? planId : -1, till: capped });
    }
  }
  return [...byTier.values()];
}

function cleanTokens(v) {
  const n = Math.floor(Number(v));
  return Number.isFinite(n) && n > 0 ? Math.min(n, 1e7) : 0;
}

module.exports = (db, router, { auth, onSubscriptionMoved = async () => {} }) => {
  async function ownDevice(userId, deviceName, conn = db) {
    const name = String(deviceName || '').trim();
    if (!name) return null;
    const [rows] = await conn.query(
      'SELECT id, device_name, model FROM devices WHERE device_name = ? AND user_id = ? ORDER BY id DESC LIMIT 1',
      [name, userId]
    );
    return rows[0] || null;
  }

  function moveView(row) {
    return {
      id: row.public_id,
      fromDeviceName: row.from_device_name,
      plans: parseJson(row.plans, []),
      tokens: Number(row.tokens) || 0,
      createdAt: Number(row.created_at_millis),
    };
  }

  // What the account paid for: plan days per tier in the last MAX_REMAINING_DAYS, and tokens.
  async function paidLimits(userId, conn) {
    const since = Date.now() - MAX_REMAINING_DAYS * DAY_MS;
    const [plans] = await conn.query(
      `SELECT tier, SUM(days) AS days FROM mpesa_payments
        WHERE purpose = 'subscription' AND status = 'paid' AND created_at_millis >= ?
          AND ((user_id = ? AND for_device_id IS NULL) OR for_user_id = ?)
        GROUP BY tier`,
      [since, userId, userId]
    );
    const [tokens] = await conn.query(
      `SELECT COALESCE(SUM(tokens), 0) AS tokens FROM mpesa_payments
        WHERE purpose = 'tokens' AND status = 'paid'
          AND ((user_id = ? AND for_device_id IS NULL) OR for_user_id = ?)`,
      [userId, userId]
    );
    return {
      daysByTier: new Map(plans.map((r) => [r.tier, Number(r.days) || 0])),
      tokens: Number(tokens[0]?.tokens) || 0,
    };
  }

  // A phone reports the plans and tokens it holds. Answered with movedOut while a move away
  // from it has not been cleared on it yet (its report is then not stored).
  router.post('/mpesa/subscription/entitlement', auth, async (req, res) => {
    try {
      const device = await ownDevice(req.user.id, req.body?.deviceName);
      if (!device) return res.status(404).json({ success: false, message: 'This phone is not registered on your account' });
      const [rows] = await db.query(
        `SELECT t.public_id, t.plans, t.tokens, t.created_at_millis
           FROM device_entitlements e JOIN subscription_transfers t ON t.id = e.moved_out_transfer_id
          WHERE e.device_id = ?`,
        [device.id]
      );
      if (rows[0]) {
        return res.json({
          success: true,
          movedOut: {
            id: rows[0].public_id,
            plans: parseJson(rows[0].plans, []),
            tokens: Number(rows[0].tokens) || 0,
            movedAt: Number(rows[0].created_at_millis),
          },
        });
      }
      const now = Date.now();
      await db.query(
        `INSERT INTO device_entitlements (device_id, user_id, plans, tokens, reported_at_millis)
         VALUES (?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE user_id = VALUES(user_id), plans = VALUES(plans),
           tokens = VALUES(tokens), reported_at_millis = VALUES(reported_at_millis)`,
        [device.id, req.user.id, JSON.stringify(activePlans(req.body?.plans, now)),
          cleanTokens(req.body?.tokens), now]
      );
      res.json({ success: true, movedOut: null });
    } catch (e) {
      console.error('[transfer] entitlement report failed', e.message);
      res.status(500).json({ success: false, message: 'Could not save this phone\'s subscription' });
    }
  });

  // The old phone cleared what was moved away from it: it reports normally again.
  router.post('/mpesa/subscription/entitlement/cleared', auth, async (req, res) => {
    try {
      const device = await ownDevice(req.user.id, req.body?.deviceName);
      if (!device) return res.status(404).json({ success: false, message: 'This phone is not registered on your account' });
      const now = Date.now();
      const [r] = await db.query(
        `UPDATE device_entitlements e JOIN subscription_transfers t ON t.id = e.moved_out_transfer_id
            SET e.moved_out_transfer_id = NULL, e.plans = '[]', e.tokens = 0, e.reported_at_millis = ?,
                t.source_cleared_at_millis = ?
          WHERE e.device_id = ? AND t.public_id = ?`,
        [now, now, device.id, String(req.body?.moveId || '')]
      );
      res.json({ success: true, cleared: r.affectedRows > 0 });
    } catch (e) {
      console.error('[transfer] clear failed', e.message);
      res.status(500).json({ success: false, message: 'Could not confirm' });
    }
  });

  // The account's other phones whose last report holds a running plan or tokens.
  router.get('/mpesa/subscription/movable', auth, async (req, res) => {
    try {
      const me = await ownDevice(req.user.id, req.query.deviceName);
      const now = Date.now();
      const [rows] = await db.query(
        `SELECT d.device_name, d.model, e.plans, e.tokens, e.reported_at_millis
           FROM device_entitlements e JOIN devices d ON d.id = e.device_id
          WHERE e.user_id = ? AND d.user_id = ? AND e.moved_out_transfer_id IS NULL AND d.id <> ?
          ORDER BY e.reported_at_millis DESC`,
        [req.user.id, req.user.id, me ? me.id : -1]
      );
      const [last] = await db.query(
        'SELECT MAX(created_at_millis) AS at FROM subscription_transfers WHERE user_id = ?',
        [req.user.id]
      );
      const lastMove = Number(last[0]?.at) || 0;
      res.json({
        success: true,
        nextMoveAt: lastMove ? lastMove + MOVE_COOLDOWN_DAYS * DAY_MS : null,
        phones: rows
          .map((r) => ({
            deviceName: r.device_name,
            model: r.model,
            plans: activePlans(parseJson(r.plans, []), now),
            tokens: Number(r.tokens) || 0,
            reportedAt: Number(r.reported_at_millis),
          }))
          .filter((p) => p.plans.length > 0 || p.tokens > 0),
      });
    } catch (e) {
      console.error('[transfer] movable failed', e.message);
      res.status(500).json({ success: false, message: 'Could not list your phones' });
    }
  });

  // Moves the old phone's last reported plans and tokens to this phone.
  router.post('/mpesa/subscription/move', auth, async (req, res) => {
    const conn = await db.getConnection();
    let moved = null;
    try {
      await conn.beginTransaction();
      const to = await ownDevice(req.user.id, req.body?.toDeviceName, conn);
      const from = await ownDevice(req.user.id, req.body?.fromDeviceName, conn);
      const fail = async (status, message) => {
        await conn.rollback();
        res.status(status).json({ success: false, message });
      };
      if (!to) return await fail(404, 'This phone is not registered on your account. Register it under Online Management first.');
      if (!from) return await fail(404, 'That phone is not on your account.');
      if (from.id === to.id) return await fail(400, 'Choose your old phone, not this one.');

      const now = Date.now();
      // Locks the account's moves, so two at once cannot both pass the cooldown.
      const [last] = await conn.query(
        'SELECT MAX(created_at_millis) AS at FROM subscription_transfers WHERE user_id = ? FOR UPDATE',
        [req.user.id]
      );
      const lastMove = Number(last[0]?.at) || 0;
      if (lastMove && now - lastMove < MOVE_COOLDOWN_DAYS * DAY_MS) {
        const next = new Date(lastMove + MOVE_COOLDOWN_DAYS * DAY_MS).toISOString().slice(0, 10);
        return await fail(429, `A subscription can be moved once every ${MOVE_COOLDOWN_DAYS} days. Next move: ${next}.`);
      }
      const [ents] = await conn.query(
        'SELECT plans, tokens, moved_out_transfer_id FROM device_entitlements WHERE device_id = ? AND user_id = ? FOR UPDATE',
        [from.id, req.user.id]
      );
      const ent = ents[0];
      if (!ent) return await fail(404, 'That phone has not reported a subscription. Open BSAT on it while online, then try again.');
      if (ent.moved_out_transfer_id != null) return await fail(409, 'That phone\'s subscription was already moved.');

      const limits = await paidLimits(req.user.id, conn);
      const plans = activePlans(parseJson(ent.plans, []), now)
        .map((p) => {
          const paidDays = limits.daysByTier.get(p.tier) || 0;
          return { ...p, till: Math.min(p.till, now + paidDays * DAY_MS) };
        })
        .filter((p) => p.till > now);
      const tokens = Math.min(Number(ent.tokens) || 0, limits.tokens);
      if (!plans.length && tokens <= 0) return await fail(400, 'That phone has no running plan or tokens to move.');

      const publicId = crypto.randomUUID();
      const [ins] = await conn.query(
        `INSERT INTO subscription_transfers
           (public_id, user_id, from_device_id, to_device_id, plans, tokens, created_at_millis)
         VALUES (?, ?, ?, ?, ?, ?, ?)`,
        [publicId, req.user.id, from.id, to.id, JSON.stringify(plans), tokens, now]
      );
      await conn.query(
        'UPDATE device_entitlements SET moved_out_transfer_id = ? WHERE device_id = ?',
        [ins.insertId, from.id]
      );
      await conn.commit();
      moved = { id: publicId, fromDeviceId: from.id };
      res.json({
        success: true,
        move: { id: publicId, fromDeviceName: from.device_name, plans, tokens, createdAt: now },
      });
    } catch (e) {
      try { await conn.rollback(); } catch (_) {}
      console.error('[transfer] move failed', e.message);
      if (!res.headersSent) res.status(500).json({ success: false, message: 'Could not move the subscription' });
    } finally {
      conn.release();
    }
    // Tells the old phone at once (FCM { type: 'subscription_moved' }) when the server wires it.
    if (moved) {
      onSubscriptionMoved({ deviceId: moved.fromDeviceId })
        .catch((err) => console.error('[transfer] onSubscriptionMoved failed', err.message));
    }
  });

  // Moves to this phone not yet applied on it (the app closed mid-way).
  router.get('/mpesa/subscription/moves/pending', auth, async (req, res) => {
    try {
      const me = await ownDevice(req.user.id, req.query.deviceName);
      if (!me) return res.json({ success: true, moves: [] });
      const [rows] = await db.query(
        `SELECT t.*, d.device_name AS from_device_name FROM subscription_transfers t
           JOIN devices d ON d.id = t.from_device_id
          WHERE t.to_device_id = ? AND t.user_id = ? AND t.applied_at_millis IS NULL ORDER BY t.id`,
        [me.id, req.user.id]
      );
      res.json({ success: true, moves: rows.map(moveView) });
    } catch (e) {
      console.error('[transfer] pending moves failed', e.message);
      res.status(500).json({ success: false, message: 'Could not check moved subscriptions' });
    }
  });

  router.post('/mpesa/subscription/moves/:id/applied', auth, async (req, res) => {
    try {
      const me = await ownDevice(req.user.id, req.body?.deviceName);
      if (!me) return res.status(404).json({ success: false, message: 'This phone is not registered on your account' });
      const [r] = await db.query(
        `UPDATE subscription_transfers SET applied_at_millis = ?
          WHERE public_id = ? AND to_device_id = ? AND user_id = ? AND applied_at_millis IS NULL`,
        [Date.now(), req.params.id, me.id, req.user.id]
      );
      res.json({ success: true, applied: r.affectedRows === 1 });
    } catch (e) {
      console.error('[transfer] applied failed', e.message);
      res.status(500).json({ success: false, message: 'Could not confirm' });
    }
  });
};

module.exports.activePlans = activePlans;
module.exports.MOVE_COOLDOWN_DAYS = MOVE_COOLDOWN_DAYS;
