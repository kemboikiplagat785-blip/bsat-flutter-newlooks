import 'package:bsat/components/header.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

/// One topic inside a help section: a short heading and its explanation.
/// Lines in [body] that start with "• " are shown as bullets.
class _HelpTopic {
  const _HelpTopic(this.heading, this.body);

  final String heading;
  final String body;
}

class _HelpSection {
  const _HelpSection({
    required this.title,
    required this.icon,
    required this.color,
    required this.summary,
    required this.topics,
  });

  final String title;
  final IconData icon;
  final Color color;
  final String summary;
  final List<_HelpTopic> topics;

  bool matches(String query) {
    if (query.isEmpty) return true;
    bool has(String s) => s.toLowerCase().contains(query);
    return has(title) ||
        has(summary) ||
        topics.any((t) => has(t.heading) || has(t.body));
  }
}

const _sections = <_HelpSection>[
  _HelpSection(
    title: 'What BSAT does',
    icon: CupertinoIcons.sparkles,
    color: kPrimaryColor,
    summary: 'Sell data, SMS and minutes automatically, the moment a '
        'customer pays.',
    topics: [
      _HelpTopic(
        'The idea',
        'BSAT (Bingwa Sokoni Automation Toolkit) watches the M-PESA messages '
            'that arrive on your phone. When a customer pays you, BSAT reads '
            'the amount, finds the offer you set for that amount, and dials '
            'its USSD code for the customer\'s number. It then reads '
            'Safaricom\'s reply, records the sale and, if you want, texts the '
            'customer.',
      ),
      _HelpTopic(
        'How one sale works',
        '• A customer sends money to your M-PESA number or Till.\n'
            '• BSAT receives the M-PESA SMS and reads the amount and number.\n'
            '• It looks for an offer with that exact amount (and time, if '
            'the offer has working hours).\n'
            '• It dials the offer\'s USSD code with the customer\'s number '
            'and the SIM you chose.\n'
            '• Safaricom\'s reply decides the status: successful, error, '
            'second attempt, Okoa, unavailable and so on.\n'
            '• A matching reply (if you made one) is sent to the customer.\n'
            '• Everything is saved in History and counted on the dashboard.',
      ),
      _HelpTopic(
        'BSAT is independent',
        'BSAT is a personal project. It is not affiliated with Safaricom '
            'or M-PESA.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Getting started',
    icon: CupertinoIcons.flag_fill,
    color: kIndigoColor,
    summary: 'Permissions, your first offers and keeping BSAT running.',
    topics: [
      _HelpTopic(
        '1. Allow the permissions',
        'BSAT needs SMS (to read M-PESA messages and send replies), Phone '
            '(to dial USSD) and Notifications (to keep running and show '
            'alerts). Offers marked "Advanced USSD" or "Run in one call" also '
            'need the Accessibility service, so BSAT can read and answer USSD '
            'menus. If Android greys out Accessibility, follow the on-screen '
            'guide: open App info, tap the three dots and allow restricted '
            'settings, then turn it on.',
      ),
      _HelpTopic(
        '2. Add your offers',
        'Nothing is sold until you add offers. Go to Tools → Offers and add '
            'one offer for every price you sell at. See "Offers" below.',
      ),
      _HelpTopic(
        '3. Add replies (optional)',
        'Go to Tools → Automated replies to set the SMS customers get after '
            'a purchase, an error, an unavailable amount and so on.',
      ),
      _HelpTopic(
        '4. Activate a subscription',
        'BSAT needs an active plan to process payments. Open Settings → '
            'Subscription to buy or renew a plan with M-PESA.',
      ),
      _HelpTopic(
        '5. Keep BSAT running',
        '• Leave BSAT open or in the background; it keeps working when you '
            'close it.\n'
            '• Turn off battery optimisation for BSAT if Android asks.\n'
            '• Keep enough airtime on the SIM used for dialling.\n'
            '• Use Black Screen to save power during long sessions.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Home dashboard',
    icon: CupertinoIcons.house_fill,
    color: kPrimaryColor,
    summary: 'Your balance, today\'s sales and shortcuts to every tool.',
    topics: [
      _HelpTopic(
        'Balance card',
        '• Airtime Balance: the airtime on your selling SIM.\n'
            '• Est. Commission: an estimate of what you earned today.\n'
            '• Eye buttons hide or show the balance and commission.\n'
            '• Refresh reloads the numbers and checks your SIM balance.\n'
            '• The chart button (or tapping the card) opens Business '
            'insights.',
      ),
      _HelpTopic(
        'Banners',
        '• "Version … is ready": a new BSAT version can be installed.\n'
            '• No subscription: renew your plan to keep selling.\n'
            '• "Offers might have changed. Click to resume": BSAT noticed '
            'that Safaricom may have changed a USSD menu and paused sales. '
            'Check your offers, then tap the banner to resume.',
      ),
      _HelpTopic(
        'History and status pills',
        'The pills under History count today\'s transactions by status. Tap '
            'a pill to open History filtered to that status. "All >" opens the '
            'full History. The latest transaction is shown below the pills.',
      ),
      _HelpTopic(
        'My tools',
        'Shortcuts to the tools you use most. "All tools >" opens the Tools '
            'tab.',
      ),
      _HelpTopic(
        'Bottom tabs',
        '• Home: this dashboard.\n'
            '• Data: History, Check transactions, Business insights, Inbox and '
            'Clients.\n'
            '• Tools: Offers, Scheduler, Dialpad, Replies and forwarding.\n'
            '• Settings: Subscription, Online management, app Settings, Black '
            'Screen and About.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Offers',
    icon: CupertinoIcons.tag_fill,
    color: kErrorColor,
    summary: 'The packages you sell and the USSD code BSAT dials for each.',
    topics: [
      _HelpTopic(
        'Adding an offer',
        'Tools → Offers → +. Each offer is matched by the exact amount the '
            'customer pays. Fill in:\n'
            '• Offer Name: how you recognise it, e.g. "1GB 1hr".\n'
            '• Amount (Ksh): what the customer pays you.\n'
            '• Bundle price (Ksh): what Safaricom charges you, used for '
            'profit figures.\n'
            '• Received On: which SIM (or both) the payment arrives on.\n'
            '• USSD Code: the code to dial. Write n where the customer\'s '
            'number goes, e.g. *180*5*2*n*6*1#. Only digits, *, # and n are '
            'allowed.\n'
            '• Dial Using: the SIM that dials the code.',
      ),
      _HelpTopic(
        'Several codes and working hours',
        'Use "Add Code" to give one offer more than one code, each with a '
            'start and end time. BSAT dials the code whose timeframe covers '
            'the time of payment. Timeframes must not overlap. Outside all '
            'timeframes the offer is not sold and the customer gets your '
            '"Paused" reply.',
      ),
      _HelpTopic(
        'Advanced USSD',
        'Turn this on when the code is a menu you must answer step by step. '
            'BSAT uses Accessibility to read each screen and reply. Advanced '
            'transactions wait in a queue and run one at a time.',
      ),
      _HelpTopic(
        'Run in one call, screen off',
        'For simple codes: dials the whole code in one go, even with the '
            'screen off. Needs Accessibility.',
      ),
      _HelpTopic(
        'Alternative code',
        'An extra code BSAT tries when the main one fails, after the delay '
            '(seconds) you set. It can be advanced too, and can be limited to '
            'while a code variant is active. It can also run on another of '
            'your phones: over LAN when that phone is paired over LAN, '
            'otherwise Online.',
      ),
      _HelpTopic(
        'Auto-Retry on Error',
        'Retries the offer automatically when Safaricom returns an error.',
      ),
      _HelpTopic(
        'Bonga points',
        'Pay for bundles with Bonga points. Set the points deducted per '
            'transaction, a USSD code to check the points balance, and an '
            'emergency (fallback) code used when the points are too low.',
      ),
      _HelpTopic(
        'Signature (detect code changes)',
        'Record each step of an advanced code once. Later, if Safaricom '
            'changes the menu, BSAT stops before the last step so nothing '
            'wrong is bought, and marks the sale "Offer changed". With Auto '
            'switch on, it uses the new menu it detected instead.',
      ),
      _HelpTopic(
        'Download offers from another phone',
        'In the Offers page (or Settings → "Get offers from another BSAT '
            'phone") you can copy all offers from a paired phone. Downloaded '
            'offers replace the offers on this phone.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Transaction statuses',
    icon: CupertinoIcons.list_bullet,
    color: kWarningColor,
    summary: 'What each colour and label in History means.',
    topics: [
      _HelpTopic(
        'Successful',
        '• Successful (confirmed): Safaricom confirmed the bundle by SMS.\n'
            '• Successful (pending): the request was accepted but no '
            'confirmation SMS has arrived yet. BSAT can retry these after a '
            'while (see Settings).',
      ),
      _HelpTopic(
        'Problems',
        '• Error: Safaricom returned a system error.\n'
            '• Second attempt: the customer already bought this offer today. '
            'On a Bingwa (*180*) offer with a repeat purchase fee, BSAT does '
            'not dial it: the customer is asked to send the fee (topu? in the '
            'reply), and it is sold once they do, or at midnight.\n'
            '• Okoa: the customer has an Okoa Jahazi debt, so the bundle '
            'cannot be sent.\n'
            '• Unavailable offer: no offer matches the amount paid.\n'
            '• Timed out: the USSD session took too long.\n'
            '• Offer changed: the USSD menu no longer matches the recorded '
            'signature; nothing was bought.',
      ),
      _HelpTopic(
        'Waiting or stopped',
        '• Advanced / In queue: waiting for its turn as an Advanced USSD.\n'
            '• Paused: sales are paused or the offer is outside its hours.\n'
            '• Blacklisted: the number is on your blacklist and was not '
            'served.\n'
            '• Masked: M-PESA hid part of the customer\'s number '
            '(e.g. 0712***678). BSAT completes it once the full number is '
            'known, for example when the customer calls or texts you.',
      ),
      _HelpTopic(
        'Forwarding',
        '• Forwarded: sent to another of your phones to process.\n'
            '• Forwarded (Pending): waiting for the other phone\'s result.\n'
            '• Forwarded (Successful): the other phone completed it.\n'
            '• Pata More: a second attempt where the customer topped up and '
            'another phone completed the combined amount.',
      ),
      _HelpTopic(
        'Working with a transaction',
        'Tap a transaction to see the M-PESA message, the code dialled and '
            'Safaricom\'s reply. From there you can retry it, forward it, '
            'reverse it or delete it. A long code shrinks to fit the screen, '
            'even with a large font; tap the copy icon to copy it.',
      ),
    ],
  ),
  _HelpSection(
    title: 'History and Check transactions',
    icon: CupertinoIcons.clock_fill,
    color: kPrimaryColor,
    summary: 'Find any sale and recover payments that were missed.',
    topics: [
      _HelpTopic(
        'History',
        'Data → History lists every transaction. Search by amount, name or '
            'M-PESA code, and filter by status.',
      ),
      _HelpTopic(
        'Check transactions',
        'Data → Check transactions finds M-PESA payments that were received '
            'but not processed (for example while the phone was off). Choose '
            'the categories and tap "Retry all unprocessed", or retry one at '
            'a time. Payments already processed or being auto-retried are not '
            'sent again. Transactions you deleted from History show as '
            'deleted (purple) and are never retried.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Automated replies',
    icon: CupertinoIcons.chat_bubble_text_fill,
    color: kIndigoColor,
    summary: 'SMS (or WhatsApp) messages sent to customers automatically.',
    topics: [
      _HelpTopic(
        'Making a reply',
        'Tools → Automated replies → +. Pick when it is sent, then write the '
            'message. Tap a ready-made template to start from it, or use '
            '"Write with AI" where available.',
      ),
      _HelpTopic(
        'When replies are sent',
        'On receiving a payment, on pending or successful purchase, on '
            'Safaricom system error, on second purchase attempt, on '
            'unavailable offer, blacklisted number, paused, offer changed, '
            'advanced, has Okoa, timed out, in queue, forwarded, forwarded '
            '(pending / successful) and Pata More.',
      ),
      _HelpTopic(
        'Words that fill themselves in',
        '• grti? greeting (Good morning…)\n'
            '• fnam? / lnam? customer\'s first / last name\n'
            '• numb? customer\'s number\n'
            '• amnt? amount received\n'
            '• date? time? dayw? date, time and day of the week\n'
            'Example: "Thank you fnam?! Your Ksh amnt? bundle has been sent."',
      ),
      _HelpTopic(
        'Amount condition and target offer',
        'A reply can be limited to one amount. For "On unavailable offer" you '
            'can also choose a target offer: the customer is told how much to '
            'top up to get that offer, and BSAT completes it once they do.',
      ),
      _HelpTopic(
        'WhatsApp replies',
        'In Edit Reply tap the WhatsApp icon and scan the QR code from '
            'WhatsApp → Linked Devices on your phone. Replies can then go '
            'out on WhatsApp. "Disconnect" logs WhatsApp out of BSAT.',
      ),
      _HelpTopic(
        'Share / Download replies',
        'Copy replies from another of your phones, Online or over LAN. '
            'Downloaded replies are added; nothing is deleted.',
      ),
      _HelpTopic(
        'Picture for customers',
        'Send a picture (a price list, a promotion) to customers by WhatsApp. '
            'In My Replies tap the picture icon at the top.\n'
            '• Pick a picture and, if you like, a caption.\n'
            '• Choose when it is sent, e.g. "On successful purchase '
            '(confirmed)".\n'
            '• Each number gets the picture once, however many bundles or SMS '
            'they buy. Picking a new picture lets everyone get it once again.\n'
            '• Set how many customers a day get it, and if you like a total '
            'for the picture.\n'
            '• Use "Send a test to" to try it on your own number first.\n'
            'It needs BSAT\'s WhatsApp connected and is never sent by SMS. A '
            'number without WhatsApp is skipped; a send that fails is tried '
            'again on the customer\'s next purchase.',
      ),
      _HelpTopic(
        'Keep your WhatsApp safe',
        'WhatsApp does not publish a daily limit, but it restricts or bans '
            'accounts that send the same thing to many people who have not '
            'saved the number or replied, especially if they block or report '
            'it. Start around 20 customers a day. BSAT waits about a minute '
            'between pictures so they do not go out in a burst.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Scheduler',
    icon: CupertinoIcons.calendar,
    color: kPrimaryColor,
    summary: 'Run USSD codes later or on repeat.',
    topics: [
      _HelpTopic(
        'Scheduled tasks',
        'Tools → Scheduler → +. Enter the customer\'s number, choose the '
            'offer, the time it runs and for how many days, for example '
            '"dial a code at midnight for 3 consecutive days". Turn on '
            '"Delete after running" for one-off tasks. Long-press or use the '
            'menu to delete several tasks.',
      ),
      _HelpTopic(
        'Failed sales',
        'In Settings, "Auto-schedule failed recommendations" puts failed '
            'sales into the Scheduler to run again later.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Dialpad',
    icon: Icons.dialpad_rounded,
    color: kWarningColor,
    summary: 'Sell to a customer by hand.',
    topics: [
      _HelpTopic(
        'Manual transactions',
        'Tools → Dialpad. Type the customer\'s number (or pick a client), '
            'tap the offer amount, then choose the SIM. BSAT dials the '
            'offer\'s code just like an automatic sale and records it in '
            'History.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Clients and blacklist',
    icon: CupertinoIcons.person_2_fill,
    color: kPrimaryColor,
    summary: 'Everyone who has bought from you.',
    topics: [
      _HelpTopic(
        'My clients',
        'Data → My clients lists customers with their purchases. Search by '
            'name or phone, open a client to see their transactions, or delete '
            'clients.',
      ),
      _HelpTopic(
        'Sync client data',
        'Build your client list from old M-PESA messages (choose how many '
            'days back) and your contacts. You can also import a .csv or .vcf '
            'file, export clients, or share contacts with a paired phone.',
      ),
      _HelpTopic(
        'Auto Save Contacts',
        'In Settings, save new customers to your phone contacts with a name '
            'prefix such as "Customer".',
      ),
      _HelpTopic(
        'Blacklist',
        'Data → Blacklisted clients. Numbers here are never served; they get '
            'your "Blacklisted number" reply instead.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Inbox',
    icon: CupertinoIcons.envelope_fill,
    color: kWarningColor,
    summary: 'Your M-PESA and Safaricom messages in one place.',
    topics: [
      _HelpTopic(
        'Inbox',
        'Data → Inbox shows M-PESA and Safaricom messages. Masked numbers are '
            'shown in full once BSAT knows them. You can also send a message '
            'from here.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Business insights',
    icon: CupertinoIcons.chart_bar_alt_fill,
    color: kIndigoColor,
    summary: 'Sales, airtime, commission and profit.',
    topics: [
      _HelpTopic(
        'What you see',
        '• Sales per day, week or month.\n'
            '• Sales by offer: tap an offer to see its transactions.\n'
            '• Airtime your sales used, and what it cost you.\n'
            '• Commission: 10% of the bundle price on Bingwa (*180*) bundles.\n'
            '• Sold above bundle price: what customers paid above the price.\n'
            '• Profit and number of customers.\n'
            '• SIM balances.',
      ),
      _HelpTopic(
        'New clients',
        'Customers who bought from you for the first time: today, yesterday '
            '(use the arrows), this week, month or year. You see how many, '
            'compared with the period before, a chart, how many bought each '
            'bundle, and each new client with the bundle they bought. Tap a '
            'client to open their transactions. A client you already had '
            'before is not counted again, even after old history is deleted.',
      ),
      _HelpTopic(
        'Airtime rate',
        'Enter what you paid for airtime and how much airtime you got, so '
            'BSAT can count your airtime discount as profit. Before the first '
            'rate, airtime is counted at face value.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Forwarding to another phone',
    icon: CupertinoIcons.arrow_right_arrow_left,
    color: kWarningColor,
    summary: 'Share the work between two or more phones.',
    topics: [
      _HelpTopic(
        'Why forward',
        'One phone can receive all M-PESA payments and pass some amounts to '
            'another phone that sells them, for example to split simple and '
            'advanced offers, or to sell offers your main line cannot.',
      ),
      _HelpTopic(
        'OFFLINE SMS forwarding',
        'Tools → OFFLINE SMS forwarding. Choose the amounts and the number to '
            'forward to; payments of those amounts are sent on by SMS. On the '
            'other phone, add this phone under "Numbers that can forward '
            'messages to me" (whitelist), so it trusts them.',
      ),
      _HelpTopic(
        'ONLINE forwarding',
        'Tools → ONLINE SMS forwarding. Log in on both phones, pair them, and '
            'add forwarding rules. Works on any network as long as both '
            'phones have Internet.',
      ),
      _HelpTopic(
        'LAN forwarding',
        'Tools → LAN forwarding. Works when both phones are on the same '
            'Wi-Fi or hotspot, with no account or Internet needed. Give this '
            'phone a name, pair by scanning the QR code (or typing the '
            '8-digit code), then add rules for the amounts to forward. BSAT '
            'must be running on both phones.',
      ),
      _HelpTopic(
        'Forwarding settings',
        'In Settings you can also forward unavailable amounts (up to a '
            'highest amount) so another phone can complete them, and forward '
            'masked messages the same way as unmasked ones.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Online management',
    icon: CupertinoIcons.globe,
    color: kIndigoColor,
    summary: 'Your selling link, paired devices and remote control.',
    topics: [
      _HelpTopic(
        'Account',
        'Settings → Online management. Sign up or log in with your phone '
            'number (OTP). Some features need an account; LAN does not.',
      ),
      _HelpTopic(
        'My Link (online shop)',
        'A web page where customers buy bundles, also for another number. '
            'Add your Till number and Safaricom Daraja keys to take M-PESA '
            'payments on it: customers pay straight into your own Till. Keys '
            'are stored encrypted and never shown again.',
      ),
      _HelpTopic(
        'Paired devices and remote control',
        'See and manage your phones, pair new ones, and view or control them '
            'from portal.$kBaseAppUrl.',
      ),
      _HelpTopic(
        'Buy for another number by SMS',
        'In Settings: customers text the number the bundle is for, with no '
            'data needed.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Subscription and tokens',
    icon: CupertinoIcons.creditcard_fill,
    color: kPrimaryColor,
    summary: 'Keep BSAT active.',
    topics: [
      _HelpTopic(
        'Plans',
        'Settings → Subscription. Pick a daily, weekly or monthly plan, enter '
            'your M-PESA number and confirm the PIN prompt. The plan applies '
            'straight away. Payments made while the app was closed are added '
            'the next time you open Subscription.',
      ),
      _HelpTopic(
        'Auto-renew',
        'Enter an M-PESA number for renewals. When your plan runs out, BSAT '
            'sends a PIN prompt for the same plan so selling continues once you '
            'enter your PIN.',
      ),
      _HelpTopic(
        'Tokens',
        'Tokens are used for Offline and Online forwarded requests. Buy them '
            'with M-PESA on the same page.',
      ),
    ],
  ),
  _HelpSection(
    title: 'App alert notifications',
    icon: CupertinoIcons.bell_fill,
    color: kErrorColor,
    summary: 'Alarms and admin messages when something needs you.',
    topics: [
      _HelpTopic(
        'What can raise an alarm',
        '• Failed transactions in a row. Errors, Timed out, Okoa and Menu '
            'changed each have their own switch and their own count; a '
            'successful sale starts every count again.\n'
            '• Low airtime on a SIM (checked every few minutes).\n'
            '• Low tokens or plan time.\n'
            '• Subscription about to end.\n'
            '• App or LAN disconnected. When the LAN-paired phone is back, the '
            'LAN alarm stops by itself.',
      ),
      _HelpTopic(
        'Messages to the admin',
        '• Notify if already recommended: when Safaricom says a customer '
            'already got an offer today. Use @name, @phone, @offer, @amount '
            'and @time in the message.\n'
            '• Notify on My Replies: pick reply categories (successful, '
            'unavailable offer, Okoa and so on); the admin is told whenever '
            'that reply is sent to a customer.\n'
            '• Alarms are sent to the admin too.\n'
            '• "Messages to admin" switches all of them on or off.',
      ),
      _HelpTopic(
        'SMS, WhatsApp or both',
        'Under "Send by" choose SMS, WhatsApp or Both. WhatsApp uses BSAT\'s '
            'connected WhatsApp; if it cannot send, the message goes by SMS.',
      ),
      _HelpTopic(
        'A SIM that cannot send SMS',
        'Notification SIMs often cannot send SMS. Under "Send admin messages '
            'from", pick a paired phone that can (Phone A): it sends this '
            'phone\'s admin messages, over LAN or Online. If it cannot be '
            'reached, this phone tries itself. You can leave the admin number '
            'empty to use Phone A\'s admin number.',
      ),
      _HelpTopic(
        'Second attempt on a forwarded sale',
        'When Phone A forwards a sale to Phone B and B finds the customer '
            'already recommended, the sale becomes Second attempt on A too, '
            'and Phone A alerts the admin (B does not, so the admin is not '
            'told twice). Turn on "Notify if already recommended" on Phone A.',
      ),
      _HelpTopic(
        'How you are alerted',
        'BSAT can ring, wake the screen with a pulse dialog, show a network '
            'pop-up, message the admin, and even call the admin.',
      ),
      _HelpTopic(
        'Where',
        'Settings → Settings → App Alert Notifications.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Settings',
    icon: CupertinoIcons.gear_alt_fill,
    color: kWarningColor,
    summary: 'Fine-tune how BSAT behaves.',
    topics: [
      _HelpTopic(
        'Retries',
        '• Auto-retry failed / error transactions after a number of minutes.\n'
            '• Auto-retry long pending transactions (successful pending with '
            'no reply) after the minutes you choose, 0 to 30. Note: a retry can buy '
            'again if Safaricom did complete the first request.\n'
            '• Auto-schedule failed recommendations.',
      ),
      _HelpTopic(
        'Code changes',
        'Detect code changes uses offer signatures to notice when Safaricom '
            'changes a menu. Auto-switch uses the new code automatically '
            '(experimental).',
      ),
      _HelpTopic(
        'Custom Statuses',
        'Teach BSAT new Safaricom replies: enter words to look for (e.g. '
            '"successfully recommended") and the status they mean.',
      ),
      _HelpTopic(
        'Copy settings from another phone',
        'Settings → "Copy settings from another BSAT phone" sets this phone up '
            'like a paired phone, Online or over LAN: Settings, App Alert '
            'Notifications, transaction strings and Custom Statuses. They '
            'replace this phone\'s. Login, subscription, tokens, pairings and '
            'SIMs are not copied. It is also under Share / Download in My '
            'Replies and Clients.',
      ),
      _HelpTopic(
        'Logs and history',
        'Send logs to the developer when you need support, clear logs, clear '
            'transaction history between two dates, or auto-delete history '
            'older than a number of days (0 turns it off).',
      ),
      _HelpTopic(
        'Updates',
        'Check for updates downloads the latest BSAT. Android asks you once '
            'to allow the install. Your offers, clients and history are kept.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Black Screen',
    icon: CupertinoIcons.moon_fill,
    color: kIndigoColor,
    summary: 'Save power during long selling sessions.',
    topics: [
      _HelpTopic(
        'Using it',
        'Settings tab → Black Screen. The screen goes black and ignores '
            'touches while BSAT keeps selling. Press back twice to unlock.',
      ),
    ],
  ),
  _HelpSection(
    title: 'Troubleshooting',
    icon: CupertinoIcons.wrench_fill,
    color: kErrorColor,
    summary: 'When sales are not going through.',
    topics: [
      _HelpTopic(
        'Nothing happens when a customer pays',
        '• Check you have an active subscription.\n'
            '• Check an offer exists for that exact amount and SIM.\n'
            '• Check SMS and Phone permissions are allowed.\n'
            '• Make sure BSAT is not paused (look for a banner on Home).\n'
            '• Use Data → Check transactions to process missed payments.',
      ),
      _HelpTopic(
        'Advanced USSD does not answer the menu',
        'Turn the Accessibility service for BSAT off and on again, and keep '
            'the phone unlocked or use Black Screen.',
      ),
      _HelpTopic(
        'Many errors in a row',
        'Check your airtime balance and the offer\'s USSD code by dialling it '
            'yourself. Safaricom may have changed the menu: record a new '
            'signature.',
      ),
      _HelpTopic(
        'The picture or WhatsApp message is not sent',
        '• Check BSAT\'s WhatsApp is connected and the phone has Internet.\n'
            '• Try "Send a test to" with your own number.\n'
            '• Check the daily limit has not been reached ("Sent today").\n'
            '• Each number gets each picture once: pick the picture again to '
            'send it to everyone again.',
      ),
      _HelpTopic(
        'The admin gets no alerts',
        '• Check "Messages to admin" is on and the admin number is saved.\n'
            '• If this SIM cannot send SMS, choose WhatsApp or a paired phone '
            'under "Send admin messages from".',
      ),
      _HelpTopic(
        'Still stuck?',
        'Open Settings tab → About BSAT to call or WhatsApp support, and '
            'send your logs from Settings → Send Logs to Developer.',
      ),
    ],
  ),
];

/// "How to use BSAT": a searchable guide to every feature of the app.
class HowToUsePage extends StatefulWidget {
  const HowToUsePage({super.key});

  @override
  State<HowToUsePage> createState() => _HowToUsePageState();
}

class _HowToUsePageState extends State<HowToUsePage> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final query = _query.trim().toLowerCase();
    final visible = _sections.where((s) => s.matches(query)).toList();

    return Scaffold(
      body: SafeArea(
        child: Column(
          children: [
            header(context, 'How to use BSAT'),
            Padding(
              padding:
                  const EdgeInsets.fromLTRB(kPagePadding, 0, kPagePadding, 12),
              child: TextField(
                onChanged: (value) => setState(() => _query = value),
                decoration: InputDecoration(
                  hintText: 'Search help, e.g. offers, LAN, retry',
                  prefixIcon: const Icon(CupertinoIcons.search, size: 20),
                  filled: true,
                  fillColor: theme.cardColor,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(color: hairlineColor(context)),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide(color: hairlineColor(context)),
                  ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 12),
                ),
              ),
            ),
            Expanded(
              child: visible.isEmpty
                  ? const EmptyState(
                      message: 'No help topics match your search.',
                      icon: CupertinoIcons.question_circle,
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.fromLTRB(
                          kPagePadding, 0, kPagePadding, 32),
                      itemCount: visible.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (context, index) => _SectionCard(
                        // Re-create when the search changes, so matching
                        // sections open while searching.
                        key: ValueKey('${visible[index].title}|$query'),
                        section: visible[index],
                        initiallyExpanded: query.isNotEmpty,
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    super.key,
    required this.section,
    required this.initiallyExpanded,
  });

  final _HelpSection section;
  final bool initiallyExpanded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: surfaceDecoration(context, radius: 18),
      child: Theme(
        // No divider lines above and below an open tile.
        data: theme.copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          initiallyExpanded: initiallyExpanded,
          shape: const RoundedRectangleBorder(),
          collapsedShape: const RoundedRectangleBorder(),
          tilePadding: const EdgeInsets.fromLTRB(14, 6, 12, 6),
          childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
          leading: IconBadge(icon: section.icon, color: section.color),
          title: Text(
            section.title,
            style: theme.textTheme.titleMedium
                ?.copyWith(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              section.summary,
              style: TextStyle(fontSize: 12.5, color: theme.hintColor),
            ),
          ),
          expandedCrossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final topic in section.topics) _TopicView(topic: topic),
          ],
        ),
      ),
    );
  }
}

class _TopicView extends StatelessWidget {
  const _TopicView({required this.topic});

  final _HelpTopic topic;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bodyStyle = TextStyle(
      fontSize: 14,
      height: 1.45,
      color: theme.colorScheme.onSurface.withValues(alpha: 0.85),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            topic.heading,
            style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 4),
          for (final line in topic.body.split('\n'))
            if (line.startsWith('• '))
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('•  ', style: bodyStyle),
                    Expanded(child: Text(line.substring(2), style: bodyStyle)),
                  ],
                ),
              )
            else
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(line, style: bodyStyle),
              ),
        ],
      ),
    );
  }
}
