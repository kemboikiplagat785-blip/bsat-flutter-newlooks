// Daily till report: shortly after midnight (Kenyan time) e-mails what BSAT's Till received the
// day before, 00:00 to 23:59, to the addresses in DAILY_REPORT_TO.
//
//  * Plans and token packs are BSAT's own income. Shop sales paid into BSAT's Till for agents
//    (collected_by = 'bsat') are shown apart: that money is owed to the agents.
//  * Each day is e-mailed at most once: its row in daily_reports is unique, and only the process
//    that inserts it sends it. A failed send is retried on later ticks, up to MAX_ATTEMPTS.
//  * If the server slept through a night, the missed days (up to CATCH_UP_DAYS back) are sent
//    when it wakes, oldest first.
//
// See README.md, "Daily till report".
'use strict';

const crypto = require('crypto');

const EAT_OFFSET_MS = 3 * 3600 * 1000; // Kenya is UTC+3 all year
const DAY_MS = 24 * 3600 * 1000;
const TICK_MS = 15 * 60 * 1000;
const MAX_ATTEMPTS = 3;
const CATCH_UP_DAYS = 7;
const STUCK_AFTER_MS = 30 * 60 * 1000; // 'sending' this long: the process died mid-send
const MAX_RECIPIENTS = 10;

/** UTC millis of 00:00 Kenyan time on the Kenyan day containing [millis]. */
function kenyaDayStart(millis) {
  const eat = new Date(millis + EAT_OFFSET_MS);
  return Date.UTC(eat.getUTCFullYear(), eat.getUTCMonth(), eat.getUTCDate()) - EAT_OFFSET_MS;
}

/** 'YYYY-MM-DD' (Kenyan date) of a day start. */
function dayKey(start) {
  return new Date(start + EAT_OFFSET_MS).toISOString().slice(0, 10);
}

/** Day start (UTC millis) of a 'YYYY-MM-DD' Kenyan date, or null. */
function parseDayKey(key) {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(String(key || ''))) return null;
  const ms = Date.parse(`${key}T00:00:00+03:00`);
  return Number.isNaN(ms) || dayKey(ms) !== key ? null : ms;
}

/** Comma/space separated e-mail addresses; throws on a bad one. */
function parseRecipients(raw) {
  const list = String(raw || '')
    .split(/[,;\s]+/)
    .map((s) => s.trim())
    .filter(Boolean);
  if (!list.length) throw new Error('DAILY_REPORT_TO is empty');
  for (const a of list) {
    if (!/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(a)) throw new Error(`DAILY_REPORT_TO: "${a}" is not an e-mail address`);
  }
  if (list.length > MAX_RECIPIENTS) throw new Error(`DAILY_REPORT_TO lists more than ${MAX_RECIPIENTS} addresses`);
  return [...new Set(list)];
}

const ksh = (n) => `KES ${Number(n || 0).toLocaleString('en-KE')}`;

function longDate(key) {
  return new Date(`${key}T12:00:00Z`).toLocaleDateString('en-GB', {
    weekday: 'long', day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC',
  });
}

/**
 * The e-mail for one day. [day] = { key, plans: [{tier, days, payments, total}], tokens: {payments,
 * total}, shop: {payments, total}, previousTotal, monthTotal }.
 */
function buildReport(day) {
  const plansTotal = day.plans.reduce((a, p) => a + p.total, 0);
  const plansCount = day.plans.reduce((a, p) => a + p.payments, 0);
  const own = plansTotal + day.tokens.total;
  const till = own + day.shop.total;
  const diff = own - day.previousTotal;
  const change = day.previousTotal === 0
    ? ''
    : ` (${diff >= 0 ? '+' : '-'}${ksh(Math.abs(diff))} on the day before)`;

  const lines = [
    `BSAT Till report for ${longDate(day.key)}, 00:00 to 23:59`,
    '',
    `Total received in the Till: ${ksh(till)}`,
    `BSAT income (plans + tokens): ${ksh(own)}${change}`,
    '',
    `Plans: ${plansCount} payment${plansCount === 1 ? '' : 's'}, ${ksh(plansTotal)}`,
    ...day.plans.map((p) => `  ${p.tier} ${p.days} day${p.days === 1 ? '' : 's'}: ${p.payments} x, ${ksh(p.total)}`),
    `Token packs: ${day.tokens.payments} payment${day.tokens.payments === 1 ? '' : 's'}, ${ksh(day.tokens.total)}`,
  ];
  if (day.shop.payments) {
    lines.push(`Shop sales for agents: ${day.shop.payments} payment${day.shop.payments === 1 ? '' : 's'}, `
      + `${ksh(day.shop.total)} (owed to the agents)`);
  }
  lines.push('', `BSAT income this month so far: ${ksh(day.monthTotal)}`);

  return {
    subject: `BSAT Till ${day.key}: ${ksh(till)}`,
    text: `${lines.join('\n')}\n`,
  };
}

module.exports = function dailyReport(db, router) {
  const env = () => ({
    enabled: process.env.DAILY_REPORT_ENABLED === '1',
    // Minutes after midnight before sending, so late M-Pesa callbacks for 23:5x land first.
    delayMs: Math.max(5, Number(process.env.DAILY_REPORT_SEND_AFTER_MINUTES) || 30) * 60 * 1000,
  });

  let transporter = null;
  function mailer() {
    if (transporter) return transporter;
    let nodemailer;
    try {
      nodemailer = require('nodemailer');
    } catch (_) {
      throw new Error('nodemailer is not installed: run "npm install nodemailer" in the API folder');
    }
    const host = process.env.SMTP_HOST;
    const user = process.env.SMTP_USER;
    if (!host || !user || !process.env.SMTP_PASS) throw new Error('SMTP_HOST / SMTP_USER / SMTP_PASS not set');
    const port = Number(process.env.SMTP_PORT) || 465;
    transporter = nodemailer.createTransport({
      host,
      port,
      secure: port === 465,
      auth: { user, pass: process.env.SMTP_PASS },
    });
    return transporter;
  }

  async function send(report) {
    const to = parseRecipients(process.env.DAILY_REPORT_TO);
    await mailer().sendMail({
      from: process.env.DAILY_REPORT_FROM || `BSAT Reports <${process.env.SMTP_USER}>`,
      to: to.join(', '),
      subject: report.subject,
      text: report.text,
    });
  }

  // Same rule as the earnings split: a payment belongs to the day its PIN prompt was sent.
  async function totals(from, to) {
    const [rows] = await db.query(
      `SELECT purpose, tier, days, COUNT(*) AS payments, COALESCE(SUM(amount), 0) AS total
       FROM mpesa_payments
       WHERE status = 'paid' AND amount > 0 AND created_at_millis >= ? AND created_at_millis < ?
         AND (purpose IN ('subscription', 'tokens') OR (purpose = 'shop' AND collected_by = 'bsat'))
       GROUP BY purpose, tier, days`,
      [from, to]
    );
    const sum = (list) => ({
      payments: list.reduce((a, r) => a + Number(r.payments), 0),
      total: list.reduce((a, r) => a + Number(r.total), 0),
    });
    const plans = rows
      .filter((r) => r.purpose === 'subscription')
      .map((r) => ({ tier: r.tier || 'Plan', days: Number(r.days) || 0, payments: Number(r.payments), total: Number(r.total) }))
      .sort((a, b) => a.tier.localeCompare(b.tier) || a.days - b.days);
    return {
      plans,
      tokens: sum(rows.filter((r) => r.purpose === 'tokens')),
      shop: sum(rows.filter((r) => r.purpose === 'shop')),
    };
  }

  async function ownIncome(from, to) {
    const t = await totals(from, to);
    return t.plans.reduce((a, p) => a + p.total, 0) + t.tokens.total;
  }

  async function dayData(start) {
    const key = dayKey(start);
    const t = await totals(start, start + DAY_MS);
    const monthStart = parseDayKey(`${key.slice(0, 8)}01`);
    return {
      key,
      ...t,
      previousTotal: await ownIncome(start - DAY_MS, start),
      monthTotal: await ownIncome(monthStart, start + DAY_MS),
    };
  }

  /** Sends [start]'s report if this process claims it (or it failed before). */
  async function sendDay(start, { force = false } = {}) {
    const key = dayKey(start);
    const now = Date.now();
    const claimId = crypto.randomUUID();
    if (force) {
      await db.query(
        `INSERT INTO daily_reports (report_date, status, attempts, claim_id, updated_at_millis)
         VALUES (?, 'sending', 0, ?, ?)
         ON DUPLICATE KEY UPDATE status = 'sending', attempts = 0, claim_id = VALUES(claim_id),
           updated_at_millis = VALUES(updated_at_millis)`,
        [key, claimId, now]
      );
    } else {
      await db.query(
        `INSERT IGNORE INTO daily_reports (report_date, status, attempts, claim_id, updated_at_millis)
         VALUES (?, 'sending', 0, ?, ?)`,
        [key, claimId, now]
      );
      // Retry a failed one, or one whose sender died mid-send.
      await db.query(
        `UPDATE daily_reports SET status = 'sending', claim_id = ?, updated_at_millis = ?
         WHERE report_date = ? AND attempts < ?
           AND (status = 'failed' OR (status = 'sending' AND updated_at_millis < ?))`,
        [claimId, now, key, MAX_ATTEMPTS, now - STUCK_AFTER_MS]
      );
    }
    const [mine] = await db.query(
      "SELECT 1 FROM daily_reports WHERE report_date = ? AND claim_id = ? AND status = 'sending'",
      [key, claimId]
    );
    if (!mine.length) return { key, sent: false, skipped: true };

    let data;
    try {
      data = await dayData(start);
      const report = buildReport(data);
      await send(report);
      const own = data.plans.reduce((a, p) => a + p.total, 0) + data.tokens.total;
      await db.query(
        `UPDATE daily_reports SET status = 'sent', attempts = attempts + 1, income_total = ?, till_total = ?,
           error = NULL, sent_at_millis = ?, updated_at_millis = ? WHERE report_date = ? AND claim_id = ?`,
        [own, own + data.shop.total, Date.now(), Date.now(), key, claimId]
      );
      console.log(`[daily-report] ${key} sent: ${report.subject}`);
      return { key, sent: true, subject: report.subject };
    } catch (e) {
      await db.query(
        `UPDATE daily_reports SET status = 'failed', attempts = attempts + 1, error = ?, updated_at_millis = ?
         WHERE report_date = ? AND claim_id = ?`,
        [String(e.message).slice(0, 255), Date.now(), key, claimId]
      );
      console.error(`[daily-report] ${key} failed:`, e.message);
      return { key, sent: false, error: e.message };
    }
  }

  let running = false;
  async function tick() {
    if (running || !env().enabled) return;
    running = true;
    try {
      const now = Date.now();
      const today = kenyaDayStart(now);
      // Yesterday is due once the delay after midnight has passed.
      const lastDue = now - today >= env().delayMs ? today - DAY_MS : today - 2 * DAY_MS;
      // First run: only the last due day, so turning this on does not e-mail a week of reports.
      const [last] = await db.query(
        "SELECT DATE_FORMAT(MAX(report_date), '%Y-%m-%d') AS d FROM daily_reports"
      );
      const lastStart = last[0]?.d ? parseDayKey(last[0].d) : null;
      let start = lastStart == null ? lastDue : Math.max(lastStart, lastDue - (CATCH_UP_DAYS - 1) * DAY_MS);
      for (; start <= lastDue; start += DAY_MS) await sendDay(start);
    } catch (e) {
      console.error('[daily-report] tick failed', e.message);
    } finally {
      running = false;
    }
  }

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

  function dayFrom(req) {
    if (!req.query.date && !req.body?.date) return kenyaDayStart(Date.now()) - DAY_MS;
    return parseDayKey(req.query.date || req.body.date);
  }

  // The report for ?date=YYYY-MM-DD (default yesterday), without sending it. Today works too
  // (so far).
  router.get('/mpesa/report/daily/preview', owner, async (req, res) => {
    const start = dayFrom(req);
    if (start == null) return res.status(400).json({ success: false, message: 'date must be YYYY-MM-DD' });
    try {
      const data = await dayData(start);
      res.json({ success: true, ...buildReport(data), data });
    } catch (e) {
      res.status(500).json({ success: false, message: e.message });
    }
  });

  // E-mails {date} (default yesterday) now, even if it was sent before: to test the setup.
  router.post('/mpesa/report/daily/send', owner, async (req, res) => {
    const start = dayFrom(req);
    if (start == null) return res.status(400).json({ success: false, message: 'date must be YYYY-MM-DD' });
    const result = await sendDay(start, { force: true });
    res.status(result.sent ? 200 : 500).json({ success: result.sent, ...result });
  });

  // Last 30 reports and how they went.
  router.get('/mpesa/report/daily', owner, async (req, res) => {
    const [rows] = await db.query(
      `SELECT DATE_FORMAT(report_date, '%Y-%m-%d') AS report_date, status, attempts, income_total, till_total, error, sent_at_millis
       FROM daily_reports ORDER BY report_date DESC LIMIT 30`
    );
    res.json({ success: true, enabled: env().enabled, reports: rows });
  });

  // Runs the scheduler now (sends any day that is due).
  router.post('/mpesa/report/daily/run', owner, async (req, res) => {
    await tick();
    res.json({ success: true });
  });

  if (env().enabled) {
    try {
      const to = parseRecipients(process.env.DAILY_REPORT_TO);
      console.log(`[daily-report] e-mailing ${to.length} address${to.length === 1 ? '' : 'es'} after midnight`);
    } catch (e) {
      console.error('[daily-report] setup problem:', e.message);
    }
    setTimeout(tick, 45 * 1000).unref?.();
    setInterval(tick, TICK_MS).unref?.();
  }
};

module.exports.kenyaDayStart = kenyaDayStart;
module.exports.dayKey = dayKey;
module.exports.parseDayKey = parseDayKey;
module.exports.parseRecipients = parseRecipients;
module.exports.buildReport = buildReport;
