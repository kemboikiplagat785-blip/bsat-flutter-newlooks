// BSAT M-Pesa module: drop into the API server and mount with
//   const mpesa = require('./mpesa')(db, JWT_SECRET);
//   app.use('/api', mpesa);
// See README.md for setup.
'use strict';

const crypto = require('crypto');
const express = require('express');
const jwt = require('jsonwebtoken');
const daraja = require('./daraja');
const secrets = require('./secrets');
const { SUBSCRIPTION_PLANS, TOKEN_PACKS } = require('./plans');

const PENDING_QUERY_AFTER_MS = 20 * 1000; // ask Daraja if no callback after 20s
const QUERY_EVERY_MS = 15 * 1000;
const GIVE_UP_AFTER_MS = 10 * 60 * 1000; // pending this long without an answer -> failed

module.exports = (db, JWT_SECRET, options = {}) => {
  const router = express.Router();
  // Optional hook so the server can push an FCM message to the agent's phone when a
  // shop order is paid: onShopOrderPaid({ userId, order }) => Promise
  const onShopOrderPaid = options.onShopOrderPaid || (async () => {});
  // Optional hook to push an FCM data message ({ type: 'subscription_gift' }) to a phone
  // that another phone paid a plan or token pack for, so it applies it at once:
  // onPaidForDevice({ deviceId /* devices.id */, payment }) => Promise
  const onPaidForDevice = options.onPaidForDevice || (async () => {});
  let sms = null; // bulk SMS module (set at the bottom), credits paid SMS top-ups
  // Agent referrals: a new agent's first paid plan earns the inviting agent tokens.
  const referrals = require('../referrals')(db);

  // ---------------------------------------------------------------- helpers
  function auth(req, res, next) {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ success: false, message: 'No token' });
    try {
      req.user = jwt.verify(token, JWT_SECRET);
      next();
    } catch (_) {
      res.status(401).json({ success: false, message: 'Invalid token' });
    }
  }

  // Safaricom numbers only: 07XXXXXXXX / 01XXXXXXXX / 2547... / +2547... -> 2547XXXXXXXX
  function normalizePhone(v) {
    const s = String(v || '').replace(/[\s-]/g, '');
    let m;
    if ((m = s.match(/^0([17]\d{8})$/))) return '254' + m[1];
    if ((m = s.match(/^\+?254([17]\d{8})$/))) return '254' + m[1];
    if ((m = s.match(/^([17]\d{8})$/))) return '254' + m[1];
    return null;
  }

  // offer_data may be an object, a JSON string, or (MariaDB JSON = LONGTEXT) a
  // JSON string that itself contains JSON. Unwrap until we reach an object.
  function parseJson(raw) {
    let v = raw;
    for (let i = 0; i < 3 && typeof v === 'string'; i++) {
      try { v = JSON.parse(v); } catch (_) { return {}; }
    }
    return v && typeof v === 'object' ? v : {};
  }

  function callbackUrl() {
    const base = (process.env.MPESA_CALLBACK_BASE || '').replace(/\/+$/, '');
    const token = process.env.MPESA_CALLBACK_TOKEN || '';
    if (!base || !token) throw new Error('MPESA_CALLBACK_BASE / MPESA_CALLBACK_TOKEN not set');
    return `${base}/api/mpesa/callback/${token}`;
  }

  function bsatCreds() {
    const c = {
      consumerKey: process.env.MPESA_CONSUMER_KEY,
      consumerSecret: process.env.MPESA_CONSUMER_SECRET,
      passkey: process.env.MPESA_PASSKEY,
      shortCode: process.env.MPESA_SHORTCODE, // store number for a Till
      partyB: process.env.MPESA_TILL_NUMBER || process.env.MPESA_SHORTCODE,
      type: (process.env.MPESA_TYPE || 'till').toLowerCase(),
    };
    if (!c.consumerKey || !c.consumerSecret || !c.passkey || !c.shortCode || !c.partyB) {
      throw new Error('BSAT M-Pesa credentials are not configured in .env');
    }
    return c;
  }

  // The agent's own Till + Daraja keys.
  async function agentOwnCreds(userId) {
    const [rows] = await db.query('SELECT * FROM agent_mpesa_config WHERE user_id = ?', [userId]);
    const r = rows[0];
    if (!r || !r.consumer_key_enc || !r.consumer_secret_enc || !r.passkey_enc || !r.till_number || !r.store_number) {
      return null;
    }
    return {
      consumerKey: secrets.decrypt(r.consumer_key_enc),
      consumerSecret: secrets.decrypt(r.consumer_secret_enc),
      passkey: secrets.decrypt(r.passkey_enc),
      shortCode: r.store_number,
      partyB: r.till_number,
      type: 'till',
    };
  }

  // Shop sales are always paid into the agent's own Till (BSAT never holds
  // agents' money). Returns null when online payments are off or not set up.
  async function shopPaymentFor(userId) {
    const [rows] = await db.query('SELECT enabled FROM agent_mpesa_config WHERE user_id = ?', [userId]);
    if (!rows[0] || !rows[0].enabled) return null;
    return agentOwnCreds(userId);
  }

  async function credsFor(row) {
    return row.purpose === 'shop' ? agentOwnCreds(row.user_id) : bsatCreds();
  }

  function publicView(row) {
    return {
      id: row.public_id,
      purpose: row.purpose,
      status: row.status,
      amount: row.amount,
      planId: row.plan_id,
      tier: row.tier,
      days: row.days,
      tokens: row.tokens,
      receipt: row.mpesa_receipt,
      message: row.result_desc,
      claimed: !!row.claimed_at_millis,
      claimedAt: row.claimed_at_millis ? Number(row.claimed_at_millis) : null,
      createdAt: Number(row.created_at_millis),
      // Paid for another phone: the payer's phone must not apply it.
      forAnotherDevice: row.for_device_id != null,
    };
  }

  // The phone a plan is bought for: any registered BSAT phone the payer picked
  // from their paired phones, by its device name (unique across all accounts;
  // device_id is not: it is the Android build number). Paying for a phone only
  // gives it something, so knowing its name is enough.
  async function targetDevice(req) {
    const deviceName = String(req.body?.forDeviceName || '').trim();
    if (!deviceName) return { none: true };
    const [rows] = await db.query(
      'SELECT id, user_id FROM devices WHERE device_name = ? ORDER BY id DESC LIMIT 1',
      [deviceName]
    );
    return rows[0] ? { device: rows[0] } : { missing: true };
  }

  // Rows this phone may apply: its account's own (not bought for another phone),
  // and ones another phone bought for this very phone (deviceName = its name).
  const CLAIMABLE = `((user_id = ? AND for_device_id IS NULL) OR
      (for_user_id = ? AND for_device_id IN (SELECT id FROM devices WHERE device_name = ? AND user_id = ?)))`;
  const claimableParams = (userId, deviceName) => [userId, userId, String(deviceName || ''), userId];

  // In-memory throttle: stops one number or IP from spamming PIN prompts.
  const recent = new Map();
  function throttled(key, limit, windowMs) {
    const now = Date.now();
    const hits = (recent.get(key) || []).filter((t) => now - t < windowMs);
    hits.push(now);
    recent.set(key, hits);
    if (recent.size > 5000) for (const [k, v] of recent) if (!v.some((t) => now - t < windowMs)) recent.delete(k);
    return hits.length > limit;
  }

  async function startPayment({ creds, row, description }) {
    const now = Date.now();
    const publicId = crypto.randomUUID();
    const [ins] = await db.query(
      `INSERT INTO mpesa_payments
        (public_id, purpose, user_id, for_device_id, for_user_id, plan_id, tier, days, tokens, offer_id,
         offer_snapshot, amount, payer_phone, recipient_phone, status, created_at_millis, updated_at_millis)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)`,
      [publicId, row.purpose, row.user_id, row.for_device_id ?? null, row.for_user_id ?? null,
        row.plan_id ?? null, row.tier ?? null, row.days ?? null,
        row.tokens ?? null,
        row.offer_id ?? null, row.offer_snapshot ? JSON.stringify(row.offer_snapshot) : null,
        row.amount, row.payer_phone, row.recipient_phone ?? null, now, now]
    );
    try {
      const stk = await daraja.stkPush(creds, {
        phone: row.payer_phone,
        amount: row.amount,
        accountReference: row.purpose === 'shop' ? 'Bingwa' : 'BSAT',
        description,
        callbackUrl: callbackUrl(),
      });
      await db.query(
        'UPDATE mpesa_payments SET merchant_request_id = ?, checkout_request_id = ?, updated_at_millis = ? WHERE id = ?',
        [stk.merchantRequestId, stk.checkoutRequestId, Date.now(), ins.insertId]
      );
      return { publicId, customerMessage: stk.customerMessage };
    } catch (err) {
      await db.query(
        "UPDATE mpesa_payments SET status = 'failed', result_desc = ?, updated_at_millis = ? WHERE id = ?",
        [String(err.message).slice(0, 255), Date.now(), ins.insertId]
      );
      console.error('[mpesa] STK push failed', err.code, err.message, err.details || '');
      throw err;
    }
  }

  // fromCallback: Safaricom's callback is authoritative, so a "paid" callback may also
  // correct a payment that a status query had already given up on (marked failed).
  async function applyResult(row, { state, resultCode, resultDesc, receipt }, { fromCallback = false } = {}) {
    if (state === 'pending') return row;
    const canOverride = fromCallback && state === 'paid' && row.status === 'failed';
    if (row.status !== 'pending' && !canOverride) return row;
    await db.query(
      `UPDATE mpesa_payments SET status = ?, result_code = ?, result_desc = ?,
         mpesa_receipt = COALESCE(?, mpesa_receipt), updated_at_millis = ?
       WHERE id = ? AND status = ?`,
      [state, resultCode, resultDesc ? String(resultDesc).slice(0, 255) : null, receipt || null, Date.now(), row.id, row.status]
    );
    const [rows] = await db.query('SELECT * FROM mpesa_payments WHERE id = ?', [row.id]);
    const updated = rows[0];
    if (updated.purpose === 'shop' && updated.status === 'paid' && row.status !== 'paid') {
      onShopOrderPaid({ userId: updated.user_id, order: shopOrderView(updated) })
        .catch((e) => console.error('[mpesa] onShopOrderPaid failed', e.message));
    }
    if (updated.purpose === 'sms' && updated.status === 'paid' && row.status !== 'paid' && sms) {
      sms.creditTopup(updated).catch((e) => console.error('[mpesa] SMS top-up credit failed', e.message));
    }
    if (updated.purpose === 'subscription' && updated.status === 'paid' && row.status !== 'paid') {
      referrals.onPlanPaid(updated).catch((e) => console.error('[mpesa] referral award failed', e.message));
    }
    if (updated.for_device_id != null && updated.status === 'paid' && row.status !== 'paid') {
      onPaidForDevice({ deviceId: updated.for_device_id, payment: publicView(updated) })
        .catch((e) => console.error('[mpesa] onPaidForDevice failed', e.message));
    }
    return updated;
  }

  // If Safaricom's callback never arrived, ask Daraja directly (rate-limited per payment).
  async function reconcile(row) {
    if (row.status !== 'pending' || !row.checkout_request_id) return row;
    const now = Date.now();
    const age = now - Number(row.created_at_millis);
    if (age < PENDING_QUERY_AFTER_MS) return row;
    if (row.last_query_at_millis && now - Number(row.last_query_at_millis) < QUERY_EVERY_MS) return row;
    await db.query('UPDATE mpesa_payments SET last_query_at_millis = ? WHERE id = ?', [now, row.id]);
    try {
      const creds = await credsFor(row);
      if (!creds) return row;
      const q = await daraja.stkQuery(creds, row.checkout_request_id);
      if (q.state === 'pending' && age > GIVE_UP_AFTER_MS) {
        return applyResult(row, { state: 'failed', resultCode: null, resultDesc: 'No response from M-Pesa' });
      }
      return applyResult(row, q);
    } catch (e) {
      console.error('[mpesa] STK query failed', e.message);
      return row;
    }
  }

  function shopOrderView(row) {
    const offer = parseJson(row.offer_snapshot);
    return {
      id: row.public_id,
      status: row.status,
      amount: row.amount,
      offerId: row.offer_id,
      offer,
      recipientPhone: row.recipient_phone,
      payerPhone: row.payer_phone,
      receipt: row.mpesa_receipt,
      paidAt: Number(row.updated_at_millis),
      delivered: !!row.claimed_at_millis,
    };
  }

  // ------------------------------------------------- Safaricom callback (public)
  router.post('/mpesa/callback/:token', async (req, res) => {
    // Always ACK so Safaricom doesn't retry; ignore anything that isn't ours.
    res.json({ ResultCode: 0, ResultDesc: 'Accepted' });
    try {
      if (req.params.token !== process.env.MPESA_CALLBACK_TOKEN) return;
      const cb = req.body?.Body?.stkCallback;
      if (!cb?.CheckoutRequestID) return;
      const [rows] = await db.query('SELECT * FROM mpesa_payments WHERE checkout_request_id = ?', [cb.CheckoutRequestID]);
      if (!rows.length) return;
      const row = rows[0];
      const items = Object.fromEntries((cb.CallbackMetadata?.Item || []).map((i) => [i.Name, i.Value]));
      let { state } = daraja.classifyResult(Number(cb.ResultCode));
      let desc = cb.ResultDesc;
      if (state === 'paid' && items.Amount !== undefined && Number(items.Amount) < row.amount) {
        state = 'failed';
        desc = `Amount mismatch: paid ${items.Amount}, expected ${row.amount}`;
      }
      await applyResult(row, {
        state,
        resultCode: Number(cb.ResultCode),
        resultDesc: desc,
        receipt: items.MpesaReceiptNumber,
      }, { fromCallback: true });
    } catch (e) {
      console.error('[mpesa] callback handling failed', e);
    }
  });

  // ------------------------------------------------------------ Subscriptions
  // Start paying for a BSAT subscription plan into BSAT's Till.
  router.post('/mpesa/subscription/stk', auth, async (req, res) => {
    const plan = SUBSCRIPTION_PLANS[Number(req.body?.planId)];
    if (!plan) return res.status(400).json({ success: false, message: 'Unknown plan' });
    const phone = normalizePhone(req.body?.phone);
    if (!phone) return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number' });
    if (throttled(`sub:${req.user.id}`, 5, 5 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Wait a few minutes and try again.' });
    }
    const target = await targetDevice(req);
    if (target.missing) {
      return res.status(404).json({ success: false, message: 'That phone is not registered with BSAT Online.' });
    }
    try {
      const { publicId, customerMessage } = await startPayment({
        creds: bsatCreds(),
        description: 'BSAT plan',
        row: {
          purpose: 'subscription', user_id: req.user.id, plan_id: Number(req.body.planId),
          tier: plan.tier, days: plan.days, amount: plan.amount, payer_phone: phone,
          for_device_id: target.device?.id, for_user_id: target.device?.user_id,
        },
      });
      res.json({ success: true, paymentId: publicId, message: customerMessage || 'Check your phone and enter your M-Pesa PIN.' });
    } catch (e) {
      res.status(502).json({ success: false, message: e.message || 'Could not start M-Pesa payment' });
    }
  });

  // Start paying for a token pack (offline/online requests) into BSAT's Till.
  router.post('/mpesa/tokens/stk', auth, async (req, res) => {
    const pack = TOKEN_PACKS[Number(req.body?.packId)];
    if (!pack) return res.status(400).json({ success: false, message: 'Unknown token pack' });
    const phone = normalizePhone(req.body?.phone);
    if (!phone) return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number' });
    if (throttled(`tok:${req.user.id}`, 5, 5 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Wait a few minutes and try again.' });
    }
    const target = await targetDevice(req);
    if (target.missing) {
      return res.status(404).json({ success: false, message: 'That phone is not registered with BSAT Online.' });
    }
    try {
      const { publicId, customerMessage } = await startPayment({
        creds: bsatCreds(),
        description: 'BSAT tokens',
        row: {
          purpose: 'tokens', user_id: req.user.id, plan_id: Number(req.body.packId),
          tokens: pack.tokens, amount: pack.amount, payer_phone: phone,
          for_device_id: target.device?.id, for_user_id: target.device?.user_id,
        },
      });
      res.json({ success: true, paymentId: publicId, message: customerMessage || 'Check your phone and enter your M-Pesa PIN.' });
    } catch (e) {
      res.status(502).json({ success: false, message: e.message || 'Could not start M-Pesa payment' });
    }
  });

  // Status of one of the caller's payments (app polls this after the PIN prompt).
  router.get('/mpesa/payments/:id', auth, async (req, res) => {
    const [rows] = await db.query('SELECT * FROM mpesa_payments WHERE public_id = ? AND user_id = ?', [req.params.id, req.user.id]);
    if (!rows.length) return res.status(404).json({ success: false, message: 'Payment not found' });
    const row = await reconcile(rows[0]);
    res.json({ success: true, payment: publicView(row) });
  });

  // App calls this after it has applied a paid plan or token pack locally, so it is applied once.
  // Body { deviceName } (this phone's name) claims one another phone bought for it.
  router.post('/mpesa/payments/:id/claim', auth, async (req, res) => {
    const [r] = await db.query(
      `UPDATE mpesa_payments SET claimed_at_millis = ?, updated_at_millis = ?
       WHERE public_id = ? AND ${CLAIMABLE} AND purpose IN ('subscription', 'tokens') AND status = 'paid'
         AND claimed_at_millis IS NULL`,
      [Date.now(), Date.now(), req.params.id, ...claimableParams(req.user.id, req.body?.deviceName)]
    );
    res.json({ success: true, claimed: r.affectedRows === 1 });
  });

  // Paid plans and token packs not yet applied on a device (recovers a payment if the app
  // closed mid-way). Older apps skip the 'tokens' rows, so they stay unclaimed for newer ones.
  // ?deviceName= (this phone's name) also lists the ones another phone bought for it.
  router.get('/mpesa/subscription/unclaimed', auth, async (req, res) => {
    const [rows] = await db.query(
      `SELECT * FROM mpesa_payments WHERE ${CLAIMABLE} AND purpose IN ('subscription', 'tokens')
         AND status = 'paid' AND claimed_at_millis IS NULL ORDER BY id`,
      claimableParams(req.user.id, req.query.deviceName)
    );
    res.json({ success: true, payments: rows.map(publicView) });
  });

  // -------------------------------------------------------- Shop (public page)
  router.post('/sitelink/purchase', async (req, res) => {
    const { linkExtension, offerId } = req.body || {};
    const recipient = normalizePhone(req.body?.phone);
    const payer = normalizePhone(req.body?.mpesaNumber || req.body?.phone);
    if (!linkExtension || !offerId) return res.status(400).json({ success: false, message: 'Missing offer' });
    if (!recipient || !payer) return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number, e.g. 0712 345 678.' });
    // Behind nginx/Passenger req.ip is the proxy; use the real client address.
    const clientIp = String(req.headers['x-forwarded-for'] || '').split(',')[0].trim() || req.ip;
    if (throttled(`shop:ip:${clientIp}`, 30, 10 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Please wait a few minutes and try again.' });
    }
    try {
      const [offers] = await db.query(
        'SELECT * FROM online_offers WHERE id = ? AND LOWER(link_extension) = LOWER(?)',
        [offerId, String(linkExtension)]
      );
      if (!offers.length) return res.status(404).json({ success: false, message: 'This offer is no longer available.' });
      const offer = offers[0];
      const data = parseJson(offer.offer_data);
      const amount = Number(data.amount);
      if (!Number.isInteger(amount) || amount < 1) {
        return res.status(400).json({ success: false, message: 'This offer has an invalid price. Please contact the agent.' });
      }
      const creds = await shopPaymentFor(offer.user_id);
      if (!creds) {
        return res.status(404).json({ success: false, message: 'Online M-Pesa payments are not switched on for this shop yet. Please contact the agent.' });
      }
      // Only real PIN prompts count toward the per-number limit.
      if (throttled(`shop:payer:${payer}`, 3, 3 * 60 * 1000)) {
        return res.status(429).json({ success: false, message: 'Too many attempts. Please wait a few minutes and try again.' });
      }
      const { publicId, customerMessage } = await startPayment({
        creds,
        description: 'Bundle',
        row: {
          purpose: 'shop', user_id: offer.user_id, offer_id: offer.id, offer_snapshot: data,
          amount, payer_phone: payer, recipient_phone: recipient,
        },
      });
      res.json({ success: true, orderId: publicId, message: customerMessage || 'Check your phone and enter your M-Pesa PIN.' });
    } catch (e) {
      res.status(502).json({ success: false, message: 'Could not send the M-Pesa prompt. Please try again.' });
    }
  });

  // Public order status for the shop page (the id is an unguessable UUID).
  router.get('/sitelink/purchase/:id', async (req, res) => {
    const [rows] = await db.query("SELECT * FROM mpesa_payments WHERE public_id = ? AND purpose = 'shop'", [req.params.id]);
    if (!rows.length) return res.status(404).json({ success: false, message: 'Order not found' });
    const row = await reconcile(rows[0]);
    res.json({
      success: true,
      status: row.status,
      delivered: row.delivery_status === 'delivered',
      message: row.result_desc,
      // What the agent's phone reported: processing / delivered / failed (null = not yet).
      delivery: { status: row.delivery_status || null, message: row.delivery_message || null },
      recipientPhone: row.recipient_phone,
    });
  });

  // ------------------------------------------- Agent phone: WhatsApp / SMS bot
  // The agent's sales bot asks for a PIN prompt to the agent's own Till (the
  // same keys and switch as the online shop). Stored as a 'shop' payment: it is
  // the agent's money, and if the phone's bot misses the Till SMS, the shop
  // claim still delivers it to recipientPhone. The phone polls
  // GET /mpesa/payments/:id for the result.
  router.post('/mpesa/bot/stk', auth, async (req, res) => {
    const payer = normalizePhone(req.body?.payerPhone);
    const recipient = normalizePhone(req.body?.recipientPhone || req.body?.payerPhone);
    const amount = Number(req.body?.amount);
    if (!payer || !recipient) return res.status(400).json({ success: false, message: 'Invalid phone number' });
    if (!Number.isInteger(amount) || amount < 1 || amount > 150000) {
      return res.status(400).json({ success: false, message: 'Invalid amount' });
    }
    try {
      const creds = await shopPaymentFor(req.user.id);
      if (!creds) {
        return res.status(409).json({ success: false, notConfigured: true, message: 'Online M-Pesa payments are not set up or are off.' });
      }
      if (throttled(`bot:user:${req.user.id}`, 60, 10 * 60 * 1000) || throttled(`bot:payer:${payer}`, 3, 3 * 60 * 1000)) {
        return res.status(429).json({ success: false, message: 'Too many payment prompts. Try again in a few minutes.' });
      }
      const offerName = String(req.body?.offerName || '').slice(0, 100);
      const channel = req.body?.channel === 'sms' ? 'sms' : 'whatsapp';
      const { publicId, customerMessage } = await startPayment({
        creds,
        description: 'Bundle',
        row: {
          purpose: 'shop', user_id: req.user.id,
          offer_snapshot: { source: `${channel}_bot`, name: offerName, amount },
          amount, payer_phone: payer, recipient_phone: recipient,
        },
      });
      res.json({ success: true, paymentId: publicId, message: customerMessage || 'Prompt sent' });
    } catch (e) {
      res.status(502).json({ success: false, message: 'Could not send the M-Pesa prompt.' });
    }
  });

  // ------------------------------------------- Agent: shop orders to deliver
  router.get('/mpesa/shop/orders', auth, async (req, res) => {
    const [rows] = await db.query(
      `SELECT * FROM mpesa_payments WHERE user_id = ? AND purpose = 'shop'
         AND status = 'paid' AND claimed_at_millis IS NULL ORDER BY id LIMIT 50`,
      [req.user.id]
    );
    res.json({ success: true, orders: rows.map(shopOrderView) });
  });

  router.post('/mpesa/shop/orders/:id/delivered', auth, async (req, res) => {
    const note = req.body?.note ? String(req.body.note).slice(0, 255) : null;
    const [r] = await db.query(
      `UPDATE mpesa_payments SET claimed_at_millis = ?, claim_note = ?, updated_at_millis = ?
       WHERE public_id = ? AND user_id = ? AND purpose = 'shop' AND status = 'paid' AND claimed_at_millis IS NULL`,
      [Date.now(), note, Date.now(), req.params.id, req.user.id]
    );
    res.json({ success: true, marked: r.affectedRows === 1 });
  });

  // 0XXXXXXXXX form of a full or masked number (masked digits kept).
  function localPhone(v) {
    let s = String(v || '').replace(/[^\d*xX]/g, '');
    if (s.startsWith('254')) s = '0' + s.slice(3);
    return s;
  }

  // Does the number shown in an M-Pesa SMS (maybe masked: 0712***678) match a full number?
  function samePhone(shown, full) {
    const a = localPhone(shown);
    const b = localPhone(full);
    if (a.length < 7 || b.length < 7) return false;
    const first = a.search(/[*xX]/);
    if (first < 0) return a === b;
    // Visible digits before and after the masked part (0712***678, 07******678).
    const prefix = a.slice(0, first);
    const suffix = a.slice(a.replace(/[*xX]/g, '#').lastIndexOf('#') + 1);
    return prefix.length + suffix.length >= 5 && b.startsWith(prefix) && b.endsWith(suffix);
  }

  // Agent phone: an M-Pesa payment SMS arrived. If it pays for a shop order, claim the
  // order so the phone delivers to the order's recipient (not the payer the SMS shows).
  // Matched by receipt, or, before Safaricom's callback lands, by amount + the payer
  // number in the SMS. Claiming again with the same receipt returns the same order.
  // `waiting: true` = an order with this amount is still pending: ask again shortly.
  router.post('/mpesa/shop/claim', auth, async (req, res) => {
    const receipt = String(req.body?.receipt || '').trim().toUpperCase();
    const amount = Number(req.body?.amount);
    const hint = req.body?.payerHint ? String(req.body.payerHint) : '';
    if (!/^[A-Z0-9]{8,12}$/.test(receipt)) {
      return res.status(400).json({ success: false, message: 'Invalid receipt' });
    }
    try {
      let [rows] = await db.query(
        "SELECT * FROM mpesa_payments WHERE user_id = ? AND purpose = 'shop' AND (mpesa_receipt = ? OR claim_note = ?) ORDER BY id DESC LIMIT 1",
        [req.user.id, receipt, receipt]
      );
      let row = rows[0];
      let waiting = false;
      if (!row && Number.isInteger(amount) && amount > 0) {
        [rows] = await db.query(
          `SELECT * FROM mpesa_payments WHERE user_id = ? AND purpose = 'shop' AND amount = ?
             AND status IN ('pending', 'paid') AND claimed_at_millis IS NULL AND mpesa_receipt IS NULL
             AND created_at_millis >= ? ORDER BY id DESC`,
          [req.user.id, amount, Date.now() - 15 * 60 * 1000]
        );
        const matches = hint ? rows.filter((r) => samePhone(hint, r.payer_phone)) : [];
        // Only a single clear match: never guess between two customers.
        if (matches.length === 1) row = matches[0];
        else waiting = rows.length > 0;
      }
      if (!row) return res.json({ success: true, order: null, waiting });

      // The Till's own M-Pesa SMS proves the money arrived: a still-pending order
      // (callback late or lost) is marked paid with that receipt.
      const now = Date.now();
      const [r] = await db.query(
        `UPDATE mpesa_payments
            SET claimed_at_millis = COALESCE(claimed_at_millis, ?), claim_note = ?,
                status = IF(status = 'pending', 'paid', status),
                result_desc = IF(status = 'paid' AND result_desc IS NULL, 'Confirmed by the agent''s M-Pesa SMS', result_desc),
                mpesa_receipt = COALESCE(mpesa_receipt, ?),
                delivery_status = COALESCE(delivery_status, 'processing'),
                delivery_at_millis = COALESCE(delivery_at_millis, ?), updated_at_millis = ?
          WHERE id = ? AND (claimed_at_millis IS NULL OR claim_note = ?)`,
        [now, receipt, receipt, now, now, row.id, receipt]
      );
      if (r.affectedRows !== 1) return res.json({ success: true, order: null, waiting: false });
      res.json({ success: true, order: shopOrderView({ ...row, claim_note: receipt }) });
    } catch (e) {
      console.error('[mpesa] shop claim failed', e.code, e.message);
      res.status(500).json({ success: false, message: setupProblem(e) || 'Could not check shop orders.' });
    }
  });

  // Agent phone: how the purchase for a shop order went. Shown on the shop page.
  router.post('/mpesa/shop/orders/:id/result', auth, async (req, res) => {
    const status = String(req.body?.status || '');
    if (!['processing', 'delivered', 'failed'].includes(status)) {
      return res.status(400).json({ success: false, message: 'Invalid status' });
    }
    const message = req.body?.message ? String(req.body.message).slice(0, 255) : null;
    const now = Date.now();
    try {
      const [r] = await db.query(
        `UPDATE mpesa_payments
            SET delivery_status = ?, delivery_message = ?, delivery_at_millis = ?,
                claimed_at_millis = COALESCE(claimed_at_millis, ?), updated_at_millis = ?
          WHERE public_id = ? AND user_id = ? AND purpose = 'shop'`,
        [status, message, now, now, now, req.params.id, req.user.id]
      );
      res.json({ success: true, updated: r.affectedRows === 1 });
    } catch (e) {
      console.error('[mpesa] shop result failed', e.code, e.message);
      res.status(500).json({ success: false, message: setupProblem(e) || 'Could not save the result.' });
    }
  });

  // ------------------------------------- Shop page: agent's customer care
  // The number customers call if they don't get their bundle: the one the agent set in
  // the app (My Link), else the phone number the agent signed up with. 07XXXXXXXX form.
  async function careNumberFor(userId, signupPhone) {
    let custom = null;
    try {
      const [rows] = await db.query('SELECT care_phone FROM shop_profile WHERE user_id = ?', [userId]);
      custom = rows[0]?.care_phone || null;
    } catch (e) {
      // shop_profile missing (v6 migration not run yet): fall back to the sign-up number.
      if (e.code !== 'ER_NO_SUCH_TABLE') throw e;
    }
    const n = normalizePhone(custom) || normalizePhone(signupPhone);
    return { careNumber: n ? '0' + n.slice(3) : null, custom: !!normalizePhone(custom) };
  }

  // The users table belongs to the main API; read whole rows so a different
  // column name (phone / phone_number, name / username) can't break the shop.
  const signupPhoneOf = (u) => (u ? u.phone_number ?? u.phoneNumber ?? u.phone ?? u.mobile ?? null : null);
  const nameOf = (u) => (u ? u.name ?? u.full_name ?? u.username ?? null : null);

  async function userById(id) {
    const [rows] = await db.query('SELECT * FROM users WHERE id = ? LIMIT 1', [id]);
    return rows[0] || null;
  }

  // The shop link's owner: users.link_extension, else whoever owns offers on that link.
  async function userByLink(linkExtension) {
    try {
      const [rows] = await db.query('SELECT * FROM users WHERE LOWER(link_extension) = LOWER(?) LIMIT 1', [linkExtension]);
      if (rows.length) return rows[0];
    } catch (e) {
      if (e.code !== 'ER_BAD_FIELD_ERROR') throw e;
    }
    const [offers] = await db.query(
      'SELECT user_id FROM online_offers WHERE LOWER(link_extension) = LOWER(?) LIMIT 1',
      [linkExtension]
    );
    return offers.length ? userById(offers[0].user_id) : null;
  }

  router.get('/sitelink/agent/:linkExtension', async (req, res) => {
    try {
      const user = await userByLink(String(req.params.linkExtension || ''));
      if (!user) return res.status(404).json({ success: false, message: 'Shop not found' });
      const { careNumber } = await careNumberFor(user.id, signupPhoneOf(user));
      res.json({ success: true, name: nameOf(user), careNumber });
    } catch (e) {
      console.error('[mpesa] shop agent lookup failed', e.code, e.message);
      res.status(500).json({ success: false, message: 'Could not load the shop.' });
    }
  });

  router.get('/mpesa/shop/profile', auth, async (req, res) => {
    try {
      const r = await careNumberFor(req.user.id, signupPhoneOf(await userById(req.user.id)));
      res.json({ success: true, careNumber: r.careNumber, custom: r.custom });
    } catch (e) {
      console.error('[mpesa] shop profile load failed', e.code, e.message);
      res.status(500).json({ success: false, message: setupProblem(e) || 'Could not load the shop settings.' });
    }
  });

  // {careNumber: '07XXXXXXXX'}, or empty to go back to the sign-up number.
  router.put('/mpesa/shop/profile', auth, async (req, res) => {
    const raw = String(req.body?.careNumber || '').trim();
    const phone = raw ? normalizePhone(raw) : null;
    if (raw && !phone) {
      return res.status(400).json({ success: false, message: 'Enter a valid phone number, e.g. 0712 345 678.' });
    }
    try {
      await db.query(
        `INSERT INTO shop_profile (user_id, care_phone, updated_at_millis) VALUES (?, ?, ?)
         ON DUPLICATE KEY UPDATE care_phone = VALUES(care_phone), updated_at_millis = VALUES(updated_at_millis)`,
        [req.user.id, phone, Date.now()]
      );
      const r = await careNumberFor(req.user.id, signupPhoneOf(await userById(req.user.id)));
      res.json({ success: true, careNumber: r.careNumber, custom: r.custom });
    } catch (e) {
      console.error('[mpesa] shop profile save failed', e.code, e.message);
      res.status(500).json({ success: false, message: setupProblem(e) || 'Could not save the customer care number.' });
    }
  });

  // ------------------------------------- Agent: their own Till + Daraja keys
  function configView(r) {
    // Only a Till with saved Daraja keys counts (old BSAT-Till rows have none).
    const hasKeys = !!(r && r.consumer_key_enc && r.consumer_secret_enc && r.passkey_enc && r.till_number && r.store_number);
    if (!hasKeys) return { success: true, configured: false, hasKeys: false };
    return {
      success: true,
      configured: true,
      enabled: !!r.enabled,
      tillNumber: r.till_number || null,
      storeNumber: r.store_number || null,
      // Secrets are write-only: only whether they exist is sent back.
      hasKeys: !!(r.consumer_key_enc && r.consumer_secret_enc && r.passkey_enc),
    };
  }

  // Server set-up problems are reported plainly so the owner knows what to fix.
  function setupProblem(e) {
    const msg = String(e && e.message || '');
    if (msg.includes('MPESA_CRED_KEY')) return 'Server setup: MPESA_CRED_KEY is missing or not 64 hex characters in .env.';
    if (e && (e.code === 'ER_NO_SUCH_TABLE' || e.code === 'ER_BAD_FIELD_ERROR')) return 'Server setup: run server/mpesa/migration.sql in phpMyAdmin.';
    return null;
  }

  router.get('/mpesa/agent-config', auth, async (req, res) => {
    try {
      const [rows] = await db.query('SELECT * FROM agent_mpesa_config WHERE user_id = ?', [req.user.id]);
      res.json(configView(rows[0]));
    } catch (e) {
      console.error('[mpesa] load agent config failed', e.code, e.message);
      res.status(500).json({ success: false, message: setupProblem(e) || 'Could not load M-Pesa settings.' });
    }
  });

  router.put('/mpesa/agent-config', auth, async (req, res) => {
    const b = req.body || {};
    const enabled = b.enabled === undefined ? 1 : (b.enabled ? 1 : 0);
    const now = Date.now();
    try {
      const [existing] = await db.query('SELECT * FROM agent_mpesa_config WHERE user_id = ?', [req.user.id]);
      const prev = existing[0];
      const till = String(b.tillNumber || '').trim();
      const store = String(b.storeNumber || '').trim();
      if (!/^\d{5,10}$/.test(till) || !/^\d{5,10}$/.test(store)) {
        return res.status(400).json({ success: false, message: 'Enter valid Till and Store numbers (digits only).' });
      }
      const keep = (field) => (prev && prev[field] ? secrets.decrypt(prev[field]) : null);
      const consumerKey = b.consumerKey?.trim() || keep('consumer_key_enc');
      const consumerSecret = b.consumerSecret?.trim() || keep('consumer_secret_enc');
      const passkey = b.passkey?.trim() || keep('passkey_enc');
      if (!consumerKey || !consumerSecret || !passkey) {
        return res.status(400).json({ success: false, message: 'Consumer Key, Consumer Secret and Passkey are required.' });
      }
      // Encrypt first: a server set-up problem should not look like bad keys.
      const enc = [secrets.encrypt(consumerKey), secrets.encrypt(consumerSecret), secrets.encrypt(passkey)];
      try {
        await daraja.getAccessToken(consumerKey, consumerSecret);
      } catch (_) {
        return res.status(400).json({ success: false, message: 'Safaricom rejected the Consumer Key / Secret. Check them in your Daraja app.' });
      }
      await db.query(
        `INSERT INTO agent_mpesa_config
           (user_id, till_number, store_number, consumer_key_enc, consumer_secret_enc, passkey_enc,
            enabled, updated_at_millis)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)
         ON DUPLICATE KEY UPDATE till_number = VALUES(till_number),
           store_number = VALUES(store_number), consumer_key_enc = VALUES(consumer_key_enc),
           consumer_secret_enc = VALUES(consumer_secret_enc), passkey_enc = VALUES(passkey_enc),
           enabled = VALUES(enabled), updated_at_millis = VALUES(updated_at_millis)`,
        [req.user.id, till, store, ...enc, enabled, now]
      );
      const [rows] = await db.query('SELECT * FROM agent_mpesa_config WHERE user_id = ?', [req.user.id]);
      res.json(configView(rows[0]));
    } catch (e) {
      console.error('[mpesa] save agent config failed', e.code, e.message);
      res.status(500).json({ success: false, message: setupProblem(e) || 'Could not save M-Pesa settings.' });
    }
  });

  router.delete('/mpesa/agent-config', auth, async (req, res) => {
    await db.query('DELETE FROM agent_mpesa_config WHERE user_id = ?', [req.user.id]);
    res.json({ success: true, configured: false });
  });

  // Automatic 4:3:3 (or any) split of BSAT's income at the end of each week/month.
  require('./earnings')(db, router, { normalizePhone });

  // E-mails yesterday's Till income (00:00-23:59 Kenyan time) every morning.
  require('./daily_report')(db, router);

  // Agent invites in the BSAT app: GET /referrals/me, POST /referrals/apply.
  referrals.appRoutes(router, auth);

  // Moving a phone's plans and tokens to a new phone of the same account (transfer.js).
  require('./transfer')(db, router, { auth, onSubscriptionMoved: options.onSubscriptionMoved });

  // Bulk SMS through Africa's Talking (server/sms, uploaded next to this folder). Top-ups
  // use the STK push above. Skipped if the sms folder is not on the server.
  try {
    sms = require('../sms')(db, router, { auth, startPayment, bsatCreds, reconcile, throttled });
  } catch (e) {
    if (e.code !== 'MODULE_NOT_FOUND' || !String(e.message).includes('../sms')) throw e;
  }

  // Online customer rewards on the shop page (server/rewards, uploaded next to this folder).
  // Skipped if the rewards folder is not on the server.
  try {
    require('../rewards')(db, router, { auth, throttled, normalizePhone, userByLink });
  } catch (e) {
    if (e.code !== 'MODULE_NOT_FOUND' || !String(e.message).includes('../rewards')) throw e;
  }

  return router;
};
