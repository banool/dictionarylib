import 'package:flutter/widgets.dart';

import 'analytics.dart';
import 'common.dart' show printAndLog, rootNavigatorKey;
import 'globals.dart' show appFirstFrameShown;

/// Where a launch's time goes, from the start of Dart's `main()` to the app's
/// first frame, so launch speed can be read from real devices rather than
/// guessed at.
///
/// The clock starts when [start] is first called, which runDictionaryApp does
/// before anything else. What comes before that (the OS starting the process,
/// the Flutter engine and the Dart VM coming up) is not in these numbers:
/// Dart has no way to see it without native code on each platform.
///
/// One line goes to the log on every launch, and one `app_startup` analytics
/// event with the same figures as coarse buckets (see
/// [Analytics.durationBucket]).
class StartupTiming {
  StartupTiming._();

  static final Stopwatch _clock = Stopwatch();

  /// Milliseconds from [start] at which each named point was reached.
  static final Map<String, int> _marks = {};

  static int? _dataStartedAt;
  static int? _dataMs;
  static bool _coldStart = false;
  static bool _retried = false;
  static bool _reported = false;

  /// Start the clock. Only the first call does anything, so the shared setup
  /// can call it too for callers that skip runDictionaryApp (the test
  /// harness).
  static void start() {
    if (!_clock.isRunning) _clock.start();
  }

  /// Note that [point] has been reached. The first time wins, which keeps a
  /// retried setup from moving a mark.
  static void mark(String point) {
    _marks.putIfAbsent(point, () => _clock.elapsedMilliseconds);
  }

  /// The dictionary load (read, parse, apply; or the blocking download on a
  /// cold start) is starting.
  static void dataLoadStarted() {
    _dataStartedAt ??= _clock.elapsedMilliseconds;
  }

  /// The dictionary load has finished.
  static void dataLoadFinished() {
    final startedAt = _dataStartedAt;
    if (startedAt == null) return;
    _dataMs ??= _clock.elapsedMilliseconds - startedAt;
  }

  /// This launch has no dictionary on disk and is downloading it: its total is
  /// mostly that download, so it is reported apart from ordinary launches.
  static void noteColdStart() {
    _coldStart = true;
  }

  /// Setup failed, so the app will only start if the person presses Retry.
  /// The clock keeps running while they read the error screen, so this launch
  /// is not reported.
  static void noteRetry() {
    _retried = true;
  }

  /// The figures as they stand, for the log line and for tests.
  static Map<String, int?> get snapshot => {
    'prefs': _marks['prefs'],
    'data': _dataMs,
    'setup': _marks['setup'],
    'first_frame': _marks['first_frame'],
  };

  /// The most frames [reportAfterFirstFrame] waits through for the app's first
  /// page before reporting anyway.
  static const int _maxFramesToWait = 20;

  /// Call right after `runApp` for the app proper: reports once the first
  /// frame with a page in it has been built, laid out and painted.
  ///
  /// That is not always the very first frame. The router works out its first
  /// route asynchronously, so the first frame can be an empty shell; the frame
  /// that counts is the first one after which the root navigator exists.
  static void reportAfterFirstFrame() {
    var framesSeen = 0;
    void onFrame(Duration _) {
      framesSeen += 1;
      final pageUp = rootNavigatorKey.currentState != null;
      if (!pageUp && framesSeen < _maxFramesToWait) {
        WidgetsBinding.instance.addPostFrameCallback(onFrame);
        WidgetsBinding.instance.scheduleFrame();
        return;
      }
      _report();
    }

    WidgetsBinding.instance.addPostFrameCallback(onFrame);
    // runApp has a frame on the way already; this is for a caller that
    // hasn't, so the report can't be left waiting on a frame nobody asked for.
    WidgetsBinding.instance.scheduleFrame();
  }

  static void _report() {
    appFirstFrameShown = true;
    if (_reported) return;
    _reported = true;
    mark('first_frame');
    final kind = _retried ? 'retry' : (_coldStart ? 'cold' : 'warm');
    printAndLog(
      "Startup timing ($kind, ms from main): prefs ready ${_marks['prefs']}, "
      "dictionary load took $_dataMs, setup done ${_marks['setup']}, "
      "first frame ${_marks['first_frame']}",
    );
    if (_retried) return;
    final total = _marks['first_frame'];
    if (total == null) return;
    Analytics.track(
      'app_startup',
      props: {
        'kind': kind,
        'total': Analytics.durationBucket(total),
        if (_dataMs != null) 'data': Analytics.durationBucket(_dataMs!),
        if (_marks['prefs'] != null)
          'prefs': Analytics.durationBucket(_marks['prefs']!),
      },
    );
  }

  /// Back to a stopped clock with nothing recorded.
  @visibleForTesting
  static void reset() {
    _clock
      ..stop()
      ..reset();
    _marks.clear();
    _dataStartedAt = null;
    _dataMs = null;
    _coldStart = false;
    _retried = false;
    _reported = false;
  }
}
