# BSAT M-Pesa (Daraja) module

Adds M-Pesa STK push to the BSAT API (`api.bsat.co.ke`):

- **Subscriptions** – the app's Subscriptions page sends a PIN prompt; money goes to BSAT's Till.
- **Online shop** – `bingwa.bsat.co.ke/<agent>` sends a PIN prompt; money goes to **that agent's own Till**
  using the agent's own Daraja keys (entered in the app under My Link).

No new npm packages are needed (uses `express`, `jsonwebtoken`, `mysql2` already in the server).

## Files

| File | Purpose |
|---|---|
| `index.js` | Express router with all endpoints (mount at `/api`) |
| `daraja.js` | Safaricom client: OAuth token, STK push, STK query |
| `secrets.js` | AES-256-GCM encryption of agents' Daraja keys |
| `plans.js` | Server-side subscription prices (must match `kSubscriptionTiers` in the app) |
| `migration.sql` | Creates `mpesa_payments` and `agent_mpesa_config` |
| `.env.example` | Settings to add to the server's `.env` |

## Install on HostAfrica (cPanel)

1. **Back up first**: in File Manager, compress the API app folder (the one with `server.js`) and download the zip.
2. **Upload** this `mpesa` folder into the API app folder, next to `server.js` and `routes/`.
3. **Database**: phpMyAdmin → the API database → *SQL* tab → paste `migration.sql` → *Go*.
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
| `POST /api/mpesa/payments/:id/claim` | user | App: mark plan applied on the phone |
| `GET  /api/mpesa/subscription/unclaimed` | user | App: recover plans paid while the app was closed |
| `GET/PUT/DELETE /api/mpesa/agent-config` | user | App: agent's Till + Daraja keys (keys are write-only) |
| `GET  /api/mpesa/shop/orders` | user | Agent phone: paid orders waiting for delivery |
| `POST /api/mpesa/shop/orders/:id/delivered` | user | Agent phone: mark an order delivered |
| `POST /api/sitelink/purchase` `{linkExtension, offerId, phone, mpesaNumber}` | public | Shop page: start purchase |
| `GET  /api/sitelink/purchase/:id` | public | Shop page: poll order status |
| `POST /api/mpesa/callback/:MPESA_CALLBACK_TOKEN` | Safaricom | Payment result |

Optional: pass `{ onShopOrderPaid: async ({ userId, order }) => { /* send FCM to agent's device */ } }`
as the third argument to push paid orders to the agent's phone immediately instead of waiting for it to poll.
