// Minimal Safaricom Daraja client (STK push + STK query) with no dependencies.
// Works on Node 14+ (uses the built-in https module, not fetch).
'use strict';

const https = require('https');

const HOSTS = {
  production: 'api.safaricom.co.ke',
  sandbox: 'sandbox.safaricom.co.ke',
};

function host() {
  const env = (process.env.MPESA_ENV || 'production').toLowerCase();
  return HOSTS[env] || HOSTS.production;
}

function request(method, path, { headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const payload = body === undefined ? undefined : JSON.stringify(body);
    const req = https.request(
      {
        method,
        host: host(),
        path,
        headers: {
          Accept: 'application/json',
          ...(payload ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(payload) } : {}),
          ...headers,
        },
        timeout: 30000,
      },
      (res) => {
        let raw = '';
        res.setEncoding('utf8');
        res.on('data', (c) => (raw += c));
        res.on('end', () => {
          let json = null;
          try { json = raw ? JSON.parse(raw) : {}; } catch (_) { /* non-JSON error page */ }
          resolve({ status: res.statusCode, json, raw });
        });
      }
    );
    req.on('timeout', () => req.destroy(new Error('Daraja request timed out')));
    req.on('error', reject);
    if (payload) req.write(payload);
    req.end();
  });
}

// Access tokens live ~3599s; cache per consumer key so each agent's keys get their own token.
const tokenCache = new Map();

async function getAccessToken(consumerKey, consumerSecret) {
  const cached = tokenCache.get(consumerKey);
  if (cached && cached.expiresAt > Date.now() + 60000) return cached.token;

  const basic = Buffer.from(`${consumerKey}:${consumerSecret}`).toString('base64');
  const res = await request('GET', '/oauth/v1/generate?grant_type=client_credentials', {
    headers: { Authorization: `Basic ${basic}` },
  });
  if (res.status !== 200 || !res.json || !res.json.access_token) {
    const err = new Error('Could not get an M-Pesa access token. Check the Consumer Key and Consumer Secret.');
    err.code = 'DARAJA_AUTH';
    err.details = res.json || res.raw;
    throw err;
  }
  const ttl = (Number(res.json.expires_in) || 3599) * 1000;
  tokenCache.set(consumerKey, { token: res.json.access_token, expiresAt: Date.now() + ttl });
  return res.json.access_token;
}

// Daraja expects Kenyan local time (EAT, UTC+3) as YYYYMMDDHHmmss.
function timestamp() {
  return new Date(Date.now() + 3 * 3600 * 1000).toISOString().replace(/[-:TZ.]/g, '').slice(0, 14);
}

function password(shortCode, passkey, ts) {
  return Buffer.from(`${shortCode}${passkey}${ts}`).toString('base64');
}

/**
 * Start an STK push (the M-Pesa PIN prompt on the customer's phone).
 *
 * creds: {
 *   consumerKey, consumerSecret, passkey,
 *   shortCode   - BusinessShortCode. For a Till this is the STORE (head office) number.
 *   partyB      - Where money lands. For a Till this is the TILL number.
 *   type        - 'till' (CustomerBuyGoodsOnline) or 'paybill' (CustomerPayBillOnline)
 * }
 */
async function stkPush(creds, { phone, amount, accountReference, description, callbackUrl }) {
  const token = await getAccessToken(creds.consumerKey, creds.consumerSecret);
  const ts = timestamp();
  const body = {
    BusinessShortCode: creds.shortCode,
    Password: password(creds.shortCode, creds.passkey, ts),
    Timestamp: ts,
    TransactionType: creds.type === 'paybill' ? 'CustomerPayBillOnline' : 'CustomerBuyGoodsOnline',
    Amount: amount,
    PartyA: phone,
    PartyB: creds.partyB,
    PhoneNumber: phone,
    CallBackURL: callbackUrl,
    AccountReference: String(accountReference || 'BSAT').slice(0, 12),
    TransactionDesc: String(description || 'Payment').slice(0, 13),
  };
  const res = await request('POST', '/mpesa/stkpush/v1/processrequest', {
    headers: { Authorization: `Bearer ${token}` },
    body,
  });
  const j = res.json || {};
  if (res.status === 200 && String(j.ResponseCode) === '0' && j.CheckoutRequestID) {
    return {
      merchantRequestId: j.MerchantRequestID,
      checkoutRequestId: j.CheckoutRequestID,
      customerMessage: j.CustomerMessage,
    };
  }
  const err = new Error(j.errorMessage || j.ResponseDescription || 'M-Pesa did not accept the payment request.');
  err.code = 'DARAJA_STK';
  err.details = j || res.raw;
  throw err;
}

/**
 * Ask Daraja for the result of an STK push (used when a callback was missed).
 * Returns { state: 'pending' | 'paid' | 'cancelled' | 'failed', resultCode, resultDesc }.
 */
async function stkQuery(creds, checkoutRequestId) {
  const token = await getAccessToken(creds.consumerKey, creds.consumerSecret);
  const ts = timestamp();
  const res = await request('POST', '/mpesa/stkpushquery/v1/query', {
    headers: { Authorization: `Bearer ${token}` },
    body: {
      BusinessShortCode: creds.shortCode,
      Password: password(creds.shortCode, creds.passkey, ts),
      Timestamp: ts,
      CheckoutRequestID: checkoutRequestId,
    },
  });
  const j = res.json || {};
  if (j.ResultCode === undefined) {
    // e.g. errorCode 500.001.1001 "The transaction is being processed"
    return { state: 'pending', resultCode: null, resultDesc: j.errorMessage || 'Processing' };
  }
  return { ...classifyResult(Number(j.ResultCode)), resultCode: Number(j.ResultCode), resultDesc: j.ResultDesc };
}

function classifyResult(code) {
  if (code === 0) return { state: 'paid' };
  if (code === 1032) return { state: 'cancelled' }; // user cancelled the prompt
  if (code === 4999) return { state: 'pending' }; // "The transaction is still under processing"
  return { state: 'failed' }; // 1 insufficient funds, 1037 timeout, 2001 wrong PIN, ...
}

/**
 * Send money from a B2C shortcode to a phone (Business to Customer).
 *
 * creds: {
 *   consumerKey, consumerSecret - of a Daraja app with the B2C product
 *   shortCode           - the B2C (bulk disbursement) shortcode the money leaves from (PartyA)
 *   initiatorName       - the API operator created in the M-Pesa Org Portal
 *   securityCredential  - that operator's password encrypted with Safaricom's certificate
 *                         (Daraja portal -> APIs -> B2C -> "Security Credentials")
 * }
 * Returns { conversationId, originatorConversationId } once Safaricom has ACCEPTED the
 * request; the actual result arrives later on resultUrl.
 */
async function b2cPayment(creds, { originatorConversationId, phone, amount, remarks, occasion, resultUrl, timeoutUrl }) {
  const token = await getAccessToken(creds.consumerKey, creds.consumerSecret);
  const res = await request('POST', '/mpesa/b2c/v3/paymentrequest', {
    headers: { Authorization: `Bearer ${token}` },
    body: {
      OriginatorConversationID: originatorConversationId,
      InitiatorName: creds.initiatorName,
      SecurityCredential: creds.securityCredential,
      CommandID: 'BusinessPayment',
      Amount: amount,
      PartyA: creds.shortCode,
      PartyB: phone,
      Remarks: String(remarks || 'BSAT earnings').slice(0, 100),
      QueueTimeOutURL: timeoutUrl,
      ResultURL: resultUrl,
      Occassion: String(occasion || '').slice(0, 100), // sic: Daraja's spelling
    },
  });
  const j = res.json || {};
  if (res.status === 200 && String(j.ResponseCode) === '0' && j.ConversationID) {
    return { conversationId: j.ConversationID, originatorConversationId: j.OriginatorConversationID };
  }
  const err = new Error(j.errorMessage || j.ResponseDescription || 'M-Pesa did not accept the B2C payment.');
  err.code = 'DARAJA_B2C';
  err.details = j || res.raw;
  throw err;
}

module.exports = { getAccessToken, stkPush, stkQuery, classifyResult, b2cPayment };
