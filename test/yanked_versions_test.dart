import 'dart:async';

import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/globals.dart';
import 'package:dictionarylib/page_force_upgrade.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A launch decides whether its version is yanked from the list the last
/// launch stored, without waiting on the network, and fetches the list behind
/// the first screen. These cover each way that can go.

const String _url = 'https://example.test/yanked_versions';
const String _mine = '2.3.0';

Future<void> _prefs(Map<String, Object> values) async {
  SharedPreferences.setMockInitialValues(values);
  sharedPreferences = await SharedPreferences.getInstance();
}

/// A network whose answer to the yanked-versions request arrives when the test
/// says so.
class _Network {
  final List<Completer<http.Response>> _pending = [];

  int get requests => _pending.length;

  Future<http.Response> _handle(http.Request request) {
    final answer = Completer<http.Response>();
    _pending.add(answer);
    return answer.future;
  }

  void answer(String body, {int status = 200}) =>
      _pending.last.complete(http.Response(body, status));

  void fail() => _pending.last.completeError(http.ClientException('offline'));

  Future<T> run<T>(Future<T> Function() body) =>
      http.runWithClient(body, () => MockClient(_handle));
}

/// Lets the futures a completed request wakes up run to their end.
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 20));

void main() {
  late _Network network;
  late GitHubYankedVersionChecker checker;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await _prefs({});
    packageInfo = PackageInfo(
      appName: 'Test',
      packageName: 'test',
      version: _mine,
      buildNumber: '1',
    );
    network = _Network();
    checker = GitHubYankedVersionChecker(_url);
  });

  tearDown(() => packageInfo = null);

  group('parseYankedVersions', () {
    test('reads one version per line, ignoring blank lines and spaces', () {
      expect(
        GitHubYankedVersionChecker.parseYankedVersions('1.0.0\n 2.1.3 \n\n'),
        ['1.0.0', '2.1.3'],
      );
    });

    test('an empty file is an empty list, not a failure', () {
      expect(GitHubYankedVersionChecker.parseYankedVersions('\n'), isEmpty);
    });

    test('a web page is not a yanked versions file', () {
      expect(
        GitHubYankedVersionChecker.parseYankedVersions(
          '<html>\n<body>Sign in to Wi-Fi</body>\n</html>',
        ),
        isNull,
      );
    });
  });

  group('with nothing stored', () {
    test('starts without waiting for the network', () async {
      await network.run(() async {
        await checker.throwIfShouldUpgrade();
        // Returned, although the request it made has had no answer.
        await _settle();
        expect(network.requests, 1);
        network.answer('1.0.0');
        await _settle();
      });
      expect(sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE), [
        '1.0.0',
      ]);
    });

    test('reports a yanked version when the answer comes in', () async {
      YankedVersionError? discovered;
      await network.run(() async {
        await checker.throwIfShouldUpgrade(
          onYankedLater: (e) => discovered = e,
        );
        await _settle();
        expect(discovered, isNull);
        network.answer('1.0.0\n$_mine');
        await _settle();
      });
      expect(discovered?.version, _mine);
      expect(discovered?.yankedVersions, ['1.0.0', _mine]);
    });

    test('says nothing when the fetch fails', () async {
      YankedVersionError? discovered;
      await network.run(() async {
        await checker.throwIfShouldUpgrade(
          onYankedLater: (e) => discovered = e,
        );
        await _settle();
        network.fail();
        await _settle();
      });
      expect(discovered, isNull);
      expect(
        sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE),
        isNull,
      );
    });
  });

  group('with a stored list that does not name this version', () {
    setUp(
      () => _prefs({
        KEY_YANKED_VERSIONS_CACHE: ['1.0.0'],
      }),
    );

    test('starts without waiting, then stores the fresh list', () async {
      await network.run(() async {
        await checker.throwIfShouldUpgrade();
        await _settle();
        expect(network.requests, 1);
        network.answer('1.0.0\n1.5.0');
        await _settle();
      });
      expect(sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE), [
        '1.0.0',
        '1.5.0',
      ]);
    });

    test('a version yanked since is turned away at the next launch with '
        'no network', () async {
      await network.run(() async {
        await checker.throwIfShouldUpgrade();
        await _settle();
        network.answer('1.0.0\n$_mine');
        await _settle();
      });

      // The next launch, offline.
      final next = _Network();
      await next.run(() async {
        final check = checker.throwIfShouldUpgrade();
        await _settle();
        next.fail();
        await expectLater(check, throwsA(isA<YankedVersionError>()));
      });
    });
  });

  group('with a stored list that names this version', () {
    setUp(
      () => _prefs({
        KEY_YANKED_VERSIONS_CACHE: ['1.0.0', _mine],
      }),
    );

    test('asks again, and turns the person away if it is still '
        'yanked', () async {
      await network.run(() async {
        final check = checker.throwIfShouldUpgrade();
        await _settle();
        expect(network.requests, 1);
        network.answer('1.0.0\n$_mine');
        await expectLater(check, throwsA(isA<YankedVersionError>()));
      });
    });

    test('turns the person away when there is no answer', () async {
      await network.run(() async {
        final check = checker.throwIfShouldUpgrade();
        await _settle();
        network.fail();
        await expectLater(
          check,
          throwsA(
            isA<YankedVersionError>().having(
              (e) => e.yankedVersions,
              'the stored list',
              ['1.0.0', _mine],
            ),
          ),
        );
      });
    });

    test('lets the person in once the version is off the list', () async {
      await network.run(() async {
        final check = checker.throwIfShouldUpgrade();
        await _settle();
        network.answer('1.0.0');
        await check;
      });
      expect(sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE), [
        '1.0.0',
      ]);
    });

    test('a captive portal page does not lift the yank', () async {
      await network.run(() async {
        final check = checker.throwIfShouldUpgrade();
        await _settle();
        network.answer('<html>\nSign in to continue\n</html>');
        await expectLater(check, throwsA(isA<YankedVersionError>()));
      });
      expect(sharedPreferences.getStringList(KEY_YANKED_VERSIONS_CACHE), [
        '1.0.0',
        _mine,
      ]);
    });

    test('an error status does not lift the yank', () async {
      await network.run(() async {
        final check = checker.throwIfShouldUpgrade();
        await _settle();
        network.answer('Not Found', status: 404);
        await expectLater(check, throwsA(isA<YankedVersionError>()));
      });
    });
  });

  test('without package info it does not check, and asks nothing', () async {
    packageInfo = null;
    await network.run(() => checker.throwIfShouldUpgrade());
    expect(network.requests, 0);
  });
}
