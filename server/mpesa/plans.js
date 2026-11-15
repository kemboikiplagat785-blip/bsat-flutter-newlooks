// Server-side copy of the app's subscription plans (lib/utils/constants.dart,
// kSubscriptionTiers). The server charges THESE prices, never a price sent by
// the app, so a modified app cannot pay less. Keep both lists in sync.
'use strict';

const SUBSCRIPTION_PLANS = {
  0: { tier: 'Offline', days: 1, amount: 10 },
  1: { tier: 'Offline', days: 5, amount: 50 },
  2: { tier: 'Offline', days: 30, amount: 300 },
  3: { tier: 'Online', days: 1, amount: 20 },
  4: { tier: 'Online', days: 5, amount: 100 },
  5: { tier: 'Online', days: 30, amount: 600 },
  6: { tier: 'Online +', days: 1, amount: 25 },
  7: { tier: 'Online +', days: 5, amount: 120 },
  8: { tier: 'Online +', days: 30, amount: 700 },
};

module.exports = { SUBSCRIPTION_PLANS };
