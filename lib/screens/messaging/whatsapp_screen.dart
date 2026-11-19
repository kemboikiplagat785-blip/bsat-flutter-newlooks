import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:whatsapp_bot_flutter/whatsapp_bot_flutter.dart';

import 'package:bsat/services/shared_preferences_service.dart';

import 'whatsapp.dart';

class WhatsappScreen extends StatefulWidget {
  const WhatsappScreen({super.key});

  @override
  State<WhatsappScreen> createState() => _WhatsappScreenState();
}

class _WhatsappScreenState extends State<WhatsappScreen> {
  // Shared with the service so re-opening this screen shows the QR of the
  // connection attempt that is already running.
  ValueNotifier<Uint8List?> get qrImageNotifier => whatsappService.qrImage;

  bool whatsappConnected = false;
  bool connectionInProgress = false;
  bool sendingSample = false;
  bool gettingCode = false;

  /// What the spinner is waiting for. With a saved link there is no QR at
  /// all: WhatsApp loads the chats, which can take a minute.
  String _progressText(ConnectionEvent? event) {
    switch (event) {
      case ConnectionEvent.authenticated:
      case ConnectionEvent.connecting:
        return "WhatsApp is linked. Loading your chats…\n"
            "This can take a minute. No QR needed.";
      case ConnectionEvent.waitingForQrScan:
        return "Getting the QR code…";
      default:
        return "Opening WhatsApp…";
    }
  }

  bool get _linkedOrLoading {
    final s = whatsappService.status.value;
    return s == ConnectionEvent.authenticated ||
        s == ConnectionEvent.connecting ||
        s == ConnectionEvent.connected;
  }

  void _onStatus() {
    if (!mounted) return;
    setState(() {
      whatsappConnected = whatsappService.isConnected ||
          whatsappService.status.value == ConnectionEvent.connected;
      connectionInProgress = whatsappService.isConnecting;
    });
  }

  void startWhatsapp() async {
    if (whatsappService.isConnected) {
      setState(() {
        whatsappConnected = true;
        connectionInProgress = false;
      });
      return;
    }

    setState(() {
      connectionInProgress = true;
      whatsappConnected = false;
    });
    try {
      print("Initializing WhatsApp connection...");
      await whatsappService.initWhatsapp();
    } catch (e) {
      print("Error initializing WhatsApp: $e");
    }

    _onStatus();
  }

  /// "Link with phone number instead": asks for the number, then shows the
  /// code to type into WhatsApp.
  Future<void> _linkWithPhoneNumber() async {
    final saved = await SharedPreferencesService().getPhoneNumber();
    if (!mounted) return;
    final controller = TextEditingController(text: saved ?? '');
    final number = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Link with phone number'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Enter the number of the WhatsApp account that will '
                'send the replies.'),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              keyboardType: TextInputType.phone,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'WhatsApp number',
                hintText: '0712345678',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Get code'),
          ),
        ],
      ),
    );
    if (number == null || !mounted) return;
    if (WhatsappService.normalizeKenyanNumber(number) == null) {
      _snack('Enter the WhatsApp number, e.g. 0712345678.');
      return;
    }

    setState(() {
      gettingCode = true;
      connectionInProgress = true;
    });
    try {
      await whatsappService.requestLinkCode(number);
    } catch (e) {
      _snack(e.toString());
    }
    if (!mounted) return;
    setState(() => gettingCode = false);
    _onStatus();
  }

  Future<void> _backToQr() async {
    setState(() => connectionInProgress = true);
    await whatsappService.restartLinking();
    _onStatus();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  void initState() {
    super.initState();
    whatsappConnected = whatsappService.isConnected;
    whatsappService.status.addListener(_onStatus);
    startWhatsapp();
  }

  @override
  void dispose() {
    whatsappService.status.removeListener(_onStatus);
    super.dispose();
  }

  Widget _qrView(Uint8List value) {
    return Column(
      children: [
        const Text("Scan with WhatsApp",
            style: TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 20),
        Stack(
          alignment: Alignment.center,
          children: [
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
              ),
              padding: const EdgeInsets.all(16),
              child: Image.memory(value, width: 250, height: 250),
            ),
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(40),
              ),
              child: Image.asset("assets/icons/whatsapp.png",
                  width: 40, height: 40),
            ),
          ],
        ),
      ],
    );
  }

  Widget _codeView(String code) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Column(
        children: [
          const Text(
            "On the phone with WhatsApp:\n"
            "1. Tap the WhatsApp notification \"Enter code to link new device\", or\n"
            "    open WhatsApp > ⋮ > Linked devices > Link a device >\n"
            "    Link with phone number instead\n"
            "2. Enter this code:",
            style: TextStyle(fontSize: 15),
          ),
          const SizedBox(height: 16),
          SelectableText(
            code,
            style: const TextStyle(
              fontSize: 34,
              fontWeight: FontWeight.bold,
              letterSpacing: 4,
            ),
          ),
          TextButton.icon(
            icon: const Icon(Icons.copy, size: 18),
            label: const Text('Copy code'),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: code.replaceAll('-', '')));
              _snack('Code copied. Open WhatsApp and paste it.');
            },
          ),
          const SizedBox(height: 4),
          const Text('Waiting for WhatsApp…',
              style: TextStyle(color: Colors.grey)),
          TextButton(
            onPressed: _backToQr,
            child: const Text('Use the QR code instead'),
          ),
        ],
      ),
    );
  }

  /// The second way to link, shown under the QR (and while it loads).
  Widget _phoneNumberOption() {
    if (whatsappConnected || _linkedOrLoading) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        children: [
          const Text(
            "Can't scan? (e.g. WhatsApp is on this same phone)",
            style: TextStyle(fontSize: 12, color: Colors.grey),
          ),
          TextButton(
            onPressed: gettingCode ? null : _linkWithPhoneNumber,
            child: Text(gettingCode
                ? 'Getting the code…'
                : 'Link with phone number instead'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("Link WhatsApp Bot")),
      body: ValueListenableBuilder<String?>(
        valueListenable: whatsappService.linkCode,
        builder: (context, code, _) => SingleChildScrollView(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Column(
              children: [
                if (!whatsappConnected && code == null)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 24),
                    child: Text(
                      "To link your WhatsApp account, \n\n\t1. Open WhatsApp on your phone\n\t2. Go to Settings > Linked Devices > Link a Device\n\t3. Scan the QR code below",
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 16),
                    ),
                  ),
                Center(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (code != null && !whatsappConnected)
                        _codeView(code)
                      else
                        ValueListenableBuilder<Uint8List?>(
                          valueListenable: qrImageNotifier,
                          builder: (context, value, child) {
                            if (value != null) return _qrView(value);
                            return Column(
                              children: [
                                if (!whatsappConnected && connectionInProgress)
                                  const CircularProgressIndicator(),
                                const SizedBox(height: 10),
                                Text(
                                  whatsappConnected
                                      ? "WhatsApp connected"
                                      : connectionInProgress
                                          ? _progressText(
                                              whatsappService.status.value)
                                          : "Not connected",
                                  textAlign: TextAlign.center,
                                ),
                              ],
                            );
                          },
                        ),
                      if (code == null) _phoneNumberOption(),
                      const SizedBox(height: 12),
                      ElevatedButton(
                        onPressed: connectionInProgress ? null : startWhatsapp,
                        child: Text(
                          whatsappConnected
                              ? "Connected"
                              : (connectionInProgress
                                  ? "Connecting..."
                                  : "Reconnect WhatsApp"),
                        ),
                      ),
                      if (whatsappConnected)
                        ElevatedButton(
                          onPressed: () async {
                            if (whatsappConnected) {
                              await whatsappService.disconnect();
                              _onStatus();
                            }
                          },
                          child: const Text("Disconnect"),
                        ),
                      if (whatsappConnected)
                        ElevatedButton(
                          // One message per tap: disabled while it is sent.
                          // Goes to the linked account itself ("Message
                          // yourself"), never to someone else.
                          onPressed: sendingSample
                              ? null
                              : () async {
                                  setState(() => sendingSample = true);
                                  final me = await whatsappService.myNumber();
                                  final sent = me != null &&
                                      await whatsappService.sendMessage(
                                        me,
                                        "BSAT test message at ${DateTime.now()}",
                                      );
                                  if (!mounted) return;
                                  setState(() => sendingSample = false);
                                  _snack(sent
                                      ? 'Sample message sent to your own '
                                          'WhatsApp ("Message yourself").'
                                      : 'Sample message not sent. Is WhatsApp connected?');
                                },
                          child: Text(sendingSample
                              ? "Sending…"
                              : "Send sample message to myself"),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
