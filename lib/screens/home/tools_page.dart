import 'package:bsat/screens/dialpad.dart';
import 'package:bsat/screens/foward_sms.dart';
import 'package:bsat/screens/home/home.dart';
import 'package:bsat/screens/messaging/bulk_sms.dart';
import 'package:bsat/screens/messaging/whatsapp_bot_settings.dart';
import 'package:bsat/screens/online_management/lan/lan_management.dart';
import 'package:bsat/screens/online_management/online_management.dart';
import 'package:bsat/screens/replies/replies.dart';
import 'package:bsat/screens/tasks/tasks.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../components/button_descriptive.dart';
import '../../components/header.dart';
import '../../components/section_header.dart';
import '../../utils/constants.dart';
import '../../utils/ui.dart';
import '../offers/offers.dart';

/// The tools that do the selling: offers, scheduling, manual dialling,
/// replies, and forwarding work to another phone.
class ToolsPage extends StatefulWidget {
  const ToolsPage({super.key});

  @override
  State<ToolsPage> createState() => _ToolsPageState();
}

class _ToolsPageState extends State<ToolsPage> {
  void _open(Widget page) => Navigator.of(context).push(appRoute(page));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          child: Column(
            children: [
              header(context, "Tools", hideBack: true),
              const SizedBox(height: 8),
              sectionHeader('Automation'),
              buttonDescriptive(
                context,
                title: 'Add, edit, or delete offers',
                subtitle: 'Manage offers',
                onTap: () => _open(const OffersPage()),
                icon: const Icon(CupertinoIcons.tag_fill, color: kErrorColor),
              ),
              buttonDescriptive(
                context,
                title: 'Schedule transactions for later',
                subtitle: 'Scheduler',
                onTap: () => _open(const TaskManagerPage()),
                icon:
                    const Icon(CupertinoIcons.calendar, color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Make transaction manually',
                subtitle: 'Dialpad',
                onTap: () => _open(DialPadScreen()),
                icon: const Icon(Icons.dialpad_rounded, color: kWarningColor),
              ),
              buttonDescriptive(
                context,
                title: 'Edit or manage your automated rules and replies',
                subtitle: 'Automated replies',
                onTap: () => _open(const RepliesPage()),
                icon: const Icon(CupertinoIcons.chat_bubble_text_fill,
                    color: kIndigoColor),
              ),
              const SizedBox(height: 28),
              sectionHeader('Messaging'),
              buttonDescriptive(
                context,
                title: 'Send one message to your new or old clients',
                subtitle: 'Bulk SMS',
                onTap: () => _open(const BulkSmsPage()),
                icon: const Icon(CupertinoIcons.chat_bubble_2_fill,
                    color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Send one WhatsApp message to your new or old clients',
                subtitle: 'Bulk WhatsApp',
                onTap: () => _open(const BulkSmsPage(whatsapp: true)),
                icon: const Icon(CupertinoIcons.chat_bubble_text,
                    color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Sell offers in WhatsApp chats: menu, payment, purchase',
                subtitle: 'WhatsApp Bot',
                onTap: () => _open(const WhatsappBotSettingsPage()),
                icon: const Icon(Icons.smart_toy_rounded,
                    color: kPrimaryColor),
              ),
              buttonDescriptive(
                context,
                title: 'Sell offers by SMS: menu, payment, purchase',
                subtitle: 'SMS Bot',
                onTap: () => _open(const WhatsappBotSettingsPage(sms: true)),
                icon: const Icon(Icons.sms_rounded, color: kPrimaryColor),
              ),
              const SizedBox(height: 28),
              sectionHeader('Forwarding messages'),
              buttonDescriptive(
                context,
                title: 'Set up SMS forwarding to another number',
                subtitle: 'OFFLINE SMS forwarding',
                onTap: () => _open(const ForwardSmsPage()),
                icon: const Icon(CupertinoIcons.arrow_right_arrow_left,
                    color: kWarningColor),
              ),
              buttonDescriptive(
                context,
                title: 'Set up online SMS forwarding to another device',
                subtitle: 'ONLINE SMS forwarding',
                onTap: () => _open(const OnlineManagementScreen()),
                icon: const Icon(CupertinoIcons.globe, color: kIndigoColor),
              ),
              buttonDescriptive(
                context,
                title:
                    'Forward to a phone on the same Wi-Fi or hotspot, no account needed',
                subtitle: 'LAN forwarding',
                onTap: () => _open(const LanManagementScreen()),
                icon: const Icon(CupertinoIcons.wifi, color: kPrimaryColor),
              ),
              const SizedBox(height: kHomeNavClearance),
            ],
          ),
        ),
      ),
    );
  }
}
