import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:whatsapp_bot_flutter/whatsapp_bot_flutter.dart';
// ignore: implementation_imports
import 'package:whatsapp_bot_flutter_mobile/src/wpclient_mobile.dart';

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

    // Assign before _connect() runs: its first status event fires
    // synchronously and listeners read [isConnecting].
    final completer = Completer<void>();
    _connectFuture = completer.future;
    completer.complete(_connect());
    return _connectFuture = completer.future.whenComplete(() {
      _connectFuture = null;
    });
  }

  Future<void> _connect() async {
    final sw = Stopwatch()..start();
    void log(String m) => print('[WA +${sw.elapsedMilliseconds}ms] $m');

    _emit(ConnectionEvent.initializing);

    final String wppJs;
    try {
      wppJs = await _getWppJs();
    } catch (e) {
      log('Could not load wa-js: $e');
      _emit(ConnectionEvent.disconnected);
      rethrow;
    }
    log('wa-js ready (${wppJs.length} chars)');

    HeadlessInAppWebView? webView;
    try {
      final page = await _openWhatsappWeb(log);
      webView = page.webView;
      await _waitForLogin(page.client, page.controller, wppJs, log);
      whatsappClient = WhatsappClient(wpClient: page.client);
      log('connected');
      _emit(ConnectionEvent.connected);
    } catch (e) {
      log('connect failed: $e');
      qrImage.value = null;
      await webView?.dispose();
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

  /// Starts a hidden WebView on WhatsApp Web and waits until the page has
  /// loaded.
  ///
  /// Replaces `WhatsappBotFlutterMobile.connect`'s page loading, which waits
  /// forever for an `onLoadStop` that never arrives now that WhatsApp Web
  /// redirects to `/login/`, so the QR never appeared.
  Future<
      ({
        HeadlessInAppWebView webView,
        InAppWebViewController controller,
        WpClientMobile client,
      })> _openWhatsappWeb(void Function(String) log) async {
    final loaded = Completer<InAppWebViewController>();
    void done(InAppWebViewController c) {
      if (!loaded.isCompleted) loaded.complete(c);
    }

    final webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri(WhatsAppMetadata.whatsAppURL)),
      initialSettings: InAppWebViewSettings(
        preferredContentMode: UserPreferredContentMode.DESKTOP,
        userAgent: WhatsAppMetadata.userAgent,
        javaScriptEnabled: true,
        // Keep cache + login between launches: WhatsApp Web loads from cache
        // and an already-linked device skips the QR.
        incognito: false,
        clearCache: false,
        cacheEnabled: true,
      ),
      onConsoleMessage: (controller, message) =>
          WhatsappLogger.log('ConsoleLog: ${message.message}'),
      onLoadStop: (controller, url) => done(controller),
      onProgressChanged: (controller, progress) {
        if (progress >= 100) done(controller);
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame != false && !loaded.isCompleted) {
          loaded.completeError(error.description);
        }
      },
      onJsConfirm: (controller, request) async =>
          JsConfirmResponse(action: JsConfirmResponseAction.CONFIRM),
      onJsAlert: (controller, request) async =>
          JsAlertResponse(action: JsAlertResponseAction.CONFIRM),
      onJsPrompt: (controller, request) async =>
          JsPromptResponse(action: JsPromptResponseAction.CONFIRM),
    );

    try {
      await webView.run();
      InAppWebViewController controller;
      try {
        controller = await loaded.future.timeout(const Duration(seconds: 20));
      } on TimeoutException {
        // Still loading after 20 s: carry on, the login loop re-checks.
        final c = webView.webViewController;
        if (c == null) throw 'WhatsApp Web did not load';
        controller = c;
      }
      log('page loaded: ${await controller.getUrl()}');
      return (
        webView: webView,
        controller: controller,
        client: WpClientMobile(
          controller: controller,
          headlessInAppWebView: webView,
        ),
      );
    } catch (e) {
      await webView.dispose();
      rethrow;
    }
  }

  /// Shows the QR as soon as the page draws it, injects wa-js into each page
  /// load (the login page, and the chat page after the scan), and returns
  /// once WhatsApp Web is linked and the chat screen is ready.
  Future<void> _waitForLogin(
    WpClientMobile wpClient,
    InAppWebViewController controller,
    String wppJs,
    void Function(String) log,
  ) async {
    final auth = WppAuth(wpClient);
    final deadline = DateTime.now().add(const Duration(seconds: 120));
    String? lastQr;
    bool configured = false;
    bool authenticated = false;

    // Every page call is bounded: a call that never returns must not stall
    // the whole connection.
    Future<T?> bounded<T>(String what, Future<T> call,
        [Duration limit = const Duration(seconds: 5)]) async {
      try {
        return await call.timeout(limit);
      } on TimeoutException {
        log('$what timed out');
      } catch (e) {
        log('$what failed: $e');
      }
      return null;
    }

    Future<dynamic> js(String source) => bounded(
        source.length > 60 ? '${source.substring(0, 60)}…' : source,
        controller.evaluateJavascript(source: source));

    while (DateTime.now().isBefore(deadline)) {
      if (await bounded('isLoading', controller.isLoading()) != true) {
        // 1. QR first: it is on the page long before wa-js is ready.
        final qr = await bounded('getQrCode', wpClient.getQrCode());
        final code = qr?.urlCode;
        final image = qr?.base64Image;
        if (code != null && image != null && code != lastQr) {
          Uint8List? bytes;
          try {
            bytes = base64Decode(image.split(',').last);
          } catch (_) {}
          if (bytes != null) {
            lastQr = code;
            if (qrImage.value == null) {
              log('QR shown');
              _emit(ConnectionEvent.waitingForQrScan);
            } else {
              log('QR refreshed');
            }
            qrImage.value = bytes;
            _onQrCode?.call(code, bytes);
          }
        }

        // 2. wa-js once per page load (a new page clears the marker), but
        //    never on WhatsApp Web's /login/ page: wa-js freezes that page,
        //    so the QR could no longer be read. It is only needed on the
        //    chat page, which loads after the QR is scanned.
        //    (null = the check timed out: don't inject again blindly.)
        final path =
            (await bounded('getUrl', controller.getUrl()))?.path ?? '';
        if (path.startsWith('/login')) {
          await Future.delayed(const Duration(milliseconds: 500));
          continue;
        }
        if (await js('window.__bsatWpp === true') == false) {
          log('injecting wa-js into ${await controller.getUrl()}');
          configured = false;
          await js('window.__bsatWpp = true;');
          // The script's last statement evaluates to the whole WPP object,
          // which the WebView then tries to serialise as the result and
          // never returns (this is what hung the plugin). Return `true`
          // instead, and never wait on it for long.
          await bounded(
              'wa-js injection',
              controller.evaluateJavascript(source: '$wppJs\n;true;'),
              const Duration(seconds: 15));
          log('wa-js injected');
        }

        // 3. Once wa-js is ready, check the login.
        final ready = await js(
            "typeof window.WPP !== 'undefined' && window.WPP.isReady === true");
        if (ready == true) {
          if (!configured) {
            configured = true;
            log('wa-js ready');
            await js('WPP.chat.defaultSendMessageOptions.createChat = true;');
            await js('WPP.conn.setKeepAlive(true);');
            await js("WPP.config.poweredBy = 'Whatsapp-Bot-Flutter';");
          }
          if (await bounded('isAuthenticated', auth.isAuthenticated()) ==
              true) {
            if (!authenticated) {
              authenticated = true;
              log('authenticated');
              qrImage.value = null;
              _emit(ConnectionEvent.authenticated);
              _emit(ConnectionEvent.connecting);
            }
            if (await bounded('isMainReady', auth.isMainReady()) == true) {
              return;
            }
          }
        }
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
    throw authenticated
        ? 'Linked, but WhatsApp chats did not load in time'
        : 'QR was not scanned in time';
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
