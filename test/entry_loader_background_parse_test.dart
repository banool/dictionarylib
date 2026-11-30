import 'dart:io';

import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/data_fetch.dart';
import 'package:dictionarylib/entry_loader.dart';
import 'package:dictionarylib/entry_types.dart';
import 'package:dictionarylib/globals.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '_helpers.dart';

/// A downloaded dictionary is parsed on a background isolate when the loader
/// supplies a parser for one, and the copy on disk is parsed on the UI isolate
/// at launch (see the comments on EntryLoader for why each is where it is).
///
/// The parser here says where it ran. A background isolate starts with its
/// own, fresh copies of every top-level variable, so one that the test sets on
/// the UI isolate is still unset wherever else the parser runs.

bool _thisIsTheUiIsolate = false;

/// Parses anything into one entry, keyed by where the parsing happened.
Set<Entry> _parseAndSayWhere(String data) {
  if (data == 'unparseable') throw const FormatException('bad dump');
  return {FakeEntry(_thisIsTheUiIsolate ? 'ui' : 'background')};
}

class _Loader extends EntryLoader {
  _Loader({required this.inBackground, this.dump = 'a dump'});

  final bool inBackground;
  final String dump;

  /// What was last handed to [setEntriesGlobal].
  Set<Entry>? applied;

  /// Each status the loader reported, in order.
  final List<DictionaryDownloadStage?> stages = [];

  @override
  EntriesParser? get backgroundEntriesParser =>
      inBackground ? _parseAndSayWhere : null;

  @override
  Set<Entry> loadEntriesInner(String data) => _parseAndSayWhere(data);

  @override
  Future<NewData?> downloadNewData(
    int currentVersion,
    bool forceDownload, {
    Duration requestTimeout = kDataFetchTimeout,
  }) async => NewData(dump, currentVersion, currentVersion + 1);

  // Only the parse is under test: skip the globals the real one rebuilds.
  @override
  void setEntriesGlobal(Set<Entry> entries) => applied = entries;
}

/// Hands out [path] as the documents directory.
class _DocumentsIn extends PathProviderPlatform {
  _DocumentsIn(this.path);

  final String path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

void main() {
  late Directory documents;
  late PathProviderPlatform realPathProvider;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    _thisIsTheUiIsolate = true;
    SharedPreferences.setMockInitialValues({});
    sharedPreferences = await SharedPreferences.getInstance();
    documents = Directory.systemTemp.createTempSync('background_parse');
    realPathProvider = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _DocumentsIn(documents.path);
  });

  tearDown(() {
    PathProviderPlatform.instance = realPathProvider;
    if (documents.existsSync()) documents.deleteSync(recursive: true);
  });

  String keyOf(Set<Entry>? entries) => entries!.single.getKey();

  test('a downloaded dump is parsed off the UI isolate', () async {
    final loader = _Loader(inBackground: true);
    loader.downloadStatusNotifier.addListener(
      () => loader.stages.add(loader.downloadStatusNotifier.value?.stage),
    );

    final newData = await loader.downloadAndApplyNewData(true);

    expect(newData, isNotNull);
    expect(keyOf(loader.applied), 'background');
    // It said it was applying while that went on, and cleared up after.
    expect(loader.stages, [DictionaryDownloadStage.applying, null]);
    // The entries came back whole: the dump was also written for next time.
    expect(
      File('${documents.path}/word_dictionary.json').readAsStringSync(),
      'a dump',
    );
    expect(sharedPreferences.getInt(KEY_DICTIONARY_DATA_CURRENT_VERSION), 1);
  });

  test('a loader with no background parser parses where it is', () async {
    final loader = _Loader(inBackground: false);
    await loader.downloadAndApplyNewData(true);
    expect(keyOf(loader.applied), 'ui');
  });

  test('the copy on disk is parsed on the UI isolate at launch', () async {
    final loader = _Loader(inBackground: true);
    await loader.downloadAndApplyNewData(true);

    final entries = await loader.loadEntriesFromLocalStorage();

    expect(keyOf(entries), 'ui');
  });

  test('a dump the background parser rejects fails the download the same '
      'way, and nothing is stored', () async {
    final loader = _Loader(inBackground: true, dump: 'unparseable');

    await expectLater(
      loader.downloadAndApplyNewData(true),
      throwsA(isA<FormatException>()),
    );

    expect(loader.applied, isNull);
    expect(
      File('${documents.path}/word_dictionary.json').existsSync(),
      isFalse,
    );
    expect(
      sharedPreferences.getInt(KEY_DICTIONARY_DATA_CURRENT_VERSION),
      isNull,
    );
    expect(loader.downloadStatusNotifier.value, isNull);
  });
}
