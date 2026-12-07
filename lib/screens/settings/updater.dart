import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:open_filex/open_filex.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:bsat/components/header.dart';
import 'package:bsat/services/update_service.dart';
import 'package:bsat/utils/constants.dart';

class ApkDownloaderPage extends StatefulWidget {
  const ApkDownloaderPage({super.key});

  @override
  State<ApkDownloaderPage> createState() => _ApkDownloaderPageState();
}

class _ApkDownloaderPageState extends State<ApkDownloaderPage>
    with WidgetsBindingObserver {
  int _received = 0;
  int _total = -1;
  bool _isDownloading = false;
  bool _isDownloaded = false;
  String _savePath = "";

  bool _isLoadingConfig = true;

  /// Version installed on this phone.
  String? _installedVersion;

  /// What the server says about the newest version; null if unknown.
  UpdateInfo? _info;
  String? _configError;
  String? _downloadError;

  /// Android has not yet allowed BSAT to install the APK it downloaded.
  bool _needsInstallPermission = false;

  /// The installer was opened at least once.
  bool _installerOpened = false;

  /// Versions the server keeps for this phone's ABI, newest first, other
  /// than the installed and the latest one.
  List<String> _olderVersions = [];

  /// The older version being downloaded or installed; null for the latest.
  String? _olderVersion;

  /// Where to send people when the in-app download does not work.
  static const String _downloadPage = 'https://$kBaseAppUrl/';

  /// Downloaded updates are named `bsat-<version>.apk`; the older name was
  /// update.apk. Both, and their .part files, are cleaned up.
  static final RegExp _updateFile =
      RegExp(r'^(bsat-[\w.+-]+|update)\.apk(\.part)?$');

  bool? get _updateAvailable => _info?.available;
  String? get _latestVersion => _info?.latest;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _fetchAppConfig();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Back from Android settings: if installing is now allowed, carry on.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _needsInstallPermission &&
        _isDownloaded) {
      _installApk();
    }
  }

  Future<void> _fetchAppConfig() async {
    if (mounted) {
      setState(() {
        _isLoadingConfig = true;
        _configError = null;
      });
    }
    String? installed;
    try {
      installed = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}

    UpdateInfo? info;
    String? error;
    try {
      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 15),
      ));
      final response =
          await dio.get('https://api.$kBaseAppUrl/api/devices/app-config');
      final body = response.data;
      // The server wraps the values in "appConfig".
      final config = body is Map && body['appConfig'] is Map
          ? body['appConfig'] as Map
          : (body is Map ? body : const {});
      await UpdateService.saveFromConfig(config);
      info = await UpdateService.compare(
        config['latest_version']?.toString(),
        UpdateService.parseNotes(config['release_notes']),
      );
    } catch (e) {
      debugPrint("Update check failed: $e");
      // Show what the last successful check said, if anything.
      info = await UpdateService.cached();
      error = "Could not reach $kBaseAppUrl to check for updates. "
          "${info != null ? "This is from the last check. " : ""}"
          "You can still download the latest version below.";
    }

    if (info != null && info.available) {
      // Seen here, so the Home notice for this version goes away.
      await UpdateService.markSeen(info.latest);
      await _findFinishedDownload(info.latest);
    } else if (info != null) {
      // Up to date: update files left on the phone are no longer needed.
      await _deleteUpdateFiles();
    }

    final older = await _fetchOlderVersions(
      installed: info?.installed ?? installed,
      latest: info?.latest,
    );

    if (!mounted) return;
    setState(() {
      _installedVersion = info?.installed ?? installed;
      _info = info;
      _configError = error;
      _isLoadingConfig = false;
      _olderVersions = older;
    });
  }

  /// The versions the server keeps, without [installed] and [latest]. Empty
  /// when the server does not list them (before it was updated).
  Future<List<String>> _fetchOlderVersions({
    String? installed,
    String? latest,
  }) async {
    try {
      final dio = Dio(BaseOptions(
        connectTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 15),
      ));
      final response = await dio.get(
        'https://api.$kBaseAppUrl/api/general/app-versions',
        queryParameters: {'arch_type': await _archType()},
      );
      final body = response.data;
      final versions = body is Map && body['versions'] is List
          ? body['versions'] as List
          : const [];
      final skip = {installed, latest, body is Map ? body['latest'] : null};
      return [
        for (final v in versions)
          if ((v is Map ? v['version'] : v)?.toString() case final version?)
            if (UpdateService.parseVersion(version) != null &&
                !skip.contains(version))
              version,
      ];
    } catch (e) {
      debugPrint("Older versions not available: $e");
      return [];
    }
  }

  /// This phone's ABI as the server names it in arch_type.
  Future<String> _archType() async {
    String archType = "arm64-v8a";
    try {
      final androidInfo = await DeviceInfoPlugin().androidInfo;
      if (androidInfo.supportedAbis.isNotEmpty) {
        archType = androidInfo.supportedAbis[0];
      }
    } catch (e) {
      debugPrint("Error getting device info: $e");
    }
    if (archType.contains("arm64")) return "arm64";
    if (archType.contains("armeabi")) return "armeabi-v7a";
    return archType;
  }

  Future<void> _confirmOlderVersion(String version) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Install version $version?'),
        content: Text(
          'This replaces version ${_installedVersion ?? 'installed'} with '
          'the older $version. Your offers, clients and history are kept, '
          'but what was added in newer versions is not there. You can update '
          'again here at any time.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Install'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) _downloadAndInstall(olderVersion: version);
  }

  /// An APK for [version] downloaded earlier is installed again instead of
  /// spending the data twice. It only gets its name once it is complete.
  Future<void> _findFinishedDownload(String version) async {
    try {
      final file = File(await _pathFor(version));
      if (await file.exists() && await file.length() > 0) {
        _savePath = file.path;
        _isDownloaded = true;
      }
    } catch (_) {}
  }

  Future<String> _pathFor(String? version) async {
    final dir = await getTemporaryDirectory();
    final safe = version?.replaceAll(RegExp(r'[^\w.+-]'), '');
    final name = safe == null || safe.isEmpty ? 'update' : 'bsat-$safe';
    return '${dir.path}/$name.apk';
  }

  /// Deletes downloaded updates and unfinished downloads.
  Future<void> _deleteUpdateFiles() async {
    try {
      final dir = await getTemporaryDirectory();
      await for (final entity in dir.list()) {
        final name = entity.uri.pathSegments.last;
        if (entity is File && _updateFile.hasMatch(name)) {
          await entity.delete();
        }
      }
    } catch (e) {
      debugPrint("Could not clean up old updates: $e");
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
    if (_needsInstallPermission) return "Allow installs";
    if (_isDownloaded && _olderVersion != null) {
      return "Install $_olderVersion";
    }
    if (_isDownloaded) return "Install Now";
    return _updateAvailable == false ? "Download Again" : "Download Update";
  }

  IconData get _buttonIcon {
    if (_needsInstallPermission) return CupertinoIcons.checkmark_shield;
    return _isDownloaded ? Icons.install_mobile : Icons.download;
  }

  void _onButton() {
    if (_needsInstallPermission) {
      UpdateService.openInstallPermission();
    } else if (_isDownloaded) {
      _installApk();
    } else {
      _downloadAndInstall();
    }
  }

  /// Downloads the latest version, or [olderVersion], and installs it.
  Future<void> _downloadAndInstall({String? olderVersion}) async {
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
      _downloadError = null;
      _olderVersion = olderVersion;
    });

    try {
      // 1. The APK for this phone's architecture
      final archType = await _archType();
      final String apkUrl =
          "https://api.$kBaseAppUrl/api/general/download-app?arch_type=$archType"
          "${olderVersion != null ? "&version=$olderVersion" : ""}";

      // 2. Named after the version, so a finished download can be reused.
      // Older update files go first, so they do not fill the phone.
      await _deleteUpdateFiles();
      _savePath = await _pathFor(
          olderVersion ?? (_updateAvailable == true ? _latestVersion : null));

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
        _downloadError = olderVersion != null
            ? "Version $olderVersion did not download. Check the connection "
                "and try again."
            : "The download did not finish. Check the connection "
                "and tap Download Update to try again, or download it from "
                "$kBaseAppUrl instead.";
      });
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

    // Android asks once whether BSAT may install apps. Explain it here and
    // open the switch, rather than leave people at a blocked installer.
    if (!await UpdateService.canInstallPackages()) {
      if (mounted) setState(() => _needsInstallPermission = true);
      return;
    }
    if (mounted) {
      setState(() {
        _needsInstallPermission = false;
        _installerOpened = true;
      });
    }

    // OpenFilex automatically uses the correct Android Intent based on the .apk extension
    final OpenResult result;
    try {
      result = await OpenFilex.open(_savePath);
    } on MissingPluginException catch (e) {
      // The plugin's channel is gone (see MainActivity.configureFlutterEngine).
      // Don't crash the app over it: send people to the download page instead.
      debugPrint("Could not open the installer: $e");
      if (!mounted) return;
      setState(() => _installerOpened = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
            content: Text('Could not open the installer. '
                'Opening the download page instead.')),
      );
      await _openDownloadPage();
      return;
    }

    if (!mounted) return;
    if (result.type != ResultType.done) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text('Could not open the installer: ${result.message}')),
      );
    }
  }

  Future<void> _openDownloadPage() async {
    try {
      await launchUrl(Uri.parse(_downloadPage),
          mode: LaunchMode.externalApplication);
    } catch (e) {
      debugPrint("Could not open $_downloadPage: $e");
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.textTheme.bodyMedium?.copyWith(color: theme.hintColor);
    double receivedMB = _received / (1024 * 1024);
    double totalMB = _total != -1 ? _total / (1024 * 1024) : 0;

    // Attempting to calculate percentage if total is known
    double progressValue =
        _total != -1 && _total > 0 ? _received / _total : 0.0;

    final notes = _info?.notes ?? const <String>[];
    final showNotes = _updateAvailable == true && notes.isNotEmpty;

    return Scaffold(
      // Pull down to check the server again; not while downloading.
      body: RefreshIndicator(
        onRefresh: _isDownloading ? () async {} : _fetchAppConfig,
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: Column(
            children: [
              header(context, 'App Update'),
              Padding(
                padding: const EdgeInsets.all(kPagePadding),
                child: Container(
                  decoration: BoxDecoration(
                    color: theme.cardColor,
                    borderRadius: BorderRadius.circular(kBorderRadius),
                  ),
                  padding: const EdgeInsets.all(24.0),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.system_update,
                          size: 80, color: theme.primaryColor),
                      const SizedBox(height: 24),

                      if (_isLoadingConfig)
                        const CircularProgressIndicator()
                      else ...[
                        Text(
                          _headline,
                          style: theme.textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.bold),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 12),
                        if (_installedVersion != null)
                          Text(
                            "Installed: $_installedVersion"
                            "${_latestVersion != null ? "  ·  Latest: $_latestVersion" : ""}",
                            style: theme.textTheme.bodyMedium,
                            textAlign: TextAlign.center,
                          ),
                        if (_updateAvailable == true) ...[
                          const SizedBox(height: 6),
                          Text(
                            "Your offers, clients and history are kept.",
                            style: muted,
                            textAlign: TextAlign.center,
                          ),
                        ],
                        if (showNotes) ...[
                          const SizedBox(height: 18),
                          _WhatsNew(notes: notes),
                        ],
                        if (_configError != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            _configError!,
                            style: theme.textTheme.bodyMedium,
                            textAlign: TextAlign.center,
                          ),
                          TextButton.icon(
                            onPressed: _fetchAppConfig,
                            icon: const Icon(CupertinoIcons.refresh, size: 18),
                            label: const Text("Check again"),
                          ),
                        ],
                        const SizedBox(height: 8),
                        Text(
                          "Downloads from $kBaseAppUrl · Pull down to check again",
                          style: theme.textTheme.bodySmall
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
                          Text(
                              "${receivedMB.toStringAsFixed(2)} MB Downloaded"),
                        const SizedBox(height: 6),
                        Text("About 30 MB. Wi-Fi is best if you have it.",
                            style: muted, textAlign: TextAlign.center),
                      ],

                      if (!_isDownloading && _needsInstallPermission) ...[
                        const _InstallPermissionHelp(),
                        const SizedBox(height: 16),
                      ] else if (!_isDownloading && _installerOpened) ...[
                        Text(
                          'Tap "Update" or "Install" on the next screen. '
                          'If it closed, tap Install Now again.',
                          style: muted,
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                      ],

                      if (!_isDownloading && _downloadError != null) ...[
                        Text(
                          _downloadError!,
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(color: kErrorColor),
                          textAlign: TextAlign.center,
                        ),
                        TextButton.icon(
                          onPressed: _openDownloadPage,
                          icon: const Icon(CupertinoIcons.globe, size: 18),
                          label: const Text("Open $kBaseAppUrl"),
                        ),
                        const SizedBox(height: 16),
                      ],

                      // Action Buttons
                      if (!_isDownloading && !_isLoadingConfig)
                        ElevatedButton.icon(
                          onPressed: _onButton,
                          icon: Icon(_buttonIcon),
                          label: Text(_buttonLabel),
                          style: ElevatedButton.styleFrom(
                            minimumSize: const Size(double.infinity, 50),
                            shape: RoundedRectangleBorder(
                              borderRadius:
                                  BorderRadius.circular(kBorderRadius),
                            ),
                          ),
                        ),

                      if (!_isDownloading &&
                          !_isLoadingConfig &&
                          _olderVersions.isNotEmpty) ...[
                        const SizedBox(height: 16),
                        ExpansionTile(
                          tilePadding: EdgeInsets.zero,
                          leading: const Icon(CupertinoIcons.clock),
                          title: const Text('Install an older version'),
                          subtitle: Text(
                            'If this version gives you trouble',
                            style: muted,
                          ),
                          children: [
                            for (final version in _olderVersions)
                              ListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text('Version $version'),
                                trailing: const Icon(Icons.download, size: 20),
                                onTap: () => _confirmOlderVersion(version),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The server's release notes, one bullet per line.
class _WhatsNew extends StatelessWidget {
  const _WhatsNew({required this.notes});

  final List<String> notes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: kPrimaryColor.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "WHAT'S NEW",
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.hintColor,
              fontWeight: FontWeight.w900,
              letterSpacing: 1,
            ),
          ),
          const SizedBox(height: 6),
          for (final note in notes)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    "•  ",
                    style: TextStyle(
                        color: kPrimaryColor, fontWeight: FontWeight.w900),
                  ),
                  Expanded(
                    child: Text(
                      note,
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.35),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Shown when Android has not yet allowed BSAT to install apps.
class _InstallPermissionHelp extends StatelessWidget {
  const _InstallPermissionHelp();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: kWarningColor.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Text(
        "The update is downloaded. Android needs your OK once before BSAT "
        "can install it: tap Allow installs, turn on \"Allow from this "
        "source\", then come back. The install starts by itself.",
        style: theme.textTheme.bodyMedium?.copyWith(height: 1.35),
      ),
    );
  }
}
