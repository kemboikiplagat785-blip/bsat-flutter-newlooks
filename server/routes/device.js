const express = require('express');
const jwt = require('jsonwebtoken');
const admin = require('firebase-admin');
const router = express.Router();

module.exports = (db, JWT_SECRET) => {
  // Register device
  router.post('/register', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { deviceName, deviceId, model, androidVersion, fcmToken } = req.body;
      if (!deviceName || !deviceId) return res.status(400).json({ error: 'Missing fields' });

      // Construct final device ID
      const finalDeviceId = deviceId;

      const [existing] = await db.query('SELECT * FROM devices WHERE device_name = ?', [deviceName]);

      if (existing.length > 0) {
        const deviceRow = existing[0];

        // Rule: a name is considered registered if owned by another user, or by the same user while logged in
        if (deviceRow.user_id !== user.id) {
          return res.status(409).json({ error: 'Device name already in use by another user. Try another name.' });
        }

        if (deviceRow.status === 'loggedIn') {
          return res.status(409).json({ error: 'You already have a device with this name. Please pick a unique device name.', deviceId: deviceRow.device_id });
        }

        // Same user and loggedOut: reactivate and update details
        await db.query(
          'UPDATE devices SET device_id = ?, model = ?, android_version = ?, fcm_token = ?, status = ? WHERE id = ?',
          [finalDeviceId, model || null, androidVersion || null, fcmToken || null, 'loggedIn', deviceRow.id]
        );

        return res.json({ success: true, reactivated: true, deviceId: finalDeviceId });
      }

      const created_at_millis = Date.now();
      await db.query(
        'INSERT INTO devices (user_id, device_name, device_id, model, android_version, fcm_token, status, created_at_millis) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [
          user.id,
          deviceName,
          finalDeviceId,
          model || null,
          androidVersion || null,
          fcmToken || null,
          'loggedIn',
          created_at_millis
        ]
      );
      res.json({ success: true });
    } catch (err) {
      res.status(500).json({ error: 'Error: ' + err.message });
    }
  });

  // Change device owner
  router.post('/changeowner', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { deviceId, newOwnerId } = req.body;
      if (!deviceId || !newOwnerId) return res.status(400).json({ error: 'Missing fields' });

      const [device] = await db.query('SELECT * FROM devices WHERE id = ? AND user_id = ?', [deviceId, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });

      await db.query('UPDATE devices SET user_id = ? WHERE id = ?', [newOwnerId, deviceId]);
      res.json({ success: true });
    } catch (err) {
      res.status(401).json({ error: 'Invalid token' });
    }
  });

  router.post('/update-fcm-token', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { deviceName, fcmToken } = req.body;
      if (!deviceName || !fcmToken) return res.status(400).json({ error: 'Missing fields' });
      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });
      await db.query('UPDATE devices SET fcm_token = ? WHERE id = ?', [fcmToken, device[0].id]);
      await db.query('UPDATE devices SET status = ? WHERE id = ?', ['loggedIn', device[0].id]);
      res.json({ success: true });
    } catch (err) {
      res.status(401).json({ error: 'Invalid token' });
    }
  });

  // /mine
  router.get('/mine', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      const [devices] = await db.query('SELECT id, device_name, device_id, model, android_version, status FROM devices WHERE user_id = ?', [user.id]);
      res.json({ devices });
    } catch (err) {
      res.status(401).json({ error: 'Invalid token' });
    }
  });

  // Get all devices
  router.get('/', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const [devices] = await db.query(
        'SELECT id, device_name, device_id, model, android_version, status, created_at FROM devices WHERE user_id = ?',
        [user.id]
      );
      res.json({ devices });
    } catch (err) {
      res.status(401).json({ error: 'Invalid token' });
    }
  });

  // Check if device is registered
  router.post('/isunique', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { name } = req.body;
      if (!name) return res.status(400).json({ error: 'Missing device name' });

      const [device] = await db.query('SELECT id FROM devices WHERE device_name = ? AND user_id = ?', [name, user.id]);
      if (device.length === 0) return res.json({ unique: true });
      res.json({ unique: false });
    } catch (err) {
      res.status(401).json({ error: 'Invalid token' });
    }
  });

  // Search devices
  router.get('/search', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { query } = req.query;
      if (!query) return res.status(400).json({ error: 'Missing query' });

      const [devices] = await db.query(
        `SELECT d.id, d.device_name, d.device_id, d.model, d.android_version, d.status, d.created_at_millis, u.email AS owner_email
         FROM devices d
         JOIN users u ON d.user_id = u.id
         WHERE (d.device_name LIKE ? OR d.device_id LIKE ? OR u.email LIKE ?)`,
        [`%${query}%`, `%${query}%`, `%${query}%`]
      );
      res.json({ devices });
    } catch (err) {
      res.status(401).json({ error: err.message });
    }
  });

  // Logged-out devices
  router.get('/logged-out-devices', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);

      const [devices] = await db.query('SELECT * FROM devices WHERE status = "loggedOut" AND user_id = ?', [user.id]);
      if (devices.length === 0) return res.status(404).json({ error: 'Device not found or not logged out' });

      console.log('Logged out devices for user:', user.email, 'devices:', devices);

      res.json({ success: true, devices: devices });
    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Request pairing
  router.post('/request-pairing', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { myDeviceName, targetDeviceName } = req.body;
      if (!myDeviceName || !targetDeviceName) return res.status(400).json({ error: 'Missing device names' });

      // Verify ownership of myDeviceName
      console.log('Verifying ownership of myDeviceName:', myDeviceName, 'for user:', user.email, 'userId:', user.id);
      const [myDevice] = await db.query('SELECT id, device_name FROM devices WHERE device_name = ? AND user_id = ?', [myDeviceName, user.id]);
      if (myDevice.length === 0) return res.status(403).json({ error: 'You do not own the source device' });

      // Verify target device exists
      const [targetDevice] = await db.query('SELECT id, fcm_token FROM devices WHERE device_name = ?', [targetDeviceName]);
      if (targetDevice.length === 0) return res.status(404).json({ error: 'Target device not found' });

      const requesterId = myDevice[0].id;
      const recipientId = targetDevice[0].id;

      if (requesterId === recipientId) return res.status(400).json({ error: 'Cannot pair with yourself' });

      // Check if already exists
      const [existing] = await db.query(
        'SELECT * FROM device_pairs WHERE (requester_device_id = ? AND recipient_device_id = ?) OR (requester_device_id = ? AND recipient_device_id = ?)',
        [requesterId, recipientId, recipientId, requesterId]
      );

      if (existing.length > 0) {
        return res.status(409).json({ error: 'Pairing or request already exists', status: existing[0].status });
      }

      await db.query(
        'INSERT INTO device_pairs (requester_device_id, recipient_device_id, status, created_at_millis) VALUES (?, ?, ?, ?)',
        [requesterId, recipientId, 'pending', Date.now()]
      );

      // Send FCM notification if token exists
      const targetToken = targetDevice[0].fcm_token;
      if (targetToken && admin.apps.length > 0) {
        try {
          await admin.messaging().send({
            notification: {
              title: 'New Pairing Request',
              body: `"${myDevice[0].device_name}" wants to pair with you.`
            },
            data: {
              type: 'pairing_request',
              requesterDeviceName: myDeviceName
            },
            token: targetToken
          });
          console.log('Pairing request notification sent');
        } catch (fcmError) {
          console.error('FCM Error:', fcmError);
          // Don't fail the request if notification fails
        }
      }

      res.json({ success: true, message: 'Pairing request sent' });
    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Get pending pairing requests for my device (?myDeviceName=xxx)
  router.get('/pending-pairings', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);

      const myDeviceName = req.query.myDeviceName;
      console.log('Fetching pending pairings for user:', user.email, 'myDeviceName filter:', myDeviceName);

      const sql = `SELECT dp.id, dp.status, dp.created_at_millis,
                req_dev.device_name AS requester_name, req_dev.device_id AS requester_device_id,
                rec_dev.device_id AS recipient_device_id, rec_dev.device_name AS recipient_name
         FROM device_pairs dp
         JOIN devices req_dev ON dp.requester_device_id = req_dev.id
         JOIN devices rec_dev ON dp.recipient_device_id = rec_dev.id
         WHERE (rec_dev.device_name = ? OR req_dev.device_name = ?) AND dp.status = 'pending'`;

      // With no filter this matches no device, so nothing is returned.
      const params = [myDeviceName || '', myDeviceName || ''];

      const [requests] = await db.query(sql, params);

      res.json({ requests });
    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Respond to pairing request.
  // Accept: only the owner of the recipient device.
  // Reject: either side (the requester uses this to cancel a sent request).
  router.post('/respond-pairing', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);

      // The client sends the object returned from /pending-pairings which has 'id'
      const requestId = req.body.id;
      const { accept } = req.body;

      if (!requestId || accept === undefined) return res.status(400).json({ error: 'Missing fields' });

      const [rows] = await db.query(
        `SELECT dp.id,
                rec.user_id AS recipient_user_id,
                req.user_id AS requester_user_id
           FROM device_pairs dp
           JOIN devices rec ON dp.recipient_device_id = rec.id
           JOIN devices req ON dp.requester_device_id = req.id
          WHERE dp.id = ? AND dp.status = 'pending'`,
        [requestId]
      );

      if (rows.length === 0) {
        return res.status(404).json({ error: 'Request not found', message: 'This request no longer exists.' });
      }

      const isRecipient = rows[0].recipient_user_id === user.id;
      const isRequester = rows[0].requester_user_id === user.id;
      const allowed = accept ? isRecipient : (isRecipient || isRequester);
      if (!allowed) {
        return res.status(403).json({ error: 'Not authorized', message: 'You cannot respond to this request.' });
      }

      if (accept) {
        await db.query('UPDATE device_pairs SET status = "accepted" WHERE id = ?', [requestId]);
        res.json({ success: true, message: 'Pairing accepted' });
      } else {
        await db.query('DELETE FROM device_pairs WHERE id = ?', [requestId]);
        res.json({ success: true, message: 'Pairing rejected' });
      }
    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Get paired devices
  router.get('/paired-devices', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { myDeviceName } = req.query; // Optional filter

      let query = `
        SELECT
          other_d.device_id AS partner_device_id,
          other_d.device_name AS partner_device_name,
          dp.created_at_millis
        FROM device_pairs dp
        JOIN devices my_d ON (dp.requester_device_id = my_d.id OR dp.recipient_device_id = my_d.id)
        JOIN devices other_d ON (
          (dp.requester_device_id = my_d.id AND dp.recipient_device_id = other_d.id) OR
          (dp.recipient_device_id = my_d.id AND dp.requester_device_id = other_d.id)
        )
        WHERE my_d.user_id = ? AND dp.status = 'accepted'
      `;

      const params = [user.id];
      if (myDeviceName) {
        query += ' AND my_d.device_name = ?';
        params.push(myDeviceName);
      }

      const [pairs] = await db.query(query, params);
      res.json({ pairs });

    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Get whitelisted (paired) devices: devices paired with ANY of my devices.
  router.get('/whitelisted', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });

    try {
      const user = jwt.verify(token, JWT_SECRET);

      const [devices] = await db.query(`
        SELECT DISTINCT
            other_d.id,
            other_d.device_name,
            other_d.device_id,
            u.email AS owner_email,
            other_d.user_id
        FROM device_pairs dp
        JOIN devices my_d ON (dp.requester_device_id = my_d.id OR dp.recipient_device_id = my_d.id)
        JOIN devices other_d ON (
            (dp.requester_device_id = my_d.id AND dp.recipient_device_id = other_d.id) OR
            (dp.recipient_device_id = my_d.id AND dp.requester_device_id = other_d.id)
        )
        JOIN users u ON other_d.user_id = u.id
        WHERE my_d.user_id = ? AND dp.status = 'accepted'
      `, [user.id]);

      res.json({ devices });
    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error' });
    }
  });

  // Unlink: remove every pairing between ANY of my devices and the other
  // device. Same scope as /whitelisted, so every device listed there can be
  // removed (including ones paired from an old or renamed phone).
  router.post('/unlink', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token', message: 'Please log in again.' });

    let user;
    try {
      user = jwt.verify(token, JWT_SECRET);
    } catch (err) {
      return res.status(401).json({ error: 'Invalid token', message: 'Please log in again.' });
    }

    try {
      // myDeviceName is still sent by the app but is no longer needed.
      const { otherDeviceName } = req.body;
      if (!otherDeviceName) {
        return res.status(400).json({ error: 'Missing device names', message: 'Missing device name.' });
      }

      const [result] = await db.query(
        `DELETE FROM device_pairs
          WHERE (requester_device_id IN (SELECT id FROM devices WHERE user_id = ?)
                 AND recipient_device_id IN (SELECT id FROM devices WHERE device_name = ?))
             OR (recipient_device_id IN (SELECT id FROM devices WHERE user_id = ?)
                 AND requester_device_id IN (SELECT id FROM devices WHERE device_name = ?))`,
        [user.id, otherDeviceName, user.id, otherDeviceName]
      );

      if (result.affectedRows === 0) {
        return res.status(404).json({ error: 'Pairing not found', message: 'This device is no longer paired.' });
      }

      res.json({ success: true, message: 'Device unlinked successfully' });
    } catch (err) {
      console.error(err);
      res.status(500).json({ error: 'Server error', message: 'Could not unlink the device. Try again.' });
    }
  });

  // update-offers
  router.post('/update-offers', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      console.log('Received update offers request from user:', user.email, 'with body:', req.body);
      const { deviceName, offer } = req.body;
      if (!deviceName || !offer) return res.status(400).json({ error: 'Missing fields' });
      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });

      // send request to FCM to update offers
      const fcmToken = device[0].fcm_token;
      if (fcmToken && admin.apps.length > 0) {
        try {
          await admin.messaging().send({
            notification: {
              title: 'Update Offers',
              body: `Please update offers with new data.`
            },
            data: {
              type: 'update_offers',
              offer: JSON.stringify(offer)
            },
            token: fcmToken
          });
          console.log('Update offers notification sent');
        } catch (fcmError) {
          console.error('FCM Error:', fcmError);
          return res.status(500).json({ error: 'Failed to send FCM notification' });
        }
      } else {
        return res.status(404).json({ error: 'Device does not have a valid FCM token' });
      }
      res.json({ success: true, message: 'Update offers request sent' });
    } catch (err) {
      console.error('Error updating offers:', err);
      res.status(500).json({ error: 'Error updating offers' });
    }
  });

  router.post('/renew-subscription', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      console.log('Received renew subscription request from user:', user.email, 'with body:', req.body);
      const { deviceName } = req.body;
      if (!deviceName) return res.status(400).json({ error: 'Missing device name' });
      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });

      // send request to FCM to renew subscription
      const fcmToken = device[0].fcm_token;
      if (fcmToken && admin.apps.length > 0) {
        try {
          await admin.messaging().send({
            notification: {
              title: 'Renew Subscription',
              body: `Please renew your subscription to continue using the app without interruption.`
            },
            data: {
              type: 'renew_subscription'
            },
            token: fcmToken
          });
          console.log('Renew subscription notification sent');
        } catch (fcmError) {
          console.error('FCM Error:', fcmError);
          return res.status(500).json({ error: 'Failed to send FCM notification' });
        }
      } else {
        return res.status(404).json({ error: 'Device does not have a valid FCM token' });
      }
      res.json({ success: true, message: 'Renew subscription request sent' });
    } catch (err) {
      console.error('Error renewing subscription:', err);
      res.status(500).json({ error: 'Error renewing subscription' });
    }
  });

  // Broadcasts a visible "new version available" push to every device.
  // Query/body params (all optional):
  //   latestVersion - the new version, e.g. "4.2.34". When given, each phone
  //                   shows the notice only if it runs an older version.
  //   title, body   - override the notification text.
  router.post('/new-version', async (req, res) => {
    const latestVersion = (req.body?.latestVersion || req.query.latestVersion || '').toString();
    const title = (req.body?.title || req.query.title || '').toString();
    const body = (req.body?.body || req.query.body || '').toString();

    try {
      const [devices] = await db.query('SELECT fcm_token FROM devices WHERE fcm_token IS NOT NULL AND fcm_token != ""');
      const tokens = devices.map(d => d.fcm_token);
      if (admin.apps.length === 0) {
        throw new Error('Firebase Admin not initialized. Check server logs for missing serviceAccountKey.json.');
      }

      const data = { type: 'NEW_VERSION' };
      if (latestVersion) data.latestVersion = latestVersion;
      if (title) data.title = title;
      if (body) data.body = body;

      // Data-only message: the app builds and shows the notification itself
      // (and skips phones already up to date), the same in foreground and
      // background.
      const FCM_BATCH_SIZE = 500;
      let sent = 0;
      for (let i = 0; i < tokens.length; i += FCM_BATCH_SIZE) {
        const batch = tokens.slice(i, i + FCM_BATCH_SIZE);
        const response = await admin.messaging().sendEachForMulticast({ data, tokens: batch });
        sent += response.successCount;
      }
      res.status(200).json({ success: true, message: `New-version notice sent to ${sent}/${tokens.length} devices` });
    } catch (error) {
      console.log('Error sending new-version notice:', error);
      res.status(500).json({ success: false, error: error.message });
    }
  });

  // retry-transaction
  router.post('/retry-transaction', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      console.log('Received retry transaction request from user:', user.email, 'with body:', req.body);
      const { deviceName, transactionId } = req.body;
      if (!deviceName || !transactionId) return res.status(400).json({ error: 'Missing fields' });
      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });

      // send request to FCM to retry transaction
      const fcmToken = device[0].fcm_token;
      if (fcmToken && admin.apps.length > 0) {
        try {
          await admin.messaging().send({
            data: {
              type: 'retry_transaction',
              transactionId: transactionId
            },
            token: fcmToken
          });
          console.log('Retry transaction notification sent');
        }
        catch (fcmError) {
          console.error('FCM Error:', fcmError);
          return res.status(500).json({ error: 'Failed to send FCM notification' });
        }
      } else {
        return res.status(404).json({ error: 'Device does not have a valid FCM token' });
      }

      res.json({ success: true, message: 'Retry transaction request sent' });
    } catch (err) {
      console.error('Error retrying transaction:', err);
      res.status(500).json({ error: 'Error retrying transaction' });
    }
  });

  // process-alt-request
  router.post('/process-alt-request', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      console.log('Received process alt request from user:', user.email, 'with body:', req.body);
      const { deviceName, ussdCode, isAdvanced, initialMessage } = req.body;
      if (!deviceName || !ussdCode) return res.status(400).json({ error: 'Missing required fields' });

      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });

      const fcmToken = device[0].fcm_token;
      if (fcmToken && admin.apps.length > 0) {
        try {
          await admin.messaging().send({
            notification: {
              title: 'Processing Request',
              body: `Processing USSD request automatically.`
            },
            data: {
              type: 'process_alt_request',
              ussdCode: String(ussdCode),
              isAdvanced: String(isAdvanced || false)
            },
            token: fcmToken
          });
          console.log('Process alt request notification sent');
        } catch (fcmError) {
          console.error('FCM Error:', fcmError);
          return res.status(500).json({ error: 'Failed to send FCM notification' });
        }
      } else {
        return res.status(404).json({ error: 'Device does not have a valid FCM token' });
      }
      res.json({ success: true, message: 'Process alt request sent' });
    } catch (err) {
      console.error('Error processing alt request:', err);
      res.status(500).json({ error: 'Error processing alt request' });
    }
  });

  // ping device using FCM
  router.post('/ping', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      console.log('Received ping request from user:', user.email, 'with body:', req.body);
      const { deviceName } = req.body;
      if (!deviceName) return res.status(400).json({ error: 'Missing device name' });
      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });
      const fcmToken = device[0].fcm_token;
      if (fcmToken && admin.apps.length > 0) {
        try {
          await admin.messaging().send({
            notification: {
              title: 'Ping',
              body: `This is a ping to check if the device is responsive.`
            },
            data: {
              type: 'ping'
            },
            token: fcmToken
          });
          console.log('Ping notification sent');
        } catch (fcmError) {
          console.error('FCM Error:', fcmError);
          return res.status(500).json({ error: 'Failed to send FCM notification' });
        }
      } else {
        return res.status(404).json({ error: 'Device does not have a valid FCM token' });
      }
      res.json({ success: true, message: 'Ping request sent' });
    } catch (err) {
      console.error('Error pinging device:', err);
      res.status(500).json({ error: 'Error pinging device' });
    }
  });

  router.post('/logs', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { deviceName, logs } = req.body;

      console.log(`Received logs from user: ${user.email}, device: ${deviceName}`);

      const fs = require('fs');
      const path = require('path');

      const logsDir = path.join(__dirname, '../logs');
      if (!fs.existsSync(logsDir)) {
        fs.mkdirSync(logsDir);
      }

      const timestamp = new Date().toISOString().replace(/[:.]/g, '-');
      // replace / and \ in deviceName to avoid path traversal
      const safeDeviceName = (deviceName || 'unknown').replace(/[\/\\]/g, '');
      const fileName = `${user.email}_${safeDeviceName}_${timestamp}.txt`;
      fs.writeFileSync(path.join(logsDir, fileName), logs || '');

      res.json({ success: true, message: 'Logs received successfully' });
    } catch (err) {
      console.error('Error receiving logs:', err);
      res.status(500).json({ error: 'Server error parsing logs' });
    }
  });

  // delete device
  router.delete('/delete', async (req, res) => {
    const token = req.headers.authorization?.split(' ')[1];
    if (!token) return res.status(401).json({ error: 'No token' });
    try {
      const user = jwt.verify(token, JWT_SECRET);
      const { deviceName } = req.body;
      if (!deviceName) return res.status(400).json({ error: 'Missing device name' });
      const [device] = await db.query('SELECT * FROM devices WHERE device_name = ? AND user_id = ?', [deviceName, user.id]);
      if (device.length === 0) return res.status(404).json({ error: 'Device not found' });
      await db.query('DELETE FROM devices WHERE id = ?', [device[0].id]);
      res.json({ success: true, message: 'Device deleted successfully' });
    } catch (err) {
      console.error('Error deleting device:', err);
      res.status(500).json({ error: 'Server error deleting device' });
    }
  });

  router.get('/app-config', async (req, res) => {
    // no auth required, this is used by the app to fetch config values
    res.json({
      appConfig: {
        "min_supported_version": "4.2.30",
        // Set to the version of the APK served by /api/general/download-app
        // on every release: the app's "Check for updates" compares to it.
        "latest_version": "4.2.62",
        // "What's new" for latest_version, one line per change, in the words
        // agents use. Shown on the app's update screen and announced on Home.
        // Change it together with latest_version; [] shows no list.
        "release_notes": [
          "Pata Twice: when Safaricom pays no commission because the customer was already recommended today, the sale goes to its own Pata Twice category",
          "Repeat purchase fee: a customer buying the same *180* bundle again today waits in Second Attempt until they add the fee, then the bundle is sold as Pata Twice. With no fee set, it is sold straight away as Pata Twice",
          "Repeat purchases forwarded to Phone B also wait for the fee: Phone B holds it, Phone A asks the customer, and Phone B sells it once the fee is paid",
          "Offers that share one *180* code (e.g. 55, 58 and 60) count as the same bundle for the repeat fee",
          "Phone A shows Forwarded (Successful) when Phone B sells a Pata Twice. Results from Phone B also reach Phone A sooner",
          "A notification tells you when paired phones are out of step, e.g. a payment still Forwarded (Pending) after 15 minutes",
          "Business Insights: Pata Twice for the day, week, month or year you pick, per bundle price, with the repeat fees collected. Repeat fees count as profit",
          "History: Pata Twice has sub categories by amount, like Pata More",
          "Settings: choose your own Bingwa auto-retry time, from 0 to 30 minutes",
          "Settings > Custom Statuses: Pata More and Pata Twice can be chosen for a custom code",
          "The screen stays on while BSAT is open, and BSAT keeps working with the screen off",
          "Check transactions: the full number from My clients replaces the masked one in the message",
          "Check transactions: a payment combined with another (19 + 4 sold as 23) shows yellow, not red, and is never retried",
          "Nothing is hidden behind the phone's navigation keys any more",
          "The + button slides away while you scroll down a long list",
          "Select all and delete in Blacklist, Custom Statuses, Clients and Forwarding rules",
          "Pull down to refresh on Home, History, Check transactions, Clients, Offers, Replies, Tasks and Paired devices",
          "Fixed: a transaction could disappear when retried while BSAT was paused",
          "Fixed: a repeat fee paid by M-PESA could leave the bundle unsold"
        ],
        // Kill switch. Versions below min_supported_version:
        //  - before this date: warning with countdown, can skip;
        //  - after it (or if it is not a valid date): blocked until updated.
        // Format YYYY-MM-DDTHH:MM:SSZ. A past date = immediate block.
        "last_supported_date": "2026-11-19T00:00:00Z",
        "kill_message": "This version of BSAT is no longer supported. Tap Update to install the latest version and continue.",
        "android_store_url": "https://bsat.co.ke/",
        "ios_store_url": "https://apps.apple.com/app/idYOUR_APP_ID"
      }
    });
  });
  return router;
};
