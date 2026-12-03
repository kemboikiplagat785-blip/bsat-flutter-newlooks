// How many SMS a message takes, counted the way the networks count it (the same
// rules as server/sms/segments.js):
//   GSM-7 (letters, digits, common symbols): 160 characters in 1 SMS, 153 per part when longer.
//   Unicode (any emoji or character outside GSM-7): 70 in 1 SMS, 67 per part when longer.

const _gsmBasic =
    '@£\$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !"#¤%&\'()*+,-./0123456789:;<=>?'
    '¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà';
const _gsmExtended = '^{}\\[~]|€\f'; // each counts as 2 characters

final Set<int> _basic = _gsmBasic.runes.toSet();
final Set<int> _extended = _gsmExtended.runes.toSet();

class SmsCount {
  const SmsCount(this.unicode, this.length, this.parts);

  /// True when the message is sent as Unicode (70 characters per SMS).
  final bool unicode;

  /// Characters as the network counts them.
  final int length;

  /// SMS per recipient.
  final int parts;
}

/// Replaces curly quotes, long dashes and the like that phones type, which
/// would otherwise make the whole message Unicode (70 instead of 160 per SMS).
String plainSmsText(String message) => message
    .replaceAll(RegExp('[‘’‚‛′]'), "'")
    .replaceAll(RegExp('[“”„‟″]'), '"')
    .replaceAll(RegExp('[–—−]'), '-')
    .replaceAll('…', '...')
    .replaceAll(RegExp('[   ]'), ' ')
    .replaceAll('\r\n', '\n');

SmsCount countSms(String message) {
  var gsmLength = 0;
  var gsm = true;
  for (final r in message.runes) {
    if (_basic.contains(r)) {
      gsmLength += 1;
    } else if (_extended.contains(r)) {
      gsmLength += 2;
    } else {
      gsm = false;
      break;
    }
  }
  if (gsm) {
    final parts = gsmLength == 0
        ? 0
        : gsmLength <= 160
            ? 1
            : (gsmLength / 153).ceil();
    return SmsCount(false, gsmLength, parts);
  }
  // UTF-16 code units: an emoji outside the BMP takes two.
  final units = message.length;
  return SmsCount(true, units, units <= 70 ? 1 : (units / 67).ceil());
}
