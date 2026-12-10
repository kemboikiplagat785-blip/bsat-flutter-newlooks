import 'dart:convert';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:http/http.dart' as http;
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:bsat/services/shared_preferences_service.dart';
import 'package:bsat/utils/constants.dart';
import 'package:bsat/utils/network_error.dart';

class AuthService {
  final String baseUrl =
      'https://api.$kBaseAppUrl'; // Replace with your API URL
  final SharedPreferencesService _prefs = SharedPreferencesService();

  // ping to check if phone is online
  Future<bool> pingDevice(String deviceName) async {
    try {
      // final response = await BackendService().get('/api/auth/ping?deviceName=$deviceName');
      // return response['status'] == 200;
      final response = await http.get(
        Uri.parse('https://google.com'),
      );
      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  // Signup with email and password
  Future<Map<String, dynamic>> signup({
    required String email,
    required String password,
    required String name,
    required String linkExtension,
    String referralCode = '',
  }) async {
    try {
      //print everything
      //print('Email: $email');
      //print('Name: $name');
      //print('Phone Number: $phoneNumber');
      //print('Password: $password');
      //print('Link Extension: $linkExtension');
      //print("url: $baseUrl/api/auth/register");

      // check if linkExtension contains spaces and remove them
      linkExtension = linkExtension.replaceAll(' ', '');
      //reove other special characters except _ and -
      linkExtension = linkExtension.replaceAll(RegExp(r'[^\w\-]'), '');

      final linkAvailable = await getLinkAvailable(linkExtension);
      if (!linkAvailable['success']) {
        return {
          'success': false,
          'message':
              linkAvailable['message'] ?? 'Link extension is already taken',
        };
      }

      final response = await http.post(
        Uri.parse('$baseUrl/api/auth/register'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'password': password,
          'name': name,
          'linkExtension': linkExtension,
          if (referralCode.trim().isNotEmpty) 'referralCode': referralCode.trim(),
        }),
      );

      //print('Response status: ${response.body}');

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = jsonDecode(response.body);

        // Save JWT token
        if (data['token'] != null) {
          await _prefs.setJwtToken(data['token']);
          await _prefs.setUserEmail(email);
          await _prefs.setUserName(name);
          await _prefs.setLinkExtension(linkExtension);
          if (data['user'] != null) {
            await _prefs.setUserId(data['user']['id']?.toString() ?? '');
          }
        }

        return {
          'success': true,
          'message': 'Account created successfully',
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        // final error = response.body;
        return {
          'success': false,
          // 'message': error,
          'message': error['error'] ?? 'Signup failed',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  Future<Map<String, dynamic>> getLinkAvailable(String linkExtension) async {
    try {
      final response = await http.get(
        Uri.parse(
            '$baseUrl/api/auth/check-link-extension-availability/$linkExtension'),
        headers: {'Content-Type': 'application/json'},
      );

      if (response.statusCode == 200) {
        return {
          'success': true,
          'message': 'Link is available',
        };
      } else if (response.statusCode == 409) {
        return {
          'success': false,
          'message': 'The link "$linkExtension" is already taken. '
              'Try another one.',
        };
      }
    } catch (e) {
      // debugPrint('Error checking link availability: ${e.toString()}');
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
    return {
      'success': false,
      'message': 'Error. Could not check link availability',
    };
  }

  /// Shop link part after bingwa.bsat.co.ke/: spaces become '-', anything
  /// other than letters, digits, '_' and '-' is dropped.
  static String sanitizeLinkExtension(String value) => value
      .trim()
      .replaceAll(RegExp(r'\s+'), '-')
      .replaceAll(RegExp(r'[^\w\-]'), '');

  // app.put('/api/auth/update-link-extension'
  Future<Map<String, dynamic>> updateLinkExtension({
    required String newLinkExtension,
  }) async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      newLinkExtension = sanitizeLinkExtension(newLinkExtension);
      if (newLinkExtension.isEmpty) {
        return {
          'success': false,
          'message': 'Use letters, numbers, - or _ in your link.',
        };
      }

      // No separate availability check: the update route checks it itself,
      // and the check route would call the user's own link "taken" when
      // only its capitals change (Erickson -> erickson).
      final response = await http.put(
        Uri.parse('$baseUrl/api/auth/update-link-extension'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
        body: jsonEncode({
          'newLinkExtension': newLinkExtension,
        }),
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        await _prefs.setLinkExtension(newLinkExtension);
        return {
          'success': true,
          'data': data,
          'linkExtension': newLinkExtension,
        };
      } else if (response.statusCode == 409) {
        return {
          'success': false,
          'message': 'The link "$newLinkExtension" is already taken. '
              'Try another one.',
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': (error is Map ? error['message'] ?? error['error'] : null)
                  ?.toString() ??
              'Failed to update link extension',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  Future<Map<String, dynamic>> isDeviceNameTaken(String name) async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      final response = await http.post(
        Uri.parse('$baseUrl/api/device/isunique'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
        body: jsonEncode({
          'name': name,
        }),
      );

      String error = jsonDecode(response.body)['error'] ?? '';

      if (error != '') {
        return {
          'success': false,
          'message': error,
        };
      }

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to check device registration',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // register device info
  // user_id, device_name, device_id, model, android_version, created_at
  Future<Map<String, dynamic>> registerDeviceInfo(String name) async {
    // try {
    var jwtToken = await getToken();

    if (jwtToken == null || jwtToken.isEmpty) {
      //print('No JWT token available');
      return {
        'success': false,
        'message': 'No JWT token available',
      };
    }

    // check if device is already registered
    final isRegistered = await isDeviceNameTaken(name);
    if (isRegistered['success'] == false) {
      return {
        'success': false,
        'message': isRegistered['message'] ?? 'Name already taken. try another',
      };
    }

    var deviceInfo = await DeviceInfoPlugin().androidInfo;
    var deviceId = deviceInfo.id;

    String? fcmToken = await FirebaseMessaging.instance.getToken();

    final response = await http.post(
      Uri.parse('$baseUrl/api/device/register'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $jwtToken',
      },
      body: jsonEncode({
        'deviceName': name,
        'deviceId': deviceId,
        'fcmToken': fcmToken,
        'model': deviceInfo.model,
        'androidVersion': deviceInfo.version.release,
        'createdAtMillis': DateTime.now().millisecondsSinceEpoch,
        // 'created_at_millis': DateTime.now().toIso8601String(),
      }),
    );

    if (response.statusCode == 200 || response.statusCode == 201) {
      await _prefs.setDeviceId(deviceId);
      await _prefs.setDeviceName(name);
      return {
        'success': true,
        'message': 'Device registered successfully',
      };
    }

    return {
      'success': false,
      'message': 'Failed to register device info',
    };
    // }catch (e) {

    //print('Failed to register device info, status: ${response.body}');

    // } catch (e) {
    //   print('Error registering device info: ${e.toString()}');
    //   return {
    //     'success': false,
    //     'message': 'Error registering device info: ${e.toString()}',
    //   };
    // }
  }

  // search for device using email, id or name
  Future<Map<String, dynamic>> searchDevice({
    required String query,
  }) async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      final response = await http.get(
        Uri.parse('$baseUrl/api/device/search?query=$query'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to search device',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // get whitelisted devices
  Future<Map<String, dynamic>> getWhitelistedDevices() async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      final response = await http.get(
        Uri.parse('$baseUrl/api/device/whitelisted'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to get whitelisted devices',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // Login with email and password
  Future<Map<String, dynamic>> login({
    required String email,
    required String password,
  }) async {
    try {
      final response = await http.post(
        Uri.parse('$baseUrl/api/auth/login'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'password': password,
        }),
      );

      //print('Response status: ${response.body}');

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);

        // Save JWT token and user info
        if (data['token'] != null) {
          await _prefs.setJwtToken(data['token']);
          await _prefs.setUserEmail(email);

          if (data['user'] != null) {
            await _prefs.setUserName(data['user']['name'] ?? '');
            await _prefs.setUserId(data['user']['id']?.toString() ?? '');
            await _prefs.setLinkExtension(data['user']['link_extension'] ?? '');
            if (data['user']['phone_number'] != null) {
              await _prefs.setPhoneNumber(data['user']['phone_number']);
            }
          }
        }

        return {
          'success': true,
          'message': 'Login successful',
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Invalid credentials',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  Future<Map<String, dynamic>> requestOTP({
    required String email,
  }) async {
    try {
      final response = await http.post(
        Uri.parse('$baseUrl/api/auth/send-otp'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
        }),
      );

      if (response.statusCode == 200) {
        //print('OTP requested successfully');
        return {
          'success': true,
          'message': 'OTP sent successfully',
        };
      } else {
        //print('Failed to request OTP, status: ${response.body}');
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['error'] ?? 'Failed to send OTP',
        };
      }
    } catch (e) {
      //print('Error requesting OTP: ${e.toString()}');
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // verify OTP
  Future<Map<String, dynamic>> verifyOTP({
    required String email,
    required String otp,
  }) async {
    try {
      final response = await http.post(
        Uri.parse('$baseUrl/api/auth/verify-otp'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'otp': otp,
        }),
      );

      //print('Response status: ${response.body}');

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'message': 'OTP verified successfully',
          // Short-lived token that /reset-password requires.
          'resetToken': data is Map ? data['resetToken']?.toString() : null,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? error['error'] ?? 'Invalid OTP',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // Reset password
  Future<Map<String, dynamic>> resetPassword({
    required String newPassword,
    required String email,
    required String? resetToken,
  }) async {
    if (resetToken == null || resetToken.isEmpty) {
      return {
        'success': false,
        'message': 'Your code has expired. Request a new code and try again.',
      };
    }
    try {
      final response = await http.post(
        Uri.parse('$baseUrl/api/auth/reset-password'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'newPassword': newPassword,
          'email': email,
          'resetToken': resetToken,
        }),
      );

      //print('Response status: ${response.body}');

      if (response.statusCode == 200) {
        return {
          'success': true,
          'message': 'Password reset successfully',
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message':
              error['message'] ?? error['error'] ?? 'Failed to reset password',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // CREATE TABLE IF NOT EXISTS online_offers (
//   id INT AUTO_INCREMENT PRIMARY KEY,
//   user_id INT NOT NULL,
//   link_extension VARCHAR(255) NOT NULL,
//   offer_data JSON NOT NULL,
//   created_at_millis BIGINT NOT NULL DEFAULT (UNIX_TIMESTAMP() * 1000),
//   FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
//   FOREIGN KEY (link_extension) REFERENCES users(link_extension) ON DELETE CASCADE,
//   INDEX idx_user_id (user_id),
//   INDEX idx_link_extension (link_extension)
// );

// offerData = {
//   bundleQuantity: 10,
//   bundleQuantityUnit: 'GB',
//   duration: 30,
//   durationUnit: 'days',
//   amount: 5.99
// };

  // get offers from table
  // app.get('/api/offers/:linkExtension',
  Future<Map<String, dynamic>> getOffers({
    required String linkExtension,
  }) async {
    try {
      final response = await http.get(
        Uri.parse('$baseUrl/api/offers/$linkExtension'),
        headers: {'Content-Type': 'application/json'},
      );

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to get offer',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  // post/update online data
  Future<Map<String, dynamic>> createOnlineOffer(
    String linkExtension,
    Map<String, dynamic> offerData,
  ) async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      final response = await http.post(
        Uri.parse('$baseUrl/api/offers/create'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
        body: jsonEncode({
          'linkExtension': linkExtension,
          'offerData': offerData,
        }),
      );

      if (response.statusCode == 200 || response.statusCode == 201) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        //print(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to update offer',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  Future<Map<String, dynamic>> updateOnlineOffer(
    int offerId,
    Map<String, dynamic> offerData,
  ) async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      final response = await http.post(
        Uri.parse('$baseUrl/api/offers/update/$offerId'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
        body: jsonEncode({
          'offerData': offerData,
        }),
      );

      //print('Update Response status: ${response.body}');

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to update offer',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  Future<Map<String, dynamic>> deleteOnlineOffer(
    int id,
  ) async {
    try {
      var jwtToken = await getToken();

      if (jwtToken == null || jwtToken.isEmpty) {
        //print('No JWT token available');
        return {
          'success': false,
          'message': 'No JWT token available',
        };
      }

      final response = await http.delete(
        Uri.parse('$baseUrl/api/offers/delete/$id'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $jwtToken',
        },
      );

      //print('Delete Response status: ${response.body}');

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        return {
          'success': true,
          'data': data,
        };
      } else {
        final error = jsonDecode(response.body);
        return {
          'success': false,
          'message': error['message'] ?? 'Failed to delete offer',
        };
      }
    } catch (e) {
      return {
        'success': false,
        'message': networkErrorMessage(e),
      };
    }
  }

  Future<void> logout() async {
    String deviceName = await _prefs.getDeviceName() ?? "Unknown Device";
    await http.post(
      Uri.parse('$baseUrl/api/auth/logout'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer ${await getToken()}',
      },
      body: jsonEncode({
        'deviceName': deviceName,
      }),
    );

    await _prefs.setJwtToken("");
    await _prefs.setUserEmail("");
    await _prefs.setUserName("");
    await _prefs.setUserId("");
    await _prefs.setDeviceId("");
    await _prefs.setLinkExtension("");
    await _prefs.setPhoneNumber("");

    // notify the backend about logout if needed
  }

  // Check if user is logged in
  Future<bool> isLoggedIn() async {
    final token = await _prefs.getJwtToken();
    return token != null && token.isNotEmpty;
  }

  // Get stored JWT token
  Future<String?> getToken() async {
    return await _prefs.getJwtToken();
  }

  // Get user info
  Future<Map<String, String?>> getUserInfo() async {
    return {
      'email': await _prefs.getUserEmail(),
      'name': await _prefs.getUserName(),
      'id': await _prefs.getUserId(),
    };
  }

  // // Get device info from deviceinfoplugin
  // Future<Map<String, dynamic>> getDeviceInfo() async {
  //   // Implement device info retrieval if needed
  //   var deviceInfo = await DeviceInfoPlugin().androidInfo;
  //   return {};
  // }

  // Verify token (optional - check with backend)
  Future<bool> verifyToken() async {
    try {
      final token = await getToken();
      if (token == null) return false;

      final response = await http.get(
        Uri.parse('$baseUrl/api/auth/verify-token'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $token',
        },
      );

      return response.statusCode == 200;
    } catch (e) {
      return false;
    }
  }

  static String? _appVersion;

  /// This app's version and this phone's BSAT name. Never throws: a request
  /// without these headers still works.
  Future<Map<String, String>> _clientHeaders() async {
    try {
      _appVersion ??= await getAppVersion();
      final name = await _prefs.getDeviceName();
      return {
        if (_appVersion!.isNotEmpty) 'X-App-Version': _appVersion!,
        // Encoded: header values must be plain ASCII, names may not be.
        if (name != null && name.isNotEmpty)
          'X-Device-Name': Uri.encodeComponent(name),
      };
    } catch (_) {
      return const {};
    }
  }

  // Make authenticated requests
  Future<http.Response> authenticatedRequest({
    required String endpoint,
    required String method,
    Map<String, dynamic>? body,
  }) async {
    final token = await getToken();

    // Always send a JSON object: jsonEncode(null) is "null", which the server's
    // strict JSON parser rejects with an HTML 400 before the route runs.
    final encodedBody = jsonEncode(body ?? const <String, dynamic>{});
    final headers = {
      'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
      // Lets BSAT Admin show which version each phone runs (server: admin/versions.js).
      ...await _clientHeaders(),
    };

    final uri = Uri.parse('$baseUrl$endpoint');

    switch (method.toUpperCase()) {
      case 'GET':
        return await http.get(uri, headers: headers);
      case 'POST':
        return await http.post(uri, headers: headers, body: encodedBody);
      case 'PUT':
        return await http.put(uri, headers: headers, body: encodedBody);
      case 'DELETE':
        return await http.delete(uri, headers: headers);
      default:
        throw Exception('Unsupported HTTP method: $method');
    }
  }
}
