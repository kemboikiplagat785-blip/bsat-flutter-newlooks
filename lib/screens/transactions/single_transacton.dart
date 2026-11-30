import 'package:bsat/components/dialogs/change_category_dialog.dart';
import 'package:bsat/components/dialogs/forward_text.dart';
import 'package:bsat/components/dialogs/show_confirm_dialog.dart';
import 'package:bsat/components/header.dart';
import 'package:bsat/models/client.dart';
import 'package:bsat/screens/online_management/search_device.dart';
import 'package:bsat/services/forwarding_transport_selection.dart';
import 'package:bsat/services/sms_sevice.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:bsat/components/transaction_list_item.dart';
import 'package:bsat/utils/ui.dart';
import 'package:flutter/services.dart';

import '../../components/dialogs/confirm_delete_dialog.dart';
import '../../components/dialogs/loading_dialog.dart';
import '../../components/dialogs/success_dialog.dart';
import '../../components/dialogs/till_done_dialogue.dart';
import '../../components/tool_button.dart';
import '../../controllers/transaction_controller.dart';
import '../../services/backend_service.dart';
import '../../services/contacts_service.dart';
import '../../services/shared_preferences_service.dart';
import '../../utils/constants.dart';
import '../../utils/forwarding_job_id.dart';
import '../../utils/forwarding_mode.dart';
import '../../utils/forwarding_display.dart';
import '../clients/single_client.dart';
import '../tasks/edit_task.dart';

class SingleTransactionPage extends StatefulWidget {
  final dynamic id;

  const SingleTransactionPage({required this.id, super.key});

  @override
  State<SingleTransactionPage> createState() => _SingleTransactionPageState();
}

class _SingleTransactionPageState extends State<SingleTransactionPage> {
  final _sqliteService = SQLiteService();
  late final int _currentTransactionId;
  Map<String, dynamic> _details = {};
  int? _previousTransactionId;
  int? _nextTransactionId;

  final _contactService = ContactsService();
  bool showFullMpesaMessage = false;
  bool showFullReply = false;
  bool _isBlacklisted = false;
  Client? _client;
  bool _notFound = false;

  List toForward = [];

  @override
  void initState() {
    super.initState();
    _currentTransactionId =
        int.tryParse(widget.id.toString()) ?? widget.id as int;
    getStuff();
  }

  Future<void> getStuff() async {
    if (!mounted) return;
    final details =
        await _sqliteService.queryOne('transactions', _currentTransactionId);
    if (!mounted) return;
    if (details.isEmpty) {
      // Deleted or merged since the list was drawn.
      setState(() => _notFound = true);
      return;
    }

    final previous = await _sqliteService.queryCustom(
      'transactions',
      'id < ?',
      [_currentTransactionId],
      orderBy: 'id DESC',
      limit: 1,
    );
    final next = await _sqliteService.queryCustom(
      'transactions',
      'id > ?',
      [_currentTransactionId],
      orderBy: 'id ASC',
      limit: 1,
    );

    _isBlacklisted = await _sqliteService.getCount(
          'blacklist',
          args: [details['number']],
          appendQuery: 'WHERE number = ?',
        ) >
        0;

    toForward = await _sqliteService.queryCustom(
      "forwarded",
      "(amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ? OR amounts LIKE ?)",
      [
        '[${details['amount']},%',
        '%,${details['amount']},%',
        '%,${details['amount']}]',
        '[${details['amount']}]',
      ],
    );

    Client? client;
    try {
      final numberStr = details['number'].toString();
      final clients = await _sqliteService.queryCustom(
        'clients',
        'phoneNumber LIKE ? OR phoneNumber LIKE ? OR phoneNumber LIKE ?',
        ['%$numberStr%', '%$numberStr', '0$numberStr'],
        limit: 1,
      );
      if (clients.isNotEmpty) {
        client = Client.fromMap(clients.first);
      }
    } catch (e) {
      debugPrint('Error fetching client: $e');
    }

    if (!mounted) return;
    setState(() {
      _details = details;
      _previousTransactionId = previous.isNotEmpty
          ? int.tryParse(previous.first['id'].toString())
          : null;
      _nextTransactionId =
          next.isNotEmpty ? int.tryParse(next.first['id'].toString()) : null;
      _client = client;
    });
  }

  @override
  Widget build(BuildContext context) {
    // Every action below reads _details; until the row is loaded they would
    // pass nulls where ints are required.
    if (_details.isEmpty) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(
          child: _notFound
              ? const Text('This transaction no longer exists.')
              : const CircularProgressIndicator(),
        ),
      );
    }
    return SafeArea(
      child: Scaffold(
        body: Stack(
          children: [
            SingleChildScrollView(
              padding: const EdgeInsets.only(bottom: 76),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.start,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  header(context, '0${_details["number"]}'),
                  if (_client != null)
                    Padding(
                      padding: kPagePaddingInsets,
                      child: GestureDetector(
                        onTap: () async {
                          final result = await Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  SingleClientPage(id: _client!.id ?? -1),
                            ),
                          );
                          if (result == true) {
                            getStuff();
                          }
                        },
                        child: Container(
                          padding: kPagePaddingInsets,
                          decoration: BoxDecoration(
                            color: Theme.of(context).cardColor,
                            borderRadius: BorderRadius.circular(kBorderRadius),
                            border: Border.all(
                                color: Theme.of(context)
                                    .colorScheme
                                    .outlineVariant),
                            image: const DecorationImage(
                              image: AssetImage(
                                  'assets/images/mesh_distorted.png'),
                              alignment: Alignment.centerLeft,
                              fit: BoxFit.cover,
                              opacity: 0.22,
                            ),
                          ),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  CircleAvatar(
                                    backgroundColor:
                                        kIndigoColor.withValues(alpha: 0.1),
                                    child: Text(
                                      _client!.firstName.isNotEmpty
                                          ? _client!.firstName[0].toUpperCase()
                                          : "#",
                                      style: TextStyle(
                                        color: kIndigoColor,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: kPagePadding),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          _client!.firstName.isNotEmpty
                                              ? _client!.fullName
                                              : "Unknown Client",
                                          style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                            fontSize: 16,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Row(
                                          children: [
                                            Text(
                                              _client!.formattedPhone,
                                              style: TextStyle(
                                                color: kPrimaryColor,
                                                fontSize: 13,
                                              ),
                                            ),
                                            GestureDetector(
                                              onTap: () {
                                                Clipboard.setData(
                                                  ClipboardData(
                                                    text:
                                                        _client!.formattedPhone,
                                                  ),
                                                );
                                                ScaffoldMessenger.of(context)
                                                    .showSnackBar(
                                                  SnackBar(
                                                    content: Text(
                                                      '${_client!.formattedPhone} copied to clipboard',
                                                    ),
                                                  ),
                                                );
                                              },
                                              child: Padding(
                                                padding: const EdgeInsets.all(
                                                    kPagePadding / 3),
                                                child: Icon(
                                                  Icons.copy_rounded,
                                                  size: 13,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                  Column(
                                    children: [
                                      if (_client!.noOfPurchases == 1 &&
                                          (_client!.daysSinceLastPurchase ??
                                                  999) <=
                                              1)
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          margin: const EdgeInsets.only(
                                              bottom: kPagePadding / 3),
                                          decoration: BoxDecoration(
                                            color: kIndigoColor.withValues(
                                                alpha: 0.1),
                                            borderRadius: BorderRadius.circular(
                                                kBorderRadius),
                                          ),
                                          child: Text(
                                            "New Client",
                                            style: TextStyle(
                                              color: kPrimaryColor,
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      Text(
                                        "${_client!.noOfPurchases} Purchases",
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.bold,
                                          color: kPrimaryColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                              const SizedBox(height: kPagePadding),
                              Row(
                                spacing: kPagePadding / 2,
                                children: [
                                  InkWell(
                                    onTap: () async {
                                      await tillDoneDialogue(
                                        context,
                                        Text("Adding contact"),
                                        () async {
                                          await _contactService.addNewContact(
                                            _details['source'],
                                            '0${_details["number"]}',
                                          );
                                        },
                                      );
                                      if (!context.mounted) return;
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            '0${_details['number']} added to contacts',
                                          ),
                                        ),
                                      );
                                    },
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.person_add_outlined,
                                          color: kIndigoColor,
                                          size: 14,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          "Add to phonebook",
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  InkWell(
                                    onTap: () async {
                                      final nowBlacklisted =
                                          await TransactionController()
                                              .changeBlackListStatus(
                                                  _details['number']);
                                      if (!mounted || !context.mounted) return;
                                      setState(() {
                                        _isBlacklisted = nowBlacklisted;
                                      });
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          content: Text(
                                            '0${_details['number']} ${_isBlacklisted ? "added to" : "removed from"} blacklist',
                                          ),
                                        ),
                                      );
                                    },
                                    child: Row(
                                      children: [
                                        Icon(
                                          Icons.person_remove_outlined,
                                          color: kIndigoColor,
                                          size: 14,
                                        ),
                                        const SizedBox(width: 4),
                                        Text(
                                          _isBlacklisted
                                              ? "Remove from blacklist"
                                              : "Add to blacklist",
                                          style: TextStyle(
                                            color: kErrorColor,
                                            fontSize: 12,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              if (_client!.noOfPurchases == 1 &&
                                  (_client!.daysSinceLastPurchase ?? 999) <= 1)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8.0),
                                  child: Text(
                                    "1 new purchase in last day",
                                    style: TextStyle(
                                      color:
                                          kIndigoColor.withValues(alpha: 0.7),
                                      fontSize: 11,
                                      fontStyle: FontStyle.italic,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  Padding(
                    padding: kPagePaddingInsets,
                    child: Container(
                      padding: kPagePaddingInsets,
                      decoration: BoxDecoration(
                        color: Theme.of(context).cardColor,
                        borderRadius: BorderRadius.circular(kBorderRadius),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.start,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // --- USSD Section ---
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              // A long code (*544*6*8*0701135362*00*1*0*1*1#)
                              // shrinks to fit the row at any font size.
                              Expanded(
                                child: Row(
                                  children: [
                                    Flexible(
                                      child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        alignment: Alignment.centerLeft,
                                        child: Text(
                                          '${_details["ussdDialed"]}',
                                          maxLines: 1,
                                          softWrap: false,
                                        ),
                                      ),
                                    ),
                                    GestureDetector(
                                      onTap: () {
                                        Clipboard.setData(
                                          ClipboardData(
                                            text: '${_details["ussdDialed"]}',
                                          ),
                                        );
                                        ScaffoldMessenger.of(context)
                                            .showSnackBar(
                                          SnackBar(
                                            content: Text(
                                              '${_details["ussdDialed"]} copied to clipboard',
                                            ),
                                          ),
                                        );
                                      },
                                      child: Padding(
                                        padding: const EdgeInsets.all(
                                            kPagePadding / 3),
                                        child: Icon(
                                          Icons.copy_rounded,
                                          size: 13,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Text(
                                'KSH ${_details["amount"]}',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.bold,
                                  color: kPrimaryColor,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: kPagePadding / 2),

                          // --- Date & Status Section ---
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Flexible(
                                child: Text(
                                  '${_details["time"]} $interpunct ${_details["date"]}',
                                  style: TextStyle(
                                      fontSize: 12,
                                      color: Theme.of(context).hintColor),
                                ),
                              ),
                              const SizedBox(width: kPagePadding / 2),
                              // One label and colour per status, shared with
                              // the list rows, so no status shows as "[]".
                              Flexible(
                                child: StatusPill(
                                  label: transactionStatusLabel(
                                      '${_details["status"]}'),
                                  color: transactionStatusLook(
                                          '${_details["status"]}')
                                      .color,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: kPagePadding / 2),
                          Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              toolButton(
                                () async {
                                  debugPrint(
                                      'Details before retrying: $_details');
                                  tillDoneDialogue(
                                    context,
                                    Padding(
                                      padding: kPagePaddingInsets,
                                      child: Text("Redialing"),
                                    ),
                                    () async {
                                      final scaffoldMessenger =
                                          ScaffoldMessenger.of(context);
                                      final result =
                                          await TransactionController()
                                              .manuallyRetryTransaction(
                                                  _details['id']);
                                      if (mounted) {
                                        final message = switch (result) {
                                          ManualRetryResult
                                                .executionDispatched =>
                                            'Retry execution completed; check the updated transaction status.',
                                          ManualRetryResult
                                                .executionAmbiguous =>
                                            'Retry was dispatched, but the purchase outcome is ambiguous. Check confirmation before retrying again.',
                                          ManualRetryResult
                                                .forwardingDispatched =>
                                            'Forwarding request dispatched; awaiting destination receipt.',
                                          ManualRetryResult.forwardingFailed =>
                                            'Forwarding retry failed; transaction remains in error.',
                                          ManualRetryResult.rejected =>
                                            'Retry was not started: it is already retrying, or it could not be run now (see the reply).',
                                        };
                                        scaffoldMessenger.showSnackBar(SnackBar(
                                          content: Text(message),
                                        ));
                                      }
                                      getStuff();
                                    },
                                  );
                                },
                                Icon(
                                  CupertinoIcons.phone_arrow_up_right,
                                  color: kPrimaryColor,
                                  size: 14,
                                ),
                                "Retry",
                                context,
                                textSize: 13,
                              ),
                              toolButton(
                                () {
                                  Navigator.of(context).push(
                                    PageRouteBuilder(
                                      pageBuilder: (
                                        context,
                                        animation,
                                        secondaryAnimation,
                                      ) =>
                                          EditTaskPage(
                                        taskId: -2,
                                        number: _details['number'],
                                        dialSim: _details['simSubId'],
                                        amount: _details['amount'],
                                        offer: _details['ussdDialed'],
                                      ),
                                      transitionsBuilder: (context, animation,
                                          secondaryAnimation, child) {
                                        return CupertinoPageTransition(
                                          primaryRouteAnimation: animation,
                                          secondaryRouteAnimation:
                                              secondaryAnimation,
                                          linearTransition: true,
                                          child: child,
                                        );
                                      },
                                    ),
                                  );
                                },
                                Icon(
                                  Icons.precision_manufacturing_outlined,
                                  color: kErrorColor,
                                  size: 14,
                                ),
                                "Retry later (Schedule)",
                                context,
                                textSize: 13,
                              ),
                              toolButton(
                                () async {
                                  String? status =
                                      await showChangeCategoryDialog(context);

                                  if (status != null && status.isNotEmpty) {
                                    await TransactionController()
                                        .changeCategory(
                                      [_details['id'] as int],
                                      status,
                                    );

                                    if (!mounted || !context.mounted) return;

                                    showSuccessDialog(context,
                                        text: 'Category changed to $status');

                                    getStuff();
                                  }
                                },
                                Icon(
                                  Icons.satellite_alt_rounded,
                                  color: Theme.of(context)
                                      .tabBarTheme
                                      .indicatorColor,
                                  size: 14,
                                ),
                                "Change Category",
                                context,
                                textSize: 13,
                              ),
                            ],
                          ),

                          const SizedBox(height: kPagePadding),

                          // --- Reply Section ---
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  Text(
                                    'Reply',
                                    style:
                                        TextStyle(fontWeight: FontWeight.bold),
                                  ),
                                  GestureDetector(
                                    onTap: () {
                                      Clipboard.setData(
                                        ClipboardData(
                                          text: '${_details["ussdReply"]}',
                                        ),
                                      );
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          content: Text(
                                              'USSD reply copied to clipboard'),
                                        ),
                                      );
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(
                                          kPagePadding / 3),
                                      child: Icon(
                                        Icons.copy_rounded,
                                        size: 13,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              IconButton(
                                onPressed: () {
                                  setState(() {
                                    showFullReply = !showFullReply;
                                  });
                                },
                                icon: Icon(showFullReply
                                    ? Icons.expand_less
                                    : Icons.expand_more),
                              ),
                            ],
                          ),
                          Text(
                            forwardingDisplayReply(
                              status: _details['status']?.toString() ?? '',
                              reply: _details['ussdReply']?.toString() ?? '',
                              destinationDeviceName:
                                  _details['forwardingRecipientDeviceName']
                                      ?.toString(),
                              transactionId:
                                  _details['transactionId']?.toString(),
                            ),
                            maxLines: showFullReply ? null : 1,
                          ),
                          const SizedBox(height: kPagePadding),

                          // --- MPESA Text Section ---
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Row(
                                children: [
                                  Text(
                                    'MPESA Text',
                                    style:
                                        TextStyle(fontWeight: FontWeight.bold),
                                  ),
                                  GestureDetector(
                                    onTap: () {
                                      Clipboard.setData(
                                        ClipboardData(
                                          text: '${_details["initialMessage"]}',
                                        ),
                                      );
                                      ScaffoldMessenger.of(context)
                                          .showSnackBar(
                                        SnackBar(
                                          content: Text(
                                              'MPESA text copied to clipboard'),
                                        ),
                                      );
                                    },
                                    child: Padding(
                                      padding: const EdgeInsets.all(
                                          kPagePadding / 3),
                                      child: Icon(
                                        Icons.copy_rounded,
                                        size: 13,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              IconButton(
                                onPressed: () {
                                  setState(() {
                                    showFullMpesaMessage =
                                        !showFullMpesaMessage;
                                  });
                                },
                                icon: Icon(showFullMpesaMessage
                                    ? Icons.expand_less
                                    : Icons.expand_more),
                              ),
                            ],
                          ),
                          Text(
                            '${_details["initialMessage"]}',
                            maxLines: showFullMpesaMessage ? null : 1,
                          ),
                          const SizedBox(height: kPagePadding / 2),
                          Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              toolButton(
                                () async {
                                  String? forwardedStatus;
                                  int numb = toForward.isNotEmpty
                                      ? toForward[0]['numberToReceive']
                                      : 0;
                                  final currentContext = context;
                                  final navigator =
                                      Navigator.of(currentContext);
                                  String? number = (await showForwardTextDialog(
                                    currentContext,
                                    numb,
                                  ));

                                  if (number != null) {
                                    if (number.length < 10) return;
                                    if (number.length == 12) {
                                      number =
                                          number.substring(2, number.length);
                                    }

                                    final handoffResult =
                                        await sendEvenInBackground(
                                      '254${int.parse(number)}',
                                      _details['initialMessage'],
                                    );
                                    forwardedStatus =
                                        offlineForwardingStatusForHandoff(
                                      handoffResult,
                                    );
                                    if (!mounted || !currentContext.mounted) {
                                      return;
                                    }
                                    navigator.pop(number);
                                    if (forwardedStatus == null) {
                                      await _sqliteService.updateStuff(
                                        {
                                          'status': TransactionStatuses.error,
                                          'ussdReply':
                                              'Offline forwarding SMS failed.',
                                        },
                                        'id = ?',
                                        [_details['id']],
                                        'transactions',
                                      );
                                      return;
                                    }
                                  }

                                  if (forwardedStatus == null) return;

                                  await TransactionController().dontProcess(
                                      _details['initialMessage'],
                                      (_details['transactionId']),
                                      _details['number'],
                                      _details['ussdDialed'],
                                      _details['amount'],
                                      _details['simSubId'],
                                      status: forwardedStatus,
                                      source: _details['source'],
                                      canRetry: _details['canRetry'] == 1,
                                      reply: 'Forwarded to $numb');

                                  final dialogContext = currentContext;
                                  if (!mounted || !dialogContext.mounted) {
                                    return;
                                  }

                                  final shouldDelete =
                                      await showConfirmDeleteDialog(
                                    dialogContext,
                                    title: 'Delete Transaction?',
                                    message:
                                        'Do you want to delete this transaction? This cannot be undone.',
                                    btnText: 'Delete',
                                  );

                                  if (shouldDelete ?? false) {
                                    if (!mounted || !dialogContext.mounted) {
                                      return;
                                    }
                                    showLoadingDialog(dialogContext);
                                    await _sqliteService
                                        .deleteTransaction(_details["id"]);
                                    if (!mounted || !dialogContext.mounted) {
                                      return;
                                    }
                                    Navigator.pop(dialogContext);
                                    Navigator.pop(dialogContext);
                                  }
                                },
                                Icon(
                                  Icons.send_outlined,
                                  color: Theme.of(context).colorScheme.primary,
                                  size: 14,
                                ),
                                "Forward (Offline)",
                                context,
                                textSize: 13,
                              ),
                              toolButton(
                                () async {
                                  final currentContext = context;
                                  final navigator =
                                      Navigator.of(currentContext);
                                  String? senderDeviceName =
                                      await SharedPreferencesService()
                                          .getDeviceName();
                                  final device = await navigator.push(
                                      MaterialPageRoute(
                                          builder: (context) =>
                                              SearchDevicePage()));

                                  if (!mounted || !currentContext.mounted) {
                                    return;
                                  }

                                  if (device != null) {
                                    final confirmed = await showConfirmDialog(
                                      currentContext,
                                      title: 'Confirm Forwarding',
                                      message:
                                          'Do you want to forward this transaction to ${device['device_name']} ?',
                                    );

                                    if ((confirmed ?? false) &&
                                        currentContext.mounted) {
                                      showLoadingDialog(currentContext);
                                    } else {
                                      return;
                                    }

                                    // A job its destination already received
                                    // is never forwarded again as a new job.
                                    final refusal =
                                        await TransactionController()
                                            .manualReforwardRefusal(
                                                _currentTransactionId);
                                    if (refusal != null) {
                                      if (!context.mounted) return;
                                      await showSuccessDialog(context,
                                          text: refusal);
                                      if (!context.mounted) return;
                                      Navigator.pop(context);
                                      return;
                                    }

                                    String recipientDeviceName =
                                        device['device_name'];
                                    final forwardingJobId =
                                        ForwardingJobId.generate(
                                      mpesaCode:
                                          (_details['transactionId'] ?? '')
                                              .toString(),
                                    );
                                    debugPrint(
                                      'FORWARDED SMS JOB CREATED: '
                                      'transactionId=${_details['transactionId'] ?? ''}, '
                                      'forwardingJobId=$forwardingJobId',
                                    );

                                    // The destination's transport decides
                                    // how this job is sent; a LAN
                                    // destination is never sent online.
                                    final manualTransport =
                                        await resolveManualForwardingTransport(
                                      sqliteService: _sqliteService,
                                      deviceId:
                                          device['device_id']?.toString() ?? '',
                                      deviceName: recipientDeviceName,
                                    );
                                    if (manualTransport == null) {
                                      if (!context.mounted) return;
                                      await showSuccessDialog(
                                        context,
                                        text:
                                            'Could not determine how to reach $recipientDeviceName. Nothing was sent.',
                                      );
                                      if (!context.mounted) return;
                                      Navigator.pop(context);
                                      return;
                                    }
                                    if (manualTransport ==
                                        ForwardingTransportKind.lan) {
                                      final controller =
                                          TransactionController();
                                      final lanSender = senderDeviceName ?? '';
                                      final lanTxId =
                                          await controller.dontProcess(
                                        _details['initialMessage'],
                                        (_details['transactionId']),
                                        _details['number'],
                                        _details['ussdDialed'],
                                        _details['amount'],
                                        _details['simSubId'],
                                        status: TransactionStatuses
                                            .forwardedPending,
                                        source: _details['source'],
                                        forwardingJobId: forwardingJobId,
                                        forwardingSenderDeviceName: lanSender,
                                        forwardingRecipientDeviceName:
                                            recipientDeviceName,
                                        forwardingTransport:
                                            ForwardingTransportKind.lan.name,
                                        canRetry: _details['canRetry'] == 1,
                                        reply:
                                            'Forwarding to $recipientDeviceName over LAN',
                                      );
                                      final delivered = lanTxId != null &&
                                          lanSender.isNotEmpty &&
                                          await controller
                                              .submitManualLanForwardingJob(
                                            transactionId: lanTxId,
                                            forwardingJobId: forwardingJobId,
                                            message:
                                                _details['initialMessage'] ??
                                                    '',
                                            messageId:
                                                (_details['transactionId'] ??
                                                        '')
                                                    .toString(),
                                            senderDeviceName: lanSender,
                                            recipientDeviceName:
                                                recipientDeviceName,
                                          );
                                      if (!context.mounted) return;
                                      await showSuccessDialog(
                                        context,
                                        text: delivered
                                            ? '$recipientDeviceName received the transaction over LAN. Waiting for confirmation.'
                                            : '$recipientDeviceName did not confirm receipt over LAN. The transaction was kept for retry.',
                                      );
                                      if (!context.mounted) return;
                                      Navigator.pop(context);
                                      return;
                                    }

                                    int? txId = await TransactionController()
                                        .dontProcess(
                                      _details['initialMessage'],
                                      (_details['transactionId']),
                                      _details['number'],
                                      _details['ussdDialed'],
                                      _details['amount'],
                                      _details['simSubId'],
                                      status:
                                          TransactionStatuses.forwardedPending,
                                      source: _details['source'],
                                      forwardingJobId: forwardingJobId,
                                      forwardingTransport:
                                          ForwardingTransportKind.online.name,
                                      canRetry: _details['canRetry'] == 1,
                                      reply:
                                          'Forwarding to ${device['device_name']}',
                                    );
                                    final storedRows = txId == null
                                        ? <Map<String, dynamic>>[]
                                        : await _sqliteService.queryCustom(
                                            'transactions',
                                            'id = ?',
                                            [txId],
                                            columns: ['id', 'forwardingJobId'],
                                          );
                                    debugPrint(
                                      'FORWARDED SMS STORED: '
                                      'localTransactionId=$txId, row=$storedRows',
                                    );

                                    debugPrint(
                                      'FORWARDED SMS SEND: '
                                      'transactionId=$txId, '
                                      'forwardingJobId=$forwardingJobId, '
                                      'sender=$senderDeviceName, '
                                      'recipient=$recipientDeviceName',
                                    );
                                    final result = await BackendService().post(
                                      '/api/fcm/send-secure',
                                      body: {
                                        'title': "BSAT Online Forwarding",
                                        'body': _details['initialMessage'],
                                        'senderDeviceName': senderDeviceName,
                                        'recipientDeviceName':
                                            recipientDeviceName,
                                        'data': {
                                          'type': 'forwarded_sms',
                                          'body': _details['initialMessage'],
                                          'transactionId': txId,
                                          'forwardingJobId': forwardingJobId,
                                          'forwardingStatus':
                                              ForwardingJobStatuses.pending,
                                          'title': "Forwarded Message",
                                          'senderDeviceName': senderDeviceName,
                                          'recipientDeviceName':
                                              recipientDeviceName,
                                        }
                                      },
                                    );

                                    if (result['success'] != true) {
                                      await _sqliteService.updateStuff(
                                        {
                                          'status': TransactionStatuses.error,
                                          'ussdReply':
                                              'Forwarding failed: Phone offline or server not reachable. Will retry later.',
                                        },
                                        'id = ?',
                                        [txId],
                                        'transactions',
                                      );

                                      if (!context.mounted) return;

                                      await showSuccessDialog(
                                        context,
                                        text:
                                            'Forwarding failed. The transaction was kept for retry.',
                                      );

                                      if (!context.mounted) return;
                                      Navigator.pop(context);
                                      return;
                                    }

                                    if (!context.mounted) return;

                                    await showSuccessDialog(
                                      context,
                                      text:
                                          'Forwarded to ${device['device_name']}. Waiting for confirmation.',
                                    );

                                    if (!context.mounted) return;
                                    Navigator.pop(context);
                                  }
                                },
                                Icon(
                                  Icons.send_outlined,
                                  color: Theme.of(context).indicatorColor,
                                  size: 14,
                                ),
                                "Forward (Online)",
                                context,
                                textSize: 13,
                              ),
                              toolButton(
                                () async {
                                  await showSuccessDialog(context,
                                      text: "Forwarding to 334");
                                  if (!context.mounted) return;
                                  await tillDoneDialogue(
                                      context, Text("Reversing message"),
                                      () async {
                                    String trimmedMessage =
                                        _details["initialMessage"]
                                                    .toString()
                                                    .length >
                                                160
                                            ? _details["initialMessage"]
                                                .toString()
                                                .substring(0, 160)
                                            : _details["initialMessage"]
                                                .toString();

                                    sendEvenInBackground('334', trimmedMessage);
                                  });
                                  return;
                                },
                                Icon(
                                  CupertinoIcons.exclamationmark_octagon,
                                  color: kErrorColor,
                                  size: 14,
                                ),
                                "Forward to 334",
                                context,
                                textSize: 13,
                              ),
                              toolButton(
                                () async {
                                  if ((await showConfirmDeleteDialog(
                                        context,
                                        title: 'Warning',
                                        message:
                                            'Are you sure you want to reverse this transaction?',
                                      ) ??
                                      false)) {
                                    if (!context.mounted) return;

                                    await tillDoneDialogue(
                                        context, Text("Reversing message"),
                                        () async {
                                      String trimmedMessage =
                                          _details["initialMessage"]
                                                      .toString()
                                                      .length >
                                                  160
                                              ? _details["initialMessage"]
                                                  .toString()
                                                  .substring(0, 160)
                                              : _details["initialMessage"]
                                                  .toString();

                                      sendEvenInBackground(
                                          '456', trimmedMessage);
                                    }).then((value) async {
                                      if (!context.mounted) return;

                                      if ((await showConfirmDeleteDialog(
                                            context,
                                            title: 'Done',
                                            message:
                                                'Delete this transaction too?',
                                            btnText: 'Delete',
                                          )) ??
                                          false) {
                                        if (!context.mounted) return;

                                        showLoadingDialog(context);
                                        await _sqliteService
                                            .deleteTransaction(_details["id"]);

                                        if (!context.mounted) return;

                                        if (Navigator.of(context).canPop()) {
                                          Navigator.pop(context);
                                          Navigator.pop(context);
                                        }
                                        showSuccessDialog(
                                          context,
                                          text: 'Transaction deleted',
                                        );
                                      }
                                      {}
                                    });
                                    return;
                                  }
                                },
                                Icon(
                                  CupertinoIcons.exclamationmark_octagon,
                                  color: kErrorColor,
                                  size: 14,
                                ),
                                "Reverse message",
                                context,
                                textSize: 13,
                              ),
                            ],
                          ),
                          const SizedBox(height: kPagePadding),

                          const Divider(height: 1),
                          const SizedBox(height: kPagePadding),

                          // --- Global Action Section ---
                          Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              toolButton(
                                () async {
                                  showLoadingDialog(context);

                                  await _sqliteService
                                      .deleteTransaction(_details["id"]);

                                  if (!context.mounted) return;

                                  Navigator.pop(context);
                                  Navigator.pop(context);
                                },
                                Icon(
                                  CupertinoIcons.trash,
                                  color: kErrorColor,
                                  size: 14,
                                ),
                                "Delete Transaction",
                                context,
                                textSize: 13,
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            // Previous / next, pinned below the content instead of floating
            // over it.
            Positioned(
              left: kPagePadding,
              right: kPagePadding,
              bottom: 12,
              child: Row(
                children: [
                  Expanded(
                    child: _buildEdgeNavButton(
                      context: context,
                      label: 'Previous',
                      icon: CupertinoIcons.chevron_left,
                      enabled: _previousTransactionId != null,
                      onPressed: () => _openAdjacentTransaction(
                        _previousTransactionId,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _buildEdgeNavButton(
                      context: context,
                      label: 'Next',
                      icon: CupertinoIcons.chevron_right,
                      iconAfterLabel: true,
                      enabled: _nextTransactionId != null,
                      onPressed: () => _openAdjacentTransaction(
                        _nextTransactionId,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openAdjacentTransaction(int? id) async {
    if (id == null) return;
    await Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (context) => SingleTransactionPage(id: id),
      ),
    );
  }

  Widget _buildEdgeNavButton({
    required BuildContext context,
    required String label,
    required IconData icon,
    required bool enabled,
    required VoidCallback onPressed,
    bool iconAfterLabel = false,
  }) {
    final theme = Theme.of(context);
    final iconWidget = Icon(icon, size: 16);
    return FilledButton.tonal(
      onPressed: enabled ? onPressed : null,
      style: FilledButton.styleFrom(
        backgroundColor: theme.colorScheme.surfaceContainerHighest,
        foregroundColor: theme.colorScheme.onSurface,
        disabledBackgroundColor: theme.cardColor,
        elevation: 3,
        shadowColor: Colors.black,
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (!iconAfterLabel) ...[iconWidget, const SizedBox(width: 6)],
          Flexible(child: Text(label, overflow: TextOverflow.ellipsis)),
          if (iconAfterLabel) ...[const SizedBox(width: 6), iconWidget],
        ],
      ),
    );
  }
}
