import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/whatsapp_bot/bot_engine.dart';
import 'package:bsat/services/whatsapp_bot/bot_settings.dart';
import 'package:bsat/services/whatsapp_bot/whatsapp_bot_service.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The SMS bot (Tools → SMS Bot): the WhatsApp bot's conversation, by SMS.
/// A customer texts a trigger (BUY), picks an offer, the number (0 for their
/// own), confirms and pays; BSAT buys the offer and texts the result.
///
/// It shares the WhatsApp bot's sessions, payment matching and result
/// watching; its sessions' chat key is "sms:07...". It runs in whichever
/// isolate gets the customer's SMS, and its replies are sent from there.
class SmsBotService {
  SmsBotService({
    WhatsappBotStore? store,
    Future<bool> Function(String phone, String text)? send,
    DateTime Function()? clock,
  })  : _store = store ?? WhatsappBotStore(),
        _send = send ?? _sendSms,
        _clock = clock ?? DateTime.now;

  final WhatsappBotStore _store;
  final Future<bool> Function(String phone, String text) _send;
  final DateTime Function() _clock;

  static const _maxSendAttempts = 5;
  static const _lastHandledKey = 'sms_bot_last_handled';

  static Future<bool> _sendSms(String phone, String text) async =>
      // The bot's replies repeat (menus), so they are not checked against
      // today's sent SMS.
      await sendEvenInBackground(phone, text, checkIfSimilar: false) == 'Sent';

  Future<WhatsappBotEngine> _engine(WhatsappBotSettings settings) async =>
      WhatsappBotEngine(settings, await _store.menuOffers(settings), sms: true);

  /// Handles a customer's SMS if it is for the bot: a trigger, or an answer
  /// in their open session. Returns whether it was; other texts go on to
  /// BSAT's usual handling (rewards, buy for another, waiting payments).
  /// [receivedAt] (the SMS's date) keeps one SMS from being handled twice.
  Future<bool> handle(String address, String body, {int? receivedAt}) async {
    final settings = await WhatsappBotSettings.load(sms: true);
    if (!settings.enabled) return false;
    final phone = parseKenyanPhone(address);
    if (phone == null || body.trim().isEmpty) return false;
    final chatKey = BotSession.smsChatKey(phone);
    final latest = await _store.latestFor(chatKey);
    final now = _clock();
    final engine = await _engine(settings);
    if (!engine.wantsText(latest, body, now)) return false;

    if (receivedAt != null && await _seen(phone, body, receivedAt)) {
      return true;
    }

    if (engine.isTrigger(body)) {
      final midnight = DateTime(now.year, now.month, now.day);
      final started =
          await _store.startedSince(chatKey, midnight.millisecondsSinceEpoch);
      if (started >= settings.dailySessionLimit) {
        debugPrint('SMS BOT: $phone is past today\'s '
            '${settings.dailySessionLimit} sessions; trigger ignored');
        return true;
      }
    }

    await _store.apply(
        engine.onMessage(
          latest: latest,
          chatKey: chatKey,
          phone: phone,
          text: body,
          now: now,
        ),
        engine: engine);
    await deliver();
    return true;
  }

  /// Whether this SMS was handled already (the same SMS can reach BSAT
  /// twice); marks it handled.
  Future<bool> _seen(String phone, String body, int receivedAt) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final key = '$phone|$receivedAt|${body.trim()}';
    final last = prefs.getStringList(_lastHandledKey) ?? const [];
    if (last.contains(key)) return true;
    await prefs.setStringList(
        _lastHandledKey, [...last.skip(last.length >= 50 ? 1 : 0), key]);
    return false;
  }

  /// Run by the background service: ends sessions whose time is up, texts
  /// purchase results and sends replies still waiting.
  Future<void> tick({DateTime? now}) async {
    final settings = await WhatsappBotSettings.load(sms: true);
    if (!settings.enabled) return;
    final engine = await _engine(settings);
    await WhatsappBotService.instance.expire(engine, now: now);
    await WhatsappBotService.instance.watchPushes(engine, now: now);
    await WhatsappBotService.instance.watchResults(engine, now: now);
    await deliver(now: now);
  }

  /// Sends the SMS bot's queued replies, in order per customer. Each is
  /// claimed before it is sent, so two isolates never send it twice.
  Future<void> deliver({DateTime? now}) async {
    final d = await _store.db();
    final ms = (now ?? _clock()).millisecondsSinceEpoch;
    final rows = await d.query(WhatsappBotStore.outbox,
        where: 'sentAt IS NULL AND attempts < ? AND '
            'COALESCE(nextAttemptAt, 0) <= ? AND '
            '${WhatsappBotStore.channelWhere(true)}',
        whereArgs: [_maxSendAttempts, ms],
        orderBy: 'id');
    final blocked = <String>{};
    for (final row in rows) {
      final chatKey = row['chatKey'].toString();
      if (blocked.contains(chatKey)) continue;
      final claimed = await d.rawUpdate(
          'UPDATE ${WhatsappBotStore.outbox} SET sentAt = ?, via = ? '
          'WHERE id = ? AND sentAt IS NULL',
          [ms, 'sms', row['id']]);
      if (claimed != 1) {
        blocked.add(chatKey);
        continue;
      }
      final phone = chatKey.substring(BotSession.smsPrefix.length);
      var sent = false;
      try {
        sent = await _send(phone, row['text'].toString());
      } catch (e) {
        debugPrint('SMS BOT: reply to $phone not sent: $e');
      }
      if (sent) continue;
      blocked.add(chatKey);
      final attempts = (row['attempts'] as int? ?? 0) + 1;
      await d.update(
        WhatsappBotStore.outbox,
        {
          'sentAt': null,
          'via': null,
          'attempts': attempts,
          'nextAttemptAt': ms + attempts * 15000,
        },
        where: 'id = ?',
        whereArgs: [row['id']],
      );
    }
  }
}
