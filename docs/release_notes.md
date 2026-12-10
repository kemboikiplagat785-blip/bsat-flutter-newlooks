# BSAT release notes

Changes since the new-look app (4.2.23+12), newest first.

---

## 4.2.69+12 (10 Dec 2026)

### New
- **Invite other agents and earn tokens.** Every agent has an invite code under *Online management > Invite agents*. Share it by WhatsApp or SMS. When an agent you invited pays for their first plan, you get 250 tokens and they get 100 welcome tokens. The page shows how many agents joined, how many are waiting to pay and the tokens you earned.
- **Agent code at signup.** A new agent can type the code of the agent who invited them when creating an account, or later on the Invite agents page within 7 days.
- **BSAT Admin runs the invite rewards:** the token amounts, a limit per agent every 30 days, automatic awards or approval of each one, and a list of every invite with Approve and Reject.
- **How to use BSAT** explains invites.

The server must be updated for invites to work (see `server/referrals/README.md`).

---

## 4.2.68+12 (10 Dec 2026)

Install this version on every phone that shares rewards or forwards over LAN.

### New
- **Customer rewards are shared between phones paired over LAN.** Points and codes are kept the same on paired phones every few minutes, so a customer has one balance whichever phone they buy from, and a friend's code works on any of them. A sale earns points on the phone that received the payment only, so nothing is counted twice. Turn rewards on with the same settings on each phone.
- **Rewards screen:** each customer's points history, *Add points* and *Take away*, a *Sync* button, and points held by customers in total.
- **How to use BSAT covers every feature:** Customer rewards, WhatsApp and SMS Bots, Bulk SMS and WhatsApp, Pause BSAT, repeat purchase fees, Pata Twice, Check transactions colours and auto-retry, moving a subscription to a new phone, and more troubleshooting.

### Fixed
- **Some payments in Check transactions were never retried.** When the first run of a payment stopped before it was saved (the app was closed, or it failed), every retry after it, automatic or by hand, did nothing, and the payment stayed red. Retries now process it. Auto-retry also waits for a payment that is still being processed instead of giving up on it.
- **LAN rebuilt its connection every few seconds on some Wi-Fi routers.** Routers that keep changing small network details made BSAT announce itself and fill the logs every 3 seconds. It now reacts only when the phone's network address really changes.
- **Results Phone A never receipts are sent less often.** After about 15 minutes of tries (when you are told), Phone B tries every 10 minutes instead of every minute. Phone A now writes to its logs why it did not take a result (job unknown, or refused).

---

## 4.2.67+12 (9 Dec 2026)

### Improved
- **BSAT Admin sees which version each phone runs.** BSAT now sends the app version and the phone's BSAT name to the server when it is online, so the app version dashboard can show who still needs to update. Nothing changes on your screens.

---

## 4.2.66+12 (9 Dec 2026)

### Improved
- **SMS Bot menus come in pages.** A long menu was cut short by SMS, so customers didn't see all your offers. Now each page fits in one SMS:
  - The customer replies **00** for more offers. After the last page, 00 goes back to the first.
  - Offer numbers carry on across pages, so a customer can pick any number from any page.
  - The WhatsApp Bot still sends the whole menu in one message.
- **Bot numbers for more days.** The WhatsApp Bot and SMS Bot screens show **Yesterday, Today, This week** and **This month**, in a new card: money received, success rate, sessions, completed and failed.
- **Choose your own time for auto-retrying long pending transactions.** In Settings, after you turn the retry on, pick any time from 0 to 30 minutes on a slider. Before, the choices were 20, 30 or 40 minutes. If you had 40 minutes, it is now 30. Below 5 minutes, the screen warns you that a short time can buy the same bundle twice.

---

## 4.2.65+12 (8 Dec 2026)

Three new ways to sell and keep customers: customer rewards, a WhatsApp sales bot and an SMS sales bot. All three are off until you turn them on.

### New
- **Customer rewards** (Data → Customer rewards). Customers earn points for buying and for bringing friends, and get a free bundle when they have enough.
  - Each customer gets a short code (like BS4821). A new customer who texts a friend's code earns that friend points after their first purchase.
  - Points for every purchase too, with a daily limit on referrals and points that expire after a set number of days without earning.
  - A customer texts **POINTS** to see their balance and **REDEEM** to get the free bundle. A bundle already bought today waits for midnight, and one that keeps failing gives the points back.
  - Settings: points per purchase and per friend, points for a free bundle, and the free bundle, picked from the offers you have.
  - Free bundles show as a cost in Business Insights.
  - Replies can show the customer's code (`refc?`) and points (`pnts?`). Edit Reply has ready-made replies that use them.
- **WhatsApp Bot** (Tools → WhatsApp Bot). Customers buy offers by chatting with your WhatsApp or WhatsApp Business on this phone. No linking is needed, only notification access.
  - A customer sends a trigger (like Hi or *444#), picks an offer from your menu, enters the number to buy for and the paying number, and confirms. BSAT matches their M-Pesa payment, buys the offer and tells them the result.
  - Your own triggers, menu offers, till and messages; sessions end when the customer stops replying or doesn't pay in time.
  - Today's sessions, completed, failed and money received, plus a list of every session.
- **SMS Bot** (Tools → SMS Bot). The same, by SMS, with fewer messages because the sender's number is known:
  - The customer texts **BUY**, picks an offer, replies **0** to buy for their own number (or sends another number), and confirms.
  - There's a daily limit of sessions per customer, so nobody can run up your SMS bill.
  - Other customer texts (codes, POINTS, REDEEM, buy for another number) work as before.
- **M-Pesa PIN prompt for both bots.** If your M-Pesa Till is set up online (My Link → M-Pesa Till), the customer gets a PIN prompt after confirming. If it isn't set up, or the prompt is cancelled, they get your till instructions instead.

### Improved
- **Bot menus show every offer you tick,** including offers turned off on this phone, as on a phone that forwards payments.

---

## 4.2.63+12 (8 Dec 2026)

Install this version on every phone that forwards over LAN: paired phones now answer each other when one is looked for.

### Fixed
- **A Pata Twice sale showed twice in History.** When a customer paid the repeat fee, the sale could appear as two Pata Twice transactions, as if the customer had bought twice. It is one payment and now shows as one transaction. Pairs left by earlier versions are merged into one when you update.
- **Results to paired phones were resent without end.** A result Phone A never received was sent again every minute, for weeks, even to phones that were renamed or no longer paired. Now:
  - results older than 2 days are no longer sent
  - a phone the server does not know, or that is not paired online, is tried every 30 minutes instead of every minute
  - the same result is never sent twice at once

### Improved
- **LAN keeps working after the phone restarts.** BSAT starts LAN in the background after a restart, or when Android stops and restarts the app, without you opening BSAT.
- **LAN recovers within seconds after a Wi-Fi change.** When the router restarts, Wi-Fi reconnects or a hotspot turns on, BSAT updates its LAN connection at once instead of after up to a minute.
- **A paired phone that changed its address is found at once.** BSAT asks the network where that phone is and sends there.
- **LAN management tells you why a phone cannot be reached:**
  - a VPN is on
  - this phone is not on Wi-Fi or a hotspot
  - the other phone is on a different network
  - the Wi-Fi may block phones from talking to each other (guest network or "AP/client isolation")
  - Pairing errors also warn about VPNs and guest Wi-Fi.
- **LAN problems appear in the logs you send us,** so we can see what went wrong.

---

## 4.2.62+12 (7 Dec 2026)

Install this version on both paired phones: Phone B now checks forwarded payments for repeat purchases.

### Changed
- **Repeat purchases forwarded to Phone B wait for the repeat fee.** Before, Phone B sold the bundle at once and Second Attempt was skipped. Now:
  1. Phone B sees that the customer already bought this bundle today. It keeps the payment as Second Attempt and tells Phone A the fee.
  2. Phone A puts the transaction in Second Attempt and asks the customer for the fee.
  3. When the customer pays, Phone A sends the payment back to the same Phone B. Phone B sells the bundle and moves its Second Attempt to Pata Twice. Phone A shows Forwarded (Successful).
  - With no repeat fee set, Phone B sells it straight away as Pata Twice.
  - If the customer never pays, Phone A sends it to Phone B at midnight to be sold, once.
- **Pata Twice in Business Insights follows the period you pick at the top** (day, week, month or year). It shows each bundle price (20, 55 and every other \*180\* bundle) with:
  - the number of sales
  - the airtime used
  - the commission not paid
  - the repeat fees customers paid
  - a total row
- **Repeat fees count as profit.** They appear as *Repeat fees* in the profit summary.
- **Pata Twice in History has sub categories by amount,** like Pata More.

### New
- **Yellow cards in Check transactions.** A payment combined with another of the customer's (19 + 4 sold as 23) now has a yellow border and a note, instead of red. It is not an error and is never retried.
- **Select all and delete** in Blacklist and Custom statuses: long-press an item to start. Clients has an *All* button. Forwarding rules and the whitelist have *Delete all*.
- **Pull down to refresh** on the Dashboard, History, Check transactions, Clients, Offers, Replies, Tasks, Paired devices, Blacklist, Custom statuses and Forwarding rules.

### Improved
- **Nothing is hidden behind the phone's navigation keys** on any screen, dialog or bottom sheet.
- **The + button moves out of the way.** It slides away when you scroll down a long list and comes back when you scroll up.

### Fixed
- **A combined payment could be bought again.** After 19 + 4 was sold as 23, the 19's SMS showed as unprocessed (red) in Check transactions, and auto-retry could buy it again.
- **A repeat fee paid by M-Pesa SMS could leave the purchase unsold.** BSAT could mistake the sale for the same payment arriving twice, so the transaction stayed in Second Attempt.

---

## 4.2.61+12 (7 Dec 2026)

### Changed
- **A repeat purchase with no repeat fee now goes to Pata Twice.** When a customer buys the same Bingwa (\*180\*) bundle again on the same day:
  - **Repeat fee set on the offer:** the payment waits in Second Attempt until the customer adds the fee. Then it is sold and goes to Pata Twice.
  - **No repeat fee set:** it is sold as usual and goes straight to Pata Twice, whatever Safaricom replies.
  - The day's first purchase is sold as usual.
- This works for every \*180\* offer. Offers that share one \*180\* code (for example 55, 58 and 60) count as the same bundle.

---

## 4.2.60+12 (7 Dec 2026)

### Changed
- **Phone A shows Forwarded (Successful) for a Pata Twice sale.** A forwarded payment stays *Forwarded (Pending)* on Phone A until Phone B's result arrives. When Phone B sells it as Pata Twice, Phone A shows *Forwarded (Successful)*. Pata Twice is shown only on the phone that dialed it.

### Improved
- **Results from Phone B reach Phone A sooner.**
  - When a result cannot reach Phone A over LAN (Wi-Fi asleep or changed), Phone B now also sends it over the Internet from the second try.
  - Phone B tries again sooner: after 5, 10, 15 and 30 seconds, then every minute.
  - Phone A still waits for Phone B's sale to be confirmed. For a Bingwa recommendation, that is when Safaricom's confirmation SMS reaches Phone B.

---

## 4.2.59+12 (7 Dec 2026)

### New
- **Pata Twice in Business Insights.** A new **Pata Twice** section shows how many bundles were sold again without commission, the airtime they used and the commission Safaricom did not pay: today, 7 days, 30 days, 3 months, 6 months and 12 months.
- **Pata More and Pata Twice in custom codes.** *Settings → Custom Statuses → Add custom code* now lists Pata More and Pata Twice as transaction statuses.

### Improved
- **Business Insights counts Pata Twice sales.** They count in sales, airtime used and profit, with no commission. Before, they were left out, so airtime used was too low.
- **Check transactions shows the full number in the message.** When the number comes from *My clients*, it replaces the masked one (0712***678) in the message too, and copying the message copies the full number.
- **Top-up payments are no longer left red in Check transactions.** A payment that completed, or was added to, a customer's waiting transaction now shows that transaction.

### Fixed
- **A transaction could disappear when it was retried while BSAT was paused.** Its payment then stayed red in Check transactions and could be processed again. The transaction is now kept.

---

## 4.2.58+12 (7 Dec 2026)

### New
- **Pata Twice category.** Safaricom now lets a customer be recommended more than once a day, but pays commission only on the first. When Safaricom replies *"…You will not earn commision for this recommendation…"*, the sale goes to **Pata Twice**:
  - **With a repeat fee set on the offer:** the second purchase waits in Second Attempt until the customer adds the fee. Once paid, the offer is sold and the transaction moves to Pata Twice.
  - **Without a repeat fee:** the sale goes straight to Pata Twice.
  - A Pata Twice sale stays there. Later messages never move it to Successful (Confirmed); only you can, with *Change category*.
  - Pata Twice has its own count, filter button, reply template and reply trigger.
- **Notices when paired phones are out of step.** If a forwarded payment is still *Forwarded (Pending)* on Phone A 15 minutes later, Phone A shows a notification. Phone B shows one if Phone A has not received its result. Each notice says what to check: internet or Wi-Fi, BSAT open, battery saving off.

### Improved
- **Repeat fee works for every Bingwa (\*180\*) amount.** Offers that share one \*180\* code (for example 55, 58 and 60) now count as the same offer, as Safaricom treats them. A customer who bought one of them today pays the repeat fee on any of them. An offer with no fee of its own uses the fee of an offer with the same amount.
- **Choose your own Bingwa auto-retry time.** *Settings → Auto-retry Bingwa (\*180\*) errors* now takes any number of minutes from 0 to 30 (0 retries straight away). Earlier choices carry over; anything above 30 becomes 30.
- **The screen stays on while BSAT is open,** also after closing and reopening BSAT, and on the black screen.
- **BSAT keeps working with the screen off.** It keeps the phone's processor awake while BSAT is running (not while paused), so payments are still received and dialed when the phone sleeps.

### Fixed
- **Phone A stuck on Forwarded (Pending) when Phone B had succeeded.** Some sales on Phone B never sent their result to Phone A. Phone B now sends any result Phone A has not received. Results that fail to send are retried with growing gaps, up to every 5 minutes.
- **Updating from inside BSAT no longer crashes** when the installer cannot be opened; BSAT opens the download page instead.

---

## 4.2.27+12 (17 Nov 2026)

### New
- **Download My Replies and Clients over the Internet.** *Share / Download* (on My Replies and Clients) now has two ways to get data from another of your phones:
  - **Online:** from a phone paired Online. It works on any network, as long as both phones have Internet.
  - **LAN:** from a phone paired on the same Wi-Fi. No Internet is needed, but BSAT must be running on the other phone.

  Paired phones can always download from each other, so there's no longer a "Let paired phones download" switch. Downloaded items are only added; nothing on your phone is replaced or deleted.
- **More shortcuts on the Dashboard.** *My tools* now includes **Settings**, **Subscription** and **About BSAT**.

### Improved
- **WhatsApp QR appears much faster** (Edit Reply → WhatsApp icon):
  - The WhatsApp bot script is saved on the phone instead of downloaded every time, and it starts downloading as soon as Edit Reply opens.
  - WhatsApp stays linked after you close the app, so you usually won't need to scan again.
  - Leaving and reopening the WhatsApp screen no longer starts the connection over.
  - **Disconnect** now fully logs WhatsApp out of BSAT.
- **Large lists transfer reliably.** Phones with thousands of clients can now share them over LAN: data is compressed and the transfer no longer times out partway through.

### Changed
- **The online shop takes payments only into your own Till.** Customers who pay through your BSAT link pay straight into your own M-Pesa Till. The "BSAT Till" option from 4.2.25 is gone. BSAT never holds your customers' money, so refunds stay between you and your customer.

---

## 4.2.26+12 (16 Nov 2026)

### New
- **Ready-made reply templates.** Edit Reply has templates at the bottom. Tap one to fill in the reply text.
- **Share / Download over LAN.** Copy My Replies and Clients from another phone paired on the same network.

### Improved
- **Paused replies.**
  - The trigger is now labelled **Paused**.
  - Your Paused reply is now also sent when LAN/Online forwarding is paused, or when a customer buys an offer outside its working hours.
- **Stuck USSD sessions are cancelled.** If a USSD session stalls, BSAT now presses Cancel/Back and moves on instead of leaving the dialog open on screen.
- **Dashboard.** The status pills are centred, and *My tools* is smaller (4 per row).

---

## 4.2.25+12 (16 Nov 2026)

### New
- **Auto-renew with M-Pesa.** On the Subscription page, enter the M-Pesa number to use for renewals. When your plan runs out, BSAT sends a PIN prompt for the same plan, so sales keep going once you enter your PIN.
- **Buy delivery tokens with M-Pesa.**
- **Paid while the app was closed?** Plans and tokens you paid for are added the next time you open Subscription.

### Changed
- **Subscriptions are paid only with M-Pesa.** Paying with airtime has been removed, so you no longer need to choose a SIM.
- **Secret keys stay out of the phone's system logs.** BSAT now hides them in its log output.

---

## 4.2.24+12 (15 Nov 2026)

### New
- **Pay for subscriptions with M-Pesa.** Pick a plan, enter your number, then enter your PIN on the prompt. The app shows whether the payment went through, was cancelled or failed, and applies the plan straight away. Paying with airtime is still an option in this version.
- **Accept M-Pesa on your online shop link.** Under *My Link → M-Pesa*, enter your Till number, store number and Safaricom Daraja keys. Customers who order from your link then get an M-Pesa prompt, and the money goes into your Till. Keys are checked with Safaricom when you save, stored encrypted, and never shown again.
- **New online shop page** (Bingwa Deals) for customers ordering from an agent's link.

---

## 4.2.23+12 (15 Nov 2026): first new-look release

- **BSAT keeps working when you close the app.** LAN forwarding keeps running in the background, and background jobs can still dial USSD and send SMS.
- **Device names with extra spaces now match correctly.** This affected LAN rules, alternative results and Pata More receipts.
- **Check transactions:** transactions deleted from History now show as *deleted* (purple) and are never retried.
- **Inbox and client sync:** the customer's full number is shown once it is known.
- **Replies:** saving an edited reply takes you back to My Replies.

---

## For admins: server (api.bsat.co.ke)

Install and configuration steps are in [server/mpesa/README.md](../server/mpesa/README.md).

- **4.2.24:** new M-Pesa (Daraja) module.
  - STK push for subscriptions and for agents' shop orders.
  - Payment status checks, plus recovery of payments the app never applied.
  - Agents' Daraja keys are stored encrypted (AES-256-GCM).
  - Run `migration.sql` to create `mpesa_payments` and `agent_mpesa_config`.
- **4.2.25:** token pack payments, auto-renew support, and server-side plan prices in `plans.js`. These must match the app.
- **4.2.27:**
  - Shop payments go only into the agent's own Till (BSAT Till collection removed).
  - New **automatic earnings split** (`earnings.js`): at the end of each week or month, BSAT's subscription and token income is shared between the people in `EARNINGS_SPLIT` and sent to them by M-Pesa B2C.
    - Each period and each person's payout is recorded once in the database, so nobody is paid twice.
    - Use dry-run mode (`EARNINGS_DRY_RUN=1`) for the first period.
    - Needs a Safaricom B2C shortcode and initiator. Run the updated `migration.sql`.
