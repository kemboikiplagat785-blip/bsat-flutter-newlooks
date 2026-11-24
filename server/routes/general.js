const express = require('express');
const router = express.Router();
const path = require('path');

// The APKs stay in files/apps/, as before.
process.env.BSAT_APK_DIR =
    process.env.BSAT_APK_DIR || path.join(__dirname, '..', 'files', 'apps');
const appDownload = require('./app_download');

module.exports = (db, transporter, JWT_SECRET) => {

    // The latest APK, or ?version=4.2.39 for an older one.
    router.get('/download-app', appDownload.downloadApp);

    // The versions kept in files/apps/, for "Install an older version".
    router.get('/app-versions', appDownload.appVersions);

    return router;
}
