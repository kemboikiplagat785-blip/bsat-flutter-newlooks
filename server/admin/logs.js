// Server log files: list, read the end, empty, and keep them under a size cap.
//
// A log is emptied in place (truncated), never deleted: the running app keeps the file open, so a
// deleted log would keep using disk space until a restart. Truncating frees the space at once.
'use strict';

const fs = require('fs');
const path = require('path');

const KEEP_ON_CAP = 2 * 1024 * 1024; // the newest 2 MB are kept when a log hits the cap
const CHECK_EVERY = 10 * 60 * 1000;

// key -> absolute path. ADMIN_LOG_FILES (optional) adds or replaces:  key=/path,key2=/path2
function files(appRoot) {
  const home = path.dirname(appRoot);
  const map = {
    bsat: path.join(appRoot, 'nodejs.server.log'),
    bsat_stderr: path.join(appRoot, 'stderr.log'),
    airtime: path.join(home, 'airtimebsatcoke', 'nodejs.server.log'),
    airtime_stderr: path.join(home, 'airtimebsatcoke', 'stderr.log'),
    remoteclone_php: path.join(home, 'domains', 'bsat.co.ke', 'public_html', 'rcapi', 'error_log'),
  };
  for (const pair of String(process.env.ADMIN_LOG_FILES || '').split(',')) {
    const i = pair.indexOf('=');
    if (i > 0) map[pair.slice(0, i).trim()] = pair.slice(i + 1).trim();
  }
  return map;
}

function stat(file) {
  try {
    const s = fs.statSync(file);
    return s.isFile() ? s : null;
  } catch (e) {
    return null;
  }
}

function list(appRoot) {
  const out = [];
  for (const [key, file] of Object.entries(files(appRoot))) {
    const s = stat(file);
    if (!s) continue;
    out.push({
      key,
      path: file,
      sizeBytes: s.size,
      // Real disk use. Smaller than sizeBytes when the writer kept its old position after a clear.
      diskBytes: s.blocks != null ? s.blocks * 512 : s.size,
      modifiedMillis: s.mtimeMs,
    });
  }
  return out;
}

function resolve(appRoot, key) {
  const file = files(appRoot)[key];
  return file && stat(file) ? file : null;
}

function readEnd(file, bytes) {
  const s = fs.statSync(file);
  const fd = fs.openSync(file, 'r');
  try {
    const start = Math.max(0, s.size - bytes);
    const buf = Buffer.alloc(s.size - start);
    fs.readSync(fd, buf, 0, buf.length, start);
    // Skip the first, probably cut, line and any NUL bytes left by an earlier clear.
    let text = buf.toString('utf8').replace(/\0+/g, '');
    if (start > 0) text = text.slice(text.indexOf('\n') + 1);
    return text;
  } finally {
    fs.closeSync(fd);
  }
}

function tail(appRoot, key, bytes) {
  const file = resolve(appRoot, key);
  return file ? readEnd(file, bytes) : null;
}

function clear(appRoot, key, keepBytes = 0) {
  const file = resolve(appRoot, key);
  if (!file) return null;
  const before = fs.statSync(file).size;
  const keep = keepBytes > 0 ? readEnd(file, keepBytes) : '';
  fs.truncateSync(file, 0);
  if (keep) fs.appendFileSync(file, `--- log trimmed by admin cap at ${new Date().toISOString()} ---\n${keep}`);
  return before;
}

const capMb = () => {
  const n = parseInt(process.env.ADMIN_LOG_MAX_MB || '200', 10);
  return Number.isFinite(n) ? n : 200;
};

let started = false;
function startCap(appRoot) {
  if (started || capMb() <= 0) return;
  started = true;
  const check = () => {
    const max = capMb() * 1024 * 1024;
    for (const l of list(appRoot)) {
      // Disk use, not size: after a clear, a writer without append mode leaves a big but
      // empty (sparse) file that uses no space and needs no trimming.
      if (l.diskBytes <= max) continue;
      try {
        clear(appRoot, l.key, KEEP_ON_CAP);
        console.log(`[admin] log ${l.key} was ${Math.round(l.sizeBytes / 1048576)} MB, trimmed to the last 2 MB`);
      } catch (e) {
        console.error(`[admin] could not trim log ${l.key}:`, e.message);
      }
    }
  };
  setTimeout(check, 60 * 1000);
  setInterval(check, CHECK_EVERY).unref();
}

module.exports = { list, tail, clear, capMb, startCap };
