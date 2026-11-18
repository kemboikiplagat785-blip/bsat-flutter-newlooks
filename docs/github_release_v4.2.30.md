## BSAT v4.2.30+12

This release brings together everything since the new-look app (v4.2.23+12): M-Pesa payments, auto-renew, sharing data between phones, replies by WhatsApp, and "Buy for another number" on your shop link.

### ✨ New
- **Replies by WhatsApp:** in Edit Reply, under **Using**, choose **WhatsApp** instead of a SIM.
  - Customers get the reply on WhatsApp.
  - Customers whose number has no WhatsApp account get it by SMS.
  - If WhatsApp isn't connected, the reply isn't sent; it doesn't switch to SMS.
- **Pay with M-Pesa:** subscriptions and delivery tokens are paid by M-Pesa prompt (airtime payment removed). If you pay while the app is closed, the plan is added the next time you open Subscription.
- **Auto-renew:** set an M-Pesa number on the Subscription page. When your plan runs out, BSAT sends a PIN prompt for the same plan.
- **M-Pesa on your shop link:** add your Till and Safaricom Daraja keys under *My Link → M-Pesa*, and customers who order from your link pay straight into your Till. Keys are stored encrypted and never shown again. The shop page is new too (Bingwa Deals).
- **Buy for another number:** on your shop link, a customer can pay from one number and send the bundle to another. BSAT now buys for the number they chose.
- **Bundle status on the shop page:** after paying, the customer sees "Sending your bundle…", then either "sent successfully" or the reason it couldn't be sent.
- **Share / Download My Replies and Clients** between your phones:
  - **Online:** from a phone paired Online, over the Internet.
  - **LAN:** from a phone paired on the same Wi-Fi, with no Internet needed.

  Downloaded items are only added; nothing on your phone is replaced or deleted.
- **Reply templates** at the bottom of Edit Reply.
- **Dashboard shortcuts** for Settings, Subscription and About BSAT.

### ⚡ Improved
- **WhatsApp link (Edit Reply → WhatsApp):**
  - The QR appears in about 10 seconds.
  - After you scan, BSAT waits while WhatsApp loads your chats for the first time.
  - WhatsApp stays linked after you close the app, so you rarely need to scan again.
- **WhatsApp connects by itself** when BSAT starts, if any reply uses WhatsApp.
- **Clearer error messages** when the BSAT server is down or there's no internet ("The BSAT server is not responding right now…" instead of technical errors).
- **Shop payments confirmed sooner:** when a customer pays your shop link, the payment is marked as received as soon as M-Pesa's payment SMS reaches your phone, even if Safaricom's own confirmation is late.
- **Paused replies** are now also sent when forwarding is paused or an offer is outside its working hours.
- **Stuck USSD sessions** are cancelled automatically instead of leaving the dialog open.
- **Background work:** LAN forwarding, USSD and SMS keep working when the app screen is closed.
- **Large client lists** (thousands of clients) now transfer reliably over LAN.
- **Dashboard:** centred status pills and a smaller *My tools* grid.

### 🐛 Fixed
- The WhatsApp QR took a very long time to appear, or never appeared.
- WhatsApp accepted the QR, but BSAT never showed "connected".
- WhatsApp replies to customers who had never chatted with you failed ("No LID for user").
- "Buy for another number" sent the bundle to the number that paid.
- Tapping "Send sample message" several times sent the message several times.
- Device names with extra spaces didn't match in LAN rules, alternative results and Pata More receipts.
- Transactions deleted from History now show as *deleted* and are never retried.
- Inbox and client sync now show the customer's full number once it is known.
- Saving an edited reply now returns to My Replies.

### ⚠️ Notes
- **WhatsApp replies need BSAT open.** BSAT must be running on the phone for WhatsApp replies to go out.
- **Server admins:** before the shop features work, update api.bsat.co.ke. Setup is in [`server/mpesa/README.md`](server/mpesa/README.md).
  1. Run the new **v5** part of `migration.sql`.
  2. Upload the whole `server/mpesa` folder, including `earnings.js`, and restart.
  3. Upload `web_shop/index.html` to bingwa.bsat.co.ke.

### 📦 Install
Download **`app-release.apk`** below and install it over your current BSAT app. Your data is kept.
