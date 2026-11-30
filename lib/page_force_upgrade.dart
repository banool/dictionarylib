import 'dart:async' show unawaited;
import 'dart:io';

import 'package:store_redirect/store_redirect.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';

import 'material_ui_setup.dart';

import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:http/http.dart' as http;

import 'common.dart';
import 'globals.dart';

/// Decides whether this build has been yanked and must be replaced.
///
/// A launch doesn't wait on the network for this. The list of yanked versions
/// is stored every time it is fetched, and a launch decides from the stored
/// copy:
///
/// - The stored copy doesn't list this version (or there is none yet): the
///   app starts at once, and the list is fetched behind the first screen. If
///   that fetch says this version is yanked, [onYankedLater] is told, so the
///   person is turned away within moments rather than at the next launch.
/// - The stored copy lists this version: ask again, waiting up to
///   [kMetadataFetchTimeout], because the version may have been taken off the
///   list since. A fresh answer wins either way; with no answer the stored one
///   stands and the person is turned away.
abstract class YankedVersionChecker {
  /// Fetch the yanked versions, or null if they couldn't be fetched. Private
  /// in spirit; it's public only so a subclass can supply it.
  Future<List<String>?> fetchYankedVersions({required Duration timeout});

  /// The yanked versions as last fetched, or null if none are stored.
  List<String>? cachedYankedVersions() =>
      sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE);

  Future<List<String>?> _fetchAndStore({required Duration timeout}) async {
    final fresh = await fetchYankedVersions(timeout: timeout);
    if (fresh != null) {
      await sharedPreferences.setStringList(KEY_YANKED_VERSIONS_CACHE, fresh);
    }
    return fresh;
  }

  /// Throws [YankedVersionError] if this version is known to be yanked. See
  /// the class comment for what it waits for (almost never anything).
  ///
  /// Call this after loadPackageInfo and once [sharedPreferences] is set.
  Future<void> throwIfShouldUpgrade({
    void Function(YankedVersionError error)? onYankedLater,
  }) async {
    if (packageInfo == null) {
      printAndLog(
        "packageInfo is null, can't decide whether app is a yanked version. Not forcing upgrade.",
      );
      return;
    }
    var version = packageInfo!.version;
    final cached = cachedYankedVersions();
    printAndLog("App version: $version // Stored yanked versions: $cached");

    if (cached != null && cached.contains(version)) {
      final fresh = await _fetchAndStore(timeout: kMetadataFetchTimeout);
      if (fresh != null && !fresh.contains(version)) {
        printAndLog("This version is no longer yanked, carrying on");
        return;
      }
      printAndLog(
        "User is running yanked version, throwing exception to force upgrade",
      );
      throw YankedVersionError(version, fresh ?? cached);
    }

    unawaited(() async {
      final fresh = await _fetchAndStore(
        timeout: kBackgroundMetadataFetchTimeout,
      );
      printAndLog("App version: $version // Yanked versions: $fresh");
      if (fresh != null && fresh.contains(version)) {
        printAndLog("User is running a version yanked since the last launch");
        onYankedLater?.call(YankedVersionError(version, fresh));
      }
    }());
  }
}

class YankedVersionError extends Error {
  final String version;
  final List<String> yankedVersions;

  YankedVersionError(this.version, this.yankedVersions);
}

/// Reads the yanked versions from a file on GitHub: one version per line.
class GitHubYankedVersionChecker extends YankedVersionChecker {
  final String uri;

  GitHubYankedVersionChecker(this.uri);

  /// A version as it appears in pubspec's `version:` before the `+`.
  static final RegExp _versionLine = RegExp(r'^\d+(\.\d+)*$');

  /// The versions in a yanked_versions file, or null if [body] isn't one:
  /// every line that isn't blank has to be a version. A captive portal's page
  /// answering with a 200 fails that, which matters now that the answer is
  /// stored: it must not wipe out a list that says this build is yanked.
  static List<String>? parseYankedVersions(String body) {
    final lines = body
        .split("\n")
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    if (lines.any((line) => !_versionLine.hasMatch(line))) return null;
    return lines;
  }

  @override
  Future<List<String>?> fetchYankedVersions({required Duration timeout}) async {
    try {
      var response = await http.get(Uri.parse(uri)).timeout(timeout);
      if (response.statusCode != 200) {
        throw Exception(
          "HTTP response for getting yanked versions was non 200: ${response.statusCode}",
        );
      }
      final versions = parseYankedVersions(response.body);
      if (versions == null) {
        throw const FormatException(
          "The response isn't a yanked versions file",
        );
      }
      return versions;
    } catch (e) {
      printAndLog(
        "Failed to get yanked versions, continuing without raising an error: $e",
      );
      return null;
    }
  }
}

// If we see that the app is using a yanked version, we show this page.
class ForceUpgradePage extends StatelessWidget {
  final YankedVersionError error;
  final String iOSAppId;
  final String androidAppId;

  const ForceUpgradePage({
    super.key,
    required this.error,
    required this.iOSAppId,
    required this.androidAppId,
  });

  @override
  Widget build(BuildContext context) {
    // Remove the splash screen (native only — no web splash configured).
    if (!kIsWeb) {
      FlutterNativeSplash.remove();
    }

    Widget updateButton = Container();
    if (Platform.isIOS || Platform.isAndroid) {
      updateButton = OutlinedButton(
        onPressed: () async {
          await StoreRedirect.redirect(
            iOSAppId: iOSAppId,
            androidAppId: androidAppId,
          );
        },
        child: const Text("Update"),
      );
    }

    List<Widget> children = [
      const Padding(padding: EdgeInsets.only(top: 50)),
      Text(
        "You are using an unsupported version (${error.version}) of the app, please update.",
        textAlign: TextAlign.center,
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
      const Padding(padding: EdgeInsets.only(top: 20)),
      updateButton,
    ];

    return MaterialApp(
      title: "Update",
      debugShowCheckedModeBanner: false,
      builder: (context, child) => legacyMaterialBridge(child!),
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(40),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Expanded(
                child: SingleChildScrollView(child: Column(children: children)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
