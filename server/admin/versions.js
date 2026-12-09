// Remembers which BSAT version each phone runs, and when it was last seen.
// BSAT 4.2.67+ sends X-App-Version and X-Device-Name (URI-encoded) with every logged-in request;
// this saves them on the phone's `devices` row. Older versions send nothing and show as "not reported".
// Mount in server.js BEFORE the routes:  app.use(require('./admin/versions')(db, JWT_SECRET));
'use strict';

const jwt = require('jsonwebtoken');

const WRITE_EVERY = 30 * 60 * 1000; // same version: refresh "last seen" at most every 30 minutes

module.exports = (db, JWT_SECRET) => {
  let ready = null;
  const ensureColumns = () => {
    if (!ready) {
      ready = db.query(`ALTER TABLE devices
          ADD COLUMN IF NOT EXISTS app_version VARCHAR(20) NULL,
          ADD COLUMN IF NOT EXISTS last_seen_millis BIGINT NULL`)
        .catch((e) => { ready = null; throw e; });
    }
    return ready;
  };
  ensureColumns().catch((e) => console.error('[versions] could not add columns:', e.message));

  const seen = new Map(); // "userId|deviceName" -> { version, at }

  return (req, res, next) => {
    next(); // never slow down or break the real request
    try {
      const version = String(req.headers['x-app-version'] || '').trim().slice(0, 20);
      const rawName = String(req.headers['x-device-name'] || '').trim();
      const auth = String(req.headers.authorization || '');
      if (!version || !rawName || !auth.startsWith('Bearer ')) return;
      if (!/^[0-9][0-9A-Za-z.+_-]*$/.test(version)) return;
      let name;
      try { name = decodeURIComponent(rawName).slice(0, 255); } catch (e) { return; }
      let user;
      try { user = jwt.verify(auth.slice(7), JWT_SECRET); } catch (e) { return; }
      if (!user?.id) return;

      const key = `${user.id}|${name}`;
      const now = Date.now();
      const last = seen.get(key);
      if (last && last.version === version && now - last.at < WRITE_EVERY) return;
      seen.set(key, { version, at: now });
      if (seen.size > 50000) seen.clear();

      ensureColumns()
        .then(() => db.query('UPDATE devices SET app_version = ?, last_seen_millis = ? WHERE user_id = ? AND device_name = ?',
          [version, now, user.id, name]))
        .catch((e) => console.error('[versions]', e.message));
    } catch (e) {
      console.error('[versions]', e.message);
    }
  };
};
