// BSAT bulk SMS: agents top up an SMS wallet with M-Pesa and send messages to their clients
// through Africa's Talking under a registered Sender ID (not from their own phone line).
//
// Mounted by server/mpesa/index.js (it shares the M-Pesa STK push for top-ups):
//   const sms = require('../sms')(db, router, { auth, startPayment, bsatCreds, reconcile, throttled });
//   ... sms.creditTopup(row) when a purpose = 'sms' payment becomes paid.
//
// Money rules
//  * 1 unit = 1 SMS part to 1 recipient. A 2-part message to 300 people costs 600 units.
//  * Units are taken from the wallet BEFORE sending (atomically, so the balance can never go negative)
//    and given back for every recipient Africa's Talking rejects or the agent cancels.
//    A message AT accepted but the phone never received (switched off, expired) is not refunded:
//    AT charges BSAT for it too.
//  * A top-up is credited exactly once: sms_ledger.payment_id is unique.
//
// See README.md.
'use strict';

const crypto = require('crypto');
const express = require('express');
const at = require('./africastalking');
const segments = require('./segments');

const EAT_OFFSET_MS = 3 * 3600 * 1000;
const TICK_MS = 30 * 1000;
const TICK_BUDGET_MS = 50 * 1000; // stop starting new batches after this long in one tick
const STUCK_AFTER_MS = 15 * 60 * 1000; // 'sending' this long: the process died during the AT call
const PAUSE_ON_ERROR_MS = 10 * 60 * 1000;
const PAUSE_ON_RETRYABLE_MS = 2 * 60 * 1000;
const RECIPIENT_STATUSES = ['queued', 'sending', 'sent', 'delivered', 'failed', 'rejected', 'cancelled', 'unknown'];

const env = (k, d) => (process.env[k] === undefined || process.env[k] === '' ? d : process.env[k]);
const int = (k, d) => {
  const n = Number(env(k, d));
  return Number.isFinite(n) ? Math.floor(n) : d;
};

function settings() {
  return {
    enabled: env('SMS_ENABLED', '0') === '1',
    priceCents: int('SMS_PRICE_CENTS', 0), // what an agent pays per unit, in cents (50 = KES 0.50)
    minTopup: int('SMS_MIN_TOPUP', 50),
    maxTopup: int('SMS_MAX_TOPUP', 70000),
    senderId: env('AT_SENDER_ID', null),
    maxRecipients: int('SMS_MAX_RECIPIENTS', 10000),
    dailyLimit: int('SMS_DAILY_LIMIT', 20000), // units per agent per Kenyan day
    batchSize: Math.min(Math.max(int('SMS_BATCH_SIZE', 500), 1), 1000),
    sendHours: parseHours(env('SMS_SEND_HOURS', '8-20')),
  };
}

// "8-20" -> { from: 8, to: 20 } (Kenyan time, to exclusive). "" or "any" -> null (any time).
function parseHours(v) {
  const m = String(v || '').match(/^\s*(\d{1,2})\s*-\s*(\d{1,2})\s*$/);
  if (!m) return null;
  const from = Number(m[1]);
  const to = Number(m[2]);
  return from >= 0 && from < 24 && to > from && to <= 24 ? { from, to } : null;
}

function kenyaHour(ms = Date.now()) {
  return new Date(ms + EAT_OFFSET_MS).getUTCHours();
}

function kenyaDayStart(ms = Date.now()) {
  const d = new Date(ms + EAT_OFFSET_MS);
  return Date.UTC(d.getUTCFullYear(), d.getUTCMonth(), d.getUTCDate()) - EAT_OFFSET_MS;
}

function withinSendHours(hours) {
  if (!hours) return true;
  const h = kenyaHour();
  return h >= hours.from && h < hours.to;
}

// Kenyan mobile numbers on any network: 07XX/01XX, 2547/2541, +254..., 7XXXXXXXX -> 2547XXXXXXXX.
function kenyanMobile(v) {
  const s = String(v || '').replace(/[\s\-()]/g, '');
  let m;
  if ((m = s.match(/^0([17]\d{8})$/))) return '254' + m[1];
  if ((m = s.match(/^\+?254([17]\d{8})$/))) return '254' + m[1];
  if ((m = s.match(/^([17]\d{8})$/))) return '254' + m[1];
  return null;
}

const local = (p) => (p ? '0' + String(p).slice(3) : p);

// Sender IDs are up to 11 letters/digits (AT and Safaricom rules).
function validSenderId(v) {
  return /^[A-Za-z0-9 ._-]{3,11}$/.test(String(v || '')) && /[A-Za-z]/.test(v);
}

function chunk(list, size) {
  const out = [];
  for (let i = 0; i < list.length; i += size) out.push(list.slice(i, i + size));
  return out;
}

module.exports = (db, router, helpers) => {
  const { auth, startPayment, bsatCreds, reconcile, throttled } = helpers;
  const state = { running: false, pausedUntil: 0, lastError: null, lastErrorAt: null };

  // --------------------------------------------------------------- helpers
  async function tx(fn) {
    const conn = await db.getConnection();
    try {
      await conn.beginTransaction();
      const r = await fn(conn);
      await conn.commit();
      return r;
    } catch (e) {
      try { await conn.rollback(); } catch (_) { /* ignore */ }
      throw e;
    } finally {
      conn.release();
    }
  }

  function setupProblem(e) {
    if (e && (e.code === 'ER_NO_SUCH_TABLE' || e.code === 'ER_BAD_FIELD_ERROR')) {
      return 'Server setup: run server/sms/migration.sql in phpMyAdmin.';
    }
    if (e && e.code === 'WARN_DATA_TRUNCATED') return 'Server setup: run server/sms/migration.sql in phpMyAdmin.';
    return null;
  }

  function fail(res, e, what) {
    console.error(`[sms] ${what} failed`, e.code || '', e.message);
    res.status(500).json({ success: false, message: setupProblem(e) || `Could not ${what}.` });
  }

  function noteError(msg) {
    state.lastError = String(msg).slice(0, 500);
    state.lastErrorAt = Date.now();
    console.error('[sms]', msg);
  }

  async function wallet(userId) {
    const [rows] = await db.query('SELECT * FROM sms_wallets WHERE user_id = ?', [userId]);
    return rows[0] || { user_id: userId, balance: 0, sender_id: null, suspended: 0, daily_limit: null };
  }

  function unitsFor(amount, priceCents) {
    return priceCents > 0 ? Math.floor((amount * 100) / priceCents) : 0;
  }

  // ------------------------------------------------------------- top-ups
  // Credits a paid purpose = 'sms' M-Pesa payment to its owner's wallet, once.
  async function creditTopup(row) {
    if (!row || row.purpose !== 'sms' || row.status !== 'paid' || !(row.tokens > 0)) return false;
    return tx(async (c) => {
      const [ins] = await c.query(
        `INSERT IGNORE INTO sms_ledger (user_id, units, kind, payment_id, note, created_at_millis)
         VALUES (?, ?, 'topup', ?, ?, ?)`,
        [row.user_id, row.tokens, row.id, `M-Pesa ${row.mpesa_receipt || ''} KES ${row.amount}`.trim(), Date.now()]
      );
      if (ins.affectedRows !== 1) return false;
      await c.query(
        `INSERT INTO sms_wallets (user_id, balance, updated_at_millis) VALUES (?, ?, ?)
         ON DUPLICATE KEY UPDATE balance = balance + VALUES(balance), updated_at_millis = VALUES(updated_at_millis)`,
        [row.user_id, row.tokens, Date.now()]
      );
      return true;
    });
  }

  // Catches any paid top-up the M-Pesa hook missed (server restarted at the wrong moment).
  async function creditMissedTopups(userId = null) {
    const [rows] = await db.query(
      `SELECT p.* FROM mpesa_payments p LEFT JOIN sms_ledger l ON l.payment_id = p.id
        WHERE p.purpose = 'sms' AND p.status = 'paid' AND l.id IS NULL ${userId ? 'AND p.user_id = ?' : ''}
        ORDER BY p.id LIMIT 100`,
      userId ? [userId] : []
    );
    for (const r of rows) await creditTopup(r);
  }

  // -------------------------------------------------------------- refunds
  // Gives back the units of recipients that were rejected or cancelled and not yet refunded.
  async function refund(campaign, ids) {
    if (!ids.length) return 0;
    return tx(async (c) => {
      const [u] = await c.query(
        `UPDATE sms_recipients SET refunded = 1
          WHERE campaign_id = ? AND id IN (?) AND refunded = 0 AND status IN ('rejected', 'cancelled')`,
        [campaign.id, ids]
      );
      const units = u.affectedRows * campaign.parts;
      if (!units) return 0;
      await c.query('UPDATE sms_wallets SET balance = balance + ?, updated_at_millis = ? WHERE user_id = ?',
        [units, Date.now(), campaign.user_id]);
      await c.query(
        `INSERT INTO sms_ledger (user_id, units, kind, campaign_id, note, created_at_millis)
         VALUES (?, ?, 'refund', ?, ?, ?)`,
        [campaign.user_id, units, campaign.id, `${u.affectedRows} not sent`, Date.now()]
      );
      await c.query('UPDATE sms_campaigns SET units_refunded = units_refunded + ?, updated_at_millis = ? WHERE id = ?',
        [units, Date.now(), campaign.id]);
      return units;
    });
  }

  async function optOut(userId, phones, source) {
    const now = Date.now();
    for (const part of chunk(phones, 1000)) {
      await db.query('INSERT IGNORE INTO sms_optouts (user_id, phone, source, created_at_millis) VALUES ?',
        [part.map((p) => [userId, p, source, now])]);
    }
  }

  // --------------------------------------------------------------- worker
  async function sendBatch(campaign) {
    const s = settings();
    const batchId = crypto.randomUUID();
    const now = Date.now();
    const [claim] = await db.query(
      `UPDATE sms_recipients SET status = 'sending', batch_id = ?, updated_at_millis = ?
        WHERE campaign_id = ? AND status = 'queued' ORDER BY id LIMIT ?`,
      [batchId, now, campaign.id, s.batchSize]
    );
    if (!claim.affectedRows) return false;
    const [rows] = await db.query('SELECT id, phone FROM sms_recipients WHERE batch_id = ?', [batchId]);
    if (campaign.status === 'queued') {
      await db.query("UPDATE sms_campaigns SET status = 'sending', updated_at_millis = ? WHERE id = ? AND status = 'queued'",
        [now, campaign.id]);
      campaign.status = 'sending';
    }

    let results;
    try {
      results = await at.send({ to: rows.map((r) => '+' + r.phone), message: campaign.message, from: campaign.sender_id });
    } catch (e) {
      // Nothing was sent: put the batch back and try later.
      await db.query("UPDATE sms_recipients SET status = 'queued', batch_id = NULL, updated_at_millis = ? WHERE batch_id = ?",
        [Date.now(), batchId]);
      state.pausedUntil = Date.now() + (e.retryable ? PAUSE_ON_RETRYABLE_MS : PAUSE_ON_ERROR_MS);
      noteError(e.auth ? "Africa's Talking rejected AT_USERNAME / AT_API_KEY" : e.message);
      return false;
    }

    const byNumber = new Map(results.map((r) => [String(r.number).replace(/^\+/, ''), r]));
    const rejected = [];
    const blacklisted = [];
    let outOfCredit = false;
    const t = Date.now();
    for (const row of rows) {
      const r = byNumber.get(row.phone);
      if (!r) {
        // AT said nothing about this number: it may or may not have gone out, so it is not refunded.
        await db.query("UPDATE sms_recipients SET status = 'unknown', updated_at_millis = ? WHERE id = ?", [t, row.id]);
      } else if (at.ACCEPTED.has(r.statusCode)) {
        await db.query(
          `UPDATE sms_recipients SET status = 'sent', message_id = ?, at_status_code = ?, cost_kes = ?, updated_at_millis = ?
            WHERE id = ?`,
          [r.messageId, r.statusCode, r.costKes, t, row.id]
        );
      } else if (r.statusCode === 405) {
        outOfCredit = true; // BSAT's AT account is empty: keep it queued for after the top-up
        await db.query("UPDATE sms_recipients SET status = 'queued', batch_id = NULL, updated_at_millis = ? WHERE id = ?", [t, row.id]);
      } else {
        await db.query(
          `UPDATE sms_recipients SET status = 'rejected', at_status_code = ?, failure_reason = ?, updated_at_millis = ?
            WHERE id = ?`,
          [r.statusCode, String(r.status).slice(0, 100), t, row.id]
        );
        rejected.push(row.id);
        if (r.statusCode === 406) blacklisted.push(row.phone);
      }
    }
    if (blacklisted.length) await optOut(0, blacklisted, 'provider');
    if (rejected.length) await refund(campaign, rejected);
    if (results.some((r) => r.statusCode === 402)) {
      noteError(`Sender ID "${campaign.sender_id}" is not approved on Africa's Talking (campaign ${campaign.public_id})`);
    }
    if (outOfCredit) {
      state.pausedUntil = Date.now() + PAUSE_ON_ERROR_MS;
      noteError("Africa's Talking balance is empty: top up the AT account. Waiting messages go out after that.");
      return false;
    }
    return true;
  }

  async function finishCampaigns() {
    await db.query(
      `UPDATE sms_campaigns c SET c.status = 'done', c.updated_at_millis = ?
        WHERE c.status IN ('queued', 'sending')
          AND NOT EXISTS (SELECT 1 FROM sms_recipients r WHERE r.campaign_id = c.id AND r.status IN ('queued', 'sending'))`,
      [Date.now()]
    );
  }

  async function tick() {
    if (state.running) return;
    state.running = true;
    const started = Date.now();
    try {
      await creditMissedTopups();
      await db.query(
        "UPDATE sms_recipients SET status = 'unknown', updated_at_millis = ? WHERE status = 'sending' AND updated_at_millis < ?",
        [Date.now(), Date.now() - STUCK_AFTER_MS]
      );
      const s = settings();
      if (!s.enabled || Date.now() < state.pausedUntil || !withinSendHours(s.sendHours)) return;
      const [campaigns] = await db.query(
        "SELECT * FROM sms_campaigns WHERE status IN ('queued', 'sending') ORDER BY id LIMIT 20"
      );
      // One batch per campaign per round, so a big send doesn't hold up small ones.
      let active = campaigns;
      while (active.length && Date.now() - started < TICK_BUDGET_MS && Date.now() >= state.pausedUntil) {
        const next = [];
        for (const c of active) {
          if (Date.now() - started >= TICK_BUDGET_MS || Date.now() < state.pausedUntil) break;
          if (await sendBatch(c)) next.push(c);
        }
        active = next;
      }
      await finishCampaigns();
    } catch (e) {
      if (!setupProblem(e)) noteError(`Worker: ${e.message}`);
    } finally {
      state.running = false;
    }
  }

  const kick = () => setImmediate(() => tick().catch(() => {}));
  const timer = setInterval(kick, TICK_MS);
  if (timer.unref) timer.unref();
  setTimeout(kick, 5000).unref?.();

  // ---------------------------------------------------------------- views
  async function countsFor(ids) {
    const out = new Map(ids.map((id) => [id, Object.fromEntries(RECIPIENT_STATUSES.map((s) => [s, 0]))]));
    if (!ids.length) return out;
    const [rows] = await db.query(
      'SELECT campaign_id, status, COUNT(*) AS n FROM sms_recipients WHERE campaign_id IN (?) GROUP BY campaign_id, status',
      [ids]
    );
    for (const r of rows) out.get(r.campaign_id)[r.status] = Number(r.n);
    return out;
  }

  function campaignView(c, counts) {
    return {
      id: c.public_id,
      message: c.message,
      senderId: c.sender_id,
      encoding: c.encoding,
      parts: c.parts,
      recipients: c.recipient_count,
      unitsCharged: c.units_charged,
      unitsRefunded: c.units_refunded,
      status: c.status,
      createdAt: Number(c.created_at_millis),
      counts: counts || null,
    };
  }

  function walletView(w, s) {
    return {
      success: true,
      enabled: s.enabled,
      balance: w.balance,
      suspended: !!w.suspended,
      senderId: w.sender_id || s.senderId,
      priceCents: s.priceCents,
      minTopup: s.minTopup,
      maxTopup: s.maxTopup,
      maxRecipients: s.maxRecipients,
      dailyLimit: w.daily_limit ?? s.dailyLimit,
      sendHours: s.sendHours ? `${s.sendHours.from}:00-${s.sendHours.to}:00` : null,
    };
  }

  // ----------------------------------------------------------- app routes
  router.get('/sms/wallet', auth, async (req, res) => {
    try {
      await creditMissedTopups(req.user.id);
      res.json(walletView(await wallet(req.user.id), settings()));
    } catch (e) { fail(res, e, 'load the SMS wallet'); }
  });

  // Price check before sending: { message, recipientCount } -> parts, units, balance.
  router.post('/sms/quote', auth, async (req, res) => {
    try {
      const text = segments.clean(req.body?.message);
      const c = segments.count(text);
      const n = Math.max(0, Math.floor(Number(req.body?.recipientCount) || 0));
      const w = await wallet(req.user.id);
      res.json({
        success: true, message: text, encoding: c.encoding, length: c.length, parts: c.parts,
        perPart: c.perPart, maxLength: c.maxLength, tooLong: c.parts > segments.MAX_PARTS,
        units: c.parts * n, balance: w.balance,
      });
    } catch (e) { fail(res, e, 'price the message'); }
  });

  // Buy SMS units: { amount (KES), phone } -> M-Pesa PIN prompt into BSAT's Till.
  router.post('/sms/topup/stk', auth, async (req, res) => {
    const s = settings();
    if (!s.enabled || s.priceCents <= 0) return res.status(503).json({ success: false, message: 'Bulk SMS is not available yet.' });
    const amount = Number(req.body?.amount);
    if (!Number.isInteger(amount) || amount < s.minTopup || amount > s.maxTopup) {
      return res.status(400).json({ success: false, message: `Enter an amount from KES ${s.minTopup} to KES ${s.maxTopup}.` });
    }
    const phone = kenyanMobile(req.body?.phone);
    if (!phone) {
      return res.status(400).json({ success: false, message: 'Enter a valid Safaricom number' });
    }
    if (throttled(`smstop:${req.user.id}`, 5, 5 * 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many attempts. Wait a few minutes and try again.' });
    }
    const units = unitsFor(amount, s.priceCents);
    try {
      const { publicId, customerMessage } = await startPayment({
        creds: bsatCreds(),
        description: 'BSAT SMS',
        row: { purpose: 'sms', user_id: req.user.id, tokens: units, amount, payer_phone: phone },
      });
      res.json({ success: true, paymentId: publicId, units, message: customerMessage || 'Check your phone and enter your M-Pesa PIN.' });
    } catch (e) {
      const setup = setupProblem(e);
      res.status(setup ? 500 : 502).json({ success: false, message: setup || e.message || 'Could not start M-Pesa payment' });
    }
  });

  // Top-up status (the app polls this after the PIN prompt); credits the wallet once it is paid.
  router.get('/sms/topup/:id', auth, async (req, res) => {
    try {
      const [rows] = await db.query("SELECT * FROM mpesa_payments WHERE public_id = ? AND user_id = ? AND purpose = 'sms'",
        [req.params.id, req.user.id]);
      if (!rows.length) return res.status(404).json({ success: false, message: 'Payment not found' });
      const row = await reconcile(rows[0]);
      if (row.status === 'paid') await creditTopup(row);
      const w = await wallet(req.user.id);
      res.json({
        success: true, status: row.status, units: row.tokens, amount: row.amount,
        receipt: row.mpesa_receipt, message: row.result_desc, balance: w.balance,
      });
    } catch (e) { fail(res, e, 'check the payment'); }
  });

  // Send one message to many numbers.
  // { message, recipients: ['0712...', ...], clientRef?: uuid (repeat-safe: the same ref sends once) }
  router.post('/sms/send', auth, async (req, res) => {
    const s = settings();
    if (!s.enabled) return res.status(503).json({ success: false, message: 'Bulk SMS is not available yet.' });
    const text = segments.clean(req.body?.message);
    const c = segments.count(text);
    if (!c.parts) return res.status(400).json({ success: false, message: 'Type a message.' });
    if (c.parts > segments.MAX_PARTS) {
      return res.status(400).json({ success: false, message: `The message is too long (max ${c.maxLength} characters).` });
    }
    const clientRef = req.body?.clientRef ? String(req.body.clientRef).slice(0, 64) : null;
    const raw = Array.isArray(req.body?.recipients) ? req.body.recipients : [];
    if (raw.length > s.maxRecipients * 2) {
      return res.status(400).json({ success: false, message: `Send to at most ${s.maxRecipients} numbers at a time.` });
    }
    if (throttled(`smssend:${req.user.id}`, 10, 60 * 1000)) {
      return res.status(429).json({ success: false, message: 'Too many sends. Wait a minute and try again.' });
    }

    let needed = 0;
    try {
      if (clientRef) {
        const [prev] = await db.query('SELECT * FROM sms_campaigns WHERE user_id = ? AND client_ref = ?', [req.user.id, clientRef]);
        if (prev.length) {
          const counts = await countsFor([prev[0].id]);
          return res.json({ success: true, repeated: true, campaign: campaignView(prev[0], counts.get(prev[0].id)) });
        }
      }
      const w = await wallet(req.user.id);
      if (w.suspended) return res.status(403).json({ success: false, message: 'Bulk SMS is switched off for this account. Contact BSAT.' });

      let invalid = 0;
      const seen = new Set();
      for (const r of raw) {
        const p = kenyanMobile(typeof r === 'object' && r ? r.phone : r);
        if (!p) invalid++;
        else seen.add(p);
      }
      const duplicates = raw.length - invalid - seen.size;
      const blocked = new Set();
      for (const part of chunk([...seen], 1000)) {
        const [rows] = await db.query('SELECT phone FROM sms_optouts WHERE user_id IN (0, ?) AND phone IN (?)', [req.user.id, part]);
        rows.forEach((r) => blocked.add(r.phone));
      }
      const phones = [...seen].filter((p) => !blocked.has(p));
      const skipped = { invalid, duplicates, optedOut: blocked.size };
      if (!phones.length) return res.status(400).json({ success: false, message: 'No valid numbers to send to.', skipped });
      if (phones.length > s.maxRecipients) {
        return res.status(400).json({ success: false, message: `Send to at most ${s.maxRecipients} numbers at a time.`, skipped });
      }

      const units = c.parts * phones.length;
      needed = units;
      const limit = w.daily_limit ?? s.dailyLimit;
      if (limit > 0) {
        const [[today]] = await db.query(
          `SELECT COALESCE(SUM(units_charged - units_refunded), 0) AS used FROM sms_campaigns
            WHERE user_id = ? AND created_at_millis >= ?`,
          [req.user.id, kenyaDayStart()]
        );
        if (Number(today.used) + units > limit) {
          return res.status(429).json({
            success: false, skipped,
            message: `Daily limit reached: ${limit} SMS per day (${Number(today.used)} used). Contact BSAT to raise it.`,
          });
        }
      }

      const now = Date.now();
      const publicId = crypto.randomUUID();
      const senderId = w.sender_id || s.senderId || null;
      const campaign = await tx(async (cn) => {
        const [d] = await cn.query(
          'UPDATE sms_wallets SET balance = balance - ?, updated_at_millis = ? WHERE user_id = ? AND balance >= ?',
          [units, now, req.user.id, units]
        );
        if (d.affectedRows !== 1) {
          const err = new Error('balance');
          err.code = 'NO_BALANCE';
          throw err;
        }
        const [ins] = await cn.query(
          `INSERT INTO sms_campaigns (public_id, user_id, client_ref, sender_id, message, encoding, parts,
             recipient_count, units_charged, status, created_at_millis, updated_at_millis)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 'queued', ?, ?)`,
          [publicId, req.user.id, clientRef, senderId, text, c.encoding, c.parts, phones.length, units, now, now]
        );
        await cn.query(
          `INSERT INTO sms_ledger (user_id, units, kind, campaign_id, note, created_at_millis)
           VALUES (?, ?, 'send', ?, ?, ?)`,
          [req.user.id, -units, ins.insertId, `${phones.length} x ${c.parts} SMS`, now]
        );
        for (const part of chunk(phones, 1000)) {
          await cn.query('INSERT INTO sms_recipients (campaign_id, phone, status, updated_at_millis) VALUES ?',
            [part.map((p) => [ins.insertId, p, 'queued', now])]);
        }
        const [rows] = await cn.query('SELECT * FROM sms_campaigns WHERE id = ?', [ins.insertId]);
        return rows[0];
      });
      kick();
      const counts = await countsFor([campaign.id]);
      const after = await wallet(req.user.id);
      res.json({
        success: true, campaign: campaignView(campaign, counts.get(campaign.id)), skipped, balance: after.balance,
        message: withinSendHours(s.sendHours)
          ? `Sending to ${phones.length} numbers.`
          : `Queued. Messages go out from ${s.sendHours.from}:00 (Kenyan time).`,
      });
    } catch (e) {
      if (e.code === 'NO_BALANCE') {
        const w = await wallet(req.user.id).catch(() => ({ balance: 0 }));
        return res.status(402).json({
          success: false, balance: w.balance, needed,
          message: `Not enough SMS balance: this needs ${needed} SMS and you have ${w.balance}. Top up first.`,
        });
      }
      if (e.code === 'ER_DUP_ENTRY' && clientRef) {
        return res.status(409).json({ success: false, message: 'This message is already being sent.' });
      }
      fail(res, e, 'send the message');
    }
  });

  router.get('/sms/campaigns', auth, async (req, res) => {
    try {
      const limit = Math.min(Math.max(Number(req.query.limit) || 20, 1), 100);
      const [rows] = await db.query('SELECT * FROM sms_campaigns WHERE user_id = ? ORDER BY id DESC LIMIT ?', [req.user.id, limit]);
      const counts = await countsFor(rows.map((r) => r.id));
      res.json({ success: true, campaigns: rows.map((r) => campaignView(r, counts.get(r.id))) });
    } catch (e) { fail(res, e, 'load sent messages'); }
  });

  // One send with its counts and the numbers that did not get it.
  router.get('/sms/campaigns/:id', auth, async (req, res) => {
    try {
      const [rows] = await db.query('SELECT * FROM sms_campaigns WHERE public_id = ? AND user_id = ?', [req.params.id, req.user.id]);
      if (!rows.length) return res.status(404).json({ success: false, message: 'Not found' });
      const c = rows[0];
      const counts = await countsFor([c.id]);
      const [failed] = await db.query(
        `SELECT phone, status, failure_reason FROM sms_recipients
          WHERE campaign_id = ? AND status IN ('failed', 'rejected', 'unknown') ORDER BY id LIMIT 500`,
        [c.id]
      );
      res.json({
        success: true, campaign: campaignView(c, counts.get(c.id)),
        notDelivered: failed.map((f) => ({ phone: local(f.phone), status: f.status, reason: f.failure_reason })),
      });
    } catch (e) { fail(res, e, 'load the message'); }
  });

  // Stop a send: numbers not yet sent are cancelled and their units given back.
  router.post('/sms/campaigns/:id/cancel', auth, async (req, res) => {
    try {
      const [rows] = await db.query('SELECT * FROM sms_campaigns WHERE public_id = ? AND user_id = ?', [req.params.id, req.user.id]);
      if (!rows.length) return res.status(404).json({ success: false, message: 'Not found' });
      const c = rows[0];
      if (!['queued', 'sending'].includes(c.status)) return res.json({ success: true, cancelled: 0, refunded: 0 });
      await db.query("UPDATE sms_campaigns SET status = 'cancelled', updated_at_millis = ? WHERE id = ?", [Date.now(), c.id]);
      await db.query("UPDATE sms_recipients SET status = 'cancelled', updated_at_millis = ? WHERE campaign_id = ? AND status = 'queued'",
        [Date.now(), c.id]);
      const [ids] = await db.query("SELECT id FROM sms_recipients WHERE campaign_id = ? AND status = 'cancelled' AND refunded = 0", [c.id]);
      const refunded = await refund(c, ids.map((r) => r.id));
      const w = await wallet(req.user.id);
      res.json({ success: true, cancelled: ids.length, refunded, balance: w.balance });
    } catch (e) { fail(res, e, 'cancel the message'); }
  });

  // Numbers this agent must never text (clients who asked to stop).
  router.get('/sms/optouts', auth, async (req, res) => {
    try {
      const [rows] = await db.query('SELECT phone, created_at_millis FROM sms_optouts WHERE user_id = ? ORDER BY id DESC LIMIT 5000',
        [req.user.id]);
      res.json({ success: true, optouts: rows.map((r) => ({ phone: local(r.phone), createdAt: Number(r.created_at_millis) })) });
    } catch (e) { fail(res, e, 'load the stop list'); }
  });

  router.post('/sms/optouts', auth, async (req, res) => {
    try {
      const phones = [...new Set((Array.isArray(req.body?.phones) ? req.body.phones : []).map(kenyanMobile).filter(Boolean))];
      if (!phones.length) return res.status(400).json({ success: false, message: 'Enter valid phone numbers.' });
      await optOut(req.user.id, phones.slice(0, 5000), 'agent');
      res.json({ success: true, added: phones.length });
    } catch (e) { fail(res, e, 'update the stop list'); }
  });

  router.delete('/sms/optouts/:phone', auth, async (req, res) => {
    try {
      const p = kenyanMobile(req.params.phone);
      if (!p) return res.status(400).json({ success: false, message: 'Invalid number' });
      const [r] = await db.query('DELETE FROM sms_optouts WHERE user_id = ? AND phone = ?', [req.user.id, p]);
      res.json({ success: true, removed: r.affectedRows === 1 });
    } catch (e) { fail(res, e, 'update the stop list'); }
  });

  // ------------------------------------------- Africa's Talking callbacks
  const form = express.urlencoded({ extended: false });
  const tokenOk = (t) => {
    const want = process.env.SMS_CALLBACK_TOKEN || '';
    return want.length >= 16 && String(t) === want;
  };

  // Delivery report: { id, status, phoneNumber, failureReason, networkCode, retryCount }
  router.post('/sms/dlr/:token', form, async (req, res) => {
    res.sendStatus(200);
    if (!tokenOk(req.params.token)) return;
    try {
      const b = req.body || {};
      if (!b.id) return;
      const st = String(b.status || '');
      const status = st === 'Success' ? 'delivered'
        : ['Failed', 'Rejected', 'AbsentSubscriber', 'Expired'].includes(st) ? 'failed' : 'sent';
      await db.query(
        `UPDATE sms_recipients SET status = ?, dlr_status = ?, failure_reason = COALESCE(?, failure_reason), updated_at_millis = ?
          WHERE message_id = ? AND status IN ('sent', 'unknown', 'sending', 'failed')`,
        [status, st.slice(0, 30), b.failureReason ? String(b.failureReason).slice(0, 100) : null, Date.now(), String(b.id)]
      );
    } catch (e) {
      console.error('[sms] delivery report failed', e.message);
    }
  });

  // Someone opted out of BSAT's Sender ID (AT bulk SMS opt-out): { senderId, phoneNumber }
  router.post('/sms/optout/:token', form, async (req, res) => {
    res.sendStatus(200);
    if (!tokenOk(req.params.token)) return;
    try {
      const p = kenyanMobile(req.body?.phoneNumber);
      if (p) await optOut(0, [p], 'provider');
    } catch (e) {
      console.error('[sms] opt-out callback failed', e.message);
    }
  });

  // ---------------------------------------------------------- owner routes
  function admin(req, res, next) {
    const want = process.env.SMS_ADMIN_TOKEN || process.env.EARNINGS_ADMIN_TOKEN || '';
    const got = String(req.headers['x-admin-token'] || '');
    const ok = want.length >= 16 && got.length === want.length &&
      crypto.timingSafeEqual(Buffer.from(got), Buffer.from(want));
    if (!ok) return res.status(401).json({ success: false, message: 'Unauthorized' });
    next();
  }

  // Is BSAT's AT balance enough for everything agents have prepaid? Plus 30-day sales and costs.
  router.get('/sms/admin/summary', admin, async (req, res) => {
    try {
      const since = Date.now() - 30 * 24 * 3600 * 1000;
      const [[owed]] = await db.query('SELECT COALESCE(SUM(balance), 0) AS units, COUNT(*) AS wallets FROM sms_wallets WHERE balance > 0');
      const [[queued]] = await db.query("SELECT COUNT(*) AS n FROM sms_recipients WHERE status IN ('queued', 'sending')");
      const [[sold]] = await db.query(
        "SELECT COUNT(*) AS payments, COALESCE(SUM(amount), 0) AS kes, COALESCE(SUM(tokens), 0) AS units FROM mpesa_payments WHERE purpose = 'sms' AND status = 'paid' AND created_at_millis >= ?",
        [since]
      );
      const [[spent]] = await db.query(
        `SELECT COUNT(*) AS recipients, COALESCE(SUM(cost_kes), 0) AS kes, AVG(cost_kes) AS avg_cost
           FROM sms_recipients r JOIN sms_campaigns c ON c.id = r.campaign_id
          WHERE c.created_at_millis >= ? AND r.cost_kes IS NOT NULL`,
        [since]
      );
      let balance = null;
      try { balance = await at.balance(); } catch (e) { balance = { error: e.message }; }
      const avg = spent.avg_cost == null ? null : Number(spent.avg_cost);
      res.json({
        success: true,
        africasTalking: balance,
        owedToAgents: { units: Number(owed.units), wallets: Number(owed.wallets), queuedRecipients: Number(queued.n) },
        // AT credit needed to deliver what agents already paid for (at the recent average cost per recipient).
        neededKes: avg == null ? null : Math.round(avg * (Number(owed.units) + Number(queued.n)) * 100) / 100,
        last30Days: {
          topups: Number(sold.payments), revenueKes: Number(sold.kes), unitsSold: Number(sold.units),
          recipientsSent: Number(spent.recipients), atCostKes: Math.round(Number(spent.kes) * 100) / 100,
          avgCostPerSmsKes: avg,
        },
        worker: {
          enabled: settings().enabled, pausedUntil: state.pausedUntil > Date.now() ? state.pausedUntil : null,
          lastError: state.lastError, lastErrorAt: state.lastErrorAt,
        },
      });
    } catch (e) { fail(res, e, 'build the summary'); }
  });

  // { senderId?: 'NAME' | null, suspended?: bool, dailyLimit?: n | null, creditUnits?: n (+/-), note? }
  router.post('/sms/admin/users/:userId', admin, async (req, res) => {
    const userId = Number(req.params.userId);
    const b = req.body || {};
    if (!Number.isInteger(userId) || userId < 1) return res.status(400).json({ success: false, message: 'Bad user id' });
    if (b.senderId != null && b.senderId !== '' && !validSenderId(b.senderId)) {
      return res.status(400).json({ success: false, message: 'Sender ID: 3-11 letters or digits' });
    }
    const credit = b.creditUnits === undefined ? 0 : Number(b.creditUnits);
    if (!Number.isInteger(credit)) return res.status(400).json({ success: false, message: 'creditUnits must be a whole number' });
    try {
      await tx(async (c) => {
        const now = Date.now();
        await c.query('INSERT IGNORE INTO sms_wallets (user_id, balance, updated_at_millis) VALUES (?, 0, ?)', [userId, now]);
        if (b.senderId !== undefined) {
          await c.query('UPDATE sms_wallets SET sender_id = ? WHERE user_id = ?', [b.senderId || null, userId]);
        }
        if (b.suspended !== undefined) {
          await c.query('UPDATE sms_wallets SET suspended = ? WHERE user_id = ?', [b.suspended ? 1 : 0, userId]);
        }
        if (b.dailyLimit !== undefined) {
          const lim = b.dailyLimit === null ? null : Math.max(0, Math.floor(Number(b.dailyLimit) || 0));
          await c.query('UPDATE sms_wallets SET daily_limit = ? WHERE user_id = ?', [lim, userId]);
        }
        if (credit) {
          const [u] = await c.query(
            'UPDATE sms_wallets SET balance = balance + ?, updated_at_millis = ? WHERE user_id = ? AND balance + ? >= 0',
            [credit, now, userId, credit]
          );
          if (u.affectedRows !== 1) throw Object.assign(new Error('The balance cannot go below 0'), { code: 'NEGATIVE' });
          await c.query(
            "INSERT INTO sms_ledger (user_id, units, kind, note, created_at_millis) VALUES (?, ?, 'admin', ?, ?)",
            [userId, credit, String(b.note || 'Adjusted by BSAT').slice(0, 255), now]
          );
        }
      });
      res.json({ success: true, wallet: walletView(await wallet(userId), settings()) });
    } catch (e) {
      if (e.code === 'NEGATIVE') return res.status(400).json({ success: false, message: e.message });
      if (e.code === 'ER_NO_REFERENCED_ROW_2') return res.status(404).json({ success: false, message: 'No such user' });
      fail(res, e, 'update the account');
    }
  });

  // Run the sending queue now (also clears a pause after you topped up the AT account).
  router.post('/sms/admin/run', admin, async (req, res) => {
    state.pausedUntil = 0;
    await tick();
    res.json({ success: true, lastError: state.lastError });
  });

  return { creditTopup };
};

module.exports.kenyanMobile = kenyanMobile;
