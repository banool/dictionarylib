import 'dart:async';

import 'package:dictionarylib/advisories.dart';
import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/globals.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Advisories are shown from what the last launch stored and brought up to
/// date behind the first screen. These cover the storing, the reading back,
/// what counts as new, and what a bad answer from the network may not do.

final Uri _url = Uri.parse('https://example.test/advisories.md');

String _file(int count, {String extra = ''}) => [
  '//// A comment header, as every advisories file has.',
  for (var i = 1; i <= count; i++) ...[
    'START===',
    'DATE===2026-01-0$i',
    'Advisory number $i.',
    'END===',
  ],
  extra,
].join('\n');

Future<T> _withResponse<T>(
  FutureOr<http.Response> Function(http.Request request) respond,
  Future<T> Function() body,
) => http.runWithClient(body, () => MockClient((r) async => respond(r)));

Future<void> _prefs(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  sharedPreferences = await SharedPreferences.getInstance();
}

void main() {
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _prefs({});
    packageInfo = PackageInfo(
      appName: 'Test',
      packageName: 'test',
      version: '2.3.0',
      buildNumber: '1',
    );
    advisoriesResponse = null;
    advisoryShownOnce = false;
    appFirstFrameShown = false;
  });

  tearDown(() {
    packageInfo = null;
    advisoriesResponse = null;
    advisoryShownOnce = false;
    appFirstFrameShown = false;
  });

  group('parseAdvisories', () {
    test('reads sections oldest first and skips comments', () {
      final advisories = parseAdvisories(_file(2));
      expect(advisories.map((a) => a.date), ['2026-01-01', '2026-01-02']);
      expect(advisories.first.lines, ['Advisory number 1.']);
    });

    test('drops a section whose version range excludes this build', () {
      final advisories = parseAdvisories(
        _file(
          1,
          extra: [
            'START===',
            'DATE===2026-02-01',
            'MINVERSION===3.0.0',
            'Only for a later version.',
            'END===',
          ].join('\n'),
        ),
      );
      expect(advisories.map((a) => a.date), ['2026-01-01']);
    });
  });

  group('looksLikeAdvisoriesFile', () {
    test('accepts a file with only its comment header', () {
      expect(looksLikeAdvisoriesFile('//// nothing yet\n'), isTrue);
    });

    test('accepts a file with a section and no header', () {
      expect(looksLikeAdvisoriesFile('START===\nDATE===x\nhi\nEND==='), isTrue);
    });

    test('rejects a web page', () {
      expect(
        looksLikeAdvisoriesFile('<html><body>Sign in to Wi-Fi</body></html>'),
        isFalse,
      );
    });
  });

  group('loadCachedAdvisories', () {
    test('is null when nothing has been stored', () {
      expect(loadCachedAdvisories(), isNull);
    });

    test('reads the stored file with no network', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(3), KEY_ADVISORY_VERSION: 3});
      // Any request would throw: no client is installed for this zone, and
      // the real one can't reach example.test.
      final response = loadCachedAdvisories()!;
      expect(response.advisories, hasLength(3));
      expect(response.newAdvisories, isFalse);
    });

    test('counts advisories past the seen count as new', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(3), KEY_ADVISORY_VERSION: 2});
      expect(loadCachedAdvisories()!.newAdvisories, isTrue);
    });
  });

  group('refreshAdvisories', () {
    test('stores what it fetched for the next launch', () async {
      final response = await _withResponse(
        (_) => http.Response(_file(2), 200),
        () => refreshAdvisories(_url),
      );
      expect(response!.advisories, hasLength(2));
      expect(sharedPreferences.getString(KEY_ADVISORIES_CACHE), _file(2));
      // And the next launch reads it back without asking.
      expect(loadCachedAdvisories()!.advisories, hasLength(2));
    });

    test('does not mark anything seen by fetching it', () async {
      await _prefs({KEY_ADVISORY_VERSION: 1});
      final response = await _withResponse(
        (_) => http.Response(_file(2), 200),
        () => refreshAdvisories(_url),
      );
      expect(response!.newAdvisories, isTrue);
      expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 1);
      // Still new at the next launch, until the News page is opened.
      expect(loadCachedAdvisories()!.newAdvisories, isTrue);
    });

    test('a failed request leaves the stored copy alone', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(2)});
      final response = await _withResponse(
        (_) => throw http.ClientException('offline'),
        () => refreshAdvisories(_url),
      );
      expect(response, isNull);
      expect(sharedPreferences.getString(KEY_ADVISORIES_CACHE), _file(2));
    });

    test('an error status leaves the stored copy alone', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(2), KEY_ADVISORY_VERSION: 2});
      final response = await _withResponse(
        (_) => http.Response('Not Found', 404),
        () => refreshAdvisories(_url),
      );
      expect(response, isNull);
      expect(sharedPreferences.getString(KEY_ADVISORIES_CACHE), _file(2));
      expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 2);
    });

    test('a captive portal page leaves the stored copy alone', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(2), KEY_ADVISORY_VERSION: 2});
      final response = await _withResponse(
        (_) => http.Response('<html>Sign in to continue</html>', 200),
        () => refreshAdvisories(_url),
      );
      expect(response, isNull);
      expect(sharedPreferences.getString(KEY_ADVISORIES_CACHE), _file(2));
      expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 2);
    });

    test('gives up after its timeout and leaves the stored copy', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(1)});
      final never = Completer<http.Response>();
      final response = await _withResponse(
        (_) => never.future,
        () =>
            refreshAdvisories(_url, timeout: const Duration(milliseconds: 50)),
      );
      expect(response, isNull);
      expect(sharedPreferences.getString(KEY_ADVISORIES_CACHE), _file(1));
    });

    test('brings the seen count down when advisories are removed', () async {
      await _prefs({KEY_ADVISORY_VERSION: 5});
      await _withResponse(
        (_) => http.Response(_file(3), 200),
        () => refreshAdvisories(_url),
      );
      expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 3);
      // So the next one added is new again.
      final response = await _withResponse(
        (_) => http.Response(_file(4), 200),
        () => refreshAdvisories(_url),
      );
      expect(response!.newAdvisories, isTrue);
    });
  });

  group('markAdvisoriesSeen', () {
    test('stops them counting as new at the next launch', () async {
      await _prefs({KEY_ADVISORIES_CACHE: _file(3), KEY_ADVISORY_VERSION: 1});
      advisoriesResponse = loadCachedAdvisories();
      expect(advisoriesResponse!.newAdvisories, isTrue);

      await markAdvisoriesSeen();

      expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), 3);
      expect(loadCachedAdvisories()!.newAdvisories, isFalse);
    });

    test('does nothing when there are no advisories to have seen', () async {
      await markAdvisoriesSeen();
      expect(sharedPreferences.getInt(KEY_ADVISORY_VERSION), isNull);
    });
  });

  group('applyRefreshedAdvisories', () {
    AdvisoriesResponse fresh({required bool isNew}) => AdvisoriesResponse(
      advisories: parseAdvisories(_file(2)),
      newAdvisories: isNew,
    );

    test('before the first frame, new advisories may open the News page', () {
      applyRefreshedAdvisories(fresh(isNew: true));
      expect(advisoriesResponse!.newAdvisories, isTrue);
      expect(advisoryShownOnce, isFalse);
    });

    test('once the app is up, new advisories only show the badge', () {
      appFirstFrameShown = true;
      applyRefreshedAdvisories(fresh(isNew: true));
      // Still flagged new (the badge), but the page won't open by itself.
      expect(advisoriesResponse!.newAdvisories, isTrue);
      expect(advisoryShownOnce, isTrue);
    });

    test('once the app is up, nothing new changes nothing else', () {
      appFirstFrameShown = true;
      applyRefreshedAdvisories(fresh(isNew: false));
      expect(advisoryShownOnce, isFalse);
    });

    test('tells whoever is listening', () {
      var notified = 0;
      void listener() => notified++;
      advisoriesNotifier.addListener(listener);
      addTearDown(() => advisoriesNotifier.removeListener(listener));
      applyRefreshedAdvisories(fresh(isNew: false));
      expect(notified, 1);
    });
  });
}
