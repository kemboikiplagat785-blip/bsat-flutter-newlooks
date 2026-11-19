# BSAT AI module

Adds three AI features to the BSAT API (`api.bsat.co.ke`), powered by Claude:

| Route | What the app uses it for |
|---|---|
| `POST /api/ai/read-sms` | An M-Pesa SMS the app's own patterns could not read: Claude reads the amount, code, number and name. An amount is kept only if it is written in the SMS. |
| `POST /api/ai/explain-error` | The **Explain with AI** button on error messages: Claude explains the error in plain words, with steps to fix it, using the app's recent logs. |
| `POST /api/ai/draft-replies` | **Write with AI** on the Edit Reply page: three reply drafts for the chosen trigger, using the app's placeholders (`fnam?`, `amnt?` ...). The agent picks one and can edit it. |

All routes need the user's normal BSAT login token. The Claude API key stays on the server and is never sent to phones.

## Install on HostAfrica (cPanel)

1. **Back up first**: compress the API app folder (the one with `server.js`) and download the zip.
2. **Upload** this `ai` folder into the API app folder, next to `server.js` and `mpesa/`.
3. **Install the Claude SDK** (needs Node.js 18 or newer): cPanel → *Setup Node.js App* → open the app →
   enter the virtual environment command it shows, then run

   ```bash
   npm install @anthropic-ai/sdk
   ```
4. **Settings**: add the variables from `.env.example` to the server's `.env`
   (or *Setup Node.js App* → *Environment variables*). Only `ANTHROPIC_API_KEY` is required.
5. **Mount the routes** in `server.js`, after `app.use(express.json())` and after `JWT_SECRET` exists:

   ```js
   const aiRoutes = require('./ai')(JWT_SECRET);
   app.use('/api', aiRoutes);
   ```
6. **Restart** the Node app.
7. **Check**: with a login token from the app,

   ```bash
   curl -X POST https://api.bsat.co.ke/api/ai/read-sms \
     -H "Authorization: Bearer <token>" -H "Content-Type: application/json" \
     -d '{"sms":"TKJ3ABC12X Confirmed. Ksh1,500.00 received from JOHN DOE 0712345678."}'
   ```

   should return `{"success":true,"data":{"isPaymentReceived":true,"amount":1500,...}}`.
   Without the key it returns `AI is not set up on the server.`; the app then simply works as before.

## Cost and limits

- Each request is one short Claude call at low effort. Change the model with `AI_MODEL`.
- `AI_DAILY_LIMIT` (default 300) caps requests per BSAT account per day, so a phone stuck in a loop
  cannot run up the bill. The count is kept in memory and resets when the app restarts.
- If Claude declines a request, the API retries it on a fallback model (`fallbacks: "default"`).

## Privacy

What is sent to Claude: the SMS being read, the error text plus the last ~12,000 characters of the
app log (which can contain customer names and numbers), and the agent's reply instruction. Nothing
is stored by this module.
