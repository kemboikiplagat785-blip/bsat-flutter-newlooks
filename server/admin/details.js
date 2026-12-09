// Detail pages behind the dashboard figures: GET /api/admin/details/:key?period=
// Every page has the same shape, so the app draws all of them with one screen:
//   { title, periods, period, summary: [{label, value, prev?, kind}],
//     chart?: {title, kind, points: [{day, value}]},
//     breakdowns: [{title, kind, items: [{label, value, sub?, ownerId?, rcId?}]}],
//     listTitle, rows: [{title, sub, value?, kind?, status?, time?, ends?, ownerId?, rcId?}] }
// kind is 'money' or 'count'. time and ends are milliseconds.
'use strict';

const DAY = 24 * 60 * 60 * 1000;
const EAT = 3 * 60 * 60 * 1000;
const LIST_MAX = 300;

const PERIODS = ['today', 'yesterday', '7d', 'month', 'lastmonth', '30d', '90d', 'year'];

const startOfDay = (ms) => Math.floor((ms + EAT) / DAY) * DAY - EAT;
const startOfMonth = (ms, back = 0) => {
  const d = new Date(ms + EAT);
  return Date.UTC(d.getUTCFullYear(), d.getUTCMonth() - back, 1) - EAT;
};

/** [from, to) in milliseconds, plus the period just before it with the same length. */
function range(period) {
  const now = Date.now();
  const today = startOfDay(now);
  let from;
  let to = now;
  switch (period) {
    case 'today': from = today; break;
    case 'yesterday': from = today - DAY; to = today; break;
    case '7d': from = today - 6 * DAY; break;
    case '30d': from = today - 29 * DAY; break;
    case '90d': from = today - 89 * DAY; break;
    case 'lastmonth': from = startOfMonth(now, 1); to = startOfMonth(now); break;
    case 'year': { const d = new Date(now + EAT); from = Date.UTC(d.getUTCFullYear(), 0, 1) - EAT; break; }
    default: from = startOfMonth(now); // month
  }
  return { from, to, prevFrom: from - (to - from), prevTo: from };
}

/** The chart covers the period, but never less than 14 days so it is worth looking at. */
const chartFrom = (r) => Math.min(r.from, startOfDay(r.to - 1) - 13 * DAY);

const n = (v) => Number(v || 0);
const rcMs = (v) => (v ? Date.parse(String(v).replace(' ', 'T') + (String(v).endsWith('Z') ? '' : 'Z')) : null);
const kes = (v) => `KSh ${n(v).toLocaleString('en-KE')}`;
const parsePlans = (v) => {
  if (!v) return [];
  if (Array.isArray(v)) return v;
  try { const p = JSON.parse(v); return Array.isArray(p) ? p : []; } catch (e) { return []; }
};
const dayKey = (d) => new Date(n(d) * DAY).toISOString().slice(0, 10);
const join = (parts) => parts.filter((p) => p != null && p !== '').join(' · ');

module.exports = ({ db, airtimeDb, rcDb, plans: SUBSCRIPTION_PLANS, toDb, fail, compareVersions }) => {
  const one = async (conn, sql, p) => (await conn.query(sql, p))[0][0];
  const all = async (conn, sql, p) => (await conn.query(sql, p))[0];
  const need = (conn, env) => { if (!conn) throw fail(503, `Set ${env} in .env`); return conn; };

  // Daily totals for BSAT/Airtime tables, which keep times as milliseconds.
  async function dailyMs(conn, table, valueSql, where, params, r) {
    const rows = await all(conn,
      `SELECT FLOOR((created_at_millis + ${EAT}) / ${DAY}) AS d, ${valueSql} AS v FROM ${table}
       WHERE ${where} AND created_at_millis >= ? AND created_at_millis < ? GROUP BY d ORDER BY d`,
      [...params, chartFrom(r), r.to]);
    return rows.map((x) => ({ day: dayKey(x.d), value: n(x.v) }));
  }
  // Same for RemoteClone, which keeps UTC DATETIME.
  async function dailyRc(table, valueSql, where, params, r) {
    const rows = await all(rcDb,
      `SELECT DATE(created_at + INTERVAL 3 HOUR) AS d, ${valueSql} AS v FROM ${table}
       WHERE ${where} AND created_at >= ? AND created_at < ? GROUP BY d ORDER BY d`,
      [...params, toDb(chartFrom(r)), toDb(r.to)]);
    return rows.map((x) => ({ day: String(x.d).slice(0, 10), value: n(x.v) }));
  }
  const planName = (id, tier, days) => {
    const p = SUBSCRIPTION_PLANS[id];
    return p ? `${p.tier} ${p.days}d` : (tier ? `${tier}${days ? ` ${days}d` : ''}` : null);
  };

  const pages = {
    // ------------------------------------------------------------------ BSAT
    async bsat_income(r) {
      const W = "status = 'paid' AND amount > 0 AND purpose IN ('subscription','tokens','sms')";
      const sum = (a, b) => one(db, `SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS c, COUNT(DISTINCT user_id) AS owners
        FROM mpesa_payments WHERE ${W} AND created_at_millis >= ? AND created_at_millis < ?`, [a, b]);
      const [cur, prev] = await Promise.all([sum(r.from, r.to), sum(r.prevFrom, r.prevTo)]);
      const P = [r.from, r.to];
      const byKind = await all(db, `SELECT purpose, COALESCE(SUM(amount),0) AS v, COUNT(*) AS c FROM mpesa_payments
        WHERE ${W} AND created_at_millis >= ? AND created_at_millis < ? GROUP BY purpose ORDER BY v DESC`, P);
      const byPlan = await all(db, `SELECT plan_id, tier, days, COALESCE(SUM(amount),0) AS v, COUNT(*) AS c FROM mpesa_payments
        WHERE ${W} AND purpose = 'subscription' AND created_at_millis >= ? AND created_at_millis < ?
        GROUP BY plan_id, tier, days ORDER BY v DESC LIMIT 12`, P);
      const top = await all(db, `SELECT p.user_id, u.email, COALESCE(SUM(p.amount),0) AS v, COUNT(*) AS c FROM mpesa_payments p
        LEFT JOIN users u ON u.id = p.user_id WHERE ${W.replace(/(status|amount|purpose)/g, 'p.$1')}
        AND p.created_at_millis >= ? AND p.created_at_millis < ? GROUP BY p.user_id, u.email ORDER BY v DESC LIMIT 10`, P);
      const rows = await all(db, `SELECT p.*, u.email FROM mpesa_payments p LEFT JOIN users u ON u.id = p.user_id
        WHERE ${W.replace(/(status|amount|purpose)/g, 'p.$1')} AND p.created_at_millis >= ? AND p.created_at_millis < ?
        ORDER BY p.id DESC LIMIT ${LIST_MAX}`, P);
      return {
        title: 'BSAT income',
        summary: [
          { label: 'Income', value: n(cur.amount), prev: n(prev.amount), kind: 'money' },
          { label: 'Payments', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'Paying owners', value: n(cur.owners), prev: n(prev.owners), kind: 'count' },
          { label: 'Average payment', value: n(cur.c) ? Math.round(n(cur.amount) / n(cur.c)) : 0, kind: 'money' },
        ],
        chart: { title: 'Income per day', kind: 'money', points: await dailyMs(db, 'mpesa_payments', 'COALESCE(SUM(amount),0)', W, [], r) },
        breakdowns: [
          { title: 'By kind', kind: 'money', items: byKind.map((x) => ({ label: x.purpose, value: n(x.v), sub: `${n(x.c)} payments` })) },
          { title: 'By plan', kind: 'money', items: byPlan.map((x) => ({ label: planName(x.plan_id, x.tier, x.days) || `plan ${x.plan_id}`, value: n(x.v), sub: `${n(x.c)} payments` })) },
          { title: 'Top paying owners', kind: 'money', items: top.map((x) => ({ label: x.email || `user ${x.user_id}`, value: n(x.v), sub: `${n(x.c)} payments`, ownerId: x.user_id })) },
        ],
        listTitle: 'Payments',
        rows: rows.map((p) => ({
          title: p.email || `user ${p.user_id}`,
          sub: join([p.purpose === 'subscription' ? planName(p.plan_id, p.tier, p.days) : p.purpose === 'tokens' ? `${n(p.tokens)} tokens` : p.purpose,
            p.payer_phone, p.mpesa_receipt]),
          value: n(p.amount), kind: 'money', time: n(p.created_at_millis), ownerId: p.user_id,
        })),
      };
    },

    async bsat_plans() {
      const ents = await all(db, `SELECT e.device_id, e.plans, e.tokens, e.reported_at_millis, d.device_name, d.user_id, u.email
        FROM device_entitlements e JOIN devices d ON d.id = e.device_id LEFT JOIN users u ON u.id = d.user_id
        WHERE e.moved_out_transfer_id IS NULL`);
      const now = Date.now();
      const byTier = {};
      const byOwner = {};
      const rows = [];
      let soon = 0;
      for (const e of ents) {
        const active = parsePlans(e.plans).filter((p) => n(p.till) > now);
        if (!active.length) continue;
        for (const p of active) byTier[p.tier] = (byTier[p.tier] || 0) + 1;
        const key = e.user_id;
        byOwner[key] = byOwner[key] || { label: e.email || `user ${e.user_id}`, value: 0, ownerId: e.user_id };
        byOwner[key].value++;
        const ends = Math.min(...active.map((p) => n(p.till)));
        if (ends - now < 3 * DAY) soon++;
        rows.push({
          title: e.device_name,
          sub: join([e.email, active.map((p) => p.tier).join(' + '), e.tokens != null ? `${n(e.tokens)} tokens` : null]),
          ends, ownerId: e.user_id,
        });
      }
      rows.sort((a, b) => a.ends - b.ends);
      return {
        title: 'Phones with a plan',
        summary: [
          { label: 'Phones with a plan', value: rows.length, kind: 'count' },
          { label: 'Ending in 3 days', value: soon, kind: 'count' },
          ...Object.entries(byTier).map(([t, v]) => ({ label: t, value: v, kind: 'count' })),
        ],
        breakdowns: [
          { title: 'By plan', kind: 'count', items: Object.entries(byTier).sort((a, b) => b[1] - a[1]).map(([t, v]) => ({ label: t, value: v })) },
          { title: 'Owners with most phones on a plan', kind: 'count', items: Object.values(byOwner).sort((a, b) => b.value - a.value).slice(0, 10) },
        ],
        listTitle: 'Phones, soonest to end first',
        rows: rows.slice(0, LIST_MAX),
      };
    },

    async bsat_owners(r) {
      const c = (a, b) => one(db, 'SELECT COUNT(*) AS c FROM users WHERE created_at_millis >= ? AND created_at_millis < ?', [a, b]);
      const [cur, prev, total, withPhones, paying] = await Promise.all([
        c(r.from, r.to), c(r.prevFrom, r.prevTo),
        one(db, 'SELECT COUNT(*) AS c FROM users'),
        one(db, 'SELECT COUNT(DISTINCT user_id) AS c FROM devices'),
        one(db, `SELECT COUNT(DISTINCT user_id) AS c FROM mpesa_payments WHERE status = 'paid' AND amount > 0
          AND purpose IN ('subscription','tokens','sms') AND created_at_millis >= ? AND created_at_millis < ?`, [r.from, r.to]),
      ]);
      const most = await all(db, `SELECT d.user_id, u.email, COUNT(*) AS v FROM devices d LEFT JOIN users u ON u.id = d.user_id
        GROUP BY d.user_id, u.email ORDER BY v DESC LIMIT 10`);
      const rows = await all(db, `SELECT u.id, u.email, u.name, u.created_at_millis,
          (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.id) AS phones
        FROM users u WHERE u.created_at_millis >= ? AND u.created_at_millis < ? ORDER BY u.id DESC LIMIT ${LIST_MAX}`, [r.from, r.to]);
      return {
        title: 'BSAT owners',
        summary: [
          { label: 'New owners', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'All owners', value: n(total.c), kind: 'count' },
          { label: 'Owners with a phone', value: n(withPhones.c), kind: 'count' },
          { label: 'Owners who paid', value: n(paying.c), kind: 'count' },
        ],
        chart: { title: 'New owners per day', kind: 'count', points: await dailyMs(db, 'users', 'COUNT(*)', '1=1', [], r) },
        breakdowns: [
          { title: 'Most phones', kind: 'count', items: most.map((x) => ({ label: x.email || `user ${x.user_id}`, value: n(x.v), ownerId: x.user_id })) },
        ],
        listTitle: 'New owners',
        rows: rows.map((u) => ({
          title: u.name || u.email, sub: join([u.name ? u.email : null, `${n(u.phones)} phones`]),
          time: n(u.created_at_millis), ownerId: u.id,
        })),
      };
    },

    async bsat_phones(r) {
      const c = (a, b) => one(db, 'SELECT COUNT(*) AS c FROM devices WHERE created_at_millis >= ? AND created_at_millis < ?', [a, b]);
      const [cur, prev, total] = await Promise.all([
        c(r.from, r.to), c(r.prevFrom, r.prevTo),
        one(db, "SELECT COUNT(*) AS c, SUM(status = 'loggedIn') AS li, SUM(status = 'loggedOut') AS lo FROM devices"),
      ]);
      const models = await all(db, `SELECT COALESCE(model, 'unknown') AS m, COUNT(*) AS v FROM devices GROUP BY m ORDER BY v DESC LIMIT 10`);
      const android = await all(db, `SELECT COALESCE(android_version, 'unknown') AS a, COUNT(*) AS v FROM devices GROUP BY a ORDER BY v DESC LIMIT 10`);
      const rows = await all(db, `SELECT d.id, d.device_name, d.model, d.android_version, d.status, d.user_id, d.created_at_millis, u.email
        FROM devices d LEFT JOIN users u ON u.id = d.user_id
        WHERE d.created_at_millis >= ? AND d.created_at_millis < ? ORDER BY d.id DESC LIMIT ${LIST_MAX}`, [r.from, r.to]);
      return {
        title: 'BSAT phones',
        summary: [
          { label: 'New phones', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'All phones', value: n(total.c), kind: 'count' },
          { label: 'Logged in', value: n(total.li), kind: 'count' },
          { label: 'Logged out', value: n(total.lo), kind: 'count' },
        ],
        chart: { title: 'New phones per day', kind: 'count', points: await dailyMs(db, 'devices', 'COUNT(*)', '1=1', [], r) },
        breakdowns: [
          { title: 'Models', kind: 'count', items: models.map((x) => ({ label: x.m, value: n(x.v) })) },
          { title: 'Android versions', kind: 'count', items: android.map((x) => ({ label: `Android ${x.a}`, value: n(x.v) })) },
        ],
        listTitle: 'New phones',
        rows: rows.map((d) => ({
          title: d.device_name, sub: join([d.email, d.model, d.android_version ? `Android ${d.android_version}` : null]),
          status: d.status, time: n(d.created_at_millis), ownerId: d.user_id,
        })),
      };
    },

    async bsat_shop(r) {
      const W = "status = 'paid' AND purpose = 'shop'";
      const sum = (a, b) => one(db, `SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS c, COUNT(DISTINCT user_id) AS shops
        FROM mpesa_payments WHERE ${W} AND created_at_millis >= ? AND created_at_millis < ?`, [a, b]);
      const [cur, prev] = await Promise.all([sum(r.from, r.to), sum(r.prevFrom, r.prevTo)]);
      const top = await all(db, `SELECT p.user_id, u.email, u.link_extension, COALESCE(SUM(p.amount),0) AS v, COUNT(*) AS c
        FROM mpesa_payments p LEFT JOIN users u ON u.id = p.user_id
        WHERE p.status = 'paid' AND p.purpose = 'shop' AND p.created_at_millis >= ? AND p.created_at_millis < ?
        GROUP BY p.user_id, u.email, u.link_extension ORDER BY v DESC LIMIT 10`, [r.from, r.to]);
      const rows = await all(db, `SELECT p.*, u.email FROM mpesa_payments p LEFT JOIN users u ON u.id = p.user_id
        WHERE p.status = 'paid' AND p.purpose = 'shop' AND p.created_at_millis >= ? AND p.created_at_millis < ?
        ORDER BY p.id DESC LIMIT ${LIST_MAX}`, [r.from, r.to]);
      return {
        title: 'Shop sales',
        summary: [
          { label: 'Sales', value: n(cur.amount), prev: n(prev.amount), kind: 'money' },
          { label: 'Orders', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'Shops selling', value: n(cur.shops), prev: n(prev.shops), kind: 'count' },
          { label: 'Average order', value: n(cur.c) ? Math.round(n(cur.amount) / n(cur.c)) : 0, kind: 'money' },
        ],
        chart: { title: 'Shop sales per day', kind: 'money', points: await dailyMs(db, 'mpesa_payments', 'COALESCE(SUM(amount),0)', W, [], r) },
        breakdowns: [
          { title: 'Top shops', kind: 'money', items: top.map((x) => ({ label: x.link_extension || x.email || `user ${x.user_id}`, value: n(x.v), sub: `${n(x.c)} orders`, ownerId: x.user_id })) },
        ],
        listTitle: 'Orders',
        rows: rows.map((p) => ({
          title: p.email || `user ${p.user_id}`, sub: join([p.payer_phone, p.recipient_phone, p.mpesa_receipt, p.delivery_status]),
          value: n(p.amount), kind: 'money', time: n(p.created_at_millis), ownerId: p.user_id,
        })),
      };
    },

    async bsat_free() {
      const rows = await all(db, `SELECT f.*, u.email, u.name, (SELECT COUNT(*) FROM devices d WHERE d.user_id = f.user_id) AS phones
        FROM admin_free_owners f JOIN users u ON u.id = f.user_id ORDER BY f.created_at_millis DESC`);
      const phones = rows.reduce((a, x) => a + n(x.phones), 0);
      return {
        title: 'Free owners',
        summary: [
          { label: 'Free owners', value: rows.length, kind: 'count' },
          { label: 'Their phones', value: phones, kind: 'count' },
        ],
        breakdowns: [],
        listTitle: 'Free owners',
        rows: rows.map((f) => ({
          title: f.name || f.email,
          sub: join([f.name ? f.email : null, planName(f.plan_id), `${n(f.phones)} phones`, f.note, `by ${f.added_by}`]),
          time: n(f.created_at_millis), ownerId: f.user_id,
        })),
      };
    },

    // Which BSAT version each phone runs (reported by BSAT 4.2.67+, see versions.js).
    async bsat_versions() {
      const rows = await all(db, `SELECT d.id, d.device_name, d.model, d.status, d.app_version, d.last_seen_millis, d.user_id, u.email, u.name
        FROM devices d LEFT JOIN users u ON u.id = d.user_id`);
      const now = Date.now();
      const counts = {};
      const owners = {};
      for (const d of rows) {
        const v = d.app_version || 'not reported';
        counts[v] = (counts[v] || 0) + 1;
        if (d.app_version) {
          const o = owners[d.user_id] || (owners[d.user_id] = { email: d.email, versions: new Set() });
          o.versions.add(d.app_version);
        }
      }
      const reported = Object.keys(counts).filter((v) => v !== 'not reported').sort(compareVersions);
      const newest = reported[reported.length - 1] || null;
      const onNewest = newest ? counts[newest] : 0;
      const known = rows.length - (counts['not reported'] || 0);
      const order = (d) => (d.app_version ? 0 : 1);
      const list = rows
        .sort((a, b) => order(a) - order(b) || compareVersions(a.app_version || '0', b.app_version || '0') || n(b.last_seen_millis) - n(a.last_seen_millis));
      return {
        title: 'BSAT versions',
        summary: [
          { label: 'Newest in use', value: newest || '-', kind: 'text' },
          { label: `Phones on ${newest || 'newest'}`, value: onNewest, kind: 'count' },
          { label: 'Phones on older versions', value: known - onNewest, kind: 'count' },
          { label: 'Not reported yet', value: counts['not reported'] || 0, kind: 'count' },
          { label: 'Seen in the last 7 days', value: rows.filter((d) => n(d.last_seen_millis) > now - 7 * DAY).length, kind: 'count' },
          { label: 'Owners reporting', value: Object.keys(owners).length, kind: 'count' },
        ],
        breakdowns: [
          { title: 'Phones per version', kind: 'count', items: [...reported].reverse().map((v) => ({ label: v, value: counts[v] }))
            .concat(counts['not reported'] ? [{ label: 'not reported (older than 4.2.67, or not opened since)', value: counts['not reported'] }] : []) },
        ],
        listTitle: 'Phones, oldest version first',
        rows: list.slice(0, 2000).map((d) => ({
          title: `${d.app_version ? `v${d.app_version}` : 'not reported'} · ${d.device_name}`,
          sub: join([d.name || d.email, d.model, d.last_seen_millis ? null : 'not seen since tracking began']),
          status: d.app_version && d.app_version === newest ? 'newest' : (d.app_version ? 'older' : null),
          time: d.last_seen_millis ? n(d.last_seen_millis) : null, ownerId: d.user_id,
        })),
      };
    },

    // --------------------------------------------------------------- Airtime
    async airtime_sales(r) {
      const a = need(airtimeDb, 'ADMIN_AIRTIME_DB');
      const W = "status = 'delivered'";
      const sum = (x, y) => one(a, `SELECT COALESCE(SUM(pay_amount),0) AS paid, COALESCE(SUM(airtime_amount),0) AS airtime,
        COUNT(*) AS c, COUNT(DISTINCT user_id) AS buyers FROM airtime_orders WHERE ${W} AND created_at_millis >= ? AND created_at_millis < ?`, [x, y]);
      const [cur, prev] = await Promise.all([sum(r.from, r.to), sum(r.prevFrom, r.prevTo)]);
      const byStatus = await all(a, `SELECT status, COUNT(*) AS v FROM airtime_orders
        WHERE created_at_millis >= ? AND created_at_millis < ? GROUP BY status ORDER BY v DESC`, [r.from, r.to]);
      const top = await all(a, `SELECT user_id, MAX(user_email) AS email, COALESCE(SUM(pay_amount),0) AS v, COUNT(*) AS c FROM airtime_orders
        WHERE ${W} AND created_at_millis >= ? AND created_at_millis < ? GROUP BY user_id ORDER BY v DESC LIMIT 10`, [r.from, r.to]);
      const rows = await all(a, `SELECT * FROM airtime_orders WHERE ${W} AND created_at_millis >= ? AND created_at_millis < ?
        ORDER BY id DESC LIMIT ${LIST_MAX}`, [r.from, r.to]);
      return {
        title: 'Airtime sales',
        summary: [
          { label: 'Paid', value: n(cur.paid), prev: n(prev.paid), kind: 'money' },
          { label: 'Airtime sent', value: n(cur.airtime), prev: n(prev.airtime), kind: 'money' },
          { label: 'Difference', value: n(cur.paid) - n(cur.airtime), prev: n(prev.paid) - n(prev.airtime), kind: 'money' },
          { label: 'Orders', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'Buyers', value: n(cur.buyers), prev: n(prev.buyers), kind: 'count' },
        ],
        chart: { title: 'Paid per day', kind: 'money', points: await dailyMs(a, 'airtime_orders', 'COALESCE(SUM(pay_amount),0)', W, [], r) },
        breakdowns: [
          { title: 'Top buyers', kind: 'money', items: top.map((x) => ({ label: x.email || `user ${x.user_id}`, value: n(x.v), sub: `${n(x.c)} orders`, ownerId: x.user_id })) },
          { title: 'All orders by status', kind: 'count', items: byStatus.map((x) => ({ label: x.status, value: n(x.v) })) },
        ],
        listTitle: 'Delivered orders',
        rows: rows.map((o) => ({
          title: `${kes(o.airtime_amount)} → ${o.recipient_phone}`, sub: join([o.user_email, o.mpesa_receipt, o.delivery_mode]),
          value: n(o.pay_amount), kind: 'money', time: n(o.created_at_millis), ownerId: o.user_id,
        })),
      };
    },

    async airtime_stock(r) {
      const a = need(airtimeDb, 'ADMIN_AIRTIME_DB');
      const s = await one(a, 'SELECT stock_balance FROM airtime_settings WHERE id = 1');
      const moves = await all(a, `SELECT reason, COALESCE(SUM(change_amount),0) AS v, COUNT(*) AS c FROM airtime_stock_log
        WHERE created_at_millis >= ? AND created_at_millis < ? GROUP BY reason ORDER BY v`, [r.from, r.to]);
      const used = await one(a, `SELECT COALESCE(SUM(airtime_amount),0) AS v FROM airtime_orders
        WHERE status = 'delivered' AND created_at_millis >= ?`, [startOfDay(Date.now()) - 6 * DAY]);
      const perDay = n(used.v) / 7;
      const rows = await all(a, `SELECT * FROM airtime_stock_log WHERE created_at_millis >= ? AND created_at_millis < ?
        ORDER BY id DESC LIMIT ${LIST_MAX}`, [r.from, r.to]);
      return {
        title: 'Airtime stock',
        summary: [
          { label: 'Stock now', value: n(s?.stock_balance), kind: 'money' },
          { label: 'Sent per day (last 7 days)', value: Math.round(perDay), kind: 'money' },
          { label: 'Days left at that rate', value: perDay > 0 ? Math.floor(n(s?.stock_balance) / perDay) : 0, kind: 'count' },
        ],
        breakdowns: [
          { title: 'Stock changes by reason', kind: 'money', items: moves.map((x) => ({ label: x.reason, value: n(x.v), sub: `${n(x.c)} times` })) },
        ],
        listTitle: 'Stock changes',
        rows: rows.map((x) => ({
          title: `${n(x.change_amount) > 0 ? '+' : ''}${kes(x.change_amount)} · ${x.reason}`,
          sub: join([`balance ${kes(x.balance_after)}`, x.note, x.by_email, x.order_id ? `order ${x.order_id}` : null]),
          time: n(x.created_at_millis),
        })),
      };
    },

    async airtime_waiting() {
      const a = need(airtimeDb, 'ADMIN_AIRTIME_DB');
      const rows = await all(a, `SELECT * FROM airtime_orders WHERE status IN ('paid','sending','delivery_failed') ORDER BY id LIMIT ${LIST_MAX}`);
      const byStatus = {};
      for (const o of rows) byStatus[o.status] = (byStatus[o.status] || 0) + 1;
      return {
        title: 'Airtime waiting to send',
        summary: [
          { label: 'Orders waiting', value: rows.length, kind: 'count' },
          { label: 'Airtime owed', value: rows.reduce((s, o) => s + n(o.airtime_amount), 0), kind: 'money' },
          { label: 'Oldest waiting', value: rows.length ? Math.round((Date.now() - n(rows[0].created_at_millis)) / 60000) : 0, kind: 'minutes' },
        ],
        breakdowns: [
          { title: 'By status', kind: 'count', items: Object.entries(byStatus).map(([k, v]) => ({ label: k, value: v })) },
        ],
        listTitle: 'Oldest first',
        rows: rows.map((o) => ({
          title: `${kes(o.airtime_amount)} → ${o.recipient_phone}`, sub: join([o.user_email, o.mpesa_receipt, o.result_desc]),
          value: n(o.pay_amount), kind: 'money', status: o.status, time: n(o.created_at_millis), ownerId: o.user_id,
        })),
      };
    },

    // ----------------------------------------------------------- RemoteClone
    async rc_income(r) {
      need(rcDb, 'ADMIN_REMOTECLONE_DB');
      const sum = (x, y) => one(rcDb, `SELECT COALESCE(SUM(amount),0) AS amount, COUNT(*) AS c, COUNT(DISTINCT owner_id) AS payers
        FROM mpesa_transactions WHERE status = 'success' AND created_at >= ? AND created_at < ?`, [toDb(x), toDb(y)]);
      const [cur, prev] = await Promise.all([sum(r.from, r.to), sum(r.prevFrom, r.prevTo)]);
      const P = [toDb(r.from), toDb(r.to)];
      const byStatus = await all(rcDb, `SELECT status, COUNT(*) AS v FROM mpesa_transactions
        WHERE created_at >= ? AND created_at < ? GROUP BY status ORDER BY v DESC`, P);
      const rows = await all(rcDb, `SELECT t.*, u.email FROM mpesa_transactions t LEFT JOIN users u ON u.id = t.owner_id
        WHERE t.status = 'success' AND t.created_at >= ? AND t.created_at < ? ORDER BY t.created_at DESC LIMIT ${LIST_MAX}`, P);
      return {
        title: 'RemoteClone income',
        summary: [
          { label: 'Income', value: n(cur.amount), prev: n(prev.amount), kind: 'money' },
          { label: 'Payments', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'Payers', value: n(cur.payers), prev: n(prev.payers), kind: 'count' },
        ],
        chart: { title: 'Income per day', kind: 'money', points: await dailyRc('mpesa_transactions', 'COALESCE(SUM(amount),0)', "status = 'success'", [], r) },
        breakdowns: [
          { title: 'All payment attempts by status', kind: 'count', items: byStatus.map((x) => ({ label: x.status, value: n(x.v) })) },
        ],
        listTitle: 'Payments',
        rows: rows.map((t) => ({
          title: t.email || t.phone_number, sub: join([t.phone_number, t.result_desc]),
          value: n(t.amount), kind: 'money', time: rcMs(t.created_at), rcId: t.owner_id,
        })),
      };
    },

    async rc_plans() {
      need(rcDb, 'ADMIN_REMOTECLONE_DB');
      const now = toDb(Date.now());
      const rows = await all(rcDb, `SELECT s.*, u.email, p.display_name FROM subscriptions s JOIN users u ON u.id = s.owner_id
        LEFT JOIN profiles p ON p.id = u.id
        WHERE s.status <> 'canceled' AND (s.current_period_end > ? OR s.trial_ends_at > ?)`, [now, now]);
      const out = rows.map((s) => {
        const paid = rcMs(s.current_period_end);
        const paidOn = paid && paid > Date.now();
        const ends = paidOn ? paid : rcMs(s.trial_ends_at);
        return { title: s.display_name || s.email, sub: join([s.display_name ? s.email : null]), status: paidOn ? 'paid' : 'trial', ends, rcId: s.owner_id };
      }).sort((a, b) => a.ends - b.ends);
      const paid = out.filter((x) => x.status === 'paid').length;
      return {
        title: 'RemoteClone plans',
        summary: [
          { label: 'Paid', value: paid, kind: 'count' },
          { label: 'Free trial', value: out.length - paid, kind: 'count' },
          { label: 'Ending in 3 days', value: out.filter((x) => x.ends - Date.now() < 3 * DAY).length, kind: 'count' },
        ],
        breakdowns: [],
        listTitle: 'Soonest to end first',
        rows: out.slice(0, LIST_MAX),
      };
    },

    async rc_users(r) {
      need(rcDb, 'ADMIN_REMOTECLONE_DB');
      const c = (x, y) => one(rcDb, 'SELECT COUNT(*) AS c FROM users WHERE created_at >= ? AND created_at < ?', [toDb(x), toDb(y)]);
      const [cur, prev, total] = await Promise.all([c(r.from, r.to), c(r.prevFrom, r.prevTo), one(rcDb, 'SELECT COUNT(*) AS c FROM users')]);
      const rows = await all(rcDb, `SELECT u.id, u.email, u.created_at, p.display_name, p.phone_number,
          (SELECT COUNT(*) FROM devices d WHERE d.owner_id = u.id) AS phones
        FROM users u LEFT JOIN profiles p ON p.id = u.id WHERE u.created_at >= ? AND u.created_at < ?
        ORDER BY u.created_at DESC LIMIT ${LIST_MAX}`, [toDb(r.from), toDb(r.to)]);
      return {
        title: 'RemoteClone accounts',
        summary: [
          { label: 'New accounts', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'All accounts', value: n(total.c), kind: 'count' },
        ],
        chart: { title: 'New accounts per day', kind: 'count', points: await dailyRc('users', 'COUNT(*)', '1=1', [], r) },
        breakdowns: [],
        listTitle: 'New accounts',
        rows: rows.map((u) => ({
          title: u.display_name || u.email, sub: join([u.display_name ? u.email : null, u.phone_number, `${n(u.phones)} phones`]),
          time: rcMs(u.created_at), rcId: u.id,
        })),
      };
    },

    async rc_online() {
      need(rcDb, 'ADMIN_REMOTECLONE_DB');
      const five = toDb(Date.now() - 5 * 60 * 1000);
      const rows = await all(rcDb, `SELECT d.*, u.email FROM devices d LEFT JOIN users u ON u.id = d.owner_id
        WHERE d.last_seen_at > ? ORDER BY d.last_seen_at DESC LIMIT ${LIST_MAX}`, [toDb(startOfDay(Date.now()))]);
      const total = await one(rcDb, 'SELECT COUNT(*) AS c FROM devices');
      const versions = await all(rcDb, `SELECT COALESCE(app_version, 'unknown') AS v, COUNT(*) AS c FROM devices
        GROUP BY v ORDER BY c DESC LIMIT 10`);
      const online = rows.filter((d) => n(d.online) === 1 && String(d.last_seen_at) > five);
      return {
        title: 'RemoteClone phones',
        summary: [
          { label: 'Online now', value: online.length, kind: 'count' },
          { label: 'Seen today', value: rows.length, kind: 'count' },
          { label: 'All phones', value: n(total.c), kind: 'count' },
          { label: 'Blocked', value: rows.filter((d) => n(d.blocked) === 1).length, kind: 'count' },
        ],
        breakdowns: [
          { title: 'App versions (all phones)', kind: 'count', items: versions.map((x) => ({ label: x.v, value: n(x.c) })) },
        ],
        listTitle: 'Seen today',
        rows: rows.map((d) => ({
          title: d.name || d.model, sub: join([d.email, d.model, d.app_version ? `v${d.app_version}` : null,
            d.battery_level != null ? `${d.battery_level}%${n(d.charging) ? ' charging' : ''}` : null, d.network_type]),
          status: online.includes(d) ? 'online' : 'offline', time: rcMs(d.last_seen_at), rcId: d.owner_id,
        })),
      };
    },

    async rc_sessions(r) {
      need(rcDb, 'ADMIN_REMOTECLONE_DB');
      const c = (x, y) => one(rcDb, 'SELECT COUNT(*) AS c, COUNT(DISTINCT owner_id) AS o FROM remote_sessions WHERE created_at >= ? AND created_at < ?', [toDb(x), toDb(y)]);
      const [cur, prev] = await Promise.all([c(r.from, r.to), c(r.prevFrom, r.prevTo)]);
      const P = [toDb(r.from), toDb(r.to)];
      const byMode = await all(rcDb, 'SELECT mode, COUNT(*) AS v FROM remote_sessions WHERE created_at >= ? AND created_at < ? GROUP BY mode ORDER BY v DESC', P);
      const byEnd = await all(rcDb, "SELECT COALESCE(end_reason, status) AS e, COUNT(*) AS v FROM remote_sessions WHERE created_at >= ? AND created_at < ? GROUP BY e ORDER BY v DESC", P);
      const rows = await all(rcDb, `SELECT s.*, u.email FROM remote_sessions s LEFT JOIN users u ON u.id = s.owner_id
        WHERE s.created_at >= ? AND s.created_at < ? ORDER BY s.created_at DESC LIMIT ${LIST_MAX}`, P);
      return {
        title: 'RemoteClone sessions',
        summary: [
          { label: 'Sessions', value: n(cur.c), prev: n(prev.c), kind: 'count' },
          { label: 'Accounts using it', value: n(cur.o), prev: n(prev.o), kind: 'count' },
        ],
        chart: { title: 'Sessions per day', kind: 'count', points: await dailyRc('remote_sessions', 'COUNT(*)', '1=1', [], r) },
        breakdowns: [
          { title: 'By mode', kind: 'count', items: byMode.map((x) => ({ label: x.mode || 'unknown', value: n(x.v) })) },
          { title: 'How they ended', kind: 'count', items: byEnd.map((x) => ({ label: x.e || 'unknown', value: n(x.v) })) },
        ],
        listTitle: 'Sessions',
        rows: rows.map((s) => ({
          title: s.email || s.owner_id, sub: join([s.mode, s.end_reason]), status: s.status, time: rcMs(s.created_at), rcId: s.owner_id,
        })),
      };
    },
  };

  // Pages without a time period: they show the state right now.
  const NO_PERIOD = new Set(['bsat_plans', 'bsat_free', 'bsat_versions', 'airtime_waiting', 'rc_plans', 'rc_online']);

  return async (req, res) => {
    const key = String(req.params.key);
    const page = Object.prototype.hasOwnProperty.call(pages, key) ? pages[key] : null;
    if (!page) throw fail(404, 'Unknown page');
    const periods = !NO_PERIOD.has(key);
    const period = PERIODS.includes(String(req.query.period)) ? String(req.query.period) : 'month';
    const out = await page(range(period));
    res.json({ success: true, periods, period: periods ? period : null, ...out });
  };
};
