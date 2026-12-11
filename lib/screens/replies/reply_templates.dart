import 'package:bsat/utils/constants.dart';

/// Ready-made replies for the Edit Reply page, by trigger condition. They use
/// the same placeholders as typed replies (fnam?, amnt?, grti? ...), which are
/// filled in when the reply is sent.
final Map<int, List<String>> kReplyTemplates = {
  TransactionStatuses.doneConfirmedMap.keys.first: [
    'grti? fnam?, your Ksh amnt? bundle has been sent. Thank you for buying with us!',
    'Thank you fnam?! Ksh amnt? received and your offer is active. Karibu tena.',
    'grti? fnam?, your Ksh amnt? bundle has been sent. Share your code refc? with a friend: when they buy, you earn points. You have pnts? points.',
  ],
  TransactionStatuses.successfulPendingMap.keys.first: [
    'grti? fnam?, your Ksh amnt? request has been submitted. You will receive it shortly.',
  ],
  TransactionStatuses.doneMap.keys.first: [
    'grti? fnam?, Ksh amnt? received. Your bundle is being processed, please wait a moment.',
  ],
  TransactionStatuses.errorMap.keys.first: [
    'Sorry fnam?, Safaricom has a system delay. Your Ksh amnt? is safe and will be processed shortly.',
  ],
  TransactionStatuses.secondAttemptMap.keys.first: [
    'fnam?, you already bought this offer today. Send Ksh topu? more to get it again now, or it will be sent at midnight.',
    'fnam?, you already bought this offer today. Top up to get a higher offer, or wait until tomorrow.',
  ],
  TransactionStatuses.unavailableOfferMap.keys.first: [
    'Sorry fnam?, there is no offer for Ksh amnt?. Please send the exact offer amount or call us for a refund.',
  ],
  TransactionStatuses.blacklistedMap.keys.first: [
    'Sorry, this number cannot be served. Please contact the agent.',
  ],
  TransactionStatuses.pausedMap.keys.first: [
    'grti? fnam?, Ksh amnt? received. Offers are paused for a moment; you will be served shortly.',
    'fnam?, we have received Ksh amnt?. Our system is paused right now, please be patient, we will serve you soon.',
  ],
  TransactionStatuses.offerChangedMap.keys.first: [
    'fnam?, Safaricom changed the offers. Your Ksh amnt? is safe and will be processed shortly.',
  ],
  TransactionStatuses.advancedUssdMap.keys.first: [
    'grti? fnam?, your Ksh amnt? request is being processed.',
  ],
  TransactionStatuses.hasOkoaMap.keys.first: [
    'Sorry fnam?, your line has an Okoa Jahazi debt, so the bundle cannot be sent. Clear it and we will retry.',
  ],
  TransactionStatuses.timedOutMap.keys.first: [
    'fnam?, Safaricom is slow right now. Your Ksh amnt? is safe and will be retried shortly.',
  ],
  TransactionStatuses.advancedQueueMap.keys.first: [
    'fnam?, your Ksh amnt? request is in the queue. Please wait a moment.',
  ],
  TransactionStatuses.forwardedMap.keys.first: [
    'grti? fnam?, Ksh amnt? received and sent for processing.',
  ],
  TransactionStatuses.forwardedOnlineMap.keys.first: [
    'fnam?, Ksh amnt? received. Your bundle is being processed.',
  ],
  TransactionStatuses.forwardedConfirmedMap.keys.first: [
    'Thank you fnam?! Your Ksh amnt? bundle has been sent.',
  ],
  TransactionStatuses.pataTwiceMap.keys.first: [
    'grti? fnam?, your Ksh amnt? offer has been sent again. Thank you for buying with us!',
    'grti? fnam?, your Ksh amnt? offer has been sent again. You have pnts? points. Share code refc? with friends to earn more.',
  ],
  TransactionStatuses.pataMoreMap.keys.first: [
    'Thank you fnam?! Your top-up was added and your offer has been sent.',
  ],
};

/// Fit any trigger condition.
const List<String> kGeneralReplyTemplates = [
  'grti? fnam?, thank you for buying with us. For help call or WhatsApp us on this number.',
  'Thank you fnam?! Your rewards code is refc?: ask a friend to SMS it to this number when they first buy, and you earn points. You have pnts? points.',
];
