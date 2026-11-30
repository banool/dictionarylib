import 'dart:io';

import 'package:dictionarylib/advisories.dart';
import 'package:dictionarylib/app_bootstrap.dart';
import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/entry_types.dart';
import 'package:dictionarylib/globals.dart';
import 'package:dictionarylib/page_force_upgrade.dart';
import 'package:dictionarylib/page_news.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';

import '../config.dart';
import '../helpers.dart';

// A launch draws its first screen from the advisories and the yanked-versions
// list that the last launch stored, and fetches both behind it. This runs the
// app's real startup on a device against a server the test controls, standing
// in for GitHub, and walks through what that server can do to a launch:
// answer late, not answer at all, yank the running version, take the yank
// back, and publish news while the app is open.
//
// The dictionary itself still comes from the real network, as in every suite.

String _advisoriesFile(int count) => [
  '//// Test advisories.',
  for (var i = 1; i <= count; i++) ...[
    'START===',
    'DATE===2026-01-0$i',
    'Test advisory number $i.',
    'END===',
  ],
].join('\n');

/// Stands in for the host the advisories and yanked-versions files are
/// fetched from. Each file can be answered, held (the request is accepted and
/// gets no reply until [release]) or cut off (the connection is dropped, as
/// when there is no network).
class _MetadataServer {
  _MetadataServer._(this._server);

  final HttpServer _server;

  String advisories = _advisoriesFile(0);
  String yanked = '0.0.1';

  bool holdAdvisories = false;
  bool holdYanked = false;
  bool down = false;

  final List<HttpRequest> _held = [];

  int get heldCount => _held.length;

  Uri get advisoriesUrl =>
      Uri.parse('http://127.0.0.1:${_server.port}/advisories.md');
  String get yankedVersionsUrl =>
      'http://127.0.0.1:${_server.port}/yanked_versions';

  static Future<_MetadataServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final self = _MetadataServer._(server);
    server.listen(self._handle);
    return self;
  }

  bool _isAdvisories(HttpRequest request) =>
      request.uri.path.contains('advisories');

  Future<void> _handle(HttpRequest request) async {
    if (down) {
      final socket = await request.response.detachSocket(writeHeaders: false);
      socket.destroy();
      return;
    }
    final hold = _isAdvisories(request) ? holdAdvisories : holdYanked;
    if (hold) {
      _held.add(request);
      return;
    }
    await _answer(request);
  }

  Future<void> _answer(HttpRequest request) async {
    request.response
      ..statusCode = 200
      ..write(_isAdvisories(request) ? advisories : yanked);
    await request.response.close();
  }

  /// Answer everything that was being held, and stop holding.
  Future<void> release() async {
    holdAdvisories = false;
    holdYanked = false;
    final held = List.of(_held);
    _held.clear();
    for (final request in held) {
      await _answer(request);
    }
  }

  Future<void> close() => _server.close(force: true);
}

/// Wait, in real time, for [condition]. For things the app does behind the
/// scenes with nothing on screen to pump.
Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting: $reason');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

/// The same wait with the app on screen, pumping frames while it waits.
Future<void> _untilOnScreen(
  WidgetTester tester,
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting: $reason');
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void runStartupMetadataSuite(DictAppTestConfig cfg) {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a launch draws from stored advisories and yanked versions and '
      'never waits on the network for them', (WidgetTester tester) async {
    final appConfig = cfg.bootstrapConfig;
    if (appConfig == null) {
      fail('This suite needs DictAppTestConfig.bootstrapConfig');
    }
    final server = await _MetadataServer.start();
    addTearDown(server.close);
    final config = appConfig.withMetadataUrls(
      advisoriesUrl: server.advisoriesUrl,
      yankedVersionsUrl: server.yankedVersionsUrl,
    );

    final List<YankedVersionError> yankedLater = [];
    Future<void> launch() => setupDictionaryApp(
      config,
      handleNativeSplash: false,
      onYankedVersionDiscovered: yankedLater.add,
    );

    List<String>? storedYanked() =>
        sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE);

    // --- A first launch, with a network that accepts both requests and never
    // answers. Nothing is stored yet, so this is also the first launch after
    // updating to a build that stores them.
    server
      ..advisories = _advisoriesFile(2)
      ..holdAdvisories = true
      ..holdYanked = true;
    await launch();
    await _until(
      () => server.heldCount == 2,
      reason: 'both metadata requests to have been made',
    );
    // Startup has finished and neither has been answered.
    expect(advisoriesResponse, isNull);
    expect(storedYanked(), isNull);
    expect(entriesGlobal, isNotEmpty);

    // --- The answers arrive. Before the app's first frame that is as good as
    // having had them at startup: the news counts as new and may open by
    // itself, as it does on a fresh install today.
    await server.release();
    await _until(
      () => advisoriesResponse != null && storedYanked() != null,
      reason: 'the late answers to be taken in and stored',
    );
    expect(advisoriesResponse!.advisories, hasLength(2));
    expect(advisoriesResponse!.newAdvisories, isTrue);
    expect(advisoryShownOnce, isFalse);
    expect(storedYanked(), ['0.0.1']);
    expect(yankedLater, isEmpty);

    // --- The next launch, with no network at all: the news is there anyway.
    server.down = true;
    advisoriesResponse = null;
    await launch();
    expect(advisoriesResponse, isNotNull);
    expect(advisoriesResponse!.advisories, hasLength(2));
    // A moment for the two doomed fetches to fail and change nothing.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(advisoriesResponse!.advisories, hasLength(2));
    expect(storedYanked(), ['0.0.1']);

    // --- A launch on a network that swallows requests: both are accepted and
    // neither is answered. The dictionary is on disk by now, so there is
    // nothing else this launch could be waiting for, and it has to be up in
    // less time than any code that waited on a fetch would give up in. (A
    // launch like this takes a fraction of a second; the shortest a fetch is
    // ever waited for is kMetadataFetchTimeout.)
    server
      ..down = false
      ..holdAdvisories = true
      ..holdYanked = true;
    final launchTime = Stopwatch()..start();
    await launch();
    launchTime.stop();
    expect(
      launchTime.elapsed,
      lessThan(kMetadataFetchTimeout),
      reason:
          'a launch with the dictionary on disk waited on the network: it '
          'took ${launchTime.elapsedMilliseconds} ms with the advisories and '
          'yanked-versions requests left unanswered',
    );
    await _until(
      () => server.heldCount == 2,
      reason: 'both metadata requests of this launch to have been made',
    );
    await server.release();

    // --- This version is yanked. The launch that finds out starts normally
    // (its stored list didn't say so) and is told moments later.
    final mine = packageInfo!.version;
    server.yanked = '0.0.1\n$mine';
    await launch();
    await _until(
      () => yankedLater.isNotEmpty,
      reason: 'the background fetch to report the yanked version',
    );
    expect(yankedLater.single.version, mine);
    expect(storedYanked(), contains(mine));

    // --- From then on a launch is turned away before anything is drawn, with
    // or without a network.
    server.down = true;
    await expectLater(launch(), throwsA(isA<YankedVersionError>()));
    server.down = false;
    await expectLater(launch(), throwsA(isA<YankedVersionError>()));

    // --- The yank is taken back: the next launch asks again, and is let in.
    server.yanked = '0.0.1';
    yankedLater.clear();
    await launch();
    expect(storedYanked(), ['0.0.1']);
    expect(yankedLater, isEmpty);

    // --- News published while the app is open. The person has read the two
    // stored advisories; a third is on the server, and its answer is held
    // until the app is up.
    await sharedPreferences.setInt(KEY_ADVISORY_VERSION, 2);
    server
      ..advisories = _advisoriesFile(3)
      ..holdAdvisories = true;
    advisoryShownOnce = false;
    await launch();
    expect(advisoriesResponse!.advisories, hasLength(2));
    expect(advisoriesResponse!.newAdvisories, isFalse);

    await tester.pumpWidget(cfg.buildApp(LOCALE_ENGLISH));
    await settle(tester);
    // What runDictionaryApp records once the app's first frame is drawn.
    appFirstFrameShown = true;
    addTearDown(() => appFirstFrameShown = false);

    final newsButton = find.byIcon(Icons.campaign_outlined);
    final newsBadge = find.ancestor(
      of: newsButton,
      matching: find.byType(Badge),
    );
    expect(newsButton, findsOneWidget);
    expect(newsBadge, findsNothing);

    await _until(
      () => server.heldCount == 1,
      reason: 'the advisories request of this launch to have been made',
    );
    await server.release();
    await _untilOnScreen(
      tester,
      () => newsBadge.evaluate().isNotEmpty,
      reason: 'the News button to show its badge once the new advisory lands',
    );
    // It did not take the screen over.
    await settle(tester);
    expect(find.byType(NewsPage), findsNothing);
    expect(advisoriesResponse!.advisories, hasLength(3));
    // And it isn't marked as seen until the person looks.
    expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 2);

    // --- Opening the News page is what counts as seeing it.
    await tester.tap(newsButton);
    await settle(tester);
    expect(find.byType(NewsPage), findsOneWidget);
    expect(find.text('2026-01-03'), findsOneWidget);
    expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 3);

    await tester.pageBack();
    await settle(tester);
    expect(find.byType(NewsPage), findsNothing);
    expect(newsButton, findsOneWidget);
    expect(newsBadge, findsNothing);

    // The next launch reads three, none of them new.
    final nextLaunch = loadCachedAdvisories()!;
    expect(nextLaunch.advisories, hasLength(3));
    expect(nextLaunch.newAdvisories, isFalse);
  });
}
