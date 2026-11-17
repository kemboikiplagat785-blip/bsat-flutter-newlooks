## BSAT v4.2.27+12

This release brings together everything since the new-look app (v4.2.23+12): M-Pesa payments, auto-renew, sharing data between phones, and a faster WhatsApp link.

### ✨ New
- **Pay with M-Pesa:** subscriptions and delivery tokens are paid by M-Pesa prompt (airtime payment removed). If you pay while the app is closed, the plan is added the next time you open Subscription.
- **Auto-renew:** set an M-Pesa number on the Subscription page. When your plan runs out, BSAT sends a PIN prompt for the same plan.
- **M-Pesa on your shop link:** add your Till and Safaricom Daraja keys under *My Link → M-Pesa*, and customers who order from your link pay straight into your Till. Keys are stored encrypted and never shown again. The shop page is new too (Bingwa Deals).
- **Share / Download My Replies and Clients** between your phones:
  - **Online:** from a phone paired Online, over the Internet.
  - **LAN:** from a phone paired on the same Wi-Fi, with no Internet needed.

  Downloaded items are only added; nothing on your phone is replaced or deleted.
- **Reply templates** at the bottom of Edit Reply.
- **Dashboard shortcuts** for Settings, Subscription and About BSAT.

### ⚡ Improved
- **Faster WhatsApp QR** (Edit Reply → WhatsApp icon). WhatsApp also stays linked after you close the app, so you rarely need to scan again.
- **Paused replies** are now also sent when forwarding is paused or an offer is outside its working hours.
- **Stuck USSD sessions** are cancelled automatically instead of leaving the dialog open.
- **Background work:** LAN forwarding, USSD and SMS keep working when the app screen is closed.
- **Large client lists** (thousands of clients) now transfer reliably over LAN.
- **Dashboard:** centred status pills and a smaller *My tools* grid.

### 🐛 Fixed
- Device names with extra spaces didn't match in LAN rules, alternative results and Pata More receipts.
- Transactions deleted from History now show as *deleted* and are never retried.
- Inbox and client sync now show the customer's full number once it is known.
- Saving an edited reply now returns to My Replies.

### ⚠️ Notes
- **Shop payments go only into your own Till.** BSAT never holds your customers' money.
- **Disconnect** on the WhatsApp screen now fully logs WhatsApp out of BSAT.
- **Server admins:** api.bsat.co.ke needs the M-Pesa module and the updated `migration.sql` before the payment features work. Setup is in [`server/mpesa/README.md`](server/mpesa/README.md), including the new automatic earnings split; start it with `EARNINGS_DRY_RUN=1`.

### 📦 Install
Download **`app-release.apk`** below and install it over your current BSAT app. Your data is kept.
