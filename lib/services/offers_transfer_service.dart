import 'dart:convert';

import 'package:bsat/services/backend_service.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/services/sqlite_service.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class OffersTransferService {
  OffersTransferService({SQLiteService? sqliteService})
      : _sqliteService = sqliteService ?? SQLiteService();

  final SQLiteService _sqliteService;
  final SharedPreferencesService _sharedPreferencesService =
      SharedPreferencesService();

  static const List<String> _allowedOfferColumns = [
    'amount',
    'fromSim',
    'dialSim',
    'canRetry',
    'isAdvanced',
    'isOneCall',
    'enabled',
    'usesBongaPoints',
    'fallbackCode',
    'balanceCheckCode',
    'bongaPointsPerTransaction',
    'offerName',
    'bundlePrice',
    'repeatFee',
  ];

  static const List<String> _allowedVariantColumns = [
    'code',
    'startTime',
    'endTime',
    'alternativeUssdCode',
    'runAltOn',
    'altIsAdvanced',
    'altDelayMinutes',
    'altDelaySeconds',
  ];

  Future<Map<String, dynamic>> requestOffersFromDevice(
    String recipientDeviceName,
  ) async {
    final String myDeviceName =
        await _sharedPreferencesService.getDeviceName() ??
            'Unknown Device ${DateTime.now().millisecondsSinceEpoch}';
    final String requestId = DateTime.now().millisecondsSinceEpoch.toString();

    return BackendService().post(
      '/api/fcm/send-secure',
      body: {
        'title': 'BSAT Offers Request',
        'body': 'Requesting offers from $recipientDeviceName',
        'senderDeviceName': myDeviceName,
        'recipientDeviceName': recipientDeviceName,
        'data': {
          'type': 'OFFERS_REQUEST',
          'requesterDeviceName': myDeviceName,
          'requestId': requestId,
        },
      },
    );
  }

  Future<Map<String, dynamic>> sendOffersToDevice(
    String recipientDeviceName, {
    String? requestId,
  }) async {
    final String myDeviceName =
        await _sharedPreferencesService.getDeviceName() ??
            'Unknown Device ${DateTime.now().millisecondsSinceEpoch}';

    return BackendService().post(
      '/api/fcm/send-secure',
      body: {
        'title': 'BSAT Offers Transfer',
        'body': 'Offers from $myDeviceName',
        'senderDeviceName': myDeviceName,
        'recipientDeviceName': recipientDeviceName,
        'data': {
          'type': 'OFFERS_RESPONSE',
          'requestId': requestId,
          'senderDeviceName': myDeviceName,
          'offers': await exportOffersJson(),
        },
      },
    );
  }

  /// This phone's offers in the form [importOffersFromPayload] takes.
  Future<String> exportOffersJson() async {
    final List<Map<String, dynamic>> offers = await _sqliteService.queryAll(
      'ussdCodes',
      orderBy: 'id ASC',
    );

    final List<Map<String, dynamic>> variants = await _sqliteService.queryAll(
      'ussdCodeVariants',
      orderBy: 'ussdCodeId ASC, id ASC',
    );

    final Map<int, List<Map<String, dynamic>>> variantsByOfferId = {};
    for (final variant in variants) {
      final cleanedVariant = _sanitizeVariantForTransfer(variant);
      if (cleanedVariant.isEmpty) {
        continue;
      }
      final offerId =
          int.tryParse(variant['ussdCodeId']?.toString() ?? '') ?? -1;
      variantsByOfferId.putIfAbsent(offerId, () => []).add(cleanedVariant);
    }

    final List<Map<String, dynamic>> serializableOffers = offers
        .map((offer) {
          final cleanedOffer = _sanitizeOfferForTransfer(offer);
          if (cleanedOffer.isEmpty) {
            return <String, dynamic>{};
          }

          final offerId = int.tryParse(offer['id']?.toString() ?? '') ?? -1;
          cleanedOffer['variants'] = variantsByOfferId[offerId] ?? [];
          return cleanedOffer;
        })
        .where((row) => row.isNotEmpty)
        .toList();

    return jsonEncode(serializableOffers);
  }

  /// The same offer from two phones: one amount, name and set of codes.
  static String offerKey(Map<String, dynamic> offer) {
    final codes = <String>[
      for (final v in (offer['variants'] is List ? offer['variants'] as List : const []))
        if (v is Map) (v['code']?.toString().trim() ?? ''),
      if (offer['code'] != null) offer['code'].toString().trim(),
    ]..sort();
    return '${int.tryParse(offer['amount']?.toString() ?? '') ?? ''}|'
        '${(offer['offerName']?.toString() ?? '').trim().toLowerCase()}|'
        '${codes.join(',')}';
  }

  /// The offers of several phones' payloads in one list, each offer once.
  static List<Map<String, dynamic>> combineOfferPayloads(
      Iterable<dynamic> payloads) {
    final seen = <String>{};
    final out = <Map<String, dynamic>>[];
    for (final payload in payloads) {
      for (final offer in _parseOffersStatic(payload)) {
        if (seen.add(offerKey(offer))) out.add(offer);
      }
    }
    return out;
  }

  /// Adds the offers in [rawOffers] that this phone does not have yet,
  /// keeping every offer already here. Returns how many were added.
  Future<int> mergeOffersFromPayload(dynamic rawOffers) async {
    final have = {
      for (final offer in _parseOffers(await exportOffersJson()))
        offerKey(offer),
    };
    final incoming = [
      for (final offer in combineOfferPayloads([rawOffers]))
        if (!have.contains(offerKey(offer))) offer,
    ];
    if (incoming.isEmpty) return 0;
    return importOffersFromPayload(incoming, replaceExisting: false);
  }

  static const _mergeUntilKey = 'offers_merge_incoming_until';

  /// Online requests to several phones: their answers, for the next 15
  /// minutes, are added to this phone's offers instead of replacing them.
  static Future<void> mergeIncomingOffersForAWhile(bool merge) async {
    final prefs = await SharedPreferences.getInstance();
    if (merge) {
      await prefs.setInt(_mergeUntilKey,
          DateTime.now().add(const Duration(minutes: 15)).millisecondsSinceEpoch);
    } else {
      await prefs.remove(_mergeUntilKey);
    }
  }

  /// An online answer (OFFERS_RESPONSE): added or replacing, as asked.
  Future<int> importIncomingOffers(dynamic rawOffers) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final merge = DateTime.now().millisecondsSinceEpoch <
        (prefs.getInt(_mergeUntilKey) ?? 0);
    return merge
        ? mergeOffersFromPayload(rawOffers)
        : importOffersFromPayload(rawOffers);
  }

  Future<int> importOffersFromPayload(
    dynamic rawOffers, {
    bool replaceExisting = true,
  }) async {
    final List<Map<String, dynamic>> parsedOffers = _parseOffers(rawOffers);

    if (parsedOffers.isEmpty) {
      return 0;
    }

    await _ensureOfferColumnsExist();

    if (replaceExisting) {
      await _sqliteService.clearTable('ussdCodes');
      await _sqliteService.clearTable('ussdCodeVariants');
    }

    int importedCount = 0;

    for (final offer in parsedOffers) {
      final offerRow = _sanitizeOfferForTransfer(offer);
      if (offerRow.isEmpty) {
        continue;
      }

      final List<Map<String, dynamic>> variantsToInsert = [];
      final dynamic rawVariants = offer['variants'];

      if (rawVariants is List) {
        for (final rawVariant in rawVariants) {
          if (rawVariant is! Map) {
            continue;
          }

          final cleanedVariant = _sanitizeVariantForTransfer(
            Map<String, dynamic>.from(rawVariant),
          );
          if (cleanedVariant.isNotEmpty) {
            variantsToInsert.add(cleanedVariant);
          }
        }
      }

      if (variantsToInsert.isEmpty) {
        final legacyCode = offer['code']?.toString().trim() ?? '';
        if (legacyCode.isNotEmpty) {
          final legacyVariant = _sanitizeVariantForTransfer({
            'code': legacyCode,
            'startTime': offer['startTime'],
            'endTime': offer['endTime'],
            'alternativeUssdCode': offer['alternativeUssdCode'],
            'runAltOn': offer['runAltOn'],
            'altIsAdvanced': offer['altIsAdvanced'],
          });
          if (legacyVariant.isNotEmpty) {
            variantsToInsert.add(legacyVariant);
          }
        }
      }

      if (variantsToInsert.isEmpty) {
        continue;
      }

      final offerId = await _sqliteService.insertStuff(offerRow, 'ussdCodes');

      for (final variant in variantsToInsert) {
        variant['ussdCodeId'] = offerId;
        await _sqliteService.insertStuff(variant, 'ussdCodeVariants');
      }

      importedCount++;
    }

    await _sharedPreferencesService.setOffersMightHaveChanged(true);
    return importedCount;
  }

  List<Map<String, dynamic>> _parseOffers(dynamic rawOffers) =>
      _parseOffersStatic(rawOffers);

  static List<Map<String, dynamic>> _parseOffersStatic(dynamic rawOffers) {
    dynamic offersData = rawOffers;

    if (rawOffers is String) {
      try {
        offersData = jsonDecode(rawOffers);
      } catch (e) {
        if (kDebugMode) {
          print('Failed to parse offers payload: $e');
        }
        return [];
      }
    }

    if (offersData is! List) {
      return [];
    }

    return offersData
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Map<String, dynamic> _sanitizeOfferForTransfer(Map<String, dynamic> row) {
    final Map<String, dynamic> cleaned = {};

    for (final key in _allowedOfferColumns) {
      if (!row.containsKey(key)) {
        continue;
      }

      dynamic value = row[key];
      if (value == null) {
        continue;
      }

      if (key == 'bundlePrice' || key == 'repeatFee') {
        final price = int.tryParse(value.toString());
        if (price == null || price <= 0) continue;
        value = price;
      }

      if (key == 'amount' ||
          key == 'fromSim' ||
          key == 'dialSim' ||
          key == 'canRetry' ||
          key == 'isAdvanced' ||
          key == 'isOneCall' ||
          key == 'enabled' ||
          key == 'usesBongaPoints' ||
          key == 'bongaPointsPerTransaction') {
        value = int.tryParse(value.toString()) ?? 0;
      }

      cleaned[key] = value;
    }

    if (cleaned['amount'] == null) {
      return {};
    }

    cleaned['enabled'] ??= 1;
    cleaned['canRetry'] ??= 0;
    cleaned['isAdvanced'] ??= 0;

    return cleaned;
  }

  Map<String, dynamic> _sanitizeVariantForTransfer(Map<String, dynamic> row) {
    final Map<String, dynamic> cleaned = {};

    for (final key in _allowedVariantColumns) {
      if (!row.containsKey(key)) {
        continue;
      }

      dynamic value = row[key];
      if (value == null) {
        continue;
      }

      if (key == 'altIsAdvanced' ||
          key == 'altDelayMinutes' ||
          key == 'altDelaySeconds') {
        final parsedValue = int.tryParse(value.toString());
        if (parsedValue == null) {
          return {};
        }
        value = parsedValue;
        if ((key == 'altDelayMinutes' || key == 'altDelaySeconds') &&
            (value as int) < 0) {
          return {};
        }
      }

      cleaned[key] = value;
    }

    if ((cleaned['code']?.toString().trim().isEmpty ?? true)) {
      return {};
    }

    cleaned['altIsAdvanced'] ??= 0;
    cleaned['altDelaySeconds'] ??=
        (cleaned['altDelayMinutes'] as int? ?? 0) * 60;
    cleaned.remove('altDelayMinutes');
    return cleaned;
  }

  Future<void> _ensureOfferColumnsExist() async {
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'isOneCall',
      'INTEGER',
      defaultValue: 0,
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'enabled',
      'INTEGER',
      defaultValue: 1,
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'isAdvanced',
      'INTEGER',
      defaultValue: 0,
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'usesBongaPoints',
      'INTEGER',
      defaultValue: 0,
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'fallbackCode',
      'TEXT',
      defaultValue: 'NULL',
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'balanceCheckCode',
      'TEXT',
      defaultValue: 'NULL',
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'bongaPointsPerTransaction',
      'INTEGER',
      defaultValue: 0,
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'bundlePrice',
      'INTEGER',
      defaultValue: 'NULL',
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodes',
      'repeatFee',
      'INTEGER',
      defaultValue: 'NULL',
    );

    await _sqliteService.addColumnIfNotExists(
      'ussdCodeVariants',
      'alternativeUssdCode',
      'TEXT',
      defaultValue: 'NULL',
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodeVariants',
      'runAltOn',
      'TEXT',
      defaultValue: 'NULL',
    );
    await _sqliteService.addColumnIfNotExists(
      'ussdCodeVariants',
      'altDelaySeconds',
      'INTEGER',
      defaultValue: 0,
    );
  }
}
