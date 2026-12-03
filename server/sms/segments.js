// How many SMS a message costs per recipient, the same way the networks count it.
//   GSM-7 (plain letters, digits, common symbols): 160 chars in 1 SMS, 153 per part when longer.
//   Unicode (any emoji or character outside GSM-7): 70 chars in 1 SMS, 67 per part when longer.
// A counter in the app must give the same answer (or ask POST /api/sms/quote).
'use strict';

const GSM_BASIC =
  '@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&\'()*+,-./0123456789:;<=>?' +
  '¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';
const GSM_EXTENDED = '^{}\\[~]|€\f'; // each counts as 2 characters
const BASIC = new Set(GSM_BASIC);
const EXTENDED = new Set(GSM_EXTENDED);

const MAX_PARTS = 6;

// Phones type curly quotes and long dashes, which would switch the whole message to Unicode
// (70 instead of 160 characters per SMS). Replace them with their plain versions.
const PLAIN = [
  [/[‘’‚‛′]/g, "'"],
  [/[“”„‟″]/g, '"'],
  [/[–—−]/g, '-'],
  [/…/g, '...'],
  [/[   ]/g, ' '],
  [/\r\n/g, '\n'],
];

function clean(message) {
  let s = String(message || '');
  for (const [re, to] of PLAIN) s = s.replace(re, to);
  return s.trim();
}

/** { encoding: 'gsm7' | 'unicode', length, parts, perPart, maxLength } for an already-cleaned message. */
function count(message) {
  const chars = Array.from(message); // code points, so an emoji is one character
  let gsm = true;
  let gsmLength = 0;
  for (const c of chars) {
    if (BASIC.has(c)) gsmLength += 1;
    else if (EXTENDED.has(c)) gsmLength += 2;
    else { gsm = false; break; }
  }
  if (gsm) {
    const parts = gsmLength === 0 ? 0 : gsmLength <= 160 ? 1 : Math.ceil(gsmLength / 153);
    return { encoding: 'gsm7', length: gsmLength, parts, perPart: parts > 1 ? 153 : 160, maxLength: 153 * MAX_PARTS };
  }
  // UCS-2: characters outside the BMP (most emoji) take two units.
  const units = chars.reduce((n, c) => n + (c.codePointAt(0) > 0xffff ? 2 : 1), 0);
  const parts = units <= 70 ? 1 : Math.ceil(units / 67);
  return { encoding: 'unicode', length: units, parts, perPart: parts > 1 ? 67 : 70, maxLength: 67 * MAX_PARTS };
}

module.exports = { clean, count, MAX_PARTS };
