import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_contacts/flutter_contacts.dart';

import 'backend_service.dart';
import 'online_data_transfer.dart';
import 'shared_preferences_service.dart';

class ContactsService {
  final SharedPreferencesService _sharedPreferencesService =
      SharedPreferencesService();

  /// Requests read/write contacts permission.
  Future<bool> _requestContactsPermission() async {
    final status = await FlutterContacts.permissions.request(
      PermissionType.readWrite,
    );

    return status == PermissionStatus.granted;
  }

  Future<String> addNewContact(String name, String phoneNumber) async {
    if (await _requestContactsPermission()) {
      final postfix =
          await _sharedPreferencesService.getPostfixContactName() ?? "Bingwa";

      final newContact = Contact(
        name: Name(
          first: name,
          last: postfix,
        ),
        phones: [
          Phone(
            number: phoneNumber,
          ),
        ],
      );

      await FlutterContacts.create(newContact);

      return 'Contact added successfully';
    } else {
      return 'Permission denied';
    }
  }

  // See if contact is already in the phonebook.
  Future<bool> contactExists(String phoneNumber) async {
    if (await _requestContactsPermission()) {
      final contacts = await FlutterContacts.getAll(
        properties: {
          ContactProperty.phone,
        },
      );

      return contacts.any(
        (contact) => contact.phones.any(
          (phone) => phone.number == phoneNumber,
        ),
      );
    }

    return false;
  }

  Future<List<Contact>> getAllContacts() async {
    if (await _requestContactsPermission()) {
      return await FlutterContacts.getAll(
        properties: {
          ContactProperty.name,
          ContactProperty.phone,
        },
      );
    }

    return [];
  }

  // Sender methods

  /// Orchestrates the full transfer flow.
  Future<String?> startContactsTransfer(String recipientDeviceName) async {
    final json = await exportContactsToJson();
    return uploadTransfer(
      recipientDeviceName,
      json,
      itemCount: (jsonDecode(json) as List).length,
    );
  }

  /// Uploads [json] to [recipientDeviceName] through the backend's transfer
  /// store; the recipient gets CONTACTS_TRANSFER_READY and downloads it.
  /// Also carries other data sets (see OnlineDataTransfer), wrapped so a
  /// phone never takes them for contacts.
  Future<String?> uploadTransfer(
    String recipientDeviceName,
    String json, {
    required int itemCount,
  }) async {
    try {
      // a. Encode
      final payload = gzipAndBase64(json);
      // The backend refuses request bodies over 100 KB ("Payload Too
      // Large"), so each chunk, with its JSON envelope, stays well under it.
      final chunks = splitIntoChunks(payload, 64 * 1024);

      final myDeviceName =
          await _sharedPreferencesService.getDeviceName() ?? "Unknown";

      // b. Initialize transfer
      final initResp = await BackendService().post(
        '/api/fcm/contacts-transfer/init',
        body: {
          "senderDeviceName": myDeviceName,
          "recipientDeviceName": recipientDeviceName,
          "totalChunks": chunks.length,
          "totalContacts": itemCount,
          "payloadEncoding": "gzip+base64",
        },
      );

      if (initResp['success'] != true) {
        debugPrint('Transfer init to "$recipientDeviceName" failed: '
            '${initResp['message'] ?? initResp}');
        return null;
      }

      final transferId = initResp['data']['transferId'];

      // c. Upload chunks sequentially
      for (int i = 0; i < chunks.length; i++) {
        bool success = false;
        int retries = 0;

        while (!success && retries < 3) {
          final chunkResp = await BackendService().post(
            '/api/fcm/contacts-transfer/chunk',
            body: {
              "transferId": transferId,
              "chunkIndex": i,
              "chunkData": chunks[i],
            },
          );

          if (chunkResp['success'] == true) {
            success = true;
          } else {
            retries++;
            await Future.delayed(
              Duration(seconds: 2 * retries),
            );
          }
        }

        if (!success) return null;
      }

      // d. Complete transfer
      final completeResp = await BackendService().post(
        '/api/fcm/contacts-transfer/complete',
        body: {
          "transferId": transferId,
        },
      );

      return completeResp['success'] == true ? transferId : null;
    } catch (e) {
      debugPrint('Contacts transfer failed: $e');

      return null;
    }
  }

  Future<String> exportContactsToJson() async {
    final contacts = await getAllContacts();

    final List<Map<String, dynamic>> contactsList =
        contacts.map((c) => c.toJson()).toList();

    return jsonEncode(contactsList);
  }

  String gzipAndBase64(String json) {
    final bytes = utf8.encode(json);
    final gzipped = gzip.encode(bytes);

    return base64Encode(gzipped);
  }

  List<String> splitIntoChunks(
    String base64Payload,
    int maxChunkChars,
  ) {
    final List<String> chunks = [];

    for (var i = 0; i < base64Payload.length; i += maxChunkChars) {
      int end = i + maxChunkChars;

      if (end > base64Payload.length) {
        end = base64Payload.length;
      }

      chunks.add(
        base64Payload.substring(i, end),
      );
    }

    return chunks;
  }

  // Receiver methods

  Future<void> handleTransferReady(String transferId) async {
    final onlineData = OnlineDataTransfer();
    // Shows "Downloading…" when this phone asked for My Replies or Clients.
    await onlineData.transferArriving();
    // importEnvelope reports its own failures.
    var importingData = false;
    try {
      // e. Download transfer
      final downloadResp = await BackendService().get(
        '/api/fcm/contacts-transfer/$transferId/download',
      );

      if (downloadResp['success'] == true) {
        final payloadData = downloadResp['data']['payloadData'];

        final jsonStr = decodeAndUngzip(payloadData);
        final decoded = jsonDecode(jsonStr);
        if (OnlineDataTransfer.isEnvelope(decoded)) {
          importingData = true;
          await onlineData.importEnvelope(decoded as Map);
          return;
        }
        final List contactsJson = decoded;

        await importContacts(contactsJson);
        // It was contacts: a data set asked for is still on its way.
        await onlineData.stillWaiting();
      } else {
        await onlineData.transferFailed(
          downloadResp['message'] ?? 'download refused',
        );
      }
    } catch (e) {
      debugPrint('Failed to handle transfer ready: $e');
      if (!importingData) await onlineData.transferFailed(e);
    }
  }

  String decodeAndUngzip(String payloadData) {
    final bytes = base64Decode(payloadData);
    final ungzipped = gzip.decode(bytes);

    return utf8.decode(ungzipped);
  }

  Future<void> importContacts(List contactsJson) async {
    if (await _requestContactsPermission()) {
      for (var contactMap in contactsJson) {
        try {
          final contact = Contact.fromJson(
            Map<String, dynamic>.from(contactMap),
          );

          // IDs from the sender are not reused as the local contact ID.
          // flutter_contacts creates a new contact in the device's
          // contacts database.
          await FlutterContacts.create(contact);
        } catch (e) {
          if (kDebugMode) {
            print('Error importing contact: $e');
          }
        }
      }
    }
  }
}
