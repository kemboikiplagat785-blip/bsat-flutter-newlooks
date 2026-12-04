import 'dart:convert';

import 'package:bsat/services/business_stats.dart';
import 'package:bsat/components/dialogs/delete_ussd_dialog.dart';
import 'package:bsat/components/dialogs/make_offer_tutorial_dialog.dart';
import 'package:bsat/components/tool_button.dart';
import 'package:bsat/screens/online_management/search_device.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_accessibility_service/flutter_accessibility_service.dart';
import 'package:another_telephony/telephony.dart';

import '../../components/device_card.dart';
import '../../components/dialogs/accessibility_permission.dart';
import '../../controllers/transaction_controller.dart';
import '../../models/code_signature.dart';
import '../../services/lan/lan_peer_store.dart';
import '../../services/phone_service.dart';
import '../../services/sqlite_service.dart';
import '../../utils/constants.dart';
import '../../utils/forwarding_mode.dart';

class EditOfferPage extends StatefulWidget {
  final int ruleId;

  const EditOfferPage({
    super.key,
    this.ruleId = -1,
  });

  @override
  State<EditOfferPage> createState() => _EditOfferPageState();
}

class _EditOfferPageState extends State<EditOfferPage> {
  final TextEditingController _amountTextController = TextEditingController();

  /// What the bundle really costs; empty uses [_suggestedBundlePrice].
  final TextEditingController _bundlePriceController = TextEditingController();
  int? _suggestedBundlePrice;
  String _errorBundlePrice = '';

  /// Bingwa (*180*) offers: what a customer who already bought this offer
  /// today adds to get it again. Empty: repeats are sold as usual.
  final TextEditingController _repeatFeeController = TextEditingController();
  String _errorRepeatFee = '';
  final TextEditingController _codeTextController = TextEditingController();
  final TextEditingController _fallbackCodeTextController =
      TextEditingController();
  final TextEditingController _balanceCheckCodeTextController =
      TextEditingController();
  final TextEditingController _bongaPointsPerTransactionTextController =
      TextEditingController();
  final TextEditingController _offerNameController = TextEditingController();
  final List<Map<String, dynamic>> _codeEntries = [];
  final Set<String> _originalCodes = {};
  final TextEditingController signatureTestNumberController =
      TextEditingController();

  String activeUssdCode = '';

  final _sqliteService = SQLiteService();

  List sims = [];

  int _fromSim = -1;
  int _dialSim = -1;

  String _errorAmount = '';
  String _errorUSSDCode = '';

  bool _hasChanges = false;

  bool isAdvanced = false;
  bool isOneCall = false;
  bool usesBongaPoints = false;
  bool _isRecordingSignature = false;

  List<Map<String, dynamic>> forwardingDevices = [];

  bool _fromBothSims = true;
  bool _canRetry = false;

  List allOptions = [];

  Map thisData = {};
  List<Map<String, String>> importantSteps = [];

  CodeSignature signature = CodeSignature(
    id: null,
    ussdCodeId: null,
    usdCode: '',
    acceptedProcedure: null,
    lastProcedure: null,
    importantSteps: [],
    isActive: false,
    autoSwitch: true,
  );

  // Fills `n` while recording. The last step is never sent, so nothing is
  // bought for this number.
  static const int _signatureProbeNumber = 701135362;

  String _currentUssdCode() => _resolveActiveUssdCode(
        _codeEntries
            .where((entry) =>
                _entryController(entry, 'code').text.trim().isNotEmpty)
            .map((entry) => <String, dynamic>{
                  'code': _entryController(entry, 'code').text.trim(),
                  'startTime': _entryController(entry, 'start').text,
                  'endTime': _entryController(entry, 'end').text,
                })
            .toList(),
      ).trim();

  Future<void> _recordSignature() async {
    final messenger = ScaffoldMessenger.of(context);
    final code = _currentUssdCode();
    if (CodeSignature.codeSteps(code).length < 2) {
      messenger.showSnackBar(const SnackBar(
        content: Text('Enter the full USSD code of this offer first.'),
      ));
      return;
    }

    setState(() => _isRecordingSignature = true);
    final res = await PhoneService().makeAdvancedRequest(
      TransactionController().replaceNWithNumber(code, _signatureProbeNumber),
      _dialSim,
      isGettingSignature: true,
    );
    if (!mounted) return;

    final isComplete = res.length > 3 && res[3] == true;
    setState(() {
      _isRecordingSignature = false;
      if (isComplete) {
        signature = signature.copyWith(
          usdCode: code,
          acceptedProcedure: CodeSignature.procedureFromRecording(
            (res[2] as List).cast<Map<String, dynamic>>(),
            '0$_signatureProbeNumber',
          ),
          mightBeCompromised: false,
        );
        _hasChanges = true;
      }
    });

    messenger.showSnackBar(SnackBar(
      content: Text(isComplete
          ? 'Signature recorded. Check the steps, then save the offer.'
          : 'Recording did not reach the last step, so it was not kept. '
              'Last reply: ${res.isNotEmpty ? res[0] : ''}'),
    ));
  }

  Future<void> getAndProcessCards() async {
    final value = await Telephony.instance.getSubscriptionList();

    if (mounted) {
      setState(() {
        sims = value;
      });
    }
  }

  String _resolveActiveUssdCode(List<Map<String, dynamic>> variants) {
    if (variants.isEmpty) return '';

    final now = DateTime.now();
    final curMin = now.hour * 60 + now.minute;

    Map<String, dynamic>? fallback;

    int? parseTime(String value) {
      final parts = value.split(':');
      if (parts.length != 2) return null;

      final hour = int.tryParse(parts[0]);
      final minute = int.tryParse(parts[1]);

      if (hour == null ||
          minute == null ||
          hour < 0 ||
          hour > 23 ||
          minute < 0 ||
          minute > 59) {
        return null;
      }

      return hour * 60 + minute;
    }

    for (final variant in variants) {
      fallback ??= variant;

      final code = variant['code']?.toString() ?? '';
      if (code.isEmpty) continue;

      final start =
          (variant['startTime'] ?? variant['start'] ?? '').toString().trim();
      final end =
          (variant['endTime'] ?? variant['end'] ?? '').toString().trim();

      if (start.isEmpty && end.isEmpty) {
        return code;
      }

      final startMin = start.isEmpty ? null : parseTime(start);
      final endMin = end.isEmpty ? null : parseTime(end);

      if (start.isNotEmpty && startMin == null) continue;
      if (end.isNotEmpty && endMin == null) continue;

      if (startMin != null && endMin == null) {
        if (curMin >= startMin) return code;
        continue;
      }

      if (startMin == null && endMin != null) {
        if (curMin < endMin) return code;
        continue;
      }

      if (startMin != null && endMin != null) {
        final isActive = startMin <= endMin
            ? curMin >= startMin && curMin < endMin
            : curMin >= startMin || curMin < endMin;

        if (isActive) return code;
      }
    }

    return fallback?['code']?.toString() ?? '';
  }

  void getDevices() async {
    final devices = await _sqliteService.queryAll('forwardingDevices');
    // LAN-paired devices can run the alternative code too, without an Online
    // account or a forwarding rule. A device that is also an Online paired
    // device keeps running it Online, as it did before.
    final names = {for (final device in devices) device['device_name']};
    final whitelisted = {
      for (final row in await _sqliteService.queryAll('whitelistedDevices'))
        row['device_name']: row,
    };
    List<LanPeer> lanPeers = const [];
    try {
      lanPeers = await LanPeerStore().all();
    } catch (_) {}
    final lanDevices = [
      for (final peer in lanPeers)
        if (peer.isTrusted && names.add(peer.deviceName))
          whitelisted[peer.deviceName] ??
              {'device_name': peer.deviceName, 'forwarding_transport': 'lan'},
    ];
    if (mounted) {
      setState(() {
        forwardingDevices = [...devices, ...lanDevices];
      });
    }
  }

  static bool _isLanDevice(Map<String, dynamic> device) =>
      device['forwarding_transport'] == 'lan';

  static String _deviceSubtitle(Map<String, dynamic> device) =>
      _isLanDevice(device)
          ? 'LAN paired device'
          : device['owner_email']?.toString() ?? '';

  Map<String, dynamic> _createCodeEntry({
    String code = '',
    String start = '',
    String end = '',
    String alternativeUssdCode = '',
    String runAltOn = '',
    bool hasAlternativeCode = false,
    bool altIsAdvanced = false,
    String altDelaySeconds = '0',
  }) {
    final entry = <String, dynamic>{
      'code': TextEditingController(text: code),
      'start': TextEditingController(text: start),
      'end': TextEditingController(text: end),
      'alternativeUssdCode': TextEditingController(text: alternativeUssdCode),
      'runAltOn': TextEditingController(text: runAltOn),
      'altDelaySeconds': TextEditingController(text: altDelaySeconds),
      'hasAlternativeCode': hasAlternativeCode,
      'altIsAdvanced': altIsAdvanced,
    };

    for (final key in [
      'code',
      'start',
      'end',
      'alternativeUssdCode',
      'runAltOn',
      'altDelaySeconds',
    ]) {
      (entry[key] as TextEditingController).addListener(() {
        if (mounted) {
          setState(() => _hasChanges = true);
        } else {
          _hasChanges = true;
        }
      });
    }

    return entry;
  }

  TextEditingController _entryController(
    Map<String, dynamic> entry,
    String key,
  ) {
    return entry[key] as TextEditingController;
  }

  void _setEntryHasAlt(Map<String, dynamic> entry, bool value) {
    setState(() {
      // Turning it off keeps the code and its settings for turning it on
      // again; they are not used while it is off.
      entry['hasAlternativeCode'] = value;
      _hasChanges = true;
    });
  }

  void _setEntryAltAdvanced(Map<String, dynamic> entry, bool value) {
    setState(() {
      entry['altIsAdvanced'] = value;
      _hasChanges = true;
    });
  }

  void _removeCodeEntry(int index) {
    final entry = _codeEntries[index];
    _entryController(entry, 'code').dispose();
    _entryController(entry, 'start').dispose();
    _entryController(entry, 'end').dispose();
    _entryController(entry, 'alternativeUssdCode').dispose();
    _entryController(entry, 'runAltOn').dispose();
    _entryController(entry, 'altDelaySeconds').dispose();
    setState(() {
      _codeEntries.removeAt(index);
      _hasChanges = true;
    });
  }

  void _clearCodeEntries() {
    for (final entry in _codeEntries) {
      _entryController(entry, 'code').dispose();
      _entryController(entry, 'start').dispose();
      _entryController(entry, 'end').dispose();
      _entryController(entry, 'alternativeUssdCode').dispose();
      _entryController(entry, 'runAltOn').dispose();
      _entryController(entry, 'altDelaySeconds').dispose();
    }
    _codeEntries.clear();
  }

  Future<bool> checkAccessibilityPermission() async {
    final status =
        await FlutterAccessibilityService.isAccessibilityPermissionEnabled();

    if (status) {
      debugPrint("Accessibility permission is granted.");
      return true;
    } else {
      return await FlutterAccessibilityService.requestAccessibilityPermission();
    }
  }

  int? _parseAmount(String text) {
    final asInt = int.tryParse(text);
    if (asInt != null) return asInt;
    final asDouble = double.tryParse(text);
    if (asDouble != null) return asDouble.round();
    return null;
  }

  static const _invalidCodeMessage =
      'USSD code can only contain digits, *, # and n.';

  void _showFormError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<bool> checkForErrorsAndProceed() async {
    final int? parsedAmount = _parseAmount(_amountTextController.text);

    if (_amountTextController.text == '' || parsedAmount == null) {
      setState(() {
        _errorAmount = _amountTextController.text == ''
            ? " *Required"
            : " *Enter a valid whole number";
      });
      return false;
    } else {
      setState(() {
        _errorAmount = "";
      });
    }
    if (_fromSim < 0 && !_fromBothSims) {
      _showFormError('Select a SIM under "Received On".');
      return false;
    }
    // Validate code entries
    if (_codeEntries.isEmpty) {
      setState(() {
        _errorUSSDCode = " *Required";
      });
      return false;
    }

    for (var entry in _codeEntries) {
      final codeText = _entryController(entry, 'code').text;
      if (codeText.isEmpty) {
        setState(() {
          _errorUSSDCode = " *Required";
        });
        return false;
      }
      if (RegExp(r'[^0-9*n#]').hasMatch(codeText)) {
        _showFormError(_invalidCodeMessage);
        return false;
      }

      if (entry['hasAlternativeCode'] == true) {
        final altCode = _entryController(entry, 'alternativeUssdCode').text;
        if (altCode.isNotEmpty && RegExp(r'[^0-9*n#]').hasMatch(altCode)) {
          _showFormError('Alternative: $_invalidCodeMessage');
          return false;
        }

        final delayText = _entryController(entry, 'altDelaySeconds').text;
        try {
          parseAlternativeDelaySeconds(delayText);
        } on FormatException {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Alternative delay must be a whole number of seconds (0 or more).',
              ),
            ),
          );
          return false;
        }
      }
    }

    setState(() {
      _errorUSSDCode = '';
    });

    // Ensure no overlapping timeframes among codes for this offer
    if (_hasOverlappingCodeTimes()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Code timeframes overlap. Please adjust times.'),
        ),
      );
      return false;
    }

    if (_dialSim < 0) {
      _showFormError('Select a SIM under "Dial Using".');
      return false;
    }
    if (usesBongaPoints) {
      if (_balanceCheckCodeTextController.text == '') {
        // toast
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
                'Balance check USSD code is required when using bonga points.'),
          ),
        );
        return false;
      }
      if (_bongaPointsPerTransactionTextController.text == '' ||
          int.tryParse(_bongaPointsPerTransactionTextController.text) == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Valid bonga points per transaction is required when using bonga points.',
            ),
          ),
        );
        return false;
      }
      if (_fallbackCodeTextController.text == '') {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content:
                Text('Fallback USSD code is required when using bonga points.'),
          ),
        );
        return false;
      }
    }
    final bundlePriceText = _bundlePriceController.text.trim();
    final bundlePrice = int.tryParse(bundlePriceText);
    if (bundlePriceText.isNotEmpty &&
        (bundlePrice == null || bundlePrice <= 0)) {
      setState(
          () => _errorBundlePrice = 'Enter a whole number, or leave empty');
      return false;
    }
    setState(() => _errorBundlePrice = '');
    final repeatFeeText = _repeatFeeController.text.trim();
    final repeatFee = int.tryParse(repeatFeeText);
    if (repeatFeeText.isNotEmpty && (repeatFee == null || repeatFee < 0)) {
      setState(() => _errorRepeatFee = 'Enter a whole number, or leave empty');
      return false;
    }
    setState(() => _errorRepeatFee = '');
    await addCodeToDatabase(parsedAmount);
    return true;
  }

  bool _timeOverlapPairs(int aStart, int aEnd, int bStart, int bEnd) {
    List<List<int>> aRanges = [];
    if (aStart <= aEnd) {
      aRanges.add([aStart, aEnd]);
    } else {
      aRanges.add([aStart, 1440]);
      aRanges.add([0, aEnd]);
    }
    List<List<int>> bRanges = [];
    if (bStart <= bEnd) {
      bRanges.add([bStart, bEnd]);
    } else {
      bRanges.add([bStart, 1440]);
      bRanges.add([0, bEnd]);
    }

    for (var ar in aRanges) {
      for (var br in bRanges) {
        if (!(ar[1] <= br[0] || br[1] <= ar[0])) return true;
      }
    }
    return false;
  }

  bool _hasOverlappingCodeTimes() {
    for (int i = 0; i < _codeEntries.length; i++) {
      final ei = _codeEntries[i];
      final s1 = ei['start']?.text ?? '';
      final e1 = ei['end']?.text ?? '';
      if (s1.isEmpty || e1.isEmpty) continue;
      final aStart = int.tryParse(s1.split(':')[0]) ?? 0;
      final aMin = int.tryParse(s1.split(':')[1]) ?? 0;
      final aEnd = int.tryParse(e1.split(':')[0]) ?? 0;
      final aEndMin = int.tryParse(e1.split(':')[1]) ?? 0;
      final aStartM = aStart * 60 + aMin;
      final aEndM = aEnd * 60 + aEndMin;

      for (int j = i + 1; j < _codeEntries.length; j++) {
        final ej = _codeEntries[j];
        final s2 = ej['start']?.text ?? '';
        final e2 = ej['end']?.text ?? '';
        if (s2.isEmpty || e2.isEmpty) continue;
        final bStart = int.tryParse(s2.split(':')[0]) ?? 0;
        final bMin = int.tryParse(s2.split(':')[1]) ?? 0;
        final bEnd = int.tryParse(e2.split(':')[0]) ?? 0;
        final bEndMin = int.tryParse(e2.split(':')[1]) ?? 0;
        final bStartM = bStart * 60 + bMin;
        final bEndM = bEnd * 60 + bEndMin;

        if (_timeOverlapPairs(aStartM, aEndM, bStartM, bEndM)) return true;
      }
    }
    return false;
  }

  Future<void> addCodeToDatabase(int amount) async {
    int codeId = -1;
    final offerRow = {
      'amount': amount,
      'offerName': _offerNameController.text.isNotEmpty
          ? _offerNameController.text
          : 'Ksh $amount',
      'fromSim': _fromSim,
      'dialSim': _dialSim,
      'canRetry': _canRetry ? 1 : 0,
      'isAdvanced': isAdvanced ? 1 : 0,
      'isOneCall': isOneCall && !isAdvanced ? 1 : 0,
      'usesBongaPoints': usesBongaPoints ? 1 : 0,
      'fallbackCode': _fallbackCodeTextController.text,
      'balanceCheckCode': _balanceCheckCodeTextController.text,
      'bongaPointsPerTransaction':
          int.tryParse(_bongaPointsPerTransactionTextController.text) ?? 0,
      'bundlePrice': int.tryParse(_bundlePriceController.text.trim()),
      'repeatFee': int.tryParse(_repeatFeeController.text.trim()),
    };

    if (widget.ruleId >= 0) {
      codeId = widget.ruleId;

      await _sqliteService.updateStuff(
        offerRow,
        'id = ?',
        [widget.ruleId],
        'ussdCodes',
      );

      // } else {
      //   await _sqliteService.deleteStuff(
      //     widget.ruleId,
      //     'codeSignature',
      //   );
      // }

      // return;
    } else {
      codeId = await _sqliteService.insertStuff(
        {
          ...offerRow,
          'fromSim': -1,
          'enabled': 1,
        },
        'ussdCodes',
      );
    }

    // A recorded signature keeps the code it was recorded from.
    signature = signature.copyWith(
      ussdCodeId: codeId,
      usdCode: (signature.acceptedProcedure?.isNotEmpty ?? false)
          ? signature.usdCode
          : _currentUssdCode(),
    );

    if (signature.id != null && signature.id! >= 0) {
      await _sqliteService.updateStuff(
        signature.sqlSavableForm(),
        'id = ?',
        [signature.id!],
        'codeSignature',
      );
    } else {
      try {
        final id = await _sqliteService.insertStuff(
          signature.sqlSavableForm(),
          'codeSignature',
        );
        signature = signature.copyWith(id: id);
      } catch (e) {}
    }

    // if (hasAcceptedProcedure) {
    //   // CodeSignature signature = CodeSignature(
    //   //   ussdCodeId: newId,
    //   //   usdCode: code,
    //   //   acceptedProcedure: jsonEncode(acceptedProcedure),
    //   //   importantSteps: importantSteps,
    //   // );
    //   await _sqliteService.insertStuff(
    //     signature.sqlSavableForm(),
    //     'codeSignature',
    //   );
    // }

    _codeTextController.clear();
    _amountTextController.clear();
    _bundlePriceController.clear();
    _repeatFeeController.clear();
    _fallbackCodeTextController.clear();
    _balanceCheckCodeTextController.clear();
    _offerNameController.clear();
    // save variants: delete existing and insert new ones
    try {
      await _sqliteService
          .deleteWhere('ussdCodeVariants', 'ussdCodeId = ?', [codeId]);
    } catch (e) {}

    // prepare new variants list to insert
    final List<Map<String, dynamic>> newVariants = [];
    for (var entry in _codeEntries) {
      final codeText = _entryController(entry, 'code').text;
      final s = _entryController(entry, 'start').text;
      final e = _entryController(entry, 'end').text;
      if (codeText.isEmpty) continue;
      newVariants.add({
        'code': codeText,
        'start': s,
        'end': e,
        'hasAlternativeCode': entry['hasAlternativeCode'] == true,
        'alternativeUssdCode':
            _entryController(entry, 'alternativeUssdCode').text,
        'runAltOn': _entryController(entry, 'runAltOn').text,
        'altIsAdvanced': entry['altIsAdvanced'] == true,
        'altDelaySeconds': parseAlternativeDelaySeconds(
          _entryController(entry, 'altDelaySeconds').text,
        ),
      });
    }

    // insert new variants for this offer
    for (var nv in newVariants) {
      try {
        await _sqliteService.insertStuff(
          {
            'ussdCodeId': codeId,
            'code': nv['code'],
            'startTime': nv['start']!.isNotEmpty ? nv['start'] : null,
            'endTime': nv['end']!.isNotEmpty ? nv['end'] : null,
            ..._alternativeColumns(nv),
          },
          'ussdCodeVariants',
        );
      } catch (e) {}
    }

    activeUssdCode = _resolveActiveUssdCode(
      newVariants
          .map((nv) => {
                'code': nv['code'],
                'startTime': nv['start'],
                'endTime': nv['end'],
              })
          .toList(),
    );

    // propagate non-amount changes to other offers that originally shared any of the original codes
    final propagatedRow = Map<String, dynamic>.from(offerRow)
      ..remove('amount')
      ..remove('offerName')
      // An empty bundle price here must not clear the price set on the
      // others; a price typed here is given to them below.
      ..remove('bundlePrice')
      // Each amount on a shared code has its own repeat fee.
      ..remove('repeatFee');

    // Offers sold at different amounts on one USSD code (20 and 25) are one
    // bundle: they share its price.
    final bundlePrice = offerRow['bundlePrice'] as int?;
    if (bundlePrice != null) {
      final sharing = await _offersSharingCodes({
        ..._originalCodes,
        for (final nv in newVariants) nv['code'].toString(),
      });
      for (final otherId in sharing) {
        if (otherId == codeId) continue;
        try {
          await _sqliteService.updateStuff(
            {'bundlePrice': bundlePrice},
            'id = ?',
            [otherId],
            'ussdCodes',
          );
        } catch (e) {
          debugPrint('Bundle price not copied to offer $otherId: $e');
        }
      }
    }

    Set<int> affectedIds = {};
    if (_originalCodes.isNotEmpty) {
      final placeholders = List.filled(_originalCodes.length, '?').join(',');
      try {
        final rows = await _sqliteService.rawQueryInput(
            'SELECT DISTINCT ussdCodeId FROM ussdCodeVariants WHERE code IN ($placeholders)',
            _originalCodes.toList());
        for (var r in rows) {
          final otherId = r['ussdCodeId'] as int;
          if (otherId != codeId) affectedIds.add(otherId);
        }
      } catch (e) {}
    }

    for (var otherId in affectedIds) {
      try {
        await _sqliteService.updateStuff(
          {
            ...propagatedRow,
            'enabled': 1,
          },
          'id = ?',
          [otherId],
          'ussdCodes',
        );

        // replace their variants with the newVariants (keeping their amount unchanged)
        try {
          await _sqliteService
              .deleteWhere('ussdCodeVariants', 'ussdCodeId = ?', [otherId]);
        } catch (e) {}

        for (var nv in newVariants) {
          try {
            await _sqliteService.insertStuff(
              {
                'ussdCodeId': otherId,
                'code': nv['code'],
                'startTime': nv['start']!.isNotEmpty ? nv['start'] : null,
                'endTime': nv['end']!.isNotEmpty ? nv['end'] : null,
                ..._alternativeColumns(nv),
              },
              'ussdCodeVariants',
            );
          } catch (e) {}
        }
      } catch (e) {}
    }
    await _sqliteService.shareCodeSignature(signature);
    _hasChanges = false;
  }

  /// A variant's alternative-code columns. A turned-off alternative is not
  /// used, but what was typed is kept in `savedAlternative`, so turning it on
  /// again shows the same code and settings.
  static Map<String, dynamic> _alternativeColumns(Map<String, dynamic> nv) {
    final on = nv['hasAlternativeCode'] == true;
    final code = (nv['alternativeUssdCode'] ?? '').toString();
    final runAltOn = (nv['runAltOn'] ?? '').toString();
    final saved = !on && code.trim().isNotEmpty
        ? jsonEncode({
            'alternativeUssdCode': code,
            'runAltOn': runAltOn,
            'altIsAdvanced': nv['altIsAdvanced'] == true,
            'altDelaySeconds': nv['altDelaySeconds'] ?? 0,
          })
        : null;
    return {
      'alternativeUssdCode': on && code.isNotEmpty ? code : null,
      'runAltOn': on && runAltOn.isNotEmpty ? runAltOn : null,
      'altIsAdvanced': on && nv['altIsAdvanced'] == true ? 1 : 0,
      'altDelaySeconds': on ? nv['altDelaySeconds'] : 0,
      'savedAlternative': saved,
    };
  }

  /// The turned-off alternative kept in [variant]'s `savedAlternative`.
  static Map<String, dynamic>? _savedAlternative(Map<String, dynamic> variant) {
    final raw = variant['savedAlternative']?.toString() ?? '';
    if (raw.isEmpty) return null;
    try {
      final saved = jsonDecode(raw);
      return saved is Map ? Map<String, dynamic>.from(saved) : null;
    } catch (_) {
      return null;
    }
  }

  /// The offers with a USSD code in [codes] (case and spaces ignored).
  Future<Set<int>> _offersSharingCodes(Set<String> codes) async {
    final wanted = {
      for (final code in codes)
        if (code.trim().isNotEmpty) code.trim().toLowerCase(),
    }.toList();
    if (wanted.isEmpty) return {};
    try {
      final rows = await _sqliteService.rawQueryInput(
        'SELECT DISTINCT ussdCodeId FROM ussdCodeVariants '
        'WHERE LOWER(TRIM(code)) IN (${List.filled(wanted.length, '?').join(',')})',
        wanted,
      );
      return {
        for (final row in rows)
          if (int.tryParse(row['ussdCodeId']?.toString() ?? '') case final id?)
            id,
      };
    } catch (e) {
      return {};
    }
  }

  /// The bundle price set on another offer that dials one of [codes].
  Future<int?> _sharedBundlePrice(Set<String> codes) async {
    for (final id in await _offersSharingCodes(codes)) {
      if (id == widget.ruleId) continue;
      final rows = await _sqliteService.queryCustom(
        'ussdCodes',
        'id = ?',
        [id],
        columns: ['bundlePrice'],
        limit: 1,
      );
      final price = int.tryParse(
          rows.firstOrNull?['bundlePrice']?.toString() ?? '');
      if (price != null && price > 0) return price;
    }
    return null;
  }

  bool ussdSyntaxHaasError() {
    RegExp regex = RegExp(r'[^0-9*n#]');

    return regex.hasMatch(_codeTextController.text);
  }

  Future<void> processData() async {
    thisData = (await _sqliteService.queryCustom(
      'ussdCodes',
      'id = ?',
      [widget.ruleId],
      limit: 1,
    ))
        .first;
    _amountTextController.text = thisData['amount'].toString();
    _bundlePriceController.text = thisData['bundlePrice']?.toString() ?? '';
    _repeatFeeController.text = thisData['repeatFee']?.toString() ?? '';
    _suggestedBundlePrice =
        await BusinessStats.suggestedPriceFor(widget.ruleId);
    _offerNameController.text =
        thisData['offerName'] ?? 'Ksh ${thisData['amount']}';
    // load variants for this ussd code row
    _clearCodeEntries();
    List<Map<String, dynamic>> variants = [];
    try {
      variants = await _sqliteService.queryCustom(
        'ussdCodeVariants',
        'ussdCodeId = ?',
        [widget.ruleId],
      );
    } catch (e) {}

    activeUssdCode = _resolveActiveUssdCode(variants);

    if (variants.isEmpty) {
      _codeEntries.add(
        _createCodeEntry(
          alternativeUssdCode: thisData['alternativeUssdCode'] ?? '',
          runAltOn: thisData['runAltOn'] ?? '',
          altIsAdvanced: (thisData['altIsAdvanced'] != null)
              ? thisData['altIsAdvanced'] == 1
              : false,
          hasAlternativeCode:
              (thisData['alternativeUssdCode'] ?? '').toString().isNotEmpty,
          altDelaySeconds: (thisData['altDelaySeconds'] ??
                  legacyAlternativeDelayMinutesToSeconds(
                    thisData['altDelayMinutes'],
                  ))
              .toString(),
        ),
      );
    } else {
      for (var v in variants) {
        final altOn = (v['alternativeUssdCode'] ?? '').toString().isNotEmpty;
        // Turned off: show what was typed, ready to turn on again.
        final saved = altOn ? null : _savedAlternative(v);
        _codeEntries.add(
          saved != null
              ? _createCodeEntry(
                  code: v['code'] ?? '',
                  start: v['startTime'] ?? '',
                  end: v['endTime'] ?? '',
                  alternativeUssdCode:
                      saved['alternativeUssdCode']?.toString() ?? '',
                  runAltOn: saved['runAltOn']?.toString() ?? '',
                  hasAlternativeCode: false,
                  altIsAdvanced: saved['altIsAdvanced'] == true,
                  altDelaySeconds:
                      (saved['altDelaySeconds'] ?? 0).toString(),
                )
              : _createCodeEntry(
                  code: v['code'] ?? '',
                  start: v['startTime'] ?? '',
                  end: v['endTime'] ?? '',
                  alternativeUssdCode: v['alternativeUssdCode'] ?? '',
                  runAltOn: v['runAltOn'] ?? '',
                  hasAlternativeCode: altOn,
                  altIsAdvanced: (v['altIsAdvanced'] != null)
                      ? v['altIsAdvanced'] == 1
                      : false,
                  altDelaySeconds: (v['altDelaySeconds'] ??
                          legacyAlternativeDelayMinutesToSeconds(
                            v['altDelayMinutes'],
                          ))
                      .toString(),
                ),
        );
        if ((v['code'] ?? '').toString().isNotEmpty) {
          _originalCodes.add(v['code'].toString());
        }
      }
    }
    // No price of its own: show the one set on an offer with the same code.
    if (_bundlePriceController.text.trim().isEmpty) {
      final shared = await _sharedBundlePrice(_originalCodes);
      if (shared != null) _bundlePriceController.text = '$shared';
    }
    _fromSim = thisData['fromSim'];
    _dialSim = thisData['dialSim'];
    _canRetry = thisData['canRetry'] == 1;
    isAdvanced =
        (thisData['isAdvanced'] != null) ? thisData['isAdvanced'] == 1 : false;
    isOneCall = thisData['isOneCall'] == 1;

    _fromBothSims = _fromSim < 0 ? true : false;
    usesBongaPoints = (thisData['usesBongaPoints'] != null)
        ? thisData['usesBongaPoints'] == 1
        : false;
    _fallbackCodeTextController.text = thisData['fallbackCode'] ?? '';
    _balanceCheckCodeTextController.text =
        thisData['balanceCheckCode'] ?? '*126*7*1#';
    _bongaPointsPerTransactionTextController.text =
        (thisData['bongaPointsPerTransaction'] != null)
            ? thisData['bongaPointsPerTransaction'].toString()
            : '60';

    final signatureRows = (await _sqliteService.queryCustom(
      'codeSignature',
      'ussdCodeId = ?',
      [widget.ruleId],
    ))
        .map(CodeSignature.fromMap)
        .toList();

    // Each code has its own signature, shared by the offers dialing it; the
    // switches carry over to a code that has not been recorded yet.
    final ownRow = signatureRows
        .where((row) => row.matchesCode(activeUssdCode))
        .firstOrNull;
    final codeSignature =
        await _sqliteService.codeSignatureFor(widget.ruleId, activeUssdCode);
    final loadedSignature =
        codeSignature?.forOffer(widget.ruleId, rowId: ownRow?.id);
    final switches = signatureRows.firstOrNull;

    if (mounted) {
      setState(() {
        signature = loadedSignature ??
            signature.copyWith(
              ussdCodeId: widget.ruleId,
              usdCode: activeUssdCode,
              isActive: switches?.isActive ?? false,
              autoSwitch: switches?.autoSwitch ?? false,
            );
        importantSteps = signature.importantSteps;
      });
    }
  }

  List<Widget> _signatureNotes() {
    final recorded = signature.acceptedProcedure?.isNotEmpty ?? false;
    final notes = [
      if (signature.mightBeCompromised == true)
        'Safaricom\'s menu changed since this was recorded, and purchases are '
            'being stopped. Fix the USSD code if needed, then record again and '
            'check that the steps show the right package.',
      if (!signature.isUsableFor(_currentUssdCode()))
        recorded
            ? 'This signature is not for the current USSD code. It is not '
                'protecting this offer until you record it again.'
            : 'Not recorded yet. Click below to record each step of this code. '
                'The last step is not sent, so nothing is bought.',
      if (!isAdvanced)
        'Signatures only protect offers dialed as Advanced USSD.',
    ];
    return [
      for (final note in notes)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Text(note, style: const TextStyle(color: kWarningColor)),
        ),
    ];
  }

  void _addChangeListeners() {
    _amountTextController.addListener(() => setState(() => _hasChanges = true));
    _bundlePriceController
        .addListener(() => setState(() => _hasChanges = true));
    _repeatFeeController.addListener(() => setState(() => _hasChanges = true));
    _codeTextController.addListener(() => setState(() => _hasChanges = true));
    _fallbackCodeTextController
        .addListener(() => setState(() => _hasChanges = true));
    _balanceCheckCodeTextController
        .addListener(() => setState(() => _hasChanges = true));
    _bongaPointsPerTransactionTextController
        .addListener(() => setState(() => _hasChanges = true));
    signatureTestNumberController
        .addListener(() => setState(() => _hasChanges = true));
    _offerNameController.addListener(() => setState(() => _hasChanges = true));
    // ensure at least one code entry exists
    if (_codeEntries.isEmpty) {
      _codeEntries.add(_createCodeEntry());
    }
  }

  @override
  void dispose() {
    _amountTextController.dispose();
    _bundlePriceController.dispose();
    _repeatFeeController.dispose();
    _codeTextController.dispose();
    _fallbackCodeTextController.dispose();
    _balanceCheckCodeTextController.dispose();
    _bongaPointsPerTransactionTextController.dispose();
    signatureTestNumberController.dispose();
    _offerNameController.dispose();
    _clearCodeEntries();
    super.dispose();
  }

  Future<void> _handleBackPress() async {
    if (!_hasChanges) {
      Navigator.pop(context);
      return;
    }

    final shouldSave = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: const Text('Unsaved Changes'),
        content: const Text('Do you want to save your changes before leaving?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Discard'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Save', style: TextStyle(color: kPrimaryColor)),
          ),
        ],
      ),
    );

    if (shouldSave == true) {
      final saved = await checkForErrorsAndProceed();
      if (saved && mounted) {
        Navigator.pop(context);
      }
    } else if (shouldSave == false && mounted) {
      Navigator.pop(context);
    }
  }

  @override
  void initState() {
    super.initState();

    getAndProcessCards();
    getDevices();
    _addChangeListeners();

    if (widget.ruleId >= 0) {
      // Loading fills the fields, which fires their change listeners. Only
      // once loading is done is the form known to be unchanged; clearing the
      // flag before that made every offer ask to "save changes" on the way
      // out, even when nothing was touched.
      processData().whenComplete(() {
        if (mounted) {
          setState(() => _hasChanges = false);
        } else {
          _hasChanges = false;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) async {
        // Also called after this page has popped; popping again would leave
        // My Offers too.
        if (didPop) return;
        _handleBackPress();
      },
      child: SafeArea(
        child: Scaffold(
          backgroundColor: theme.scaffoldBackgroundColor,
          appBar: AppBar(
            leading: IconButton(
              icon: const Icon(CupertinoIcons.back, size: 20),
              onPressed: _handleBackPress,
            ),
            title: Text(
              widget.ruleId < 0 ? 'New Entry' : 'Edit Entry',
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
            actions: [
              if (widget.ruleId >= 0)
                IconButton(
                  icon: const Icon(CupertinoIcons.trash,
                      color: kErrorColor, size: 20),
                  onPressed: () =>
                      deleteUssdDialog(context, widget.ruleId, 'ussdCodes')
                          .then(
                    (value) {
                      if (context.mounted) Navigator.pop(context);
                    },
                  ),
                ),
            ],
            elevation: 0,
            backgroundColor: Colors.transparent,
          ),
          body: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            children: [
              _buildSectionTitle('Basics'),
              _buildGroup([
                Padding(
                  padding: kPagePaddingInsets,
                  child: Row(children: [Text('On Receiving')]),
                ),
                _buildInputTile(
                  label: 'Amount (Ksh)',
                  controller: _amountTextController,
                  keyboardType: TextInputType.number,
                  errorText: _errorAmount.isEmpty ? null : _errorAmount,
                  icon: CupertinoIcons.money_dollar,
                ),
                _buildInputTile(
                  label: 'Bundle price (Ksh)',
                  controller: _bundlePriceController,
                  keyboardType: TextInputType.number,
                  hint: _suggestedBundlePrice?.toString(),
                  helperText: 'What Safaricom charges for the bundle. Selling '
                      'above it adds the difference to your profit in '
                      'Business insights. Empty: '
                      '${_suggestedBundlePrice != null ? 'Ksh $_suggestedBundlePrice, ' : ''}'
                      'the cheapest offer dialing the same code.',
                  errorText:
                      _errorBundlePrice.isEmpty ? null : _errorBundlePrice,
                  icon: CupertinoIcons.tag_circle,
                ),
                _buildInputTile(
                  label: 'Repeat purchase fee (Ksh)',
                  controller: _repeatFeeController,
                  keyboardType: TextInputType.number,
                  hint: 'e.g. 1',
                  helperText: 'Bingwa (*180*) codes only. Safaricom pays '
                      'commission only on the first sale of the day, so a '
                      'customer who already bought this offer today is not '
                      'sold it again at once: the payment is kept as Second '
                      'Attempt and they get your Second Attempt reply, asking '
                      'for this amount more. When it arrives the offer is '
                      'sent. If it never does, the offer is sent at midnight, '
                      'as the first sale of the new day. Empty: sold as usual, '
                      'even twice in one day.',
                  errorText: _errorRepeatFee.isEmpty ? null : _errorRepeatFee,
                  icon: CupertinoIcons.repeat,
                ),
                _buildInputTile(
                  label: 'Offer Name',
                  controller: _offerNameController,
                  hint: '1gb 24hrs',
                  icon: CupertinoIcons.tag,
                ),
                _buildSimSelector(
                  label: 'Received On',
                  selectedSimId: _fromSim,
                  isBoth: _fromBothSims,
                  onSelect: (id, both) => setState(() {
                    _fromSim = id;
                    _fromBothSims = both;
                  }),
                ),
                const Divider(),
                Padding(
                  padding: kPagePaddingInsets,
                  child: Row(children: [Text('Dial')]),
                ),
                // Multiple USSD codes with per-code start/end times
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('USSD Codes',
                          style: const TextStyle(fontWeight: FontWeight.w700)),
                      const SizedBox(height: 8),
                      if (_errorUSSDCode.isNotEmpty)
                        Text(_errorUSSDCode,
                            style: const TextStyle(color: Colors.red)),
                      const SizedBox(height: 8),
                      ..._codeEntries.asMap().entries.map((e) {
                        final idx = e.key;
                        final entry = e.value;
                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: Theme.of(context).cardColor,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: TextField(
                                      controller:
                                          _entryController(entry, 'code'),
                                      decoration: InputDecoration(
                                        labelText: 'USSD Code',
                                        hintText: '*180*5*2*n#',
                                        border: InputBorder.none,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    icon: const Icon(CupertinoIcons.trash,
                                        color: kErrorColor),
                                    onPressed: () {
                                      _removeCodeEntry(idx);
                                    },
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                      child: _buildTimeTile(
                                          label: 'Start',
                                          controller: _entryController(
                                              entry, 'start'))),
                                  const SizedBox(width: 8),
                                  Expanded(
                                      child: _buildTimeTile(
                                          label: 'End',
                                          controller:
                                              _entryController(entry, 'end'))),
                                ],
                              ),
                              const SizedBox(height: 8),
                              _buildSwitchTile(
                                label: 'Has Alternative Code',
                                value: entry['hasAlternativeCode'] == true,
                                onChanged: (val) => _setEntryHasAlt(entry, val),
                              ),
                              if (entry['hasAlternativeCode'] == true) ...[
                                Padding(
                                  padding: kPagePaddingInsets,
                                  child: const Text(
                                      'Use this alternative only while the variant is active.'),
                                ),
                                _buildInputTile(
                                  label: 'Alternative USSD Code',
                                  controller: _entryController(
                                      entry, 'alternativeUssdCode'),
                                  hint: '*180*5*2*n#',
                                  icon: CupertinoIcons.number,
                                ),
                                _buildSwitchTile(
                                  label: 'Alternative Code is Advanced',
                                  value: entry['altIsAdvanced'] == true,
                                  onChanged: (val) =>
                                      _setEntryAltAdvanced(entry, val),
                                ),
                                _buildInputTile(
                                  label: 'Alternative USSD Delay (seconds)',
                                  controller: _entryController(
                                      entry, 'altDelaySeconds'),
                                  hint: '0 = run immediately on failure',
                                  keyboardType: TextInputType.number,
                                  icon: CupertinoIcons.timer,
                                ),
                                _buildRunAltOnSelector(entry),
                              ],
                            ],
                          ),
                        );
                      }),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () {
                            setState(() {
                              _codeEntries.add(_createCodeEntry());
                              _hasChanges = true;
                            });
                          },
                          icon: const Icon(CupertinoIcons.plus),
                          label: const Text('Add Code'),
                        ),
                      ),
                    ],
                  ),
                ),
                _buildSimSelector(
                  label: 'Dial Using',
                  selectedSimId: _dialSim,
                  isBoth: false,
                  onSelect: (id, _) => setState(() => _dialSim = id),
                ),
                const Divider(),
                _buildSwitchTile(
                  label: 'Advanced USSD',
                  value: isAdvanced,
                  onChanged: (val) {
                    if (val) showAccessibilityPermissionDialog(context);
                    _hasChanges = true;
                    setState(() => isAdvanced = val);
                  },
                ),
                if (!isAdvanced) ...[
                  const Divider(),
                  _buildSwitchTile(
                    label: 'Run in one call, screen off',
                    value: isOneCall,
                    onChanged: (val) {
                      if (val) showAccessibilityPermissionDialog(context);
                      _hasChanges = true;
                      setState(() => isOneCall = val);
                    },
                  ),
                ],
              ]),

              _buildSectionTitle('Error detection and avoidance'),
              _buildGroup([
                _buildSwitchTile(
                  label: 'Auto-Retry on Error',
                  value: _canRetry,
                  onChanged: (val) {
                    _hasChanges = true;
                    setState(() => _canRetry = val);
                  },
                ),
                const Divider(height: 1),
                _buildSwitchTile(
                  label: 'Uses Bonga Points',
                  value: usesBongaPoints,
                  onChanged: (val) {
                    _hasChanges = true;
                    setState(() => usesBongaPoints = val);
                  },
                ),
                if (usesBongaPoints) ...[
                  Padding(
                    padding: kPagePaddingInsets,
                    child: Text(
                      'Configure the USSD codes and points required for using bonga points as a fallback when you doen\'t have enough bonga points to complete the transaction.',
                      style: TextStyle(
                        color: Theme.of(context).hintColor,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  _buildInputTile(
                    label:
                        'Emergency USSD Code (if bonga points balance too low)',
                    controller: _fallbackCodeTextController,
                    hint: 'Emergency USSD',
                    icon: CupertinoIcons.refresh_circled,
                  ),
                  _buildInputTile(
                    label: 'USSD Balance Check',
                    controller: _balanceCheckCodeTextController,
                    icon: CupertinoIcons.graph_square,
                  ),
                  _buildInputTile(
                    label: 'Points deducted per Transaction',
                    controller: _bongaPointsPerTransactionTextController,
                    keyboardType: TextInputType.number,
                    icon: CupertinoIcons.bolt_fill,
                  ),
                ],
                const Divider(),
                _buildSwitchTile(
                  label: 'Signature',
                  subtitle:
                      'Teach the app to recognize this code\'s USSD responses to detect harmful changes',
                  value: signature.isActive ?? false,
                  onChanged: (val) => setState(() {
                    signature = signature.copyWith(isActive: val);
                    _hasChanges = true;
                  }),
                ),
                if (signature.isActive == true) ...[
                  Column(
                    children: [
                      _buildSwitchTile(
                        label: 'Auto switch ',
                        subtitle:
                            'When USSD process is changed by Safaricom, use the new USSD code as detected by the app',
                        value: signature.autoSwitch ?? true,
                        onChanged: (val) {
                          _hasChanges = true;
                          setState(() {
                            signature = signature.copyWith(autoSwitch: val);
                          });
                        },
                      ),
                      ..._signatureNotes(),
                      if (signature.acceptedProcedure != null &&
                          signature.acceptedProcedure!.isNotEmpty)
                        Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.all(16.0),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(20),
                                child: Container(
                                  padding: const EdgeInsets.all(16.0),
                                  decoration: BoxDecoration(
                                    // 2. The Glass Tint (Semi-transparent white)
                                    borderRadius: BorderRadius.circular(20),
                                    // 3. The "Shine" Border
                                    border: Border.all(
                                      color: Theme.of(context).hintColor,
                                      width: 1.5,
                                    ),
                                  ),
                                  child: Column(
                                    children: [
                                      // Header Row
                                      Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.spaceBetween,
                                        children: [
                                          const Text(
                                            'Step',
                                          ),
                                          Text(
                                            'Input',
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 10),
                                      const Divider(),

                                      ...signature.acceptedProcedure!.map((e) {
                                        return Padding(
                                          padding: kPagePaddingInsets,
                                          child: Row(
                                            mainAxisAlignment:
                                                MainAxisAlignment.spaceBetween,
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  CodeSignature.chosenLabel(
                                                        e,
                                                      ) ??
                                                      'Typed input',
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              Text(
                                                e['choice'].toString(),
                                              ),
                                            ],
                                          ),
                                        );
                                      }),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      Container(
                        margin: const EdgeInsets.all(16.0),
                        decoration: BoxDecoration(
                          // color: Theme.of(context).cardColor,
                          borderRadius: BorderRadius.circular(kBorderRadius),
                          border: Border.all(
                            color: Theme.of(context)
                                .dividerColor
                                .withValues(alpha: 0.1),
                          ),
                        ),
                        child: toolButton(
                          () {
                            if (!_isRecordingSignature) _recordSignature();
                          },
                          Icon(
                            CupertinoIcons.shield_lefthalf_fill,
                            color: kWarningColor,
                          ),
                          _isRecordingSignature
                              ? "Recording, please wait..."
                              : "Click to Edit Signature",
                          context,
                        ),
                      ),
                    ],
                  ),
                ],
              ]),
              const SizedBox(height: 32),

              // Action Buttons
              Row(
                children: [
                  Expanded(
                    child: TextButton(
                      onPressed: () => makeOfferTutorialDialog(context),
                      child: Text(
                        'Need Help?',
                        style: TextStyle(
                          color: Theme.of(context).hintColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: kPrimaryColor,
                        foregroundColor: Colors.white,
                        // minimumSize: const Offset(0, 56),
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16)),
                      ),
                      onPressed: () {
                        // HapticFeedback.mediumImpact();
                        checkForErrorsAndProceed().then(
                          (value) {
                            if (value && context.mounted) Navigator.pop(context);
                          },
                        );
                      },
                      child: const Text('Save Rule',
                          style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 40),
            ],
          ),
        ),
      ),
    );
  }

  // --- UI Construction Helpers ---

  Widget _buildSectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8, top: 24),
      child: Text(
        title.toUpperCase(),
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          letterSpacing: 1.2,
          color: kIndigoColor,
        ),
      ),
    );
  }

  Widget _buildGroup(List<Widget> children) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
            color: Theme.of(context).dividerColor.withValues(alpha: 0.05)),
      ),
      child: Column(children: children),
    );
  }

  Widget _buildInputTile({
    required String label,
    required TextEditingController controller,
    String? hint,
    IconData? icon,
    TextInputType? keyboardType,
    String? errorText,
    String? helperText,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: TextField(
        controller: controller,
        keyboardType: keyboardType,
        style: const TextStyle(fontWeight: FontWeight.w600),
        decoration: InputDecoration(
          icon:
              icon != null ? Icon(icon, size: 20, color: kPrimaryColor) : null,
          labelText: label,
          hintText: hint,
          errorText: errorText,
          helperText: helperText,
          helperMaxLines: 12,
          labelStyle: const TextStyle(fontSize: 14),
          border: InputBorder.none,
          floatingLabelBehavior: FloatingLabelBehavior.auto,
        ),
      ),
    );
  }

  Widget _buildTimeTile(
      {required String label, required TextEditingController controller}) {
    return InkWell(
      onTap: () async {
        // parse current value
        int initHour = 0;
        int initMinute = 0;
        if (controller.text.isNotEmpty && controller.text.contains(':')) {
          try {
            initHour = int.parse(controller.text.split(':')[0]);
            initMinute = int.parse(controller.text.split(':')[1]);
          } catch (e) {}
        }

        int selectedHour = initHour;
        int selectedMinute = initMinute;

        await showModalBottomSheet(
          context: context,
          isScrollControlled: false,
          backgroundColor: Theme.of(context).cardColor,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
          ),
          builder: (ctx) {
            return SizedBox(
              height: 300,
              child: Column(
                children: [
                  Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: () {
                            Navigator.of(ctx).pop();
                            setState(() {
                              controller.text = '';
                              _hasChanges = true;
                            });
                          },
                          child: const Text('Clear'),
                        ),
                        Text(label,
                            style:
                                const TextStyle(fontWeight: FontWeight.w700)),
                        TextButton(
                          onPressed: () {
                            final hh = selectedHour.toString().padLeft(2, '0');
                            final mm =
                                selectedMinute.toString().padLeft(2, '0');
                            setState(() {
                              controller.text = '$hh:$mm';
                              _hasChanges = true;
                            });
                            Navigator.of(ctx).pop();
                          },
                          child: const Text('Set'),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: CupertinoPicker(
                            scrollController: FixedExtentScrollController(
                                initialItem: selectedHour),
                            itemExtent: 32,
                            onSelectedItemChanged: (i) => selectedHour = i,
                            children: List.generate(
                                24,
                                (i) => Center(
                                    child: Text(i.toString().padLeft(2, '0')))),
                          ),
                        ),
                        Expanded(
                          child: CupertinoPicker(
                            scrollController: FixedExtentScrollController(
                                initialItem: selectedMinute),
                            itemExtent: 32,
                            onSelectedItemChanged: (i) => selectedMinute = i,
                            children: List.generate(
                                60,
                                (i) => Center(
                                    child: Text(i.toString().padLeft(2, '0')))),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            );
          },
        );
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label,
                    style: const TextStyle(fontWeight: FontWeight.w700)),
                const SizedBox(height: 6),
                Text(
                  controller.text.isNotEmpty ? controller.text : 'Any time',
                  style: TextStyle(color: Theme.of(context).hintColor),
                ),
              ],
            ),
            const Icon(CupertinoIcons.clock, color: kPrimaryColor),
          ],
        ),
      ),
    );
  }

  Widget _buildSwitchTile({
    required String label,
    required bool value,
    String? subtitle,
    required Function(bool) onChanged,
  }) {
    return SwitchListTile(
      value: value,
      onChanged: onChanged,
      activeThumbColor: kPrimaryColor,
      subtitle: subtitle != null
          ? Text(
              subtitle,
              style: TextStyle(
                // fontSize: 12,
                fontWeight: FontWeight.w100,
                color: Theme.of(context).hintColor,
              ),
            )
          : null,
      title: Text(
        label,
        style: const TextStyle(
          // fontSize: 15,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _buildSimSelector(
      {required String label,
      required int selectedSimId,
      required bool isBoth,
      required Function(int, bool) onSelect}) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label,
              style: const TextStyle(
                  fontSize: 12,
                  color: kGrayColor,
                  fontWeight: FontWeight.w600)),
          // Full width, so the group stays left-aligned however few chips
          // the Wrap holds.
          const SizedBox(width: double.infinity, height: 12),
          Wrap(
            runSpacing: 8,
            children: [
              ...sims.map((s) {
                bool isSelected = !isBoth && s.subscriptionId == selectedSimId;
                return GestureDetector(
                  onTap: () => onSelect(s.subscriptionId, false),
                  child: Container(
                    margin: const EdgeInsets.only(right: 8),
                    padding:
                        const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: isSelected
                          ? kPrimaryColor.withValues(alpha: 0.1)
                          : Colors.transparent,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                          color: isSelected
                              ? kPrimaryColor
                              : kGrayColor.withValues(alpha: 0.2)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.sim_card,
                            size: 14, color: isSelected ? kPrimaryColor : null),
                        const SizedBox(width: 4),
                        Text(s.displayName,
                            style: TextStyle(
                                color: isSelected ? kPrimaryColor : null,
                                fontWeight: FontWeight.bold)),
                      ],
                    ),
                  ),
                );
              }),
              GestureDetector(
                onTap: () => onSelect(-1, true),
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: isBoth
                        ? kPrimaryColor.withValues(alpha: 0.1)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                        color: isBoth
                            ? kPrimaryColor
                            : kGrayColor.withValues(alpha: 0.2)),
                  ),
                  child: Text('Both',
                      style: TextStyle(
                          color: isBoth ? kPrimaryColor : kGrayColor,
                          fontWeight: FontWeight.bold)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  void showDevicePicker(TextEditingController controller) {
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Select Device'),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(
              shrinkWrap: true,
              children: [
                ListTile(
                  leading: const Icon(CupertinoIcons.device_phone_portrait),
                  title: const Text('This Device'),
                  onTap: () {
                    setState(() {
                      controller.text = '';
                      _hasChanges = true;
                    });
                    Navigator.pop(context);
                  },
                ),
                ...forwardingDevices.map(
                  (device) {
                    return ListTile(
                      leading: Icon(
                          _isLanDevice(device) ? Icons.wifi : Icons.devices),
                      title: Text(device['device_name'] ?? 'Unknown'),
                      subtitle: Text(_deviceSubtitle(device)),
                      onTap: () {
                        setState(() {
                          controller.text = device['device_name'];
                          _hasChanges = true;
                        });
                        Navigator.pop(context);
                      },
                    );
                  },
                ),
                // add device icon
                IconButton(
                  icon: const Icon(CupertinoIcons.plus_app),
                  onPressed: () async {
                    // open device management screen
                    var device = await Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (context) => SearchDevicePage(),
                      ),
                    );

                    if (device != null && context.mounted) {
                      Navigator.pop(context); // close the picker dialog
                      setState(() {
                        controller.text = device['device_name'];
                        _hasChanges = true;
                      });
                    }
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildRunAltOnSelector(Map<String, dynamic> entry) {
    final controller = _entryController(entry, 'runAltOn');
    Map<String, dynamic>? selectedDevice;
    if (controller.text.isNotEmpty) {
      try {
        selectedDevice = forwardingDevices.firstWhere(
          (d) => d['device_name'] == controller.text,
        );
      } catch (e) {}
    }

    return InkWell(
      onTap: () => showDevicePicker(controller),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Run the code on',
              style: TextStyle(
                fontSize: 14,
                color: Theme.of(context).hintColor,
              ),
            ),
            const SizedBox(height: 8),
            if (selectedDevice != null) ...[
              deviceCard(
                context: context,
                deviceName: selectedDevice['device_name'] ?? 'Unknown',
                deviceDetails: _deviceSubtitle(selectedDevice),
                iconData:
                    _isLanDevice(selectedDevice) ? Icons.wifi : Icons.devices,
              ),
              const SizedBox(height: 8),
            ] else if (controller.text.isNotEmpty) ...[
              Row(
                children: [
                  const Icon(Icons.devices, color: kPrimaryColor),
                  const SizedBox(width: 8),
                  Text(
                    controller.text,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ] else ...[
              Row(
                children: [
                  const Icon(CupertinoIcons.device_phone_portrait,
                      color: kPrimaryColor),
                  const SizedBox(width: 8),
                  const Text(
                    'This Device',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
          ],
        ),
      ),
    );
  }
}
