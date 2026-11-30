import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:bsat/services/app_alerts/app_alert_settings.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:whatsapp_bot_flutter/whatsapp_bot_flutter.dart';
// ignore: implementation_imports
import 'package:whatsapp_bot_flutter_mobile/src/wpclient_mobile.dart';

final whatsappService = WhatsappService();

/// How a WhatsApp message went. [notOnWhatsapp]: WhatsApp's server says the
/// number has no WhatsApp account.
enum WhatsappSendResult { sent, notOnWhatsapp, failed }

typedef QrCallback = dynamic Function(String qrString, Uint8List? imageBytes);
typedef ConnectionCallback = void Function(ConnectionEvent event);

class WhatsappService {
  WhatsappClient? whatsappClient;

  /// Latest QR image (null when none is showing / once connected).
  final ValueNotifier<Uint8List?> qrImage = ValueNotifier<Uint8List?>(null);

  /// Latest connection event reported by the plugin.
  final ValueNotifier<ConnectionEvent?> status =
      ValueNotifier<ConnectionEvent?>(null);

  /// Code to type into WhatsApp (Linked devices → Link with phone number
  /// instead), for users who can't scan the QR. Null when none is showing.
  final ValueNotifier<String?> linkCode = ValueNotifier<String?>(null);

  bool get isConnected => whatsappClient?.isConnected ?? false;

  /// True while a connect attempt is running.
  bool get isConnecting => _connectFuture != null;

  // The WhatsApp Web page of the running connect attempt (null when none).
  InAppWebViewController? _controller;
  // The page is showing WhatsApp's login screen (QR / phone number).
  bool _onLoginPage = false;
  // Linking with a code instead of the QR: don't read (or show) the QR.
  bool _codeMode = false;
  // A code was just issued: give the user time to type it in.
  bool _extendDeadline = false;
  // Stop the running attempt (e.g. to go back to the QR).
  bool _restart = false;
  Future<void>? _injecting;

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
      _controller = page.controller;
      await _waitForLogin(page.client, page.controller, wppJs, log);
      whatsappClient = WhatsappClient(wpClient: page.client);
      log('connected');
      _emit(ConnectionEvent.connected);
    } catch (e) {
      log('connect failed: $e');
      qrImage.value = null;
      linkCode.value = null;
      _controller = null;
      await webView?.dispose();
      _emit(ConnectionEvent.disconnected);
      rethrow;
    } finally {
      _onLoginPage = false;
      _codeMode = false;
      _extendDeadline = false;
    }
    linkCode.value = null;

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
    // Debug builds: the hidden page can be inspected in chrome://inspect.
    if (kDebugMode && Platform.isAndroid) {
      await InAppWebViewController.setWebContentsDebuggingEnabled(true);
    }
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
    var deadline = DateTime.now().add(const Duration(seconds: 120));
    String? lastQr;
    String? lastMode;
    var syncWaitUntil = DateTime.now();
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

    var nextHeartbeat = DateTime.now();
    DateTime? unknownSince;
    while (DateTime.now().isBefore(deadline)) {
      if (_restart) throw 'restarted';
      if (_extendDeadline) {
        // A link code was just issued: typing it in takes a while.
        _extendDeadline = false;
        deadline = DateTime.now().add(const Duration(seconds: 180));
      }
      // What the page is doing, every 10 s.
      if (DateTime.now().isAfter(nextHeartbeat)) {
        nextHeartbeat = DateTime.now().add(const Duration(seconds: 10));
        final beat = await js(_heartbeatJs);
        log('waiting: $beat');
      }
      if (await bounded('isLoading', controller.isLoading()) != true) {
        // Which screen is WhatsApp Web on? Decided from the page itself:
        // WhatsApp Web no longer moves to /login/ for the login screen (it
        // stays on /), so the URL can't tell a linked page from the QR.
        Map<String, dynamic> page = const {};
        try {
          page = Map<String, dynamic>.from(
              jsonDecode((await js(_pageStateJs)).toString()));
        } catch (_) {}
        final onLogin = page['login'] == true;
        final onChats = page['chats'] == true || page['syncing'] == true;

        if (onLogin) {
          _onLoginPage = true;
          unknownSince = null;
          if (authenticated) {
            // WhatsApp dropped the link (e.g. the first chat download
            // failed): show a new QR right away.
            log('WhatsApp logged this device out; waiting for a new scan');
            authenticated = false;
            lastQr = null;
            qrImage.value = null;
            linkCode.value = null;
            _codeMode = false;
            deadline = DateTime.now().add(const Duration(seconds: 120));
          }
          // 1. The QR, unless the user is linking with a code instead.
          if (!_codeMode) {
            final qr = await _readQr(js);
            if (qr != null && qr.code != lastQr) {
              lastQr = qr.code;
              if (qrImage.value == null) {
                log('QR shown');
                _emit(ConnectionEvent.waitingForQrScan);
              } else {
                log('QR refreshed');
              }
              qrImage.value = qr.image;
              _onQrCode?.call(qr.code, qr.image);
            }
          }
          await Future.delayed(const Duration(milliseconds: 500));
          continue;
        }
        _onLoginPage = false;

        if (!authenticated && !onChats) {
          // Neither the login screen nor the chats: WhatsApp Web is still
          // starting. If that lasts, the chat screen may just look different
          // from what we check for: carry on as linked.
          unknownSince ??= DateTime.now();
          if (DateTime.now().difference(unknownSince) <
              const Duration(seconds: 20)) {
            await Future.delayed(const Duration(milliseconds: 500));
            continue;
          }
          log('page not recognised for 20 s; assuming linked');
        }

        // Linked. The first time, WhatsApp now downloads the chats from the
        // phone ("Loading your chats").
        if (!authenticated) {
          authenticated = true;
          log('linked');
          qrImage.value = null;
          linkCode.value = null;
          _emit(ConnectionEvent.authenticated);
          _emit(ConnectionEvent.connecting);
          syncWaitUntil = DateTime.now().add(const Duration(seconds: 150));
          deadline = DateTime.now().add(const Duration(seconds: 210));
        }

        // 2. wa-js once per page load (a new page clears the marker), but
        //    not while WhatsApp is still downloading the chats: wa-js keeps
        //    the page busy for ~15 s while it starts, the download stalls,
        //    and WhatsApp then logs the device out.
        if (await js('window.__bsatWpp === true') == false) {
          if (page['chats'] != true &&
              DateTime.now().isBefore(syncWaitUntil)) {
            await Future.delayed(const Duration(seconds: 1));
            continue;
          }
          log('chat list ${page['chats'] == true ? 'shown' : 'not seen'}; '
              'injecting wa-js into ${await controller.getUrl()}');
          configured = false;
          await _injectWpp(controller, wppJs, log);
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
              // The first sync after linking can be slow on a cheap phone:
              // give it its own time instead of what is left of the QR's.
              deadline = DateTime.now().add(const Duration(seconds: 90));
            }
            // WPP.conn.isMainReady() alone never turns true here: wa-js sets
            // it only when it sees WhatsApp switch to the chat screen, and
            // wa-js is injected after that switch has already happened. Read
            // WhatsApp's own state as well.
            final raw = await js(_mainReadyJs);
            Map<String, dynamic> state = const {};
            try {
              state = Map<String, dynamic>.from(jsonDecode(raw.toString()));
            } catch (_) {}
            final mode = state['mode']?.toString();
            if (mode != lastMode) {
              lastMode = mode;
              log('WhatsApp state: $mode '
                  '(mainReady=${state['mainReady']}, '
                  'mainLoaded=${state['mainLoaded']})');
            }
            if (state['ready'] == true) return;
          }
        }
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
    throw authenticated
        ? 'Linked, but WhatsApp chats did not load in time'
        : 'QR was not scanned in time';
  }

  /// WhatsApp Web's chat screen is up: wa-js's own flag, WhatsApp's
  /// `Cmd.isMainLoaded`, or the stream already in MAIN mode. Returns JSON.
  static const _mainReadyJs = '''
(function () {
  try {
    var c = WPP.conn;
    var mode = (c.getStreamData() || {}).mode || null;
    var mainReady = c.isMainReady() === true;
    var mainLoaded = c.isMainLoaded() === true;
    return JSON.stringify({
      ready: mainReady || mainLoaded || mode === 'MAIN',
      mode: mode, mainReady: mainReady, mainLoaded: mainLoaded
    });
  } catch (e) {
    return JSON.stringify({ ready: false, mode: 'error: ' + e });
  }
})()''';

  /// Without wa-js: which screen WhatsApp Web shows. `login`: the QR / phone
  /// number screen; `syncing`: downloading the chats after linking; `chats`:
  /// the chat list. Returns JSON.
  static const _pageStateJs = '''
(function () {
  var t = (document.body && document.body.innerText) || '';
  var chats = !!document.querySelector('#pane-side, [aria-label="Chat list"]');
  var qr = !!document.querySelector('[data-ref] canvas, canvas[aria-label*="QR" i], canvas[aria-label*="scan" i]');
  var loginText = /Scan to log in|Steps to log in|Link with phone number|Log in with phone number|Enter phone number|Enter code on (your )?phone|Use WhatsApp on your computer/i.test(t);
  return JSON.stringify({
    login: !chats && (qr || loginText),
    syncing: /Loading your chats|messages are downloading/i.test(t),
    chats: chats
  });
})()''';

  /// The QR on the login screen as `{ref, img}` JSON (null when not drawn
  /// yet). `ref` changes whenever WhatsApp draws a new QR.
  static const _qrJs = '''
(function () {
  var c = document.querySelector('[data-ref] canvas') ||
          document.querySelector('canvas[aria-label*="QR" i], canvas[aria-label*="scan" i]') ||
          document.querySelector('canvas');
  if (!c || c.width < 100 || c.height < 100) return null;
  var img = c.toDataURL();
  var holder = c.closest('[data-ref]');
  var ref = holder && holder.getAttribute('data-ref');
  if (!ref) {
    var h = 0;
    for (var i = 0; i < img.length; i++) h = (h * 31 + img.charCodeAt(i)) | 0;
    ref = 'img:' + h;
  }
  return JSON.stringify({ ref: ref, img: img });
})()''';

  Future<({String code, Uint8List image})?> _readQr(
      Future<dynamic> Function(String) js) async {
    try {
      final raw = await js(_qrJs);
      if (raw == null) return null;
      final qr = Map<String, dynamic>.from(jsonDecode(raw.toString()));
      final ref = qr['ref']?.toString();
      final img = qr['img']?.toString();
      if (ref == null || img == null) return null;
      return (code: ref, image: base64Decode(img.split(',').last));
    } catch (_) {
      return null;
    }
  }

  /// Injects wa-js into the current page once (callers share one injection).
  Future<void> _injectWpp(InAppWebViewController controller, String wppJs,
      void Function(String) log) {
    return _injecting ??= () async {
      try {
        final marked = await controller
            .evaluateJavascript(source: 'window.__bsatWpp === true')
            .timeout(const Duration(seconds: 5));
        if (marked == true) return;
        await controller
            .evaluateJavascript(source: 'window.__bsatWpp = true;')
            .timeout(const Duration(seconds: 5));
        // The script's last statement evaluates to the whole WPP object,
        // which the WebView then tries to serialise as the result and never
        // returns (this is what hung the plugin). Return `true` instead, and
        // never wait on it for long.
        await controller
            .evaluateJavascript(source: '$wppJs\n;true;')
            .timeout(const Duration(seconds: 15));
        log('wa-js injected');
      } on TimeoutException {
        log('wa-js injection timed out');
      } catch (e) {
        log('wa-js injection failed: $e');
      } finally {
        _injecting = null;
      }
    }();
  }

  /// Second way to link, for when the QR can't be scanned (e.g. it is on the
  /// same phone as WhatsApp): returns a code (like `ABCD-EFGH`) to type in
  /// WhatsApp under Linked devices → Link a device → Link with phone number
  /// instead. WhatsApp also shows a notification on that phone to enter it.
  ///
  /// [phone] is the WhatsApp number to link (07…, 01…, 254… or +254…).
  /// Throws a message fit to show the user if no code could be made.
  Future<String> requestLinkCode(String phone) async {
    final number = normalizeKenyanNumber(phone);
    if (number == null) throw 'Enter the WhatsApp number, e.g. 0712345678.';
    if (isConnected) throw 'WhatsApp is already linked.';

    if (_connectFuture == null) {
      unawaited(initWhatsapp().then((_) {}, onError: (Object e) {}));
    }
    // Wait for WhatsApp Web's login screen.
    final pageBy = DateTime.now().add(const Duration(seconds: 90));
    while (!_onLoginPage || _controller == null) {
      if (isConnected) throw 'WhatsApp is already linked.';
      if (DateTime.now().isAfter(pageBy)) {
        throw 'WhatsApp Web did not open. Check the internet and try again.';
      }
      await Future.delayed(const Duration(milliseconds: 500));
    }
    final controller = _controller!;
    final wasCodeMode = _codeMode;
    _codeMode = true;
    try {
      void log(String m) => print('[WA code] $m');
      await _injectWpp(controller, await _getWppJs(), log);
      final readyBy = DateTime.now().add(const Duration(seconds: 45));
      while (await controller
              .evaluateJavascript(
                  source: "typeof window.WPP !== 'undefined' && "
                      "window.WPP.isReady === true")
              .timeout(const Duration(seconds: 5),
                  onTimeout: () => false) !=
          true) {
        if (DateTime.now().isAfter(readyBy)) {
          throw 'WhatsApp Web is taking too long to start. Try again.';
        }
        await Future.delayed(const Duration(milliseconds: 500));
      }
      final result = await controller
          .callAsyncJavaScript(
            functionBody:
                'return await WPP.conn.genLinkDeviceCodeForPhoneNumber(phone, true);',
            arguments: {'phone': number},
          )
          .timeout(const Duration(seconds: 40));
      final code = result?.value?.toString();
      if (result?.error != null || code == null || code.isEmpty) {
        log('no code: ${result?.error}');
        throw 'WhatsApp did not give a code. Check the number and try again.';
      }
      log('code issued for $number');
      final pretty = code.length == 8
          ? '${code.substring(0, 4)}-${code.substring(4)}'
          : code;
      qrImage.value = null;
      linkCode.value = pretty;
      _extendDeadline = true;
      return pretty;
    } on TimeoutException {
      _codeMode = wasCodeMode;
      throw 'WhatsApp did not answer in time. Try again.';
    } catch (e) {
      _codeMode = wasCodeMode;
      rethrow;
    }
  }

  /// Starts linking again from a fresh WhatsApp Web page (new QR). Used to go
  /// back to the QR after asking for a code.
  Future<void> restartLinking() async {
    final pending = _connectFuture;
    if (pending != null) {
      _restart = true;
      try {
        await pending;
      } catch (_) {}
      _restart = false;
    }
    linkCode.value = null;
    qrImage.value = null;
    if (!isConnected) {
      unawaited(initWhatsapp().then((_) {}, onError: (Object e) {}));
    }
  }

  /// The linked WhatsApp account's own number (254…), or null.
  Future<String?> myNumber() async {
    if (!isConnected) return null;
    try {
      final n = await _controller
          ?.evaluateJavascript(
              source: '(function(){try{return WPP.conn.getMyUserId().user;}'
                  'catch(e){return null;}})()')
          .timeout(const Duration(seconds: 5));
      return n?.toString();
    } catch (_) {
      return null;
    }
  }

  /// 07…, 01…, 7…, 254… or +254… → 254XXXXXXXXX; null if not a number like
  /// that.
  static String? normalizeKenyanNumber(String input) {
    var d = input.replaceAll(RegExp(r'[^0-9]'), '');
    if (d.startsWith('254')) d = d.substring(3);
    if (d.startsWith('0')) d = d.substring(1);
    if (d.length != 9 || !(d.startsWith('7') || d.startsWith('1'))) {
      return null;
    }
    return '254$d';
  }

  /// Diagnostics while waiting for the chat screen (JSON).
  static const _heartbeatJs = '''
(function () {
  var out = { url: location.pathname, marker: window.__bsatWpp === true,
              wpp: typeof window.WPP, wppReady: !!(window.WPP && WPP.isReady),
              hidden: document.hidden,
              canvas: document.querySelectorAll('canvas').length,
              dataRef: !!document.querySelector('[data-ref]') };
  try { out.mode = WPP.conn.getStreamData().mode; } catch (e) { out.mode = 'n/a'; }
  try { out.text = (document.body.innerText || '').replace(/\\s+/g, ' ').slice(0, 160); } catch (e) {}
  return JSON.stringify(out);
})()''';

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

  /// Sends [text] to [number] (254XXXXXXXXX). True once WhatsApp accepted it.
  Future<bool> sendMessage(String number, String text) async =>
      await sendMessageResult(number, text) == WhatsappSendResult.sent;

  /// Sends [text] to [number] (254XXXXXXXXX) and says how it went. With
  /// [imagePath] (a JPEG), sends that picture with [text] as its caption.
  Future<WhatsappSendResult> sendMessageResult(String number, String text,
      {String? imagePath}) async {
    final client = whatsappClient;
    if (client == null || !isConnected) {
      print("WhatsApp not connected: message to $number not sent");
      return WhatsappSendResult.failed;
    }
    try {
      // Look the number up on WhatsApp's server first. Numbers WhatsApp Web
      // has not seen before have no LID (WhatsApp's newer user id) in its
      // cache, and sending to them fails with "No LID for user". The lookup
      // fills that in, and also tells us if the number has no WhatsApp.
      String? image;
      if (imagePath != null) {
        final bytes = await File(imagePath).readAsBytes();
        image = 'data:image/jpeg;base64,${base64Encode(bytes)}';
      }
      final raw = await client.wpClient
          .evaluateJs(_sendJs('$number@c.us', text, image: image),
              methodName: 'sendReply')
          .timeout(Duration(seconds: image == null ? 40 : 200));
      Map<String, dynamic> info = const {};
      try {
        info = Map<String, dynamic>.from(jsonDecode(raw.toString()));
      } catch (_) {}
      print("WhatsApp send to $number: $raw");
      return switch (info['result']) {
        'sent' => WhatsappSendResult.sent,
        'not_on_whatsapp' => WhatsappSendResult.notOnWhatsapp,
        _ => WhatsappSendResult.failed,
      };
    } catch (e) {
      print("WhatsApp message to $number failed: $e");
      return WhatsappSendResult.failed;
    }
  }

  /// Sends [text] to [chatId] (`254…@c.us`) and returns JSON describing what
  /// happened (`result`: sent / not_on_whatsapp / failed, plus the steps).
  ///
  /// WhatsApp Web only messages a number once it knows its LID (WhatsApp's
  /// newer user id); otherwise it fails with "No LID for user". wa-js's own
  /// `contact.queryExists` answers from the local contact store for saved
  /// contacts and never fetches the LID, so ask WhatsApp's server directly.
  static String _sendJs(String chatId, String text, {String? image}) => '''
(async function () {
  var W = WPP.whatsapp;
  var info = { steps: [] };
  var wid = W.WidFactory.createWid(${jsonEncode(chatId)});
  function currentLid() {
    try {
      return (W.ApiContact && W.ApiContact.getCurrentLid(wid)) ||
             (W.lidPnCache && W.lidPnCache.getCurrentLid(wid)) || null;
    } catch (e) { return null; }
  }
  var lid = currentLid();
  info.steps.push(lid ? 'lid cached' : 'no cached lid');
  if (!lid) {
    try {
      var found = await Promise.race([
        W.functions.queryWidExists(wid),
        new Promise(function (_, reject) {
          setTimeout(function () { reject('timed out after 15 s'); }, 15000);
        })
      ]);
      if (!found) {
        info.result = 'not_on_whatsapp';
        return JSON.stringify(info);
      }
      lid = currentLid() || found.lid || null;
      info.steps.push(lid ? 'lid from server' : 'server: no lid');
    } catch (e) {
      info.steps.push('server lookup error: ' + e);
    }
  }
  try {
    var image = ${jsonEncode(image)};
    if (image) {
      // A picture is uploaded before it is sent, and the upload can fail
      // quietly: it counts as sent only with WhatsApp's tick, below. (Waiting
      // for WhatsApp Web's "main loaded" did not help: in BSAT's WebView it
      // never says so, and every picture waited a minute.)
      function sleep(ms) { return new Promise(function (r) { setTimeout(r, ms); }); }
      var sent = await WPP.chat.sendFileMessage(lid || wid, image,
          { type: 'image', caption: ${jsonEncode(text)}, createChat: true,
            waitForAck: true });
      info.id = sent && sent.id ? String(sent.id) : null;
      try {
        var outcome = await Promise.race([
          sent && sent.sendMsgResult,
          sleep(45000).then(function () { return 'no result after 45 s'; })
        ]);
        info.sendResult = String(outcome && outcome.messageSendResult || outcome);
      } catch (e) {
        info.sendResult = 'error: ' + e;
      }
      // Counted as sent only once WhatsApp's server has it (one tick).
      // ack: -1 error, 0 still on this phone (clock), 1 server, 2+ delivered.
      var ack = sent && typeof sent.ack === 'number' ? sent.ack : 0;
      for (var a = 0; a < 30 && ack === 0 && info.id; a++) {
        await sleep(1000);
        try {
          var msg = await WPP.chat.getMessageById(info.id);
          if (msg && typeof msg.ack === 'number') ack = msg.ack;
        } catch (e) {}
      }
      info.ack = ack;
      info.to = String(lid || wid);
      if (ack >= 1) {
        info.result = 'sent';
      } else {
        info.result = 'failed';
        info.error = ack < 0
            ? 'WhatsApp rejected the picture'
            : 'the picture never reached WhatsApp (still uploading)';
      }
      return JSON.stringify(info);
    }
    await WPP.chat.sendTextMessage(lid || wid, ${jsonEncode(text)},
        { createChat: true });
    info.result = 'sent';
    info.to = String(lid || wid);
  } catch (e) {
    info.result = 'failed';
    info.error = String(e && e.message || e);
  }
  return JSON.stringify(info);
})()''';

  /// For customer replies: connects with the saved WhatsApp session first if
  /// needed (no QR can be scanned here), then sends.
  /// [WhatsappSendResult.notOnWhatsapp] only when WhatsApp's server says the
  /// number has no account; any other problem is [WhatsappSendResult.failed].
  ///
  /// WhatsApp Web runs in one place only: the app's main isolate (see
  /// [registerAsOwner]). Replies from other isolates (the background service
  /// retrying purchases) are handed to it. A second WhatsApp Web session for
  /// the same account would take over the first ("open in another window")
  /// and both would stop sending.
  Future<WhatsappSendResult> sendReply(String number, String text,
      {String? imagePath}) async {
    if (_isOwner) return _sendReplyHere(number, text, imagePath: imagePath);

    final owner = IsolateNameServer.lookupPortByName(_ownerPortName);
    if (owner == null) {
      print("WhatsApp reply to $number not sent: BSAT's WhatsApp is not running");
      return WhatsappSendResult.failed;
    }
    final answer = ReceivePort();
    try {
      owner.send([number, text, answer.sendPort, imagePath]);
      // A picture may wait for WhatsApp Web to load, upload, then its tick.
      final name = await answer.first.timeout(
          Duration(seconds: imagePath == null ? 150 : 330));
      return WhatsappSendResult.values.firstWhere((r) => r.name == name,
          orElse: () => WhatsappSendResult.failed);
    } catch (e) {
      print("WhatsApp reply to $number: no answer from BSAT's WhatsApp ($e)");
      return WhatsappSendResult.failed;
    } finally {
      answer.close();
    }
  }

  Future<WhatsappSendResult> _sendReplyHere(String number, String text,
      {String? imagePath}) async {
    if (!isConnected) {
      try {
        // Reconnecting with the saved session takes about a minute.
        await ensureConnected().timeout(const Duration(seconds: 120));
      } catch (e) {
        print("WhatsApp reply: could not connect ($e)");
      }
    }
    if (!isConnected || qrImage.value != null || linkCode.value != null) {
      return WhatsappSendResult.failed;
    }
    return sendMessageResult(number, text, imagePath: imagePath);
  }

  static const _ownerPortName = 'bsat_whatsapp_owner';
  bool _isOwner = false;
  // Held for the app's lifetime: the port must stay open to serve replies.
  // ignore: unused_field
  ReceivePort? _ownerPort;

  /// Call once from the app's main isolate (main.dart): WhatsApp Web runs
  /// here, and other isolates send their replies through it.
  void registerAsOwner() {
    if (_isOwner) return;
    _isOwner = true;
    final port = ReceivePort();
    _ownerPort = port;
    IsolateNameServer.removePortNameMapping(_ownerPortName);
    IsolateNameServer.registerPortWithName(port.sendPort, _ownerPortName);
    port.listen((message) async {
      if (message is! List || message.length < 3) return;
      final reply = message[2];
      if (reply is! SendPort) return;
      final imagePath = message.length > 3 ? message[3] as String? : null;
      var result = WhatsappSendResult.failed;
      try {
        result = await _sendReplyHere(
            message[0] as String, message[1] as String,
            imagePath: imagePath);
      } catch (e) {
        print("WhatsApp reply for another isolate failed: $e");
      }
      reply.send(result.name);
    });
    // Connect with the saved session right away if any reply uses WhatsApp,
    // so the first reply doesn't wait a minute for WhatsApp Web to load.
    Future.delayed(const Duration(seconds: 5), () async {
      try {
        final n = await SQLiteService().getCount('replies',
            appendQuery: 'WHERE dialSim = ?', args: [kReplyViaWhatsapp]);
        final prefs = await SharedPreferences.getInstance();
        final alerts = AppAlertSettings.decode(
            prefs.getString(AppAlertSettings.prefsKey));
        final adminUsesWhatsapp =
            alerts.smsEnabled && alerts.usesWhatsapp && alerts.hasAdminPhone;
        if ((n > 0 || adminUsesWhatsapp) && !isConnected) {
          print("WhatsApp: $n replies use WhatsApp"
              "${adminUsesWhatsapp ? ', admin alerts too' : ''}; connecting");
          await ensureConnected();
        }
      } catch (e) {
        print("WhatsApp: start-up connect failed: $e");
      }
    });
  }
}
