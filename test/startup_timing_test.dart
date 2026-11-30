import 'package:dictionarylib/analytics.dart';
import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/globals.dart';
import 'package:dictionarylib/startup_timing.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Analytics.durationBucket', () {
    test('puts each duration in the band that holds it', () {
      expect(Analytics.durationBucket(0), '0-100');
      expect(Analytics.durationBucket(99), '0-100');
      expect(Analytics.durationBucket(100), '100-250');
      expect(Analytics.durationBucket(249), '100-250');
      expect(Analytics.durationBucket(250), '250-500');
      expect(Analytics.durationBucket(500), '500-750');
      expect(Analytics.durationBucket(750), '750-1000');
      expect(Analytics.durationBucket(1000), '1000-1500');
      expect(Analytics.durationBucket(1500), '1500-2000');
      expect(Analytics.durationBucket(2000), '2000-3000');
      expect(Analytics.durationBucket(3000), '3000-5000');
      expect(Analytics.durationBucket(5000), '5000-10000');
      expect(Analytics.durationBucket(10000), '10000+');
      expect(Analytics.durationBucket(600000), '10000+');
    });
  });

  group('StartupTiming', () {
    setUp(() {
      StartupTiming.reset();
      appFirstFrameShown = false;
    });
    tearDown(() {
      StartupTiming.reset();
      appFirstFrameShown = false;
    });

    test('keeps the first time a point was reached', () async {
      StartupTiming.start();
      StartupTiming.mark('prefs');
      final first = StartupTiming.snapshot['prefs'];
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // A retried setup reaches the same point again.
      StartupTiming.mark('prefs');
      expect(StartupTiming.snapshot['prefs'], first);
    });

    test('times the dictionary load as a duration, not a point', () async {
      StartupTiming.start();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      StartupTiming.dataLoadStarted();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      StartupTiming.dataLoadFinished();
      final data = StartupTiming.snapshot['data']!;
      expect(data, greaterThanOrEqualTo(25));
      // Not the 60 ms since the clock started.
      expect(data, lessThan(55));
    });

    test('a finish with no start records nothing', () {
      StartupTiming.start();
      StartupTiming.dataLoadFinished();
      expect(StartupTiming.snapshot['data'], isNull);
    });

    testWidgets('an empty first frame is not the first frame: it waits for '
        'the app\'s first page', (tester) async {
      StartupTiming.start();
      // The router hasn't produced a page yet.
      await tester.pumpWidget(const SizedBox());
      StartupTiming.reportAfterFirstFrame();
      await tester.pump();
      expect(appFirstFrameShown, isFalse);
      expect(StartupTiming.snapshot['first_frame'], isNull);

      // Now it has: the root navigator is in the tree.
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Navigator(
            key: rootNavigatorKey,
            onGenerateRoute: (_) => PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => const SizedBox(),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(appFirstFrameShown, isTrue);
      expect(StartupTiming.snapshot['first_frame'], isNotNull);
    });

    testWidgets('gives up waiting for a page that never comes', (tester) async {
      StartupTiming.start();
      await tester.pumpWidget(const SizedBox());
      StartupTiming.reportAfterFirstFrame();
      for (var i = 0; i < 25; i++) {
        await tester.pump();
      }
      expect(appFirstFrameShown, isTrue);
    });
  });
}
