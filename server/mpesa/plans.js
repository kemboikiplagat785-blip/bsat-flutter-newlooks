// Server-side copy of the app's subscription plans (lib/utils/constants.dart,
// kSubscriptionTiers) and token packs (kTokens). The server charges THESE prices, never a price sent by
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

// Token packs (lib/utils/constants.dart, kTokens): id -> tokens and price.
// One token pays for one offline/online request outside a plan.
const TOKEN_PACKS = {
  0: { tokens: 100, amount: 15 },
  1: { tokens: 250, amount: 30 },
  2: { tokens: 800, amount: 90 },
};

module.exports = { SUBSCRIPTION_PLANS, TOKEN_PACKS };
