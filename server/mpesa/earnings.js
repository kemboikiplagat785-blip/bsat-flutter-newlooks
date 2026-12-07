// Automatic earnings split: at the end of every period (week or month, Kenyan time) BSAT's
// income from subscriptions and token packs is split between the people in EARNINGS_SPLIT
// (e.g. 4:3:3) and each share is sent to their M-Pesa with B2C.
//
// Safety:
//  * A period is paid at most once: its row is unique (period_key), and each person's payout
//    is unique per period, so restarts or several server processes never pay twice.
//  * A payout is retried only when Safaricom did NOT accept it. Once accepted, it is never sent
//    again automatically; a lost result is marked 'unknown' for a person to check.
//  * EARNINGS_DRY_RUN=1 (the default) records and reports the split without sending money.
//
// See README.md, "Automatic earnings split".
'use strict';

const crypto = require('crypto');
const daraja = require('./daraja');

const EAT_OFFSET_MS = 3 * 3600 * 1000; // Kenya is UTC+3 all year
const B2C_MIN_AMOUNT = 10; // Safaricom's smallest B2C payment
const TICK_MS = 15 * 60 * 1000;
const MAX_SEND_ATTEMPTS = 3;
const UNKNOWN_AFTER_MS = 6 * 3600 * 1000; // accepted but no result this long -> 'unknown'

/** "2547XXXXXXXX:4,2547YYYYYYYY:3,2547ZZZZZZZZ:3" (optionally "Name=2547...:4"). */
function parseSplit(raw, normalizePhone) {
  const people = String(raw || '')
    .split(',')
    .map((s) => s.trim())
    .filter(Boolean)
    .map((entry) => {
      const m = entry.match(/^(?:([^=]+)=)?([^:]+):(\d+)$/);
      if (!m) throw new Error(`EARNINGS_SPLIT entry "${entry}" is not phone:share`);
      const phone = normalizePhone(m[2]);
      if (!phone) throw new Error(`EARNINGS_SPLIT phone "${m[2]}" is not a Safaricom number`);
      const share = Number(m[3]);
      if (!(share > 0)) throw new Error(`EARNINGS_SPLIT share for ${m[2]} must be above 0`);
      return { name: (m[1] || phone).trim().slice(0, 50), phone, share };
    });
  if (!people.length) throw new Error('EARNINGS_SPLIT is empty');
  if (new Set(people.map((p) => p.phone)).size !== people.length) {
    throw new Error('EARNINGS_SPLIT lists the same phone twice');
  }
  return people;
}

/**
 * Splits [total] whole shillings by shares. Every share is rounded down; the shillings left
 * over go to the people with the largest remainders (ties: the larger share, then list order),
 * so the parts always add up to [total].
 */
function splitAmount(total, people) {
  const sum = people.reduce((a, p) => a + p.share, 0);
  const parts = people.map((p, i) => {
    const exact = (total * p.share) / sum;
    return { ...p, index: i, amount: Math.floor(exact), rest: exact - Math.floor(exact) };
  });
  let left = total - parts.reduce((a, p) => a + p.amount, 0);
  [...parts]
    .sort((a, b) => b.rest - a.rest || b.share - a.share || a.index - b.index)
    .forEach((p) => { if (left > 0) { p.amount += 1; left -= 1; } });
  return parts.map(({ name, phone, share, amount }) => ({ name, phone, share, amount }));
}

/** Start (inclusive) of the period containing [millis], in UTC millis. */
function periodStart(millis, period) {
  const eat = new Date(millis + EAT_OFFSET_MS); // read the UTC fields as Kenyan wall time
  let start;
  if (period === 'week') {
    const daysSinceMonday = (eat.getUTCDay() + 6) % 7;
    start = Date.UTC(eat.getUTCFullYear(), eat.getUTCMonth(), eat.getUTCDate() - daysSinceMonday);
  } else {
    start = Date.UTC(eat.getUTCFullYear(), eat.getUTCMonth(), 1);
  }
  return start - EAT_OFFSET_MS;
}

function nextPeriodStart(start, period) {
  if (period === 'week') return start + 7 * 24 * 3600 * 1000;
  const eat = new Date(start + EAT_OFFSET_MS);
  return Date.UTC(eat.getUTCFullYear(), eat.getUTCMonth() + 1, 1) - EAT_OFFSET_MS;
}

function periodKey(start, period) {
  const eat = new Date(start + EAT_OFFSET_MS).toISOString().slice(0, 10);
  return `${period}:${eat}`; // e.g. month:2026-11-01, week:2026-11-16
}

module.exports = function earnings(db, router, { normalizePhone }) {
  const env = () => ({
    enabled: process.env.EARNINGS_SPLIT_ENABLED === '1',
    dryRun: process.env.EARNINGS_DRY_RUN !== '0',
    period: (process.env.EARNINGS_PERIOD || 'month').toLowerCase() === 'week' ? 'week' : 'month',
    // Hours to wait after a period ends, so late M-Pesa callbacks for its last payments land.
    delayMs: Math.max(1, Number(process.env.EARNINGS_PAY_AFTER_HOURS) || 2) * 3600 * 1000,
    // First period to pay (YYYY-MM-DD, Kenyan time); earlier income is never split.
    startFrom: process.env.EARNINGS_START_DATE
      ? Date.parse(`${process.env.EARNINGS_START_DATE}T00:00:00+03:00`)
      : null,
    // Percent kept back before splitting (B2C charges, other costs). Default 0.
    keepPercent: Math.min(100, Math.max(0, Number(process.env.EARNINGS_KEEP_PERCENT) || 0)),
  });

  function b2cCreds() {
    return {
      consumerKey: process.env.MPESA_B2C_CONSUMER_KEY || process.env.MPESA_CONSUMER_KEY,
      consumerSecret: process.env.MPESA_B2C_CONSUMER_SECRET || process.env.MPESA_CONSUMER_SECRET,
      shortCode: process.env.MPESA_B2C_SHORTCODE,
      initiatorName: process.env.MPESA_B2C_INITIATOR,
      securityCredential: process.env.MPESA_B2C_SECURITY_CREDENTIAL,
    };
  }

  function b2cUrls() {
    const base = (process.env.MPESA_CALLBACK_BASE || '').replace(/\/+$/, '');
    const token = process.env.MPESA_CALLBACK_TOKEN || '';
    if (!base || !token) throw new Error('MPESA_CALLBACK_BASE / MPESA_CALLBACK_TOKEN not set');
    return {
      resultUrl: `${base}/api/mpesa/b2c/result/${token}`,
      timeoutUrl: `${base}/api/mpesa/b2c/timeout/${token}`,
    };
  }

  async function income(from, to) {
    const [rows] = await db.query(
      `SELECT COALESCE(SUM(amount), 0) AS total, COUNT(*) AS payments FROM mpesa_payments
       WHERE status = 'paid' AND amount > 0 AND purpose IN ('subscription', 'tokens')
         AND created_at_millis >= ? AND created_at_millis < ?`,
      [from, to]
    );
    return { total: Number(rows[0].total), payments: Number(rows[0].payments) };
  }

  // ------------------------------------------------------------ closing periods
  /** Creates the row (and payouts) for every finished period that has none yet. */
  async function closeFinishedPeriods() {
    const cfg = env();
    const people = parseSplit(process.env.EARNINGS_SPLIT, normalizePhone);
    const now = Date.now();
    const [last] = await db.query(
      'SELECT * FROM earnings_periods WHERE period = ? ORDER BY period_start DESC LIMIT 1',
      [cfg.period]
    );
    // First run: start at EARNINGS_START_DATE, or else with the period running now, so income
    // from before the split was set up is never paid out.
    let start = last.length ? Number(last[0].period_end) : periodStart(cfg.startFrom ?? now, cfg.period);
    while (nextPeriodStart(start, cfg.period) + cfg.delayMs <= now) {
      const [prev] = await db.query(
        'SELECT carry_out FROM earnings_periods WHERE period = ? AND period_end = ?',
        [cfg.period, start]
      );
      const end = nextPeriodStart(start, cfg.period);
      await closePeriod({ cfg, people, start, end, carryIn: prev.length ? Number(prev[0].carry_out) : 0 });
      start = end;
    }
  }

  async function closePeriod({ cfg, people, start, end, carryIn }) {
    const key = periodKey(start, cfg.period);
    const { total, payments } = await income(start, end);
    const available = total + carryIn;
    const kept = Math.floor((available * cfg.keepPercent) / 100);
    const toSplit = available - kept;
    const parts = splitAmount(toSplit, people);
    // Too little for every share to reach Safaricom's minimum: carry it all to the next period.
    const carry = parts.some((p) => p.amount < B2C_MIN_AMOUNT) ? toSplit : 0;
    const status = carry ? 'carried' : cfg.dryRun ? 'dry_run' : 'paying';
    const conn = await (db.getConnection ? db.getConnection() : null);
    const q = conn || db;
    try {
      if (conn) await conn.beginTransaction();
      let ins;
      try {
        [ins] = await q.query(
          `INSERT INTO earnings_periods
            (period_key, period, period_start, period_end, income_total, income_payments, carry_in,
             kept, split_total, carry_out, split_rule, status, created_at_millis, updated_at_millis)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
          [key, cfg.period, start, end, total, payments, carryIn, kept, carry ? 0 : toSplit, carry,
            people.map((p) => `${p.phone}:${p.share}`).join(','), status, Date.now(), Date.now()]
        );
      } catch (e) {
        if (e.code === 'ER_DUP_ENTRY') { if (conn) await conn.rollback(); return; } // another process did it
        throw e;
      }
      if (!carry) {
        for (const p of parts) {
          await q.query(
            `INSERT INTO earnings_payouts
              (period_id, name, phone, share, amount, status, originator_conversation_id,
               created_at_millis, updated_at_millis)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
            [ins.insertId, p.name, p.phone, p.share, p.amount, cfg.dryRun ? 'dry_run' : 'pending',
              `BSAT-${crypto.randomUUID()}`, Date.now(), Date.now()]
          );
        }
      }
      if (conn) await conn.commit();
      console.log(`[earnings] ${key}: income ${total} (+${carryIn} carried), split ${carry ? 0 : toSplit} -> ${status}`);
    } catch (e) {
      if (conn) await conn.rollback().catch(() => {});
      throw e;
    } finally {
      if (conn) conn.release();
    }
  }

  // --------------------------------------------------------------- sending money
  async function sendPendingPayouts() {
    const [rows] = await db.query(
      `SELECT * FROM earnings_payouts WHERE status = 'pending' AND attempts < ? ORDER BY id LIMIT 20`,
      [MAX_SEND_ATTEMPTS]
    );
    if (!rows.length) return;
    const creds = b2cCreds();
    const missing = Object.entries(creds).filter(([, v]) => !v).map(([k]) => k);
    if (missing.length) {
      console.error(`[earnings] B2C not configured (${missing.join(', ')}); payouts wait`);
      return;
    }
    const urls = b2cUrls();
    for (const row of rows) {
      // Claim the row first, so two processes never send the same payout.
      const [claim] = await db.query(
        `UPDATE earnings_payouts SET status = 'sending', attempts = attempts + 1, updated_at_millis = ?
         WHERE id = ? AND status = 'pending'`,
        [Date.now(), row.id]
      );
      if (!claim.affectedRows) continue;
      try {
        const sent = await daraja.b2cPayment(creds, {
          originatorConversationId: row.originator_conversation_id,
          phone: row.phone,
          amount: row.amount,
          remarks: 'BSAT earnings share',
          occasion: `Period ${row.period_id}`,
          ...urls,
        });
        await db.query(
          `UPDATE earnings_payouts SET status = 'sent', conversation_id = ?, sent_at_millis = ?,
             updated_at_millis = ? WHERE id = ?`,
          [sent.conversationId, Date.now(), Date.now(), row.id]
        );
      } catch (e) {
        // Not accepted by Safaricom: safe to try again on a later tick.
        const giveUp = row.attempts + 1 >= MAX_SEND_ATTEMPTS;
        await db.query(
          'UPDATE earnings_payouts SET status = ?, result_desc = ?, updated_at_millis = ? WHERE id = ?',
          [giveUp ? 'failed' : 'pending', String(e.message).slice(0, 255), Date.now(), row.id]
        );
        console.error('[earnings] B2C failed', row.phone, row.amount, e.code, e.message, e.details || '');
      }
    }
  }

  async function markStale() {
    await db.query(
      `UPDATE earnings_payouts SET status = 'unknown', updated_at_millis = ?
       WHERE status IN ('sent', 'sending') AND updated_at_millis < ?`,
      [Date.now(), Date.now() - UNKNOWN_AFTER_MS]
    );
    // A period is done when none of its payouts is still on its way.
    await db.query(
      `UPDATE earnings_periods p SET status = 'done', updated_at_millis = ?
       WHERE status = 'paying' AND NOT EXISTS (
         SELECT 1 FROM earnings_payouts o WHERE o.period_id = p.id
           AND o.status IN ('pending', 'sending', 'sent'))`,
      [Date.now()]
    );
  }

  let running = false;
  async function tick() {
    if (running || !env().enabled) return;
    running = true;
    try {
      await closeFinishedPeriods();
      if (!env().dryRun) await sendPendingPayouts();
      await markStale();
    } catch (e) {
      console.error('[earnings] tick failed', e.message);
    } finally {
      running = false;
    }
  }

  // ------------------------------------------------------- Safaricom B2C results
  function b2cResultParams(result) {
    const list = result?.ResultParameters?.ResultParameter;
    return Object.fromEntries((Array.isArray(list) ? list : list ? [list] : []).map((i) => [i.Key, i.Value]));
  }

  router.post('/mpesa/b2c/result/:token', async (req, res) => {
    res.json({ ResultCode: 0, ResultDesc: 'Accepted' });
    try {
      if (req.params.token !== process.env.MPESA_CALLBACK_TOKEN) return;
      const r = req.body?.Result;
      if (!r?.OriginatorConversationID && !r?.ConversationID) return;
      const params = b2cResultParams(r);
      const ok = Number(r.ResultCode) === 0;
      await db.query(
        `UPDATE earnings_payouts SET status = ?, result_code = ?, result_desc = ?, mpesa_receipt = ?,
           receiver_name = ?, updated_at_millis = ?
         WHERE (originator_conversation_id = ? OR conversation_id = ?)
           AND status IN ('sending', 'sent', 'unknown')`,
        [ok ? 'paid' : 'failed', Number(r.ResultCode), String(r.ResultDesc || '').slice(0, 255),
          r.TransactionID || null, String(params.ReceiverPartyPublicName || '').slice(0, 100) || null,
          Date.now(), r.OriginatorConversationID || '', r.ConversationID || '']
      );
      await markStale();
    } catch (e) {
      console.error('[earnings] B2C result handling failed', e);
    }
  });

  router.post('/mpesa/b2c/timeout/:token', async (req, res) => {
    res.json({ ResultCode: 0, ResultDesc: 'Accepted' });
    try {
      if (req.params.token !== process.env.MPESA_CALLBACK_TOKEN) return;
      const r = req.body?.Result || req.body || {};
      // Safaricom may still have moved the money: never resend, a person checks it.
      await db.query(
        `UPDATE earnings_payouts SET status = 'unknown', result_desc = 'Queue timeout', updated_at_millis = ?
         WHERE (originator_conversation_id = ? OR conversation_id = ?) AND status IN ('sending', 'sent')`,
        [Date.now(), r.OriginatorConversationID || '', r.ConversationID || '']
      );
    } catch (e) {
      console.error('[earnings] B2C timeout handling failed', e);
    }
  });

  // ------------------------------------------------------------- owner endpoints
  function owner(req, res, next) {
    const want = process.env.EARNINGS_ADMIN_TOKEN || '';
    const got = String(req.headers['x-admin-token'] || '');
    const okLength = want.length >= 24 && got.length === want.length;
    if (!okLength || !crypto.timingSafeEqual(Buffer.from(got), Buffer.from(want))) {
      return res.status(401).json({ success: false, message: 'Not allowed' });
    }
    next();
  }

  // What the current period has earned so far and how it would be split.
  router.get('/mpesa/earnings/preview', owner, async (req, res) => {
    try {
      const cfg = env();
      const people = parseSplit(process.env.EARNINGS_SPLIT, normalizePhone);
      const start = periodStart(Date.now(), cfg.period);
      const end = nextPeriodStart(start, cfg.period);
      const { total, payments } = await income(start, end);
      const [last] = await db.query(
        'SELECT carry_out FROM earnings_periods WHERE period = ? ORDER BY period_start DESC LIMIT 1',
        [cfg.period]
      );
      const available = total + (last.length ? Number(last[0].carry_out) : 0);
      const toSplit = available - Math.floor((available * cfg.keepPercent) / 100);
      res.json({
        success: true,
        enabled: cfg.enabled,
        dryRun: cfg.dryRun,
        period: periodKey(start, cfg.period),
        endsAt: new Date(end).toISOString(),
        paysAfter: new Date(end + cfg.delayMs).toISOString(),
        incomeSoFar: total,
        payments,
        toSplit,
        split: splitAmount(toSplit, people),
      });
    } catch (e) {
      res.status(500).json({ success: false, message: e.message });
    }
  });

  // Closed periods and their payouts, newest first.
  router.get('/mpesa/earnings/periods', owner, async (req, res) => {
    const [periods] = await db.query('SELECT * FROM earnings_periods ORDER BY period_start DESC LIMIT 24');
    const ids = periods.map((p) => p.id);
    const [payouts] = ids.length
      ? await db.query('SELECT * FROM earnings_payouts WHERE period_id IN (?) ORDER BY id', [ids])
      : [[]];
    res.json({
      success: true,
      periods: periods.map((p) => ({ ...p, payouts: payouts.filter((o) => o.period_id === p.id) })),
    });
  });

  // Runs the scheduler now (closing finished periods and sending what is due).
  router.post('/mpesa/earnings/run', owner, async (req, res) => {
    await tick();
    res.json({ success: true });
  });

  // After checking an 'unknown' or 'failed' payout in the M-Pesa portal:
  //   {"status":"paid","receipt":"..."}  money arrived
  //   {"status":"pending"}               it did not arrive: send it again (new conversation id)
  router.post('/mpesa/earnings/payouts/:id', owner, async (req, res) => {
    const status = req.body?.status;
    if (!['paid', 'pending'].includes(status)) {
      return res.status(400).json({ success: false, message: 'status must be paid or pending' });
    }
    const [r] = await db.query(
      `UPDATE earnings_payouts SET status = ?, mpesa_receipt = COALESCE(?, mpesa_receipt), attempts = 0,
         originator_conversation_id = IF(? = 'pending', ?, originator_conversation_id),
         result_desc = 'Set by owner', updated_at_millis = ?
       WHERE id = ? AND status IN ('unknown', 'failed')`,
      [status, req.body?.receipt || null, status, `BSAT-${crypto.randomUUID()}`, Date.now(), Number(req.params.id)]
    );
    if (!r.affectedRows) return res.status(404).json({ success: false, message: 'No unknown or failed payout with that id' });
    if (status === 'pending') {
      await db.query(
        `UPDATE earnings_periods p JOIN earnings_payouts o ON o.period_id = p.id
         SET p.status = 'paying' WHERE o.id = ? AND p.status = 'done'`,
        [Number(req.params.id)]
      );
    }
    res.json({ success: true });
  });

  if (env().enabled) {
    // Validate the setup once at start, so a typo shows in the log immediately.
    try {
      parseSplit(process.env.EARNINGS_SPLIT, normalizePhone);
      console.log(`[earnings] split every ${env().period}${env().dryRun ? ' (dry run: no money is sent)' : ''}`);
    } catch (e) {
      console.error('[earnings] disabled:', e.message);
    }
    setTimeout(tick, 30 * 1000).unref?.();
    setInterval(tick, TICK_MS).unref?.();
  }
};

module.exports.splitAmount = splitAmount;
module.exports.periodStart = periodStart;
module.exports.nextPeriodStart = nextPeriodStart;
module.exports.parseSplit = parseSplit;
