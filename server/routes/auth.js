const express = require('express');
const bcrypt = require('bcrypt');
const jwt = require('jsonwebtoken');
const router = express.Router();

module.exports = (db, transporter, JWT_SECRET) => {
  // Reset tokens use their own secret, so one can never be used as a login
  // token (and a login token can never reset a password).
  const RESET_SECRET = `${JWT_SECRET}:password-reset`;
  const RESET_TOKEN_TTL = '15m';

  // Shop link: the part after bingwa.bsat.co.ke/
  const LINK_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;

  // Wrong OTP guesses per email. A 5-digit code must not be guessable by
  // trying all 90,000 values. Kept in memory: a restart only resets counts.
  const MAX_OTP_ATTEMPTS = 5;
  const otpAttempts = new Map();

  // Helper functions
  async function getUser(email) {
    const [rows] = await db.query('SELECT * FROM users WHERE email = ?', [email]);
    return rows[0];
  }

  // Case-insensitive: "Erickson" and "erickson" are the same shop link.
  // exceptUserId lets a user keep (or re-case) their own link.
  async function getLinkExtension(link_extension, exceptUserId = null) {
    const [rows] = await db.query(
      'SELECT * FROM users WHERE LOWER(link_extension) = LOWER(?) AND id <> ? LIMIT 1',
      [link_extension, exceptUserId ?? -1]
    );
    return rows[0];
  }

  // Never send the password hash to the app.
  function publicUser(user) {
    if (!user) return user;
    const { password, ...rest } = user;
    return rest;
  }

  function generateOTP() {
    return Math.floor(10000 + Math.random() * 90000).toString();
  }

  function bearerToken(req) {
    return req.headers.authorization?.split(' ')[1];
  }

  // Register
  router.post('/register', async (req, res) => {
    try {
      const { email, password, name } = req.body;
      const linkExtension = String(req.body.linkExtension || '').trim();
      const createdAtMillis = Date.now();

      if (!email || !password) return res.status(400).json({ error: 'Missing fields' });
      if (!LINK_PATTERN.test(linkExtension)) {
        return res.status(400).json({ error: 'Invalid link. Use only letters, numbers, - or _' });
      }

      const user = await getUser(email);
      if (user) return res.status(409).json({ error: 'User exists' });

      const linkUser = await getLinkExtension(linkExtension);
      if (linkUser) return res.status(409).json({ error: 'Link extension already in use. Try another' });

      const hash = await bcrypt.hash(password, 10);
      await db.query(
        'INSERT INTO users (email, password, link_extension, created_at_millis, name) VALUES (?, ?, ?, ?, ?)',
        [email, hash, linkExtension, createdAtMillis, name]
      );

      const newUser = await getUser(email);
      const token = jwt.sign({ id: newUser.id, email: newUser.email }, JWT_SECRET);
      // An agent code from the agent who invited them (optional). A wrong code never stops
      // the sign-up: the app shows the message and the code can be added later.
      let referral = null;
      const referralCode = String(req.body.referralCode || '').trim();
      if (referralCode) {
        try {
          await require('../referrals')(db).apply(newUser.id, referralCode, { atSignup: true });
          referral = { success: true };
        } catch (e) {
          if (!e.status) console.error('Error saving referral code:', e.message);
          referral = { success: false, message: e.status ? e.message : 'The agent code could not be saved. Add it later in Online management.' };
        }
      }
      res.json({ success: true, token: token, user: publicUser(newUser), referral });
    } catch (err) {
      console.error('Error registering user:', err);
      res.status(500).json({ error: 'Could not create the account. Try again.' });
    }
  });

  // Check link extension availability
  router.get('/check-link-extension-availability/:linkExtension', async (req, res) => {
    try {
      const linkExtension = String(req.params.linkExtension || '').trim();
      if (!LINK_PATTERN.test(linkExtension)) {
        return res.status(400).json({ error: 'Invalid link. Use only letters, numbers, - or _' });
      }
      const linkUser = await getLinkExtension(linkExtension);
      if (linkUser) return res.status(409).json({ error: 'Link extension already in use. Try another' });
      res.json({ available: true });
    } catch (err) {
      console.error('Error checking link extension:', err);
      res.status(500).json({ error: 'Database error' });
    }
  });

  // Update link extension. The user and all their offers move to the new
  // link together, or nothing changes. Needs the ON UPDATE CASCADE
  // migration (migrations/2026-11-19_online_offers_link_on_update_cascade.sql).
  router.put('/update-link-extension', async (req, res) => {
    const token = bearerToken(req);
    if (!token) return res.status(401).json({ error: 'No token', message: 'Please log in again.' });

    let user;
    try {
      user = jwt.verify(token, JWT_SECRET);
    } catch (err) {
      return res.status(401).json({ error: 'Invalid token', message: 'Please log in again.' });
    }

    const newLink = String(req.body?.newLinkExtension || '').trim();
    if (!LINK_PATTERN.test(newLink)) {
      return res.status(400).json({ error: 'Invalid link', message: 'Use only letters, numbers, - or _.' });
    }

    let conn;
    try {
      conn = await db.getConnection();
      await conn.beginTransaction();

      const [taken] = await conn.query(
        'SELECT id FROM users WHERE LOWER(link_extension) = LOWER(?) AND id <> ? LIMIT 1 FOR UPDATE',
        [newLink, user.id]
      );
      if (taken.length > 0) {
        await conn.rollback();
        return res.status(409).json({
          error: 'Link extension already in use. Try another',
          message: 'That link is already taken. Try another one.',
        });
      }

      await conn.query('UPDATE users SET link_extension = ? WHERE id = ?', [newLink, user.id]);
      // Covers offers whose link did not match the user's (older data).
      await conn.query('UPDATE online_offers SET link_extension = ? WHERE user_id = ?', [newLink, user.id]);
      await conn.commit();

      res.json({ success: true, linkExtension: newLink });
    } catch (err) {
      if (conn) await conn.rollback().catch(() => {});
      console.error('Error updating link extension:', err);
      res.status(500).json({ error: 'Server error', message: 'Could not update your link. Try again.' });
    } finally {
      if (conn) conn.release();
    }
  });

  // Login
  router.post('/login', async (req, res) => {
    try {
      const { email, password } = req.body;
      if (!email || !password) return res.status(400).json({ error: 'Missing fields' });

      const user = await getUser(email);
      if (!user) return res.status(401).json({ error: 'Invalid email' });

      const match = await bcrypt.compare(password, user.password);
      if (!match) return res.status(401).json({ error: 'Invalid password' });

      const token = jwt.sign({ id: user.id, email: user.email }, JWT_SECRET);
      res.json({ token: token, user: publicUser(user) });
    } catch (err) {
      console.error('Error logging in:', err);
      res.status(500).json({ error: 'Could not log in. Try again.' });
    }
  });

  // Verify token
  router.post('/verify-token', async (req, res) => {
    const { token } = req.body;
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      res.json({ valid: true, user });
    } catch (err) {
      res.status(401).json({ valid: false });
    }
  });

  // Logout (unbind device)
  router.post('/logout', async (req, res) => {
    const token = bearerToken(req);
    if (!token) return res.status(401).json({ error: 'No token' });

    let user;
    try {
      user = jwt.verify(token, JWT_SECRET);
    } catch (err) {
      return res.status(401).json({ error: 'Invalid token' });
    }

    try {
      const { deviceName } = req.body;

      console.log('Logout request for user:', user.email, 'with device name:', deviceName);

      if (deviceName) {
        const [devices] = await db.query(
          'SELECT id FROM devices WHERE user_id = ? AND device_name = ?',
          [user.id, deviceName]
        );
        if (devices.length === 0) {
          return res.status(404).json({ error: 'Device not found for this user' });
        }
        // Change device status to loggedOut instead of deleting
        await db.query(
          'UPDATE devices SET status = ? WHERE user_id = ? AND device_name = ?',
          ['loggedOut', user.id, deviceName]
        );
      }

      res.json({ success: true, message: 'Logged out and device status updated to loggedOut' });
    } catch (err) {
      console.error('Error logging out:', err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Send OTP (password reset)
  router.post('/send-otp', async (req, res) => {
    try {
      const { email } = req.body;
      if (!email) return res.status(400).json({ error: 'Email required' });

      const emailRegex = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
      if (!emailRegex.test(email)) return res.status(400).json({ error: 'Invalid email format' });

      const user = await getUser(email);
      if (!user) return res.status(404).json({ error: 'User not found' });

      const otp = generateOTP();

      await transporter.sendMail({
        from: `"BSAT" <${process.env.SMTP_USER}>`,
        to: email,
        subject: 'Your OTP Code',
        text: `Your OTP code is: ${otp}\n\nThis code will expire in 10 minutes.`,
        html: `
          <div style="font-family: Arial, sans-serif; max-width: 600px; margin: 0 auto;">
            <h2>Your OTP Code</h2>
            <p>Your one-time password is:</p>
            <h1 style="background-color: #f0f0f0; padding: 20px; text-align: center; letter-spacing: 5px;">
              ${otp}
            </h1>
            <p>This code will expire in 10 minutes.</p>
            <p style="color: #666; font-size: 12px;">If you didn't request this code, please ignore this email.</p>
          </div>
        `
      });

      const now = Date.now();
      const expiresAt = now + 10 * 60 * 1000;
      const otpHash = await bcrypt.hash(otp, 10);

      await db.query('DELETE FROM otps WHERE email = ? OR expires_at_millis < ?', [email, now]);
      await db.query(
        'INSERT INTO otps (email, otp_code, created_at_millis, expires_at_millis) VALUES (?, ?, ?, ?)',
        [email, otpHash, now, expiresAt]
      );
      otpAttempts.delete(email); // new code, new attempts

      res.json({ success: true, message: 'OTP sent to email' });
    } catch (err) {
      console.error('Error sending OTP:', err);
      res.status(500).json({ error: 'Failed to send OTP. Try again.' });
    }
  });

  // Verify OTP. On success returns a short-lived resetToken, which
  // /reset-password requires.
  router.post('/verify-otp', async (req, res) => {
    try {
      const { email, otp } = req.body;
      if (!email || !otp) return res.status(400).json({ error: 'Email and OTP required' });

      const [rows] = await db.query(
        'SELECT * FROM otps WHERE email = ? ORDER BY expires_at_millis DESC LIMIT 1',
        [email]
      );
      if (!rows || rows.length === 0) return res.status(401).json({ error: 'OTP not found or expired' });

      const stored = rows[0];
      if (Date.now() > stored.expires_at_millis) {
        await db.query('DELETE FROM otps WHERE email = ?', [email]);
        otpAttempts.delete(email);
        return res.status(401).json({ error: 'OTP expired' });
      }

      const match = await bcrypt.compare(String(otp), stored.otp_code);
      if (!match) {
        const attempts = (otpAttempts.get(email) || 0) + 1;
        if (attempts >= MAX_OTP_ATTEMPTS) {
          await db.query('DELETE FROM otps WHERE email = ?', [email]);
          otpAttempts.delete(email);
          return res.status(429).json({ error: 'Too many wrong codes. Request a new code.' });
        }
        otpAttempts.set(email, attempts);
        return res.status(401).json({ error: 'Invalid OTP' });
      }

      await db.query('DELETE FROM otps WHERE email = ?', [email]);
      otpAttempts.delete(email);

      const resetToken = jwt.sign({ email, purpose: 'password_reset' }, RESET_SECRET, {
        expiresIn: RESET_TOKEN_TTL,
      });
      res.json({ success: true, message: 'OTP verified', resetToken });
    } catch (err) {
      console.error('Error verifying OTP:', err);
      res.status(500).json({ error: 'Failed to verify OTP' });
    }
  });

  // Reset password: only with a resetToken from /verify-otp. The email is
  // taken from the token, never from the request alone.
  router.post('/reset-password', async (req, res) => {
    const { newPassword, resetToken } = req.body;
    if (!newPassword || !resetToken) {
      return res.status(400).json({ error: 'Verify the code sent to your email first.' });
    }

    let claims;
    try {
      claims = jwt.verify(resetToken, RESET_SECRET);
    } catch (err) {
      return res.status(401).json({ error: 'Your code has expired. Request a new code and try again.' });
    }
    if (claims.purpose !== 'password_reset' || !claims.email) {
      return res.status(401).json({ error: 'Invalid reset request.' });
    }
    if (req.body.email && req.body.email !== claims.email) {
      return res.status(401).json({ error: 'Invalid reset request.' });
    }

    try {
      const hashedPassword = await bcrypt.hash(newPassword, 10);
      const [result] = await db.query('UPDATE users SET password = ? WHERE email = ?', [hashedPassword, claims.email]);
      if (result.affectedRows === 0) return res.status(404).json({ error: 'User not found' });
      res.json({ success: true, message: 'Password reset successful' });
    } catch (err) {
      console.error('Error resetting password:', err);
      res.status(500).json({ error: 'Failed to reset password' });
    }
  });

  return router;
};
