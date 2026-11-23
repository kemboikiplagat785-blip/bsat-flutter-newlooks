import 'dart:io';
import 'package:flutter/material.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pub_semver/pub_semver.dart';
import 'package:bsat/components/header.dart'; // Assuming header is here based on standard
import 'package:bsat/utils/constants.dart'; // Assuming constants are here

class ApkDownloaderPage extends StatefulWidget {
  const ApkDownloaderPage({super.key});

  @override
  State<ApkDownloaderPage> createState() => _ApkDownloaderPageState();
}

class _ApkDownloaderPageState extends State<ApkDownloaderPage> {
  int _received = 0;
  int _total = -1;
  bool _isDownloading = false;
  bool _isDownloaded = false;
  String _savePath = "";

  bool _isLoadingConfig = true;

  /// Version on the server's app-config ("latest_version"), if known.
  String? _latestVersion;

  /// Version installed on this phone.
  String? _installedVersion;

  /// true: newer version on the server; false: up to date; null: unknown.
  bool? _updateAvailable;
  String? _configError;

  @override
  void initState() {
    super.initState();
    _fetchAppConfig();
  }

  static Version? _parseVersion(String? value) {
    if (value == null) return null;
    final core = RegExp(r'\d+(\.\d+){0,2}').stringMatch(value);
    if (core == null) return null;
    final parts = core.split('.');
    while (parts.length < 3) {
      parts.add('0');
    }
    try {
      return Version.parse(parts.join('.'));
    } catch (_) {
      return null;
    }
  }

  Future<void> _fetchAppConfig() async {
    String? installed;
    try {
      installed = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}

    try {
      Dio dio = Dio();
      final response =
          await dio.get('https://api.$kBaseAppUrl/api/devices/app-config');
      final body = response.data;
      // The server wraps the values in "appConfig".
      final config = body is Map && body['appConfig'] is Map
          ? body['appConfig'] as Map
          : (body is Map ? body : const {});
      final latest = config['latest_version']?.toString();
      final latestV = _parseVersion(latest);
      final installedV = _parseVersion(installed);
      if (mounted) {
        setState(() {
          _installedVersion = installed;
          _latestVersion = latest;
          _updateAvailable = latestV != null && installedV != null
              ? latestV > installedV
              : null;
          _isLoadingConfig = false;
        });
      }
    } catch (e) {
      debugPrint("Update check failed: $e");
      if (mounted) {
        setState(() {
          _installedVersion = installed;
          _isLoadingConfig = false;
          _configError =
              "Could not check for updates. You can still download the "
              "latest version below.";
        });
      }
    }
  }

  String get _headline {
    switch (_updateAvailable) {
      case true:
        return "Version $_latestVersion is available";
      case false:
        return "You have the latest version";
      default:
        return "Get the latest version";
    }
  }

  String get _buttonLabel {
    if (_isDownloaded) return "Install Now";
    return _updateAvailable == false ? "Download Again" : "Download Update";
  }

  Future<void> _downloadAndInstall() async {
    // This feature is only for Android. Prevent iOS from crashing.
    if (!Platform.isAndroid) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('In-app updates are only supported on Android.')),
      );
      return;
    }

    setState(() {
      _isDownloading = true;
      _received = 0;
      _total = -1;
      _isDownloaded = false;
    });

    try {
      // 1. Get the architecture
      String archType = "arm64-v8a";
      try {
        DeviceInfoPlugin deviceInfo = DeviceInfoPlugin();
        AndroidDeviceInfo androidInfo = await deviceInfo.androidInfo;
        if (androidInfo.supportedAbis.isNotEmpty) {
          archType = androidInfo.supportedAbis[0];
        }
      } catch (e) {
        debugPrint("Error getting device info: $e");
      }

      // Map Android specific ABIs to standard server values if necessary
      if (archType.contains("arm64")) archType = "arm64";
      if (archType.contains("armeabi")) archType = "armeabi-v7a";

      final String apkUrl =
          "https://api.$kBaseAppUrl/api/general/download-app?arch_type=$archType";

      // 2. Get the temporary directory of the device
      Directory tempDir = await getTemporaryDirectory();
      _savePath = '${tempDir.path}/update.apk';

      // 3. Download, resuming where a dropped connection stopped
      await _downloadResumable(apkUrl, _savePath);
      if (!mounted) return;

      // 4. Update UI state once downloaded
      setState(() {
        _isDownloading = false;
        _isDownloaded = true;
      });

      // 5. Automatically trigger the installation
      _installApk();
    } catch (e) {
      debugPrint("Update download failed: $e");
      if (!mounted) return;
      setState(() {
        _isDownloading = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('Could not download the update. Check the '
                'connection and tap Download Update to try again. ($e)')),
      );
    }
  }

  static const int _maxDownloadAttempts = 12;

  /// Downloads [url] to [savePath]. On a weak connection the server often
  /// closes it part-way (seen at 18 of 32 MB), so each retry asks only for
  /// the bytes still missing (the server supports Range) instead of starting
  /// over. A retry that receives data resets the attempt count.
  Future<void> _downloadResumable(String url, String savePath) async {
    final part = File('$savePath.part');
    final done = File(savePath);
    if (await part.exists()) await part.delete();
    if (await done.exists()) await done.delete();

    final dio = Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      // No data for this long counts as a dropped connection.
      receiveTimeout: const Duration(seconds: 30),
      responseType: ResponseType.stream,
      // Range answers must not be decompressed or re-encoded on the way.
      headers: {'Accept-Encoding': 'identity'},
    ));

    int total = -1;
    int attempt = 0;
    while (true) {
      final have = await part.exists() ? await part.length() : 0;
      if (total > 0 && have >= total) break;

      IOSink? sink;
      final before = have;
      try {
        final response = await dio.get<ResponseBody>(
          url,
          options: Options(headers: {if (have > 0) 'Range': 'bytes=$have-'}),
        );
        final resumed = response.statusCode == 206;
        final contentRange = response.headers.value('content-range');
        final rangeTotal = int.tryParse(contentRange?.split('/').last ?? '');
        final length =
            int.tryParse(response.headers.value('content-length') ?? '');
        // A 200 is the whole file again: start the part file over.
        int received = resumed ? have : 0;
        total = rangeTotal ?? (length != null ? received + length : -1);

        sink = part.openWrite(mode: resumed ? FileMode.append : FileMode.write);
        await for (final chunk in response.data!.stream) {
          sink.add(chunk);
          received += chunk.length;
          if (mounted) {
            setState(() {
              _received = received;
              _total = total;
            });
          }
        }
        await sink.close();
        sink = null;

        if (total <= 0 || received >= total) break;
        throw const HttpException('Connection closed before the whole file');
      } catch (e) {
        await sink?.close();
        final now = await part.exists() ? await part.length() : 0;
        attempt = now > before ? 1 : attempt + 1;
        debugPrint("Update download interrupted at $now/$total bytes "
            "(attempt $attempt): $e");
        if (attempt >= _maxDownloadAttempts || !mounted) rethrow;
        await Future.delayed(Duration(seconds: 2 * attempt.clamp(1, 5)));
      }
    }

    await part.rename(savePath);
  }

  Future<void> _installApk() async {
    if (_savePath.isEmpty) return;

    // OpenFilex automatically uses the correct Android Intent based on the .apk extension
    final result = await OpenFilex.open(_savePath);

    if (!mounted) return;
    if (result.type != ResultType.done) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('Could not open the installer: ${result.message}')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    double receivedMB = _received / (1024 * 1024);
    double totalMB = _total != -1 ? _total / (1024 * 1024) : 0;

    // Attempting to calculate percentage if total is known
    double progressValue =
        _total != -1 && _total > 0 ? _received / _total : 0.0;

    return Scaffold(
      body: SingleChildScrollView(
        child: Column(
          children: [
            header(context, 'App Update'),
            Padding(
              padding: const EdgeInsets.all(kPagePadding),
              child: Container(
                decoration: BoxDecoration(
                  color: Theme.of(context).cardColor,
                  borderRadius: BorderRadius.circular(kBorderRadius),
                ),
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.system_update,
                        size: 80, color: Theme.of(context).primaryColor),
                    const SizedBox(height: 24),

                    if (_isLoadingConfig)
                      const CircularProgressIndicator()
                    else ...[
                      Text(
                        _headline,
                        style: Theme.of(context)
                            .textTheme
                            .titleLarge
                            ?.copyWith(fontWeight: FontWeight.bold),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      if (_installedVersion != null)
                        Text(
                          "Installed: $_installedVersion"
                          "${_latestVersion != null ? "  ·  Latest: $_latestVersion" : ""}",
                          style: Theme.of(context).textTheme.bodyMedium,
                          textAlign: TextAlign.center,
                        ),
                      if (_configError != null) ...[
                        const SizedBox(height: 12),
                        Text(
                          _configError!,
                          style: Theme.of(context).textTheme.bodyMedium,
                          textAlign: TextAlign.center,
                        ),
                      ],
                      const SizedBox(height: 8),
                      Text(
                        "Downloads from $kBaseAppUrl",
                        style: Theme.of(context)
                            .textTheme
                            .bodySmall
                            ?.copyWith(color: Colors.grey),
                        textAlign: TextAlign.center,
                      ),
                    ],
                    const SizedBox(height: 32),

                    // Progress Bar
                    if (_isDownloading) ...[
                      if (_total != -1)
                        LinearProgressIndicator(value: progressValue)
                      else
                        const LinearProgressIndicator(),
                      const SizedBox(height: 12),
                      if (_total != -1)
                        Text(
                            "${receivedMB.toStringAsFixed(2)} MB / ${totalMB.toStringAsFixed(2)} MB (${(progressValue * 100).toStringAsFixed(1)}%)")
                      else
                        Text("${receivedMB.toStringAsFixed(2)} MB Downloaded"),
                    ],

                    const SizedBox(height: 32),

                    // Action Buttons
                    if (!_isDownloading)
                      ElevatedButton.icon(
                        onPressed:
                            _isDownloaded ? _installApk : _downloadAndInstall,
                        icon: Icon(_isDownloaded
                            ? Icons.install_mobile
                            : Icons.download),
                        label: Text(_buttonLabel),
                        style: ElevatedButton.styleFrom(
                          minimumSize: const Size(double.infinity, 50),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(kBorderRadius),
                          ),
                        ),
                      ),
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
