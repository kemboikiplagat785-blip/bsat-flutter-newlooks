# Agent referrals

Agents invite agents with their code (BS + 5 characters). When the new agent pays their
first plan, the inviting agent gets 250 tokens and the new agent gets 100 welcome tokens.
The amounts, the 30-day limit per agent, automatic awards and the on/off switch are
changed in BSAT Admin > BSAT > Referrals.

## Install on the server

1. Upload this `referrals` folder next to `mpesa/`, `routes/` and `admin/`.
2. Upload the changed files again:
   - `mpesa/index.js`: awards on the first paid plan and serves `/api/referrals/me` and `/api/referrals/apply`
   - `routes/auth.js`: accepts `referralCode` at signup
   - `admin/index.js`: serves `/api/admin/bsat/referrals` for BSAT Admin
3. Restart the Node app.

You do not need to set up the database by hand. On first use, `users.agent_code` and
the `agent_referrals` table are created, and the settings are stored in `admin_settings` under `referrals`.

## When an award waits for approval (held)

- The two accounts share a phone (same device id).
- The inviting agent reached the 30-day limit.
- Automatic awards are off, or invites were turned off after the code was used.
- The inviting agent has no phone registered yet.

Tokens are delivered as gifts (`mpesa_payments` rows with receipt `GIFT`), so every app version applies them.
