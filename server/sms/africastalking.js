// Minimal Africa's Talking SMS client with no dependencies (built-in https, Node 14+).
//   send()        POST /version1/messaging   (bulk SMS, form-encoded)
//   balance()     GET  /version1/user        (account balance)
'use strict';

const https = require('https');
const querystring = require('querystring');

const HOSTS = {
  production: 'api.africastalking.com',
  sandbox: 'api.sandbox.africastalking.com',
};

function config() {
  const env = (process.env.AT_ENV || 'production').toLowerCase();
  const username = env === 'sandbox' ? 'sandbox' : process.env.AT_USERNAME;
  const apiKey = process.env.AT_API_KEY;
  if (!username || !apiKey) throw new Error("Africa's Talking is not configured: set AT_USERNAME and AT_API_KEY in .env");
  return { host: HOSTS[env] || HOSTS.production, username, apiKey, sandbox: env === 'sandbox' };
}

function request(method, path, form) {
  const { host, apiKey } = config();
  return new Promise((resolve, reject) => {
    const payload = form ? querystring.stringify(form) : undefined;
    const req = https.request(
      {
        method,
        host,
        path,
        headers: {
          apiKey,
          Accept: 'application/json',
          // Required: AT's sandbox answers "403 Forbidden" (HTML) to requests without a User-Agent.
          'User-Agent': 'BSAT-SMS/1.0',
          ...(payload
            ? { 'Content-Type': 'application/x-www-form-urlencoded', 'Content-Length': Buffer.byteLength(payload) }
            : {}),
        },
        timeout: 60000,
      },
      (res) => {
        let raw = '';
        res.setEncoding('utf8');
        res.on('data', (c) => (raw += c));
        res.on('end', () => {
          let json = null;
          try { json = raw ? JSON.parse(raw) : {}; } catch (_) { /* plain-text error */ }
          resolve({ status: res.statusCode, json, raw });
        });
      }
    );
    req.on('timeout', () => req.destroy(new Error("Africa's Talking request timed out")));
    req.on('error', reject);
    if (payload) req.write(payload);
    req.end();
  });
}

// Per-recipient status codes returned when a message is submitted.
const ACCEPTED = new Set([100, 101, 102]); // Processed, Sent, Queued
const CODES = {
  401: 'RiskHold',
  402: 'InvalidSenderId',
  403: 'InvalidPhoneNumber',
  404: 'UnsupportedNumberType',
  405: 'InsufficientBalance',
  406: 'UserInBlacklist',
  407: 'CouldNotRoute',
  409: 'DoNotDisturbRejection',
  500: 'InternalServerError',
  501: 'GatewayError',
  502: 'RejectedByGateway',
};

/**
 * Sends one message to many numbers (+2547XXXXXXXX). Resolves to
 * [{ number, statusCode, status, messageId, costKes }] — one per recipient AT accepted or rejected.
 * Throws on a whole-request failure (bad key, network, AT down): err.retryable tells the caller
 * whether to try the batch again later.
 */
async function send({ to, message, from }) {
  const { username, sandbox } = config();
  const form = { username, to: to.join(','), message, bulkSMSMode: 1, enqueue: 1 };
  // The sandbox only accepts its own sender IDs; leaving it out uses the default.
  if (from && !sandbox) form.from = from;
  let res;
  try {
    res = await request('POST', '/version1/messaging', form);
  } catch (e) {
    e.retryable = true;
    throw e;
  }
  const data = res.json && res.json.SMSMessageData;
  if (res.status >= 300 || !data) {
    const text = String(res.raw).replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 200);
    const err = new Error(`Africa's Talking refused the request (HTTP ${res.status}): ${text}`);
    err.retryable = res.status === 429 || res.status >= 500;
    err.auth = res.status === 401;
    throw err;
  }
  return (data.Recipients || []).map((r) => ({
    number: r.number,
    statusCode: Number(r.statusCode),
    status: r.status || CODES[r.statusCode] || String(r.statusCode),
    messageId: r.messageId && r.messageId !== 'None' ? r.messageId : null,
    costKes: parseCost(r.cost),
  }));
}

// "KES 0.8000" -> 0.8
function parseCost(v) {
  const m = String(v || '').match(/([\d.]+)/);
  return m ? Number(m[1]) : null;
}

/** Account balance, e.g. { currency: 'KES', amount: 1234.5, raw: 'KES 1234.5000' }. */
async function balance() {
  const { username } = config();
  const res = await request('GET', `/version1/user?username=${encodeURIComponent(username)}`);
  const raw = res.json && res.json.UserData && res.json.UserData.balance;
  if (res.status >= 300 || !raw) throw new Error(`Could not read the Africa's Talking balance (HTTP ${res.status})`);
  const m = String(raw).match(/^([A-Z]{3})\s+([\d.]+)/);
  return { currency: m ? m[1] : null, amount: m ? Number(m[2]) : null, raw };
}

module.exports = { send, balance, ACCEPTED, CODES };
