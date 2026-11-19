import 'dart:async';

import 'package:bsat/services/backend_service.dart';
import 'package:bsat/utils/logger.dart';
import 'package:flutter/foundation.dart';

/// What the AI read from an SMS the app's own patterns could not read.
class AiSmsReading {
  final bool isPaymentReceived;
  final int amount;
  final String transactionCode;
  final String phoneNumber;
  final String firstName;
  final String lastName;

  const AiSmsReading({
    required this.isPaymentReceived,
    required this.amount,
    required this.transactionCode,
    required this.phoneNumber,
    required this.firstName,
    required this.lastName,
  });
}

/// An error explained in plain words.
class AiErrorExplanation {
  final String summary;
  final List<String> steps;

  const AiErrorExplanation({required this.summary, required this.steps});
}

/// The AI features, through the BSAT backend (`/api/ai/...`). The Claude API
/// key lives on the server; this phone only sends its normal login token.
/// Every method returns null (or throws [AiException] for the screens that
/// show a message) instead of breaking the flow that called it.
class AiService {
  AiService({BackendService? backend}) : _backend = backend ?? BackendService();

  final BackendService _backend;

  static const Duration _smsTimeout = Duration(seconds: 15);
  static const Duration _uiTimeout = Duration(seconds: 45);
  static const int _maxLogChars = 12000;

  /// Reads an M-Pesa SMS. The amount is kept only when it is written in
  /// [sms], so a misread can never make the app buy the wrong offer.
  Future<AiSmsReading?> readSms(String sms) async {
    try {
      final response = await _backend
          .post('/api/ai/read-sms', body: {'sms': sms}).timeout(_smsTimeout);
      final data = response['data'];
      if (response['success'] != true || data is! Map) {
        debugPrint('AI SMS: not read (${response['message']})');
        return null;
      }
      final amount = int.tryParse(data['amount']?.toString() ?? '') ?? 0;
      final code = data['transactionCode']?.toString() ?? '';
      return AiSmsReading(
        isPaymentReceived: data['isPaymentReceived'] == true,
        amount: amountAppearsIn(sms, amount) ? amount : 0,
        transactionCode: code.isNotEmpty && sms.contains(code) ? code : '',
        phoneNumber: data['phoneNumber']?.toString() ?? '',
        firstName: data['firstName']?.toString() ?? '',
        lastName: data['lastName']?.toString() ?? '',
      );
    } catch (e) {
      debugPrint('AI SMS: failed: $e');
      return null;
    }
  }

  /// Explains an error the user saw, using the newest app log lines.
  Future<AiErrorExplanation> explainError(String title, String message) async {
    final response = await _backend.post('/api/ai/explain-error', body: {
      'title': title,
      'message': message,
      'logs': await _recentLogs(),
    }).timeout(_uiTimeout, onTimeout: () => {
          'success': false,
          'message': 'The AI took too long. Please try again.',
        });
    final data = response['data'];
    if (response['success'] != true || data is! Map) {
      throw AiException(
          response['message']?.toString() ?? 'Could not explain this error.');
    }
    return AiErrorExplanation(
      summary: data['summary']?.toString() ?? '',
      steps: [for (final s in (data['steps'] as List? ?? const [])) s.toString()],
    );
  }

  /// Three reply drafts for the reply trigger [condition] (a
  /// TransactionStatuses value), using the app's placeholders.
  Future<List<String>> draftReplies({
    required String condition,
    String instruction = '',
    String currentReply = '',
    String language = 'english',
  }) async {
    final response = await _backend.post('/api/ai/draft-replies', body: {
      'condition': condition,
      'instruction': instruction,
      'currentReply': currentReply,
      'language': language,
    }).timeout(_uiTimeout, onTimeout: () => {
          'success': false,
          'message': 'The AI took too long. Please try again.',
        });
    final data = response['data'];
    if (response['success'] != true || data is! Map) {
      throw AiException(
          response['message']?.toString() ?? 'Could not write replies.');
    }
    return [for (final r in (data['replies'] as List? ?? const [])) r.toString()];
  }

  Future<String> _recentLogs() async {
    try {
      final file = BsatLogger.logFile;
      if (file == null || !await file.exists()) return '';
      final content = await file.readAsString();
      return content.length > _maxLogChars
          ? content.substring(content.length - _maxLogChars)
          : content;
    } catch (_) {
      return '';
    }
  }
}

class AiException implements Exception {
  final String message;

  const AiException(this.message);

  @override
  String toString() => message;
}

/// True when [amount] is written in [sms] as 1500, 1,500 or 1500.00 (not as
/// part of a bigger number such as 11,500).
bool amountAppearsIn(String sms, int amount) {
  if (amount <= 0) return false;
  final digits = amount.toString();
  final withCommas = digits.replaceAllMapped(
    RegExp(r'\B(?=(\d{3})+(?!\d))'),
    (_) => ',',
  );
  return RegExp('(^|[^\\d,.])($digits|$withCommas)(\\.0{1,2})?(?![\\d,]*\\d)')
      .hasMatch(sms);
}
