import 'dart:async' show Completer, unawaited;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_native_splash/flutter_native_splash.dart';
import 'package:flutter_web_plugins/url_strategy.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart';

import 'advisories.dart';
import 'analytics.dart';
import 'common.dart';
import 'entry_loader.dart';
import 'entry_types.dart';
import 'error_fallback.dart';
import 'flashcards_logic.dart';
import 'globals.dart';
import 'revision_history.dart';
import 'page_force_upgrade.dart';
import 'sharing/sharing_config.dart';
import 'startup_loading.dart';
import 'startup_timing.dart';

/// Everything app-specific about app startup. The orchestration itself —
/// binding/splash, MediaKit, the startup dependency graph, the review-history
/// migration + setupSharing after the data load, and the single runApp with the
/// force-upgrade / error fallbacks — is identical across the dictionary apps and
/// lives in [setupDictionaryApp] / [runDictionaryApp].
class DictAppBootstrapConfig {
  const DictAppBootstrapConfig({
    required this.advisoriesUrl,
    required this.yankedVersionsUrl,
    required this.knobUrlBase,
    this.extraStartupTasks = const [],
    required this.setupMediaAndEntryLoader,
    required this.sharingConfig,
    this.aptabaseAppKey = '',
    this.faqUrl,
    this.buildStartupLogo,
    this.resolveStartingLocale,
  });

  /// The app's advisories file (GitHub raw). A launch shows the copy stored by
  /// the last one and fetches this behind the first screen.
  final Uri advisoriesUrl;

  /// The app's yanked_versions file (GitHub raw). A listed version makes
  /// startup throw YankedVersionError, which runDictionaryApp turns into the
  /// ForceUpgradePage. Decided from the copy stored by the last launch and
  /// fetched behind the first screen (see YankedVersionChecker).
  final String yankedVersionsUrl;

  /// The app's knob base URL (where per-key knob files live on GitHub raw).
  /// Currently unread — every knob the apps once fetched is now hardcoded to
  /// its long-standing value — but retained as the base for [readKnob] so a
  /// live knob can be reintroduced without re-plumbing.
  final String knobUrlBase;

  /// Extra startup work run concurrently with the other best-effort metadata
  /// fetches. Currently none of the apps use this — it's the wiring point for a
  /// future per-app startup fetch, e.g. a live knob read via [readKnob]. The
  /// entry load waits on these (so [setupMediaAndEntryLoader] can read whatever
  /// they set) but the advisory / yanked fetches do not. Must not throw for
  /// anything short of "the app cannot run".
  final List<Future<void> Function()> extraStartupTasks;

  /// Set [mediaBaseUrls] and build the app's EntryLoader. Awaits
  /// [extraStartupTasks] (so it can read anything they fetch) and runs before
  /// the entry load (so the list / review migrations can resolve / strip
  /// saved-video paths against the bases).
  final Future<EntryLoader> Function() setupMediaAndEntryLoader;

  final SharingConfig sharingConfig;

  /// Public Aptabase app key (format `A-REG-0000000000`) for privacy-first
  /// anonymous analytics. Empty (the default) disables analytics entirely — a
  /// safe no-op — so an app that hasn't configured one, and the test /
  /// integration harness, collect nothing. See [Analytics].
  final String aptabaseAppKey;

  /// The app's help/FAQ page (ideally the "app won't load" section), linked
  /// from the startup error screen. Null hides the link.
  final String? faqUrl;

  /// Builds the app's logo for the cold-start loading screen, so the native
  /// splash hands off to a visually continuous frame. A builder (not a widget)
  /// so the app can pick a variant off Theme.of(context).brightness. Null
  /// shows no logo. The referenced image must be in the app's asset bundle.
  final Widget Function(BuildContext context)? buildStartupLogo;

  /// Works out which language the app starts in (a stored choice, else the
  /// system's, else English). Null for an app that only comes in English. Runs
  /// once [sharedPreferences] is available and before the entry load, which is
  /// also when the user's lists load: the default list is named in this
  /// language the first time it's created. The result lands in
  /// [startingLocale].
  final Future<Locale> Function()? resolveStartingLocale;

  /// This config with the advisories and yanked-versions files read from
  /// somewhere else. For tests that stand a server of their own in for
  /// GitHub; everything else about the app's startup stays as it ships.
  DictAppBootstrapConfig withMetadataUrls({
    required Uri advisoriesUrl,
    required String yankedVersionsUrl,
  }) => DictAppBootstrapConfig(
    advisoriesUrl: advisoriesUrl,
    yankedVersionsUrl: yankedVersionsUrl,
    knobUrlBase: knobUrlBase,
    extraStartupTasks: extraStartupTasks,
    setupMediaAndEntryLoader: setupMediaAndEntryLoader,
    sharingConfig: sharingConfig,
    aptabaseAppKey: aptabaseAppKey,
    faqUrl: faqUrl,
    buildStartupLogo: buildStartupLogo,
    resolveStartingLocale: resolveStartingLocale,
  );
}

/// The shared body of the apps' `setup()`.
///
/// Startup is expressed as a **dependency graph** rather than a fixed sequence
/// of phases: each unit of work below is a `Future` that awaits exactly its own
/// prerequisites, so the ordering is explicit (read the `await`s) and
/// everything that can run concurrently does. The only hard barrier is the
/// `Future.wait` near the end — the set of work that must be settled before the
/// first frame. To add startup work, wire a new future to the futures it truly
/// depends on; don't reach for a new "phase".
///
/// Timing: a launch with the dictionary on disk waits on no network at all.
/// The advisories and the yanked-versions list are read from what the last
/// launch stored, and both are fetched behind the first screen; what those
/// fetches bring back is applied when it lands (see [applyRefreshedAdvisories]
/// and [onYankedVersionDiscovered]). The one exception is a build whose stored
/// list says it is yanked, which asks again for up to [kMetadataFetchTimeout]
/// before turning the person away. Any app extraStartupTasks still run
/// concurrently with the entry load, which is gated on them.
///
/// [checkYankedVersion] and [handleNativeSplash] default to true for real app
/// launches; the integration harness passes false (a forced upgrade must not
/// veto an e2e run, and the tests own the splash).
///
/// [onYankedVersionDiscovered] is told when the background fetch finds that
/// this version has been yanked since the last launch. That can be at any
/// point after this function has started, including after it has returned.
///
/// [onBlockingDownloadStarted] fires when a cold start is about to do the
/// blocking dictionary download (see loadEntriesIntoGlobal) — runDictionaryApp
/// uses it to put up the loading screen. [dataRequestTimeout] bounds each data
/// request on that path; the Retry loop escalates it.
Future<void> setupDictionaryApp(
  DictAppBootstrapConfig config, {
  Set<Entry>? entriesGlobalReplacement,
  bool checkYankedVersion = true,
  bool handleNativeSplash = true,
  void Function(EntryLoader loader)? onBlockingDownloadStarted,
  void Function(YankedVersionError error)? onYankedVersionDiscovered,
  Duration dataRequestTimeout = kDataFetchTimeout,
}) async {
  StartupTiming.start();
  final widgetsBinding = WidgetsFlutterBinding.ensureInitialized();

  // Initialize media_kit for video playback (native only; web plays via the
  // HTML5 video_player path — see VideoSurface).
  if (!kIsWeb) {
    MediaKit.ensureInitialized();
  }

  // Preserve the splash screen while the app initializes. Native only —
  // there's no web splash configured, so calling this on web throws.
  if (!kIsWeb && handleNativeSplash) {
    FlutterNativeSplash.preserve(widgetsBinding: widgetsBinding);
  }

  // --- Startup dependency graph --------------------------------------------

  // Local prerequisites, independent of each other.
  final deviceInfoReady = loadDeviceInfo();
  final packageInfoReady = loadPackageInfo();

  // sharedPreferences + proxy + cache manager. Every network fetch waits on
  // this so it honours the user's proxy setting and has prefs for caching.
  final httpReady = setupHttpPrerequisites().then(
    (_) => StartupTiming.mark('prefs'),
  );

  // Advisories: what the last launch stored, with no network. The fetch that
  // brings them up to date runs behind the first screen and is never waited
  // for; it can't throw (a failed fetch leaves the stored copy standing).
  // Knobs are no longer fetched here — enableFlashcardsKnob and the apps'
  // former knobs are hardcoded to their long-standing values (see globals);
  // the readKnob mechanism and the extraStartupTasks hook below remain for
  // reintroducing a live knob.
  final advisoriesReady = () async {
    // packageInfo gates version-bounded advisory filtering.
    await Future.wait([httpReady, packageInfoReady]);
    advisoriesResponse = loadCachedAdvisories();
    unawaited(() async {
      try {
        final fresh = await refreshAdvisories(config.advisoriesUrl);
        if (fresh != null) applyRefreshedAdvisories(fresh);
      } catch (e) {
        printAndLog("Background advisories refresh failed: $e");
      }
    }());
  }();
  // Runs config.extraStartupTasks (currently empty for every app — safe: an
  // empty list settles immediately). Kept as the concurrent slot for any future
  // per-app startup fetch, e.g. a live knob read.
  final extraKnobsReady = () async {
    await httpReady;
    await Future.wait(config.extraStartupTasks.map((task) => task()));
  }();

  // The account-sync knob (`enable_account_sync`, true unless the knob file
  // says otherwise, so it can only switch the feature off). Read in the
  // background and never waited for: readKnob caches the answer in prefs,
  // which is where account sync looks, so this launch uses the last value
  // seen and the next one picks up a change.
  unawaited(() async {
    await httpReady;
    await readKnob(config.knobUrlBase, 'enable_account_sync', true);
  }());

  // Force-upgrade check. Throws YankedVersionError when the list stored by the
  // last launch says this version is yanked and a fresh fetch doesn't say
  // otherwise (runDictionaryApp turns that into the ForceUpgradePage). In
  // every other case it returns without waiting on the network and fetches the
  // list behind the first screen, reporting a newly yanked version through
  // onYankedVersionDiscovered.
  final yankedCheckReady = () async {
    if (!checkYankedVersion) return;
    await Future.wait([packageInfoReady, httpReady]);
    await GitHubYankedVersionChecker(config.yankedVersionsUrl)
        .throwIfShouldUpgrade(onYankedLater: onYankedVersionDiscovered);
  }();

  // The language the app starts in. Needs prefs (a stored choice lives there)
  // and gates the entry load, which brings the user's lists up with it.
  final localeReady = () async {
    await httpReady;
    final resolve = config.resolveStartingLocale;
    startingLocale = resolve == null ? LOCALE_ENGLISH : await resolve();
  }();

  // Essential data: resolve media + build the loader (may read the extra knobs,
  // e.g. SLSL's use_cdn_url), then load the dictionary — from disk, or a
  // blocking download if the local cache is empty. Gated only on the extra
  // knobs and the starting locale.
  final entriesReady = () async {
    await Future.wait([extraKnobsReady, localeReady]);
    final loader = await config.setupMediaAndEntryLoader();
    StartupTiming.dataLoadStarted();
    await loadEntriesIntoGlobal(
      loader,
      entriesGlobalReplacement: entriesGlobalReplacement,
      onBlockingDownloadStarted: (loader) {
        StartupTiming.noteColdStart();
        onBlockingDownloadStarted?.call(loader);
      },
      dataRequestTimeout: dataRequestTimeout,
    );
    StartupTiming.dataLoadFinished();
  }();

  // Barrier: everything that must be settled before the first frame. A yanked
  // version surfaces here as YankedVersionError. Future.wait keeps the other
  // in-flight fetches attached, so no failure becomes an unhandled zone error.
  await Future.wait([
    deviceInfoReady,
    httpReady,
    advisoriesReady,
    yankedCheckReady,
    entriesReady,
  ]);

  // Privacy-first anonymous analytics (Aptabase). A no-op unless the app passed
  // a key. Initialised here — after the barrier — so package + device info (its
  // global properties) are already loaded, and it never blocks the first frame
  // (init only sets up an in-memory buffer + timer; the first network send is
  // fire-and-forget).
  // Apply the persisted theme prefs first so the app_opened event's global
  // `theme` prop reports the user's actual variant rather than the
  // compile-time default. The root app re-applies them in initState (harmless
  // — idempotent — and that's where the debug-define overrides layer on top).
  applyPersistedThemePrefs();
  await Analytics.init(config.aptabaseAppKey);

  // Derived from enableFlashcardsKnob (hardcoded; see globals) plus the user's
  // hide-revision switch.
  showFlashcards = getShowFlashcards();

  // One-shot migration of stored DolphinSR review history from the v1 master id
  // shape ("entryKey-firstVideoFilename") to the v2 shape (per-saved-video).
  // No-op after the first successful run. Runs after the entry load because it
  // walks the dictionary to resolve legacy master ids.
  await migrateLegacyReviewsIfNeeded();

  // The stored review history is append-only and replayed in full when building
  // a revision session, so its size bounds both startup-adjacent work and how
  // long that replay takes on slow devices. Logged so user reports show when a
  // history has grown big enough to need compaction.
  printAndLog("Stored review history: ${reviewHistory.storedCount} reviews");

  // Opt in to the shared-lists feature. Runs after the entry load because the
  // synced-list manager resolves owner-share metadata against
  // userEntryListManager, which the entry load initializes.
  await setupSharing(config.sharingConfig);

  // Remove the splash screen (native only; see preserve above).
  if (!kIsWeb && handleNativeSplash) {
    FlutterNativeSplash.remove();
  }

  StartupTiming.mark('setup');
  printAndLog("Setup complete, running app");
}

/// The shared body of the apps' `main()`.
///
/// On web, deliberately a single runApp() — NOT an early runApp() with a
/// loading screen. A first runApp() before setup makes Flutter's web engine
/// normalise the browser URL to "/" and clear the title before go_router and
/// MaterialApp.title read them, which dropped /share/<id> deep links onto the
/// home tab and left the tab title showing the bare URL. The web boot/loading
/// indication lives in web/index.html instead, which Flutter replaces on its
/// first frame without touching routing.
///
/// On native there is no URL to protect, so a cold start (no cached
/// dictionary, blocking download ahead) swaps the native splash for an interim
/// StartupLoadingApp with live progress; the real app replaces it when setup
/// completes. Warm starts never show it — they hold the splash to the first
/// real frame exactly as before.
///
/// Startup failures land on ErrorFallback, whose Retry re-runs the whole setup
/// (with a longer per-request timeout — a slow network may need more than the
/// first pass's bound). Failures happen inside setup's first-frame barrier, so
/// the post-barrier steps can't have run twice; the ones that could ever be
/// reached twice are idempotent.
///
/// A version found to be yanked lands on ForceUpgradePage. Usually that is
/// known from the stored list before anything is drawn. When the list fetched
/// behind the first screen is what says so, the page replaces whatever is up
/// at that moment (the loading screen, the error screen or the app itself),
/// and the app is not started afterwards if it hadn't been yet.
Future<void> runDictionaryApp(
  DictAppBootstrapConfig config, {
  required String appName,
  required String iOSAppId,
  required String androidAppId,
  required Widget Function(Locale startingLocale) buildApp,
}) async {
  // Clean web URLs (e.g. /share/<id>) instead of the default hash routing, so
  // the share-link deep routes resolve. No-op on mobile.
  if (kIsWeb) {
    usePathUrlStrategy();
    // go_router only reflects `go()` in the browser URL by default; `push` /
    // `replace` (which is how an entry page is opened, see
    // defaultNavigateToEntryPage) leave the URL unchanged unless this is set.
    // Without it /word/<key> never shows up in the address bar.
    GoRouter.optionURLReflectsImperativeAPIs = true;
  }
  StartupTiming.start();
  printAndLog("Start of main");

  // Set once this version is known to be yanked, by either route. From then
  // on the force-upgrade page owns the screen and nothing else is run.
  var yanked = false;
  void showForceUpgrade(YankedVersionError e) {
    if (yanked) return;
    yanked = true;
    runApp(
      ForceUpgradePage(
        error: e,
        iOSAppId: iOSAppId,
        androidAppId: androidAppId,
      ),
    );
  }

  var firstAttempt = true;
  while (true) {
    try {
      await setupDictionaryApp(
        config,
        // Never re-preserve the splash on a retry: by then the error screen
        // has long since removed it and we're rendering real frames.
        handleNativeSplash: firstAttempt,
        onBlockingDownloadStarted: kIsWeb
            ? null // Web keeps the single runApp — see the doc comment above.
            : (loader) {
                if (yanked) return;
                FlutterNativeSplash.remove();
                runApp(StartupLoadingApp(config: config, loader: loader));
              },
        onYankedVersionDiscovered: showForceUpgrade,
        dataRequestTimeout: firstAttempt
            ? kDataFetchTimeout
            : kDataFetchTimeoutRetry,
      );
      if (yanked) return;
      runApp(buildApp(startingLocale));
      StartupTiming.reportAfterFirstFrame();
      return;
    } on YankedVersionError catch (e) {
      showForceUpgrade(e);
      return;
    } catch (error, stackTrace) {
      if (yanked) return;
      printAndLog("App startup failed: $error\n$stackTrace");
      StartupTiming.noteRetry();
      final retry = Completer<void>();
      runApp(
        ErrorFallback(
          appName: appName,
          error: error,
          stackTrace: stackTrace,
          faqUrl: config.faqUrl,
          onRetry: retry.complete,
        ),
      );
      await retry.future;
      printAndLog("User requested a startup retry");
      firstAttempt = false;
    }
  }
}
