# BSAT Admin API

One place to watch and manage **BSAT**, **BSAT Airtime** and **RemoteClone** without logging in to cPanel.
The **BSAT Admin** app (Android) and web dashboard (`https://api.bsat.co.ke/admin/`) use it.
The app's code lives in `C:\Users\lenovo\Projects\bsat_admin`.

## What it does

| Area | What you can do |
|---|---|
| Dashboard | Income today / this month, new owners, phones, active plans, free owners, 30-day income chart; Airtime sales, stock, orders waiting; RemoteClone income, plans, phones online, sessions; warning when a log is big or the disk is nearly full |
| BSAT owners | Search, see every phone with its plans and tokens, see payments; **give a plan or tokens** to a phone for free; take back a gift not yet applied; **free owner** switch; send a message to one phone or to all phones; **delete phones for good** (one, or select several) |
| BSAT payments | All M-Pesa payments, filter by kind and status, search by phone, receipt or email |
| Airtime | All orders, filter by status; link to the Airtime admin page (rates, stock, Sambaza, refunds stay there) |
| RemoteClone | Search accounts, see plan, phones (online, battery, version), payments, sessions; **add free days** |
| Server | Uptime, memory, disk, load; **view and clear logs**; **restart** the server; list of every admin action |

### Free plans (gifts)

A gift is a row in `mpesa_payments` with `amount = 0`, `mpesa_receipt = 'GIFT'`, `status = 'paid'` and
`for_device_id` set to the phone. The phone collects it the same way as a plan another phone paid for:
`/api/mpesa/subscription/unclaimed`, started by the `subscription_gift` push. That means
**every BSAT version already in use applies it; no app update is needed.**
Gifts are left out of the earnings split and the daily report, because both now count only `amount > 0`.

**Free owner:** every phone of the owner gets the chosen 30-day plan now, and again 3 days before it
ends (checked every hour). There is no new gift while one is still waiting on the phone. Turning it off
stops new gifts; plans already on the phones run until they end.

### Alerts (`alerts.js`)

Every 2 minutes the server checks: airtime stock low, airtime orders waiting too long, a big log, low disk,
failed BSAT payments. Each alert is pushed to **BSAT on the admins' own phones** (phones registered under an
email in `ADMIN_EMAILS`) and saved in `admin_alerts`. Thresholds are set in the app (bell icon) and kept in
`admin_settings`. Same alert again: stock/log/disk every 6 hours, waiting orders at once for new ones and every
hour while they still wait.

### Logs

A log is **emptied in place** (truncated), not deleted. The running server keeps the file open,
so deleting it would not free the disk space until a restart. Emptying frees the space at once.
Every 10 minutes the server also trims any log using more than `ADMIN_LOG_MAX_MB` (default 200 MB)
down to its newest 2 MB. This stops another 16 GB log.

Logs it looks for (only the ones that exist are shown):
`bsat-server/nodejs.server.log`, `bsat-server/stderr.log`, `airtimebsatcoke/nodejs.server.log`,
`airtimebsatcoke/stderr.log`, `domains/bsat.co.ke/public_html/rcapi/error_log`.
To add others or change a path: `ADMIN_LOG_FILES=key=/home/USER/path/file.log,key2=/path2`.

## Install on HostAfrica (cPanel)

1. **Back up**: compress the `bsat-server` folder and download the zip.
2. **Upload** this `admin` folder into `bsat-server` (next to `server.js` and `mpesa/`).
   Also upload the changed `mpesa/earnings.js` and `mpesa/daily_report.js` (gifts left out of totals).
3. **Database access**: cPanel → *MySQL Databases* → *Add User To Database*: add the BSAT database user
   (`MYSQL_DEV_DB_USER` in `.env`) to the **airtime** database and to the **remoteclone** database, with
   ALL PRIVILEGES. RemoteClone needs `SELECT`, plus `INSERT`/`UPDATE` on `subscriptions` for *Add days*.
4. **`.env`**: add
   ```
   ADMIN_EMAILS=your@email.com
   ADMIN_JWT_SECRET=<64 random characters>
   ADMIN_AIRTIME_DB=<airtime database name, e.g. bsatcoke_airtime>
   ADMIN_REMOTECLONE_DB=<remoteclone database name, e.g. bsatcoke_remoteclone>
   ADMIN_LOG_MAX_MB=200
   ```
   Make the secret with `node -e "console.log(require('crypto').randomBytes(48).toString('hex'))"`.
   It must differ from `JWT_SECRET`: BSAT app tokens never expire, so they must never open admin.
   If the airtime tables are in the BSAT database, set `ADMIN_AIRTIME_DB` to the BSAT database name.
5. **`server.js`**: add one line after the `app.use('/api', mpesaRoutes);` line:
   ```js
   app.use('/api/admin', require('./admin')(db));
   ```
   For **app versions** (which BSAT version each phone runs), also add this line **before** the
   `// Use routes` block (right after `const offersRoutes = ...` lines is fine):
   ```js
   app.use(require('./admin/versions')(db, JWT_SECRET));
   ```
   It reads the `X-App-Version` / `X-Device-Name` headers BSAT 4.2.67+ sends and saves them on the phone
   (`devices.app_version`, `devices.last_seen_millis`, added automatically). Older BSAT versions show "not reported".
6. **Web dashboard**: upload the contents of `bsat_admin/build/web` into `bsat-server/public/admin/`
   (the folder `public` is already served). Open `https://api.bsat.co.ke/admin/`.
7. **Restart** the Node app (cPanel → *Setup Node.js App* → *Restart*).
8. Log in to the app or dashboard with your BSAT email and password.

## Security

- Only emails in `ADMIN_EMAILS` can log in. Removing an email locks it out at once.
- Admin tokens last 12 hours and are signed with `ADMIN_JWT_SECRET`, not the app's secret.
- 10 wrong logins from one IP lock that IP out for 15 minutes.
- Every action (log in, gift, free on/off, message, clear log, restart, add days) is saved in `admin_audit`
  and shown under Server → Admin actions.
- Tables `admin_audit` and `admin_free_owners` are created automatically (also in `migration.sql`).

## Endpoints (all under `/api/admin`, all need `Authorization: Bearer <admin token>` except login)

`POST /login` · `GET /me` · `GET /dashboard` ·
`GET /details/:key?period=` (the page behind each dashboard figure, in `details.js`; keys: `bsat_income`, `bsat_plans`,
`bsat_owners`, `bsat_phones`, `bsat_shop`, `bsat_free`, `airtime_sales`, `airtime_stock`, `airtime_waiting`, `rc_income`,
`rc_plans`, `rc_users`, `rc_online`, `rc_sessions`; periods: `today`, `yesterday`, `7d`, `month`, `lastmonth`, `30d`, `90d`, `year`) ·
`GET /bsat/plans` · `GET /bsat/users?q=&page=&filter=free` · `GET /bsat/users/:id` ·
`POST /bsat/devices/:id/gift {planId, days} | {tokens}` · `POST /bsat/gifts/:publicId/cancel` ·
`POST /bsat/users/:id/free {enabled, planId, note}` · `POST /bsat/devices/:id/push {title, body}` ·
`POST /bsat/users/:id/devices/delete {ids: [deviceId, ...]}` (deletes phones for good, with their pairings and reported plans; payments stay) ·
`POST /bsat/users/:id/password {password}` · `POST /bsat/users/:id/email {email}` · `POST /bsat/devices/:id/move {email}` ·
`POST /bsat/users/:id/gift-all {planId, days | tokens, loggedInOnly}` · `POST /bsat/users/:id/push {title, body}` ·
`POST /bsat/push-owners {userIds, title, body}` · `GET /bsat/followups?kind=ending|stopped&days=` ·
`GET /bsat/cleanup?days=` · `POST /bsat/cleanup {days, ids}` ·
`GET /alerts` · `POST /alerts/settings` · `POST /alerts/check` · `POST /alerts/test` ·
`POST /bsat/broadcast {title, body}` · `GET /bsat/payments?purpose=&status=&q=&page=` ·
`GET /airtime/orders?status=&q=&page=` · `GET /airtime/stock-log` ·
`GET /remoteclone/users?q=&page=` · `GET /remoteclone/users/:id` · `POST /remoteclone/users/:id/extend {days}` ·
`GET /server/status` · `GET /server/logs/:key/tail?kb=` · `POST /server/logs/:key/clear` · `POST /server/restart` ·
`GET /audit`
