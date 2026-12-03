# BSAT bulk SMS (Africa's Talking)

Agents buy SMS units with M-Pesa and send one message to many of their clients. The messages go
out through **Africa's Talking (AT)** under a registered **Sender ID** (e.g. `BSAT`), not from the
agent's own SIM, so the networks don't block the line for bulk sending.

- **Top-up**: STK push into BSAT's Till (the M-Pesa module's code). KES 100 at `SMS_PRICE_CENTS=60`
  buys 166 SMS.
- **1 unit = 1 SMS part to 1 number.** A 200-character message is 2 parts, so sending it to 300
  people costs 600 units. A message with an emoji or other non-GSM character is Unicode: 70
  characters per SMS instead of 160. Curly quotes and long dashes typed on phones are turned into plain ones so they
  don't double the price.
- Units are taken **before** sending (the balance never goes negative). They are **given back**
  for numbers AT rejects (invalid number, opted out, ...) and for numbers not yet sent when the agent
  cancels. A message AT accepted but the phone never got (switched off, expired) is not refunded,
  because AT charges BSAT for it.
- Sending runs in the background in batches of 500 and resumes after a restart. Messages go out
  only between `SMS_SEND_HOURS` (default 08:00-20:00 Kenyan time); sends outside wait until morning.

No new npm packages (uses `express`, `jsonwebtoken`, `mysql2`, already in the server).

## Before you start (business side)

1. **Price check.** Look up AT's current Kenya price per SMS for each network on your account
   (it gets cheaper at higher volume). `SMS_PRICE_CENTS` must be above it. The admin summary
   below shows your real average cost and margin.
2. **Sender ID.** In the AT dashboard: *SMS -> Sender IDs -> Request*. Choose a **promotional**
   (marketing, offers) or **transactional** (alerts, receipts) ID. Approval takes about 1-2 weeks
   and has a fee per network. Until then AT sends from its shared default sender.
3. **Consent and opt-out** (Kenya Data Protection Act and CA rules): agents may only text clients
   who agreed to receive messages. Promotional messages get AT's opt-out instruction, and people who
   opt out are blocked automatically (see *Opt-out callback*). Agents can also add numbers to their
   own stop list. As the reseller, you can switch off an agent who spams (see *Owner endpoints*).
4. **Prepay AT.** Agents' units are money BSAT owes in SMS. Keep the AT balance at or above
   `neededKes` in the admin summary. If AT runs out, sending pauses and the messages wait. Nothing
   is lost, and they go out after you top up.

## Install on HostAfrica (cPanel)

1. **Back up** the API app folder (as for the M-Pesa module).
2. **Upload** this `sms` folder into the API app folder, next to `mpesa/`. Upload the updated
   `mpesa/index.js` and `mpesa/migration.sql` too: the M-Pesa module loads `../sms` and credits SMS
   top-ups. `server.js` does not change.
3. **Database**: phpMyAdmin -> *SQL*: paste `sms/migration.sql` -> *Go* (after `mpesa/migration.sql`).
   Safe to run again.
4. **Settings**: add the variables from `sms/.env.example` to `.env`. Keep `SMS_ENABLED=0` for now.
5. **Restart** the Node app, then check. The wallet needs a logged-in user's token, so log in
   with any BSAT account first (PowerShell; a browser can't send the token):

   ```powershell
   $login = Invoke-RestMethod -Method Post -Uri https://api.bsat.co.ke/api/auth/login `
     -ContentType 'application/json' -Body '{"email":"YOUR_EMAIL","password":"YOUR_PASSWORD"}'
   Invoke-RestMethod -Uri https://api.bsat.co.ke/api/sms/wallet -Headers @{ Authorization = "Bearer $($login.token)" }
   ```

   Expected: `success: True`, `enabled: False`, `balance: 0`. What other replies mean:
   - `Cannot GET /api/sms/wallet`: the `sms` folder or the new `mpesa/index.js` is not on the server.
   - `No token`: the Authorization header was not sent (opened in a browser, or PowerShell's
     own `curl`; use `curl.exe` or the commands above).
   - `Invalid token`: the token is wrong or expired; log in again.
   - `Server setup: run server/sms/migration.sql`: the tables are missing.

### Africa's Talking account

1. Sign up at africastalking.com, create a team and an app, then top it up (M-Pesa Paybill shown in the dashboard).
2. *Settings -> API Key*: generate one, then put it in `AT_API_KEY`. `AT_USERNAME` is the app's username.
3. *SMS -> SMS Callback URLs*:
   - **Delivery Reports**: `https://api.bsat.co.ke/api/sms/dlr/<SMS_CALLBACK_TOKEN>`
   - **Bulk SMS Opt Out**: `https://api.bsat.co.ke/api/sms/optout/<SMS_CALLBACK_TOKEN>`
4. Test in the sandbox first: `AT_ENV=sandbox`, the sandbox API key, `SMS_ENABLED=1`. Messages
   appear in AT's simulator (developers.africastalking.com/simulator), not on real phones.
5. Live: `AT_ENV=production`, your live key and `AT_SENDER_ID` once approved, `SMS_ENABLED=1`, restart.
   Send a small message to your own numbers first.

## App endpoints (user token)

| Method & path | Purpose |
|---|---|
| `GET  /api/sms/wallet` | Balance, price, Sender ID, limits, send hours |
| `POST /api/sms/quote` `{message, recipientCount}` | Parts, Unicode or not, units needed (the app's counter must agree) |
| `POST /api/sms/topup/stk` `{amount, phone}` | Buy units: M-Pesa PIN prompt. Returns `paymentId`, `units` |
| `GET  /api/sms/topup/:paymentId` | Poll the top-up: `status`, `balance` (credited when paid) |
| `POST /api/sms/send` `{message, recipients[], clientRef}` | Send. `clientRef` (a new UUID per send) makes a retried request send only once. Returns the campaign and `skipped: {invalid, duplicates, optedOut}`. HTTP 402 = not enough balance |
| `GET  /api/sms/campaigns?limit=20` | Recent sends with counts per status |
| `GET  /api/sms/campaigns/:id` | One send, plus numbers that did not get it and why |
| `POST /api/sms/campaigns/:id/cancel` | Stop a send and refund numbers not yet sent |
| `GET/POST /api/sms/optouts` `{phones[]}` | The agent's stop list |
| `DELETE /api/sms/optouts/:phone` | Remove a number from the agent's stop list |

Recipient statuses: `queued`, `sending`, `sent` (accepted by AT), `delivered`, `failed` (not delivered),
`rejected` (refused by AT; refunded), `cancelled` (refunded), `unknown` (no answer from AT; may have
gone out; not refunded).

Numbers: any Kenyan mobile (Safaricom, Airtel, Telkom) as `07...`, `01...`, `2547...`, `+254...`.
Duplicates, invalid numbers and opted-out numbers are skipped and not charged.

## Owner endpoints (`X-Admin-Token`: `SMS_ADMIN_TOKEN` or `EARNINGS_ADMIN_TOKEN`)

| Method & path | Purpose |
|---|---|
| `GET  /api/sms/admin/summary` | AT balance, units owed to agents and the AT credit needed for them (`neededKes`), 30-day sales vs AT cost, worker errors |
| `POST /api/sms/admin/users/:userId` | `{senderId, suspended, dailyLimit, creditUnits, note}`: the agent's own approved Sender ID, switch them off, change their daily limit, give or take back units |
| `POST /api/sms/admin/run` | Send waiting messages now (e.g. right after topping up AT) |

```
curl -H "X-Admin-Token: <token>" https://api.bsat.co.ke/api/sms/admin/summary
curl -X POST -H "X-Admin-Token: <token>" -H "Content-Type: application/json" \
     -d '{"creditUnits":100,"note":"Launch bonus"}' https://api.bsat.co.ke/api/sms/admin/users/42
```

**Agents' own Sender IDs** (e.g. `MAMAJAYDATA`) are a paid extra you can offer: the agent pays you,
you request the ID on your AT account, and once AT approves it you set it with `senderId` above.

cPanel note: Passenger may stop an idle Node app, which pauses the sending queue. It resumes on the
next request. To keep large sends moving, add a cron job every 5 minutes:
`curl -s -X POST -H "X-Admin-Token: <token>" https://api.bsat.co.ke/api/sms/admin/run`.

## Statistics

SMS top-ups are not counted in the earnings split or the daily Till report: most of that money
pays AT. Profit for a month:

```sql
SELECT (SELECT COALESCE(SUM(amount), 0) FROM mpesa_payments WHERE purpose = 'sms' AND status = 'paid'
          AND created_at_millis >= UNIX_TIMESTAMP('2026-12-01') * 1000) AS topups_kes,
       (SELECT COALESCE(SUM(r.cost_kes), 0) FROM sms_recipients r JOIN sms_campaigns c ON c.id = r.campaign_id
          WHERE c.created_at_millis >= UNIX_TIMESTAMP('2026-12-01') * 1000) AS at_cost_kes;
```

## Files

| File | Purpose |
|---|---|
| `index.js` | Routes, wallet, sending queue, callbacks |
| `africastalking.js` | AT client: send, balance |
| `segments.js` | SMS part counting (GSM-7 / Unicode) |
| `migration.sql` | `sms_wallets`, `sms_ledger`, `sms_campaigns`, `sms_recipients`, `sms_optouts` |
| `.env.example` | Settings |
