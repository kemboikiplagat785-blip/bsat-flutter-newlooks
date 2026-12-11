# BSAT online customer rewards

Customers check their points, get their free bundle and enter a friend's code on the agent's
shop page (`bingwa.bsat.co.ke/<agent>`), instead of texting POINTS / REDEEM / a code to the
agent's phone.

The agent's phones stay the authority for points (they earn them from sales). The server keeps
a copy for the page and passes customers' requests to the phones:

1. Each phone with rewards on sends its settings and every customer whose balance or code
   changed (`POST /api/rewards/sync`), at most once a minute, and everything again once a day.
2. The page reads that copy (`GET /api/sitelink/rewards/:link?phone=`).
3. A request from the page (redeem / friend's code) waits as `pending`. A phone claims it
   (`GET /api/rewards/requests`), does it exactly like a texted REDEEM or code, and sends the
   answer back (`POST /api/rewards/requests/:id/result`), which the page shows.

A free bundle always goes to the number that owns the points, so nobody can take another
customer's points. A claimed request whose phone goes quiet is handed out again after 15
minutes, once; a request nobody claims within an hour fails with a message ("your points are safe").
The phone records each request it did, so a request claimed again is answered again, never done twice.

## Install

1. Upload this `rewards` folder into the API app folder, next to `mpesa/`.
   `mpesa/index.js` mounts it (it is skipped if the folder is missing).
2. phpMyAdmin → the API database → *SQL* → paste `migration.sql` → *Go* (safe to run again).
3. Restart the Node app.
4. Check with the shop's name only, the part after `bingwa.bsat.co.ke/` (not the whole address).
   For `bingwa.bsat.co.ke/Agent-Timeon-Tony-Bingwa`:
   `https://api.bsat.co.ke/api/sitelink/rewards/Agent-Timeon-Tony-Bingwa`

   | Answer | Meaning |
   |---|---|
   | `{"success":true,"enabled":false}` | Installed; no phone with rewards on has synced yet |
   | `{"success":true,"enabled":true,...}` | Working |
   | `{"success":false,"message":"Shop not found"}` | Installed; the name is misspelt |
   | `{"success":false,"message":"Rewards are not available on this shop yet."}` | Tables missing: run `migration.sql` |
   | `Cannot GET ...` | Not loaded: upload `rewards/` and the updated `mpesa/index.js`, then restart |

No new npm packages and no new `.env` settings.

## Endpoints

| Method & path | Auth | Used by |
|---|---|---|
| `POST /api/rewards/sync` `{deviceName, settings?, customers: [{phone, points, code}]}` | user | Phone: settings and changed balances (≤ 500 per call; no points and no code = removed) |
| `GET  /api/rewards/requests` | user | Phone: claim up to 10 open requests |
| `POST /api/rewards/requests/:id/result` `{claimToken, status, message, customer?}` | user | Phone: the answer shown on the page, and the new balance |
| `GET  /api/sitelink/rewards/:link[?phone=]` | public | Page: the shop's rewards; with a number, its points, code and latest request |
| `POST /api/sitelink/rewards/:link/redeem` `{phone}` | public | Page: free bundle (needs enough points) |
| `POST /api/sitelink/rewards/:link/code` `{phone, code}` | public | Page: a new customer's friend's code (first one only) |
| `GET  /api/sitelink/rewards/request/:id` | public | Page: follow a request |

Public lookups are limited to 30 per 10 minutes per IP, and requests to 10 per 10 minutes per IP.

The shop page uses the newest phone that has rewards on and has synced in the last 3 days; a
phone with rewards off does not switch the page off for the agent's other phones.
