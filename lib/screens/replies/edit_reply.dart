import 'dart:convert';

import 'package:bsat/components/header.dart';
import 'package:bsat/screens/messaging/whatsapp.dart';
import 'package:bsat/screens/messaging/whatsapp_screen.dart';
import 'package:bsat/screens/replies/ai_reply_sheet.dart';
import 'package:bsat/screens/replies/reply_templates.dart';
import 'package:flutter/cupertino.dart';
import 'package:bsat/utils/constants.dart';
import 'package:flutter/material.dart';
import 'package:another_telephony/telephony.dart';

import '../../services/sqlite_service.dart';

class EditReplyPage extends StatefulWidget {
  final int replyId;

  const EditReplyPage({super.key, required this.replyId});

  @override
  State<EditReplyPage> createState() => _EditReplyPageState();
}

class _EditReplyPageState extends State<EditReplyPage> {
  final TextEditingController _replyTextController = TextEditingController();
  final TextEditingController _amountTextController = TextEditingController();

  final _sqliteService = SQLiteService();

  int _dialSim = -1;

  List<SubscriptionInfo> sims = [];
  List<int> _amountsForReply = [];
  List<Map<String, dynamic>> _targetOffers = [];
  int? _targetOfferId;
  bool _targetOffersLoaded = false;

  int _characterCount = 0;

  // Radio button selection states
  int _selectedOption = 0;
  String _errorReply = '';

  /// Unavailable Offer and Second Attempt replies can name the offer the
  /// customer should top up to.
  bool get _selectedOptionHasTopUpTarget =>
      _selectedOption == TransactionStatuses.unavailableOfferMap.keys.first ||
      _selectedOption == TransactionStatuses.secondAttemptMap.keys.first;

  void _populateFields() async {
    if (widget.replyId >= 0) {
      // Assuming you have a service to query the database
      var replyData = await _sqliteService.queryCustom(
        'replies',
        'id = ?',
        [widget.replyId],
      );

      if (replyData.isNotEmpty) {
        final savedTargetOfferId =
            int.tryParse(replyData[0]['targetOfferId']?.toString() ?? '');
        setState(() {
          _amountsForReply =
              List<int>.from(jsonDecode(replyData[0]['amounts'] ?? '[]'));
          _replyTextController.text = replyData[0]['reply'].toString();
          _characterCount = _replyTextController.text.length;
          // _amountTextController.text =
          //     replyData[0]['conditionAmount'].toString();
          _selectedOption = replyData[0]['condition'];
          _dialSim = replyData[0]['dialSim'];
          _targetOfferId = _targetOffersLoaded &&
                  !_targetOffers.any((offer) =>
                      int.tryParse(offer['id']?.toString() ?? '') ==
                      savedTargetOfferId)
              ? null
              : savedTargetOfferId;
        });
      }
    }
  }

  Future<void> _loadTargetOffers() async {
    final offers = await _sqliteService.queryCustom(
      'ussdCodes',
      '1 = 1',
      const [],
      orderBy: 'amount ASC, id ASC',
    );
    if (!mounted) return;
    setState(() {
      _targetOffers = offers;
      if (_targetOfferId != null &&
          !offers.any((offer) =>
              int.tryParse(offer['id']?.toString() ?? '') == _targetOfferId)) {
        _targetOfferId = null;
      }
      _targetOffersLoaded = true;
    });
  }

  void _processAmountForReply() {
    setState(() {
      _amountsForReply.add(int.parse(_amountTextController.text.trim()));
      _amountTextController.clear();
    });
  }

  Future<bool> _checkAndSave() async {
    if (_replyTextController.text.isEmpty) {
      setState(() {
        _errorReply = ' *Reply required';
      });
      return false;
    }
    if (_dialSim == -1) {
      setState(() {
        _errorReply = ' *Choose a SIM card or WhatsApp';
      });
      return false;
    }

    Map<String, dynamic> data = {
      'reply': _replyTextController.text,
      'condition': _selectedOption,
      'dialSim': _dialSim,
      'conditionAmount': 1,
      'amounts': jsonEncode(_amountsForReply),
      'targetOfferId': _selectedOptionHasTopUpTarget ? _targetOfferId : null,
    };

    if (widget.replyId >= 0) {
      int value = await _sqliteService.updateStuff(
        data,
        'id = ?',
        [widget.replyId],
        'replies',
      );
      return value >= 0;
    } else {
      int value = await _sqliteService.insertStuff(
        data,
        'replies',
      );
      return value >= 0;
    }
  }

  void _getAndProcessCards() async {
    await Telephony.instance.getSubscriptionList().then((value) {
      setState(() {
        sims = value;
      });
      // debugPrint("Got cards");
    });
  }

  void updateDB() async {
    await _sqliteService.addColumnIfNotExists('replies', 'amounts', 'TEXT');
    await _sqliteService.addColumnIfNotExists(
      'replies',
      'targetOfferId',
      'INTEGER',
    );
  }

  @override
  void initState() {
    super.initState();
    updateDB();
    _getAndProcessCards();
    _populateFields();
    _loadTargetOffers();
    // Fetch/cache the WhatsApp bot script now so the QR appears faster if the
    // user taps the WhatsApp button.
    whatsappService.prewarm();
  }

  void _useTemplate(String text) {
    setState(() {
      _replyTextController.text = text;
      _replyTextController.selection =
          TextSelection.collapsed(offset: text.length);
      _characterCount = text.length;
      _errorReply = '';
    });
  }

  /// Fixed replies for the selected trigger condition: tapping one fills the
  /// reply box, where it can still be edited before saving.
  void _openWhatsappLink() {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (context) => const WhatsappScreen()),
    );
  }

  /// "Using" option: send this reply with WhatsApp instead of a SIM.
  Widget _whatsappOption(BuildContext context) {
    final selected = _dialSim == kReplyViaWhatsapp;
    return InkWell(
      onTap: () {
        setState(() => _dialSim = kReplyViaWhatsapp);
        // Not linked yet: take the user straight to the QR.
        if (!whatsappService.isConnected) _openWhatsappLink();
      },
      child: Column(
        children: [
          Text(
            'WhatsApp',
            style: TextStyle(color: selected ? kPrimaryColor : null),
          ),
          const SizedBox(height: kPagePadding / 2),
          Container(
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? kPrimaryColor : Colors.transparent,
                width: 2,
              ),
            ),
            child: Opacity(
              opacity: selected ? 1 : 0.45,
              child: Image.asset(
                "assets/icons/whatsapp.png",
                width: 36,
                height: 36,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Under "Using" when WhatsApp is chosen: is it linked, and a way to link.
  Widget _whatsappLinkStatus(BuildContext context) {
    return ValueListenableBuilder<Object?>(
      valueListenable: whatsappService.status,
      builder: (context, _, __) {
        final connected = whatsappService.isConnected;
        return Padding(
          padding: const EdgeInsets.only(top: kPagePadding / 2),
          child: Row(
            children: [
              Icon(
                connected ? Icons.check_circle : Icons.info_outline,
                size: 16,
                color: connected ? kPrimaryColor : kGrayColor,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  connected
                      ? 'Sent by WhatsApp. Only customers without a '
                          'WhatsApp account get it by SMS.'
                      : 'WhatsApp is not linked here yet. Until it is, this '
                          'reply is not sent.',
                  style: const TextStyle(fontSize: 12, color: kGrayColor),
                ),
              ),
              TextButton(
                onPressed: _openWhatsappLink,
                child: Text(connected ? 'Manage' : 'Link'),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _writeWithAi() async {
    final condition = TransactionStatuses.statuses[_selectedOption];
    if (condition == null) return;
    final draft = await showAiReplySheet(
      context,
      condition: condition,
      currentReply: _replyTextController.text,
    );
    if (draft == null || !mounted) return;
    setState(() {
      _replyTextController.text = draft;
      _characterCount = draft.length;
      _errorReply = '';
    });
  }

  Widget _readyMadeReplies(BuildContext context) {
    final templates = [
      ...?kReplyTemplates[_selectedOption],
      ...kGeneralReplyTemplates,
    ];
    return Container(
      width: double.infinity,
      padding: kPagePaddingInsets,
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(kBorderRadius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Image.asset("assets/icons/whatsapp.png", width: 20, height: 20),
              const SizedBox(width: 8),
              const Expanded(child: Text('Ready-made replies')),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Tap one to use it, then edit it if you like.',
            style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
          ),
          const SizedBox(height: kPagePadding / 2),
          for (final template in templates)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => _useTemplate(template),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: _replyTextController.text == template
                          ? kPrimaryColor
                          : Theme.of(context).dividerColor,
                    ),
                  ),
                  child: Text(template, style: const TextStyle(fontSize: 13)),
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SingleChildScrollView(
        child: Column(
          children: [
            header(context, "Edit Reply"),
            SingleChildScrollView(
              child: Padding(
                padding: kPagePaddingInsets,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const SizedBox(height: kPagePadding),
                    // Radio buttons
                    Container(
                      padding: kPagePaddingInsets,
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardColor,
                        borderRadius: BorderRadius.circular(kBorderRadius),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Trigger condition',
                          ),
                          RadioListTile(
                            title: const Text(
                                'On successful purchase (message confirmed)'),
                            // leading: Radio<int>(
                            value:
                                TransactionStatuses.doneConfirmedMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                            // ),
                          ),
                          RadioListTile(
                            title: const Text(
                                'On Successful (Pending) - recommendation submitted'),
                            value: TransactionStatuses
                                .successfulPendingMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('On pending purchase'),
                            // leading: Radio<int>(
                            value: TransactionStatuses.doneMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                            // ),
                          ),

                          RadioListTile(
                            title: const Text('On Safaricom system error'),
                            // leading: Radio<int>(
                            value: TransactionStatuses.errorMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                            // ),
                          ),
                          RadioListTile(
                            title: const Text('On second purchase attempt'),
                            value:
                                TransactionStatuses.secondAttemptMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          // ),
                          RadioListTile(
                            title: const Text('On unavailable offer'),
                            // tileColor: Theme.of(context).colorScheme.primary,

                            // leading: Radio<int>(
                            value: TransactionStatuses
                                .unavailableOfferMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                            // ),
                          ),
                          RadioListTile(
                            title: const Text('Blacklisted number'),
                            // leading: Radio<int>(
                            value:
                                TransactionStatuses.blacklistedMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Paused'),
                            subtitle: const Text(
                                'App, offer or LAN forwarding paused'),
                            // leading: Radio<int>(
                            value: TransactionStatuses.pausedMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Offer changed'),
                            value:
                                TransactionStatuses.offerChangedMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Advanced'),
                            // leading: Radio<int>(
                            value:
                                TransactionStatuses.advancedUssdMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Has Okoa'),
                            // leading: Radio<int>(
                            value: TransactionStatuses.hasOkoaMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Timed out'),
                            value: TransactionStatuses.timedOutMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('In queue (Advanced USSD)'),
                            value:
                                TransactionStatuses.advancedQueueMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Forwarded'),
                            // leading: Radio<int>(
                            value: TransactionStatuses.forwardedMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Forwarded (Pending)'),
                            // leading: Radio<int>(
                            value: TransactionStatuses
                                .forwardedOnlineMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Forwarded (Successful)'),
                            value: TransactionStatuses
                                .forwardedConfirmedMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text('Pata More'),
                            value: TransactionStatuses.pataMoreMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                          RadioListTile(
                            title: const Text(
                                'Pata Twice (sold again, no commission)'),
                            value: TransactionStatuses.pataTwiceMap.keys.first,
                            groupValue: _selectedOption,
                            onChanged: (int? value) {
                              setState(() {
                                _selectedOption = value!;
                              });
                            },
                          ),
                        ],
                      ),
                    ),

                    const SizedBox(height: kPagePadding),

                    if (_selectedOptionHasTopUpTarget && _targetOffersLoaded)
                      Container(
                        padding: kPagePaddingInsets,
                        decoration: BoxDecoration(
                          color: Theme.of(context).cardColor,
                          borderRadius: BorderRadius.circular(kBorderRadius),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text('Target offer (optional):'),
                            const SizedBox(height: kPagePadding / 2),
                            DropdownButtonFormField<int?>(
                              initialValue: _targetOfferId,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                              ),
                              items: [
                                const DropdownMenuItem<int?>(
                                  value: null,
                                  child: Text('No target offer'),
                                ),
                                ..._targetOffers.where((offer) {
                                  return int.tryParse(
                                          offer['id']?.toString() ?? '') !=
                                      null;
                                }).map((offer) {
                                  final amount = int.tryParse(
                                          offer['amount']?.toString() ?? '') ??
                                      0;
                                  final name =
                                      offer['offerName']?.toString().trim() ??
                                          '';
                                  final displayName = name.isEmpty ||
                                          name.toLowerCase() ==
                                              'ksh $amount'.toLowerCase()
                                      ? ''
                                      : ' — $name';
                                  return DropdownMenuItem<int?>(
                                    value: int.tryParse(
                                        offer['id']?.toString() ?? ''),
                                    child: Text(
                                      'KSh $amount$displayName',
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  );
                                }),
                              ],
                              onChanged: (value) {
                                setState(() {
                                  _targetOfferId = value;
                                });
                              },
                            ),
                            const SizedBox(height: kPagePadding / 2),
                            const Text(
                              'The selected offer amount determines the required top-up; reply text is not parsed.',
                            ),
                          ],
                        ),
                      ),

                    const SizedBox(height: kPagePadding),

                    Container(
                      padding: kPagePaddingInsets,
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardColor,
                        borderRadius: BorderRadius.circular(kBorderRadius),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Amount condition (optional):'),
                          if (_amountsForReply.isNotEmpty)
                            Wrap(
                              spacing: 8.0,
                              children: _amountsForReply.map((amount) {
                                return Chip(
                                  backgroundColor: Theme.of(context).cardColor,
                                  label: Text(amount.toString()),
                                  deleteIcon: const Icon(Icons.close),
                                  onDeleted: () {
                                    setState(() {
                                      _amountsForReply.remove(amount);
                                    });
                                  },
                                );
                              }).toList(),
                            ),
                          const SizedBox(height: kPagePadding / 2),
                          Row(
                            children: [
                              Expanded(
                                child: TextField(
                                  controller: _amountTextController,
                                  keyboardType: TextInputType.number,
                                  decoration: InputDecoration(
                                    hintText: 'Enter amount',
                                    border: const OutlineInputBorder(),
                                  ),
                                  onSubmitted: (value) {
                                    setState(() {
                                      _processAmountForReply();
                                    });
                                  },
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.add),
                                onPressed: () {
                                  if (_amountTextController.text.isNotEmpty) {
                                    _processAmountForReply();
                                  }
                                },
                              ),
                            ],
                          ),
                          const SizedBox(height: kPagePadding / 2),
                        ],
                      ),
                    ),

                    const SizedBox(height: kPagePadding),

                    Container(
                      padding: kPagePaddingInsets,
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardColor,
                        borderRadius: BorderRadius.circular(kBorderRadius),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Reply:'),
                          const SizedBox(height: kPagePadding / 2),
                          TextField(
                            controller: _replyTextController,
                            decoration: InputDecoration(
                              hintText: 'Enter your reply',
                              errorText:
                                  _errorReply.isEmpty ? null : _errorReply,
                              border: const OutlineInputBorder(),
                            ),
                            onChanged: (value) {
                              setState(() {
                                _characterCount = value.length;
                              });
                            },
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              Text(
                                "$_characterCount/160",
                                style: TextStyle(fontWeight: FontWeight.w100),
                              ),
                            ],
                          ),
                          if (kAiEnabled)
                            Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: _writeWithAi,
                              icon: const Icon(CupertinoIcons.sparkles),
                              label: const Text('Write with AI'),
                            ),
                          ),
                          const SizedBox(height: kPagePadding / 2),
                          Text(
                            '''Use: 
                              \n \t$interpunct grti? - greeting (Good morning, Good afternoon, ...)
                              \n \t$interpunct numb? - customer's number 
                              \n \t$interpunct fnam? - customer's first name 
                              \n \t$interpunct lnam? - customer's last name 
                              \n \t$interpunct amnt? - amount received
                              \n \t$interpunct topu? - amount still to send (top-up or repeat fee)
                              \n \t$interpunct date? - date today
                              \n \t$interpunct time? - time now
                              \n \t$interpunct dayw? - day of the week
                              \n \t$interpunct refc? - customer's rewards code (BS4821)
                              \n \t$interpunct pnts? - customer's rewards points \n
                              \n For example: "Hello fnam? lnam?, there's no offer for Ksh amnt?.
                            ''',
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: kPagePadding / 2),
                    Container(
                      padding: kPagePaddingInsets,
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardColor,
                        borderRadius: BorderRadius.circular(kBorderRadius),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Using',
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: sims.map((s) {
                                  return InkWell(
                                    onTap: () {
                                      setState(() {
                                        _dialSim = s.subscriptionId ?? -1;
                                      });
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.only(
                                          right: kPagePadding / 2),
                                      child: Column(
                                        children: [
                                          Text(
                                            s.displayName ?? 'SIM',
                                            style: TextStyle(
                                              color:
                                                  s.subscriptionId == _dialSim
                                                      ? kPrimaryColor
                                                      : null,
                                            ),
                                          ),
                                          const SizedBox(
                                              height: kPagePadding / 2),
                                          Icon(
                                            Icons.sim_card_rounded,
                                            size: 40,
                                            color: s.subscriptionId == _dialSim
                                                ? kPrimaryColor
                                                : kGrayColor,
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                              _whatsappOption(context),
                            ],
                          ),
                          if (_dialSim == kReplyViaWhatsapp)
                            _whatsappLinkStatus(context),
                        ],
                      ),
                    ),
                    const SizedBox(height: kPagePadding / 2),
                    _readyMadeReplies(context),
                    // Save button
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () {
                            _checkAndSave().then((value) {
                              // Back to My Replies (it reloads the list);
                              // popping twice also closed My Replies.
                              if (value && context.mounted) {
                                Navigator.pop(context, true);
                              }
                            });
                          },
                          child: const Text('Save'),
                        ),
                      ],
                    ),
                    const SizedBox(height: kPagePadding * 2),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
