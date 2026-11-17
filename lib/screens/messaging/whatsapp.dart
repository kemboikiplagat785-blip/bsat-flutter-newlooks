import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:whatsapp_bot_flutter/whatsapp_bot_flutter.dart';
import 'package:whatsapp_bot_flutter_mobile/whatsapp_bot_flutter_mobile.dart';

final whatsappService = WhatsappService();

typedef QrCallback = dynamic Function(String qrString, Uint8List? imageBytes);
typedef ConnectionCallback = void Function(ConnectionEvent event);

class WhatsappService {
  WhatsappClient? whatsappClient;

  /// Latest QR image (null when none is showing / once connected).
  final ValueNotifier<Uint8List?> qrImage = ValueNotifier<Uint8List?>(null);

  /// Latest connection event reported by the plugin.
  final ValueNotifier<ConnectionEvent?> status =
      ValueNotifier<ConnectionEvent?>(null);

  bool get isConnected => whatsappClient?.isConnected ?? false;

  /// True while a connect attempt is running.
  bool get isConnecting => _connectFuture != null;

  // A single in-flight connection shared by every caller, so re-opening the
  // WhatsApp screen re-attaches to it instead of spinning up another headless
  // WebView (each of which re-downloads WhatsApp Web and wa-js).
  Future<void>? _connectFuture;
  QrCallback? _onQrCode;
  ConnectionCallback? _onConnectionEvent;

  // ---- wa-js caching -------------------------------------------------------
  //
  // The plugin otherwise downloads wppconnect-wa.js (several MB, via GitHub
  // release redirects) on *every* connect, before the QR can appear. We keep a
  // copy on disk, use it immediately, and refresh it in the background.

  static const _wppUrl =
      'https://github.com/wppconnect-team/wa-js/releases/latest/download/wppconnect-wa.js';
  static const _wppFileName = 'wppconnect-wa.js';
  static const _wppMaxAge = Duration(days: 3);

  Future<String>? _wppJsFuture;

  Future<File> _wppFile() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/$_wppFileName');
  }

  Future<String> _downloadWppJs(File file) async {
    final content = await http
        .read(Uri.parse(_wppUrl))
        .timeout(const Duration(seconds: 60));
    // Write atomically so a half-written file is never used.
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(file.path);
    return content;
  }

  Future<String> _loadWppJs() async {
    final file = await _wppFile();
    if (await file.exists()) {
      final content = await file.readAsString();
      if (content.isNotEmpty) {
        final age = DateTime.now().difference(await file.lastModified());
        if (age > _wppMaxAge) {
          // Stale: use it now, refresh for next time.
          unawaited(_downloadWppJs(file).then((_) {}, onError: (Object e) {
            print('wa-js background refresh failed: $e');
          }));
        }
        return content;
      }
    }
    return _downloadWppJs(file);
  }

  /// Returns the wa-js source, loading/downloading it at most once at a time.
  Future<String> _getWppJs() {
    return _wppJsFuture ??= _loadWppJs().catchError((Object e) {
      _wppJsFuture = null; // allow a retry next time
      throw e;
    });
  }

  /// Fetch wa-js ahead of time (e.g. when Edit Reply opens) so tapping the
  /// WhatsApp button doesn't have to wait for the download.
  void prewarm() {
    _getWppJs().then((_) {}, onError: (Object e) {
      print('wa-js prewarm failed: $e');
    });
  }

  // ---- connection ----------------------------------------------------------

  Future<bool> ensureConnected({
    QrCallback? onQrCode,
    ConnectionCallback? onConnectionEvent,
  }) async {
    if (isConnected) return true;
    await initWhatsapp(
      onQrCode: onQrCode,
      onConnectionEvent: onConnectionEvent,
    );
    return isConnected;
  }

  Future<void> initWhatsapp({
    QrCallback? onQrCode,
    ConnectionCallback? onConnectionEvent,
  }) {
    // The latest caller (the currently visible screen) receives updates.
    if (onQrCode != null) _onQrCode = onQrCode;
    if (onConnectionEvent != null) _onConnectionEvent = onConnectionEvent;

    if (isConnected) {
      print("Already connected to WhatsApp.");
      return Future.value();
    }

    final pending = _connectFuture;
    if (pending != null) {
      // Replay the QR that is already on screen in the existing attempt.
      final img = qrImage.value;
      if (img != null) _onQrCode?.call('', img);
      return pending;
    }

    return _connectFuture = _connect().whenComplete(() {
      _connectFuture = null;
    });
  }

  Future<void> _connect() async {
    // WhatsappBotUtils.enableLogs(true);
    _emit(ConnectionEvent.initializing);

    String? wppJs;
    try {
      wppJs = await _getWppJs();
    } catch (e) {
      // Fall back to letting the plugin download it itself.
      print("Could not load cached wa-js, plugin will download: $e");
    }

    try {
      whatsappClient = await WhatsappBotFlutterMobile.connect(
        // Keep the WebView cache + login between launches: WhatsApp Web loads
        // from cache and an already-linked device skips the QR entirely.
        saveSession: true,
        wppJsContent: wppJs,
        qrCodeWaitDurationSeconds: 120,
        onQrCode: (String qrString, Uint8List? imageBytes) {
          print("Scan this QR code in WhatsApp: $qrString");
          qrImage.value = imageBytes;
          return _onQrCode?.call(qrString, imageBytes) ?? imageBytes;
        },
        onConnectionEvent: _emit,
      );
    } catch (e) {
      qrImage.value = null;
      _emit(ConnectionEvent.disconnected);
      rethrow;
    }

    whatsappClient?.connectionEventStream.listen((event) {
      print("Connection Event: ${event.name}");
      if (event == ConnectionEvent.logout ||
          event == ConnectionEvent.disconnected) {
        _emit(event);
      }
    });
  }

  void _emit(ConnectionEvent event) {
    print("Connection Status: ${event.name}");
    if (event == ConnectionEvent.connected) qrImage.value = null;
    status.value = event;
    _onConnectionEvent?.call(event);
  }

  /// Disconnects and logs out (clears the saved session), so the next connect
  /// shows a fresh QR.
  Future<void> disconnect() async {
    final client = whatsappClient;
    whatsappClient = null;
    qrImage.value = null;
    await client?.disconnect(tryLogout: true);
    _emit(ConnectionEvent.disconnected);
  }

  Future<void> sendMessage(String number, String text) async {
    if (isConnected) {
      print("sending message to $number: $text");
      try {
        print(await whatsappClient!.profile.getMyStatus());
        // check if still connected before sending
        print(await whatsappClient!.isReadyToChat);
        print("sending message to $number: $text");
        await whatsappClient!.chat.sendTextMessage(
          phone: "$number@c.us", // Example: 254712345678@c.us
          message: text,
        );
        print("Message sent to $number");
      } catch (e) {
        print("Error sending message: $e");
      }
    } else {
      print("Client not connected. Please scan QR first.");
    }
  }
}
