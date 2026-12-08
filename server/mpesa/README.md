# BSAT M-Pesa (Daraja) module

Adds M-Pesa STK push to the BSAT API (`api.bsat.co.ke`):

- **Subscriptions and tokens** – the app's Payments & subscriptions page sends a PIN prompt; money goes to BSAT's Till.
  Airtime (Sambaza) is no longer used for any BSAT payment, so `mpesa_payments` holds all of BSAT's income.
- **Online shop** – `bingwa.bsat.co.ke/<agent>` sends a PIN prompt; money goes to **that agent's own Till**
  using the agent's own Daraja keys (entered in the app under My Link). BSAT never holds agents' money,
  so refunds and reversals stay between the agent and their customer.

No new npm packages are needed (uses `express`, `jsonwebtoken`, `mysql2` already in the server).

## Files

| File | Purpose |
|---|---|
| `index.js` | Express router with all endpoints (mount at `/api`) |
| `daraja.js` | Safaricom client: OAuth token, STK push, STK query |
| `secrets.js` | AES-256-GCM encryption of agents' Daraja keys |
| `plans.js` | Server-side plan and token-pack prices (must match `kSubscriptionTiers` and `kTokens` in the app) |
| `daily_report.js` | E-mails yesterday's Till income every morning (see *Daily till report*) |
| `migration.sql` | Creates `mpesa_payments` and `agent_mpesa_config` |
| `.env.example` | Settings to add to the server's `.env` |

## Install on HostAfrica (cPanel)

1. **Back up first**: in File Manager, compress the API app folder (the one with `server.js`) and download the zip.
2. **Upload** this `mpesa` folder into the API app folder, next to `server.js` and `routes/`.
3. **Database**: phpMyAdmin → the API database → *SQL* tab → paste `migration.sql` → *Go*.
   The file is safe to run again; run it after every update of this folder.
4. **Settings**: add the variables from `.env.example` to the server's `.env`
   (or cPanel → *Setup Node.js App* → *Environment variables*). Generate the two random values with the
   `node -e ...` commands shown in that file.
5. **Mount the routes** in `server.js`, after `app.use(express.json())` and after `db` and `JWT_SECRET` exist:

   ```js
   const mpesaRoutes = require('./mpesa')(db, JWT_SECRET);
   app.use('/api', mpesaRoutes);
   ```
6. **Restart** the Node app (cPanel → *Setup Node.js App* → *Restart*).
7. **Check**: `https://api.bsat.co.ke/api/sitelink/purchase/test` should return
   `{"success":false,"message":"Order not found"}` (JSON, not "Cannot GET").

## Till (Buy Goods) values

| Setting | Value |
|---|---|
| `MPESA_SHORTCODE` | The Till's **store / head-office number** (used as `BusinessShortCode` and in the password) |
| `MPESA_TILL_NUMBER` | The **Till number** customers pay into (`PartyB`) |
| `MPESA_PASSKEY` | The Lipa Na M-Pesa Online passkey Safaricom sent for that store number at Go-Live |

The Daraja app must have **M-Pesa Express (Lipa Na M-Pesa Online)** approved for the store number.
Agents enter the same three values plus their Consumer Key/Secret in the BSAT app (My Link → M-Pesa Till).

## Endpoints

| Method & path | Auth | Used by |
|---|---|---|
| `POST /api/mpesa/subscription/stk` `{planId, phone}` | user | App: start plan payment (price comes from `plans.js`) |
| `GET  /api/mpesa/payments/:id` | user | App: poll status (queries Daraja if the callback is late) |
| `POST /api/mpesa/tokens/stk` `{packId, phone}` | user | App: start token-pack payment (price and tokens come from `plans.js`) |
| `POST /api/mpesa/payments/:id/claim` | user | App: mark plan / tokens applied on the phone |
| `GET  /api/mpesa/subscription/unclaimed` | user | App: recover plans and tokens paid while the app was closed |
| `GET/PUT/DELETE /api/mpesa/agent-config` | user | App: agent's Till + Daraja keys (keys are write-only) |
| `GET  /api/mpesa/shop/orders` | user | Agent phone: paid orders waiting for delivery |
| `POST /api/mpesa/shop/orders/:id/delivered` | user | Agent phone: mark an order delivered |
| `POST /api/sitelink/purchase` `{linkExtension, offerId, phone, mpesaNumber}` | public | Shop page: start purchase |
| `GET  /api/sitelink/purchase/:id` | public | Shop page: poll order status and the bundle's delivery result |
| `POST /api/mpesa/bot/stk` `{payerPhone, recipientPhone, amount, offerName, channel}` | user | Agent phone: WhatsApp / SMS bot sends a PIN prompt to the agent's own Till (409 `notConfigured` when M-Pesa Till is off; the bot then sends the Till instructions). Stored as a `shop` payment; poll `GET /api/mpesa/payments/:id` |
| `POST /api/mpesa/shop/claim` `{receipt, amount, payerHint}` | user | Agent phone: the M-Pesa SMS it received pays which shop order (so "Buy for another number" goes to the right number) |
| `POST /api/mpesa/shop/orders/:id/result` `{status, message}` | user | Agent phone: bundle `processing` / `delivered` / `failed`, shown on the shop page |
| `POST /api/mpesa/callback/:MPESA_CALLBACK_TOKEN` | Safaricom | Payment result |

Optional: pass `{ onShopOrderPaid: async ({ userId, order }) => { /* send FCM to agent's device */ } }`
as the third argument to push paid orders to the agent's phone immediately instead of waiting for it to poll.

Optional: `onPaidForDevice: async ({ deviceId, payment }) => { /* FCM to the device with devices.id = deviceId */ }`
pushes `{ type: 'subscription_gift' }` to a phone that another phone bought a plan or token pack for
(Subscription screen → "Buy for another phone"; migration v7), so it applies it at once. Without it
the phone applies it at its next check (within 30 minutes while the app runs).

## Moving a subscription to a new phone

`transfer.js` (mounted by `index.js`; tables in migration **v9**). Plans and tokens live on the
phone once claimed, so every BSAT Online phone reports what it holds every 30 minutes and when the
Subscription screen opens. On a new phone, Subscription screen → **Move from my old phone** lists the
account's other phones that hold a running plan or tokens; **Move here** moves the old phone's last
report to the new phone. The old phone removes its copy (plans bought before the move, and the moved
tokens) the next time it is online.

| Endpoint | Who | What |
|---|---|---|
| `POST /api/mpesa/subscription/entitlement` `{deviceName, plans, tokens}` | user | Phone: report what it holds; answered with `movedOut` when it must clear a move |
| `POST /api/mpesa/subscription/entitlement/cleared` `{deviceName, moveId}` | user | Old phone: it cleared what was moved |
| `GET  /api/mpesa/subscription/movable?deviceName=` | user | New phone: the account's other phones and what they hold |
| `POST /api/mpesa/subscription/move` `{fromDeviceName, toDeviceName}` | user | New phone: move it |
| `GET  /api/mpesa/subscription/moves/pending?deviceName=` | user | New phone: moves not yet applied (app closed mid-way) |
| `POST /api/mpesa/subscription/moves/:id/applied` `{deviceName}` | user | New phone: it applied the move |

Limits: both phones on the same account; one move per account every 30 days; never more than the
account paid for (plan days per tier in the last 400 days, tokens bought). A phone that is never
online again keeps its local copy, but it cannot be moved a second time.

Optional: `onSubscriptionMoved: async ({ deviceId }) => { /* FCM { type: 'subscription_moved' } to devices.id = deviceId */ }`
tells the old phone at once. Without it the old phone clears its copy at its next 30-minute check.

## Income statistics

Everything BSAT's own Till received (subscriptions and tokens), by month:

```sql
SELECT DATE_FORMAT(FROM_UNIXTIME(created_at_millis / 1000), '%Y-%m') AS month,
       purpose, COUNT(*) AS payments, SUM(amount) AS total
FROM mpesa_payments
WHERE status = 'paid' AND purpose <> 'shop'
GROUP BY month, purpose
ORDER BY month DESC, purpose;
```

## Automatic earnings split

`earnings.js` splits BSAT's income (paid subscriptions + token packs in `mpesa_payments`) between
the people in `EARNINGS_SPLIT` at the end of every week or month (Kenyan time), and sends each share
to their M-Pesa with B2C. Example for 4:3:3 monthly:

```
EARNINGS_SPLIT_ENABLED=1
EARNINGS_DRY_RUN=1
EARNINGS_PERIOD=month
EARNINGS_SPLIT=Ann=2547XXXXXXXX:4,Ben=2547XXXXXXXX:3,Cy=2547XXXXXXXX:3
```

How it runs: every 15 minutes the server checks for a finished period (it waits
`EARNINGS_PAY_AFTER_HOURS`, default 2, so late payment callbacks land), stores it in
`earnings_periods` with one `earnings_payouts` row per person, then sends the B2C payments.
KES 1,001 splits as 401 / 300 / 300: shares are rounded down and the leftover shillings go to the
largest remainders, so the parts always add up. If any share would be under KES 10 (Safaricom's
minimum), the whole amount carries over to the next period.

**Never pays twice**: each period and each person's payout is unique in the database. A payout is
retried only when Safaricom refused it; once accepted, it is not sent again automatically. If no result
arrives it becomes `unknown`: check it in the M-Pesa Org Portal, then mark it (below).

### What you need from Safaricom

STK payments land in the **Till**. B2C pays from a **B2C shortcode** (Bulk Disbursement account), so:

1. Apply for B2C (Safaricom business care / your account manager) and get a B2C shortcode.
2. In the M-Pesa Org Portal create an **API operator (initiator)** for that shortcode.
3. On developer.safaricom.co.ke add the **B2C** product to the Daraja app (or a new app: then set
   `MPESA_B2C_CONSUMER_KEY/SECRET`). Generate the **Security Credential** from the initiator password.
4. Move money from the Till to the B2C account. Ask Safaricom for an automatic **settlement/sweep**
   from the Till to the B2C working account, or move it in the Org Portal before the period ends.
   B2C fails with "insufficient funds" if the B2C account has less than the split (the payout then
   retries on the next ticks, up to 3 times, and then stays `failed`).
5. Fill in the `MPESA_B2C_*` values and `EARNINGS_ADMIN_TOKEN`, run `migration.sql`, restart.

### Going live

1. Leave `EARNINGS_DRY_RUN=1` for the first period. Check the split:
   ```
   curl -H "X-Admin-Token: <EARNINGS_ADMIN_TOKEN>" https://api.bsat.co.ke/api/mpesa/earnings/preview
   curl -H "X-Admin-Token: <EARNINGS_ADMIN_TOKEN>" https://api.bsat.co.ke/api/mpesa/earnings/periods
   ```
   Dry-run periods are recorded but never paid later.
2. Set `EARNINGS_DRY_RUN=0` and restart. From the next finished period, money is sent.
3. Optional: `POST /api/mpesa/earnings/run` (same header) runs the check immediately.
4. After checking an `unknown`/`failed` payout in the portal:
   `POST /api/mpesa/earnings/payouts/<id>` with `{"status":"paid","receipt":"..."}` (it arrived) or
   `{"status":"pending"}` (it did not: send again).

| Method & path | Auth | Purpose |
|---|---|---|
| `GET  /api/mpesa/earnings/preview` | `X-Admin-Token` | This period's income so far and its split |
| `GET  /api/mpesa/earnings/periods` | `X-Admin-Token` | Last 24 periods with their payouts |
| `POST /api/mpesa/earnings/run` | `X-Admin-Token` | Run the scheduler now |
| `POST /api/mpesa/earnings/payouts/:id` | `X-Admin-Token` | Resolve an unknown / failed payout |
| `POST /api/mpesa/b2c/result/:MPESA_CALLBACK_TOKEN` | Safaricom | B2C result |
| `POST /api/mpesa/b2c/timeout/:MPESA_CALLBACK_TOKEN` | Safaricom | B2C queue timeout |

cPanel note: Passenger may stop an idle Node app. The scheduler catches up the next time the app wakes
(any request), so a missed hour only delays a payout. To be exact, add a cPanel cron job every
15 minutes: `curl -s -X POST -H "X-Admin-Token: <token>" https://api.bsat.co.ke/api/mpesa/earnings/run`.

## Daily till report

`daily_report.js` e-mails what BSAT's Till received the day before (00:00 to 23:59 Kenyan time) to
up to 10 people, about 30 minutes after midnight. Example e-mail:

```
Subject: BSAT Till 2026-11-30: KES 4,870

BSAT Till report for Monday 30 November 2026, 00:00 to 23:59

Total received in the Till: KES 4,870
BSAT income (plans + tokens): KES 4,420 (+KES 310 on the day before)

Plans: 23 payments, KES 4,240
  Offline 1 day: 9 x, KES 90
  Online 5 days: 14 x, KES 1,400
  ...
Token packs: 6 payments, KES 180
Shop sales for agents: 3 payments, KES 450 (owed to the agents)

BSAT income this month so far: KES 96,300
```

Only `paid` payments count, by the day the PIN prompt was sent (the same rule as the earnings split).
Shop sales paid into BSAT's Till for agents are listed apart because that money is owed to them.

Setup:

1. Create a mailbox for sending, e.g. `reports@bsat.co.ke` (cPanel -> *Email Accounts*). Its
   *Connect Devices* page shows the SMTP server and port.
2. In the API folder run `npm install nodemailer` (cPanel -> *Setup Node.js App* -> *Run NPM Install*
   after adding `"nodemailer": "^6.9.0"` to `package.json`).
3. Run `migration.sql` again (adds `daily_reports`).
4. Add the `DAILY_REPORT_*` and `SMTP_*` values from `.env.example`, with `DAILY_REPORT_ENABLED=1`,
   and set `EARNINGS_ADMIN_TOKEN` if it is not set yet. Restart.
5. Test now (sends yesterday's report even if it was sent already):
   ```
   curl -X POST -H "X-Admin-Token: <EARNINGS_ADMIN_TOKEN>" https://api.bsat.co.ke/api/mpesa/report/daily/send
   ```

Each day is sent once; a failed send is retried every 15 minutes, up to 3 times. If the server was
asleep, missed days (up to 7) are sent when it wakes. To stop the reports, set `DAILY_REPORT_ENABLED=0`
and restart. The same cPanel cron job as for the earnings split keeps it on time:
`curl -s -X POST -H "X-Admin-Token: <token>" https://api.bsat.co.ke/api/mpesa/report/daily/run`.

| Method & path | Auth | Purpose |
|---|---|---|
| `GET  /api/mpesa/report/daily/preview?date=YYYY-MM-DD` | `X-Admin-Token` | The report for a day (default yesterday; today = so far), not sent |
| `POST /api/mpesa/report/daily/send` `{date}` | `X-Admin-Token` | E-mail a day's report now (default yesterday) |
| `GET  /api/mpesa/report/daily` | `X-Admin-Token` | Last 30 reports and whether they were sent |
| `POST /api/mpesa/report/daily/run` | `X-Admin-Token` | Run the scheduler now |

## Shop orders for another number

The agent's phone buys bundles from the M-Pesa SMS its Till receives, and that SMS only
shows the number that paid. So when a payment SMS arrives, the app asks
`POST /api/mpesa/shop/claim` whether it pays for a shop order. If it does, the app writes the
order's recipient number into the SMS before buying, then reports the result to
`/api/mpesa/shop/orders/:id/result`. The shop page shows that result to the customer.

Orders are matched by M-Pesa receipt. If Safaricom's callback hasn't arrived yet, they are
matched by amount plus the payer number shown in the SMS (it may be masked), and only when
exactly one order matches. Run the **v5** part of `migration.sql` (the `delivery_*` columns) before
deploying this version.

