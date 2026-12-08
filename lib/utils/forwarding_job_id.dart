import 'dart:math';

class ForwardingJobId {
  static String generate({String? mpesaCode}) {
    final timestamp = DateTime.now().millisecondsSinceEpoch;

    if (mpesaCode != null && mpesaCode.trim().isNotEmpty) {
      final cleanCode = mpesaCode.trim().replaceAll(
            RegExp(r'[^A-Za-z0-9]'),
            '',
          );

      return 'fwd_${cleanCode}_$timestamp';
    }

    final random = Random();
    final randomPart = List.generate(
      12,
      (_) => String.fromCharCode(
        random.nextInt(26) + 65,
      ),
    ).join();

    return 'fwd_${randomPart}_$timestamp';
  }
}

/// When Phone A created [forwardingJobId] (`fwd_<code>_<epoch ms>`), or null
/// for an id in any other form.
int? forwardingJobCreatedAt(String forwardingJobId) {
  final match = RegExp(r'^fwd_[A-Za-z0-9]*_(\d{13})$').firstMatch(
    forwardingJobId,
  );
  return match == null ? null : int.tryParse(match.group(1)!);
}
