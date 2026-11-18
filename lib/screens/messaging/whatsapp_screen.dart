import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:whatsapp_bot_flutter/whatsapp_bot_flutter.dart';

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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text("Link WhatsApp Bot")),
      body: Column(
        // crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // procedure to scan code and connect to whatsapp
          const Spacer(),
          if (!whatsappConnected)
            Text(
              "To link your WhatsApp account, \n\n\t1. Open WhatsApp on your phone\n\t2. Go to Settings > Linked Devices > Link a Device\n\t3. Scan the QR code below",
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 16),
            ),
          const Spacer(),
          SizedBox(height: 20),
          Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ValueListenableBuilder<Uint8List?>(
                  valueListenable: qrImageNotifier,
                  builder: (context, value, child) {
                    if (value == null) {
                      return Column(
                        children: [
                          if (!whatsappConnected && connectionInProgress)
                            CircularProgressIndicator(),
                          SizedBox(height: 10),
                          Text(
                            whatsappConnected
                                ? "WhatsApp connected"
                                : connectionInProgress
                                    ? _progressText(whatsappService.status.value)
                                    : "Not connected",
                            textAlign: TextAlign.center,
                          ),
                        ],
                      );
                    }
                    return Column(
                      children: [
                        Text("Scan with WhatsApp",
                            style: TextStyle(fontWeight: FontWeight.bold)),
                        SizedBox(height: 20),
                        Stack(
                          alignment: Alignment.center,
                          children: [
                            // The raw QR code from the plugin
                            Container(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              padding: EdgeInsets.all(16),
                              child:
                                  Image.memory(value, width: 250, height: 250),
                            ),
                            // Your custom Logo overlay
                            Container(
                              padding: EdgeInsets.all(4),
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(40),
                              ),
                              child: Image.asset(
                                "assets/icons/whatsapp.png",
                                width: 40,
                                height: 40,
                              ),
                            ),
                          ],
                        )
                      ],
                    );
                  },
                ),
                ElevatedButton(
                  onPressed: connectionInProgress ? null : startWhatsapp,
                  child: Text(
                    whatsappConnected
                        ? "Connected"
                        : (connectionInProgress
                            ? "Reconnecting..."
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
                    child: Text("Disconnect"),
                  ),
                ElevatedButton(
                    // One message per tap: disabled while it is being sent.
                    onPressed: sendingSample
                        ? null
                        : () async {
                            setState(() => sendingSample = true);
                            final sent = await whatsappService.sendMessage(
                              "254702015937",
                              "bsat app test message at ${DateTime.now()}",
                            );
                            if (!mounted) return;
                            setState(() => sendingSample = false);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(sent
                                    ? 'Sample message sent.'
                                    : 'Sample message not sent. Is WhatsApp connected?'),
                              ),
                            );
                          },
                    child: Text(sendingSample
                        ? "Sending…"
                        : "Send sample message"))
              ],
            ),
          ),
          const Spacer(),
        ],
      ),
    );
  }
}
