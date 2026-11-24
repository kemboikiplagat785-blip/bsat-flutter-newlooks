// APK downloads with versions kept.
//
// release.ps1 names each build bsat-<abi>-<version>.apk, e.g.
//   bsat-arm64-v8a-4.2.41.apk  bsat-armeabi-v7a-4.2.41.apk  bsat-x86_64-4.2.41.apk
// Upload them next to the older ones; do not delete the older ones, they
// are what "Install an older version" offers. The highest version is the
// latest. The old unversioned files (bsat-arm64-v8a.apk ...) are still
// served when no versioned file of that ABI exists yet.
//
//   GET /download-app?arch_type=arm64                 the latest
//   GET /download-app?arch_type=arm64&version=4.2.39  that version
//   GET /app-versions?arch_type=arm64                 {latest, versions}
//
// Wiring, in the router that serves /api/general (where download-app is
// today), replacing the existing download-app handler:
//
//   const appDownload = require('./app_download');
//   router.get('/download-app', appDownload.downloadApp);
//   router.get('/app-versions', appDownload.appVersions);
//
// APK_DIR below must be the folder the current handler sends the APK from.

const fs = require('fs');
const path = require('path');

// The folder holding the APKs. Set BSAT_APK_DIR on the server, or change
// the default to the folder used today.
const APK_DIR = process.env.BSAT_APK_DIR || path.join(__dirname, '..', 'apks');

// What the app sends as arch_type, and the ABI in the file name.
const ABIS = {
  arm64: 'arm64-v8a',
  'arm64-v8a': 'arm64-v8a',
  'armeabi-v7a': 'armeabi-v7a',
  armeabi: 'armeabi-v7a',
  x86_64: 'x86_64',
};

function abiOf(archType) {
  return ABIS[String(archType || '').trim()] || 'arm64-v8a';
}

// "4.2.41" -> [4, 2, 41]; null for anything else.
function parseVersion(text) {
  const match = /^(\d+)\.(\d+)\.(\d+)$/.exec(String(text || '').trim());
  return match ? match.slice(1).map(Number) : null;
}

function compareVersions(a, b) {
  for (let i = 0; i < 3; i++) {
    if (a[i] !== b[i]) return a[i] - b[i];
  }
  return 0;
}

// The versioned APKs of [abi], newest first: [{version, file}].
function versionedApks(abi) {
  let names = [];
  try {
    names = fs.readdirSync(APK_DIR);
  } catch (e) {
    console.error(`APK folder not readable: ${APK_DIR}`, e.message);
    return [];
  }
  const prefix = `bsat-${abi}-`;
  return names
    .filter((name) => name.startsWith(prefix) && name.endsWith('.apk'))
    .map((name) => ({
      version: name.slice(prefix.length, -'.apk'.length),
      file: path.join(APK_DIR, name),
    }))
    .filter((apk) => parseVersion(apk.version))
    .sort((a, b) =>
      compareVersions(parseVersion(b.version), parseVersion(a.version)),
    );
}

function sendApk(res, file, downloadName) {
  // res.download answers Range requests, which the app uses to resume a
  // download that dropped.
  res.download(file, downloadName, (err) => {
    if (err && !res.headersSent) {
      res.status(500).json({ message: 'Could not send the app' });
    }
  });
}

function downloadApp(req, res) {
  const abi = abiOf(req.query.arch_type);
  const wanted = String(req.query.version || '').trim();
  const apks = versionedApks(abi);

  if (wanted) {
    if (!parseVersion(wanted)) {
      return res.status(400).json({ message: 'version must look like 4.2.41' });
    }
    const apk = apks.find((a) => a.version === wanted);
    if (!apk) {
      return res
        .status(404)
        .json({ message: `Version ${wanted} is not available for ${abi}` });
    }
    return sendApk(res, apk.file, path.basename(apk.file));
  }

  if (apks.length > 0) {
    return sendApk(res, apks[0].file, path.basename(apks[0].file));
  }

  // Before the first versioned upload: the old unversioned file.
  const legacy = path.join(APK_DIR, `bsat-${abi}.apk`);
  if (fs.existsSync(legacy)) return sendApk(res, legacy, `bsat-${abi}.apk`);
  return res.status(404).json({ message: `No app available for ${abi}` });
}

function appVersions(req, res) {
  const abi = abiOf(req.query.arch_type);
  const apks = versionedApks(abi);
  res.set('Cache-Control', 'no-cache');
  res.json({
    arch_type: abi,
    latest: apks.length > 0 ? apks[0].version : null,
    versions: apks.map((apk) => {
      let size = null;
      try {
        size = fs.statSync(apk.file).size;
      } catch (_) {}
      return { version: apk.version, size };
    }),
  });
}

module.exports = { downloadApp, appVersions, parseVersion, abiOf };
