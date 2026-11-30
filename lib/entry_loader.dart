import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dictionarylib/entry_list.dart';
import 'package:dictionarylib/entry_types.dart';
import 'package:dictionarylib/globals.dart';
import 'package:flutter/foundation.dart' show ValueNotifier, compute, kIsWeb;
import 'package:path_provider/path_provider.dart';

import 'common.dart';
import 'data_fetch.dart';

/// Thrown when a cold start (no cached dictionary) could not obtain data —
/// every source failed, or what they returned couldn't be used.
/// runDictionaryApp / ErrorFallback use this to show the "couldn't download
/// the dictionary" copy (plain-language causes, FAQ link) instead of the
/// generic-crash copy. Carries the original failure for the details section.
class DictionaryDataUnavailableError extends Error {
  final Object cause;
  final StackTrace causeStackTrace;

  DictionaryDataUnavailableError(this.cause, this.causeStackTrace);

  @override
  String toString() => "Failed to download dictionary data: $cause";
}

/// Web local-storage codec for the dictionary dump: the raw JSON is ~16mb
/// (over the local-storage cap), so we gzip it (~1.7mb) and base64 it for
/// string storage. Native uses a plain file and doesn't need this.
String _compressForWeb(String data) =>
    base64Encode(GZipEncoder().encodeBytes(utf8.encode(data)));

String _decompressFromWeb(String stored) =>
    utf8.decode(GZipDecoder().decodeBytes(base64Decode(stored)));

/// Turns the dictionary dump (probably JSON) into entries. See
/// [EntryLoader.backgroundEntriesParser] for what one of these may touch.
typedef EntriesParser = Set<Entry> Function(String data);

abstract class EntryLoader {
  /// Live status of an in-flight dictionary download, for the cold-start
  /// loading screen. Null when no download is in flight. Owned by the loader:
  /// each retry builds a fresh loader and hence a fresh notifier, and
  /// StartupLoadingApp is handed the loader instance driving that attempt.
  /// Never disposed — loader lifetime is app lifetime, like themeNotifier.
  final ValueNotifier<DictionaryDownloadStatus?> downloadStatusNotifier =
      ValueNotifier(null);

  /// Publish a download status update (null to clear). Called by subclasses'
  /// [downloadNewData] as they progress, and by [downloadAndApplyNewData]
  /// around the deserialize/apply step.
  void reportDownloadStatus(DictionaryDownloadStatus? status) {
    downloadStatusNotifier.value = status;
  }

  /// Filename (native) under the app documents dir for the cached
  /// dictionary dump. Overridable so a data-format change can ship under
  /// a fresh name: the new build then ignores the old cache and
  /// re-downloads, rather than reading data in a format it no longer
  /// understands (e.g. the move from full media URLs to media paths).
  String get dictionaryCacheFileName => 'word_dictionary.json';

  /// SharedPreferences key (web) for the cached dictionary dump.
  /// Overridable alongside [dictionaryCacheFileName] for the same reason.
  String get webDictionaryCacheKey => KEY_WEB_DICTIONARY_DATA;

  /// Returns the local path where we store the dictionary data we download.
  Future<File> get _dictionaryDataFilePath async {
    final path = (await getApplicationDocumentsDirectory()).path;
    return File('$path/$dictionaryCacheFileName');
  }

  /// Try to load data from local storage. If there was an error we won't throw
  /// but instead log and return an empty set.
  ///
  /// This is the launch path, and it parses on the UI isolate on purpose. The
  /// native splash is a still image and everything else in startup waits for
  /// the dictionary, so there is nothing for a background isolate to keep
  /// moving, and handing the work to one made a launch slower: measured on a
  /// release build on an Android emulator (2026-11-30), the dictionary was
  /// ready about 45 ms later (roughly 235 ms after main against 190 ms) with
  /// the read and parse on a background isolate. [parseEntries] is for when
  /// the screen is live.
  Future<Set<Entry>> loadEntriesFromLocalStorage() async {
    String? data;

    // First try to read the data from local storage.
    try {
      if (kIsWeb) {
        // On web the dump is stored gzipped + base64'd to fit local storage
        // (see _writeEntries); decompress it back to the raw JSON. A bad/old
        // value throws here and is handled by the surrounding catch (→ re-download).
        final stored = sharedPreferences.getString(webDictionaryCacheKey);
        if (stored != null) {
          data = _decompressFromWeb(stored);
        }
      } else {
        // If we're not on web, read data from the application directory, in
        // which we store it as an actual file.
        final path = await _dictionaryDataFilePath;
        data = await path.readAsString();
      }
    } catch (e) {
      printAndLog("Failed to load entries data from local storage: $e");
      return {};
    }

    if (data == null) {
      printAndLog("No entries data was found in local storage");
      return {};
    }

    try {
      var entries = loadEntriesInner(data);
      printAndLog("Loaded entries data from local storage");
      return entries;
    } catch (e) {
      printAndLog(
        "Failed to deserialize data from local storage, we'll try to download from the remote again: $e",
      );
      return {};
    }
  }

  /// Parse a dump that has just been downloaded: on a background isolate when
  /// the loader has a [backgroundEntriesParser], else right here. Throws
  /// whatever the parser throws.
  ///
  /// A download is applied while something is on screen: the loading screen
  /// on a first launch, or the app itself when a refresh lands behind it.
  /// Parsing the dump on the UI isolate froze both for as long as it took.
  Future<Set<Entry>> parseEntries(String data) async {
    final parser = backgroundEntriesParser;
    // Web has no isolates to give the work to.
    if (kIsWeb || parser == null) return loadEntriesInner(data);
    return compute(parser, data);
  }

  /// Set entriesGlobal and all the stuff that depends on it. Subclasses may
  /// want to override this to first call super and then update additional
  /// keyed entries globals. They might want to set the communityListManager
  /// too if relevant.
  void setEntriesGlobal(Set<Entry> entries) {
    entriesGlobal = entries;

    // Update the global entries variant keyed by English.
    printAndLog("Updating keyedByEnglishEntriesGlobal");
    for (Entry e in entriesGlobal) {
      // The key is the word in English, which is always present.
      keyedByEnglishEntriesGlobal[e.getPhrase(LOCALE_ENGLISH)!] = e;
    }
    printAndLog("Updated keyedByEnglishEntriesGlobal");

    // Load the user's lists — but not again once sharing is up. A share
    // made from this device wraps the list object it found when it loaded,
    // and a fresh set of objects here would leave the two holding separate
    // copies of one list for the rest of the session: a sign saved through
    // one wouldn't show in the other, and could later be overwritten by it.
    // Nothing is lost by keeping the lists as they are. They're stored apart
    // from the dictionary data, and look entries up by key as they're read,
    // so new data reaches them without a reload.
    if (!sharing.isEnabled) {
      userEntryListManager = UserEntryListManager.fromStartup();
    }

    printAndLog(
      "Updated entriesGlobal and all its downstream variables (super class)",
    );
  }

  Future<void> _writeEntries(String newData) async {
    printAndLog("Writing new data to local storage");
    if (kIsWeb) {
      // The raw dump is ~16mb of JSON — well over the ~5mb local-storage cap —
      // so on web we gzip it (~1.7mb) and base64 it for string storage, then
      // reverse it on read. Still swallow a write failure: the data is already
      // in memory for this session, we just won't have it cached next load.
      try {
        await sharedPreferences.setString(
          webDictionaryCacheKey,
          _compressForWeb(newData),
        );
        printAndLog("Wrote new data to local storage (gzipped)");
      } catch (e) {
        printAndLog(
          "Failed to persist dictionary to web local storage; continuing "
          "with in-memory data for this session: $e",
        );
      }
      return;
    }
    final path = await _dictionaryDataFilePath;
    await path.writeAsString(newData);
    printAndLog("Wrote new data to local storage");
  }

  /// Private. I just can't mark it as such because subclasses don't really
  /// work with private superclass methods.
  ///
  /// This function should parse the data (probably JSON) and return a set of
  /// entries. It should not have any side effects.
  Set<Entry> loadEntriesInner(String data);

  /// The same job as [loadEntriesInner], as a function that can run on a
  /// background isolate. An app's loader should supply one, and implement
  /// [loadEntriesInner] by calling it, so that a downloaded dump is parsed
  /// without freezing whatever is on screen (see [parseEntries]). Null, the
  /// default, parses on the UI isolate.
  ///
  /// It must be a top-level or static function, and it must work from its
  /// argument alone. A background isolate has its own copies of every global,
  /// all unset: [sharedPreferences], [mediaBaseUrls] and the rest of globals
  /// can't be read there, and anything it writes to a global is lost. What it
  /// returns is handed back to the UI isolate without being copied.
  EntriesParser? get backgroundEntriesParser => null;

  /// Private. I just can't mark it as such because subclasses don't really
  /// work with private superclass methods.
  ///
  /// The implementor must define this. This downloads new data and returns it
  /// as a string. Likely this string is JSON. This will return None if there
  /// is no new data. If forceDownload is true it should attempt to download
  /// new data even if it seems like the current data is the latest data.
  ///
  /// [requestTimeout] bounds each individual request (headers + body-stall,
  /// see fetchWithProgress) — the cold-start Retry path passes the longer
  /// [kDataFetchTimeoutRetry]. Implementations should also report progress via
  /// [reportDownloadStatus] so the cold-start loading screen has something to
  /// show.
  Future<NewData?> downloadNewData(
    int currentVersion,
    bool forceDownload, {
    Duration requestTimeout = kDataFetchTimeout,
  });

  bool _shouldCheckForNewData(int nowSecs, bool forceDownload) {
    if (forceDownload) {
      printAndLog("Forcing download of new dictionary data");
      return true;
    }
    int? lastCheckTimeSecs = sharedPreferences.getInt(
      KEY_LAST_DICTIONARY_DATA_CHECK_TIME_SECS,
    );
    if (lastCheckTimeSecs == null) {
      printAndLog(
        "Downloading new dictionary data because it seems we've never checked before",
      );
      return true;
    }
    if (nowSecs > (lastCheckTimeSecs + DATA_CHECK_INTERVAL)) {
      printAndLog(
        "Checking for new dictionary data because it has been long enough since the last check. Now: $nowSecs, last check: $lastCheckTimeSecs, check interval: $DATA_CHECK_INTERVAL",
      );
      return true;
    }
    return false;
  }

  // First we check if we should check for new data based on how long ago we
  // checked. If has been long enough, or forceDownload is true, we download
  // new data. If there was no new data, the return value will be null. If
  // forceDownload was true, the response should always be non null because we
  // download the data again even if it looks like the remote data matches
  // the local data.
  Future<NewData?> _downloadNewDataIfAppropriate(
    bool forceDownload,
    Duration requestTimeout,
  ) async {
    // Determine whether it is time to check for new dictionary data.
    int nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (!_shouldCheckForNewData(nowSecs, forceDownload)) {
      // No need to check again so soon.
      printAndLog(
        "Not checking for new dictionary data, it hasn't been long enough and forceDownload was false",
      );
      return null;
    }

    int currentVersion =
        sharedPreferences.getInt(KEY_DICTIONARY_DATA_CURRENT_VERSION) ?? 0;

    return await downloadNewData(
      currentVersion,
      forceDownload,
      requestTimeout: requestTimeout,
    );
  }

  Future<void> recordLastCheckTime() async {
    int nowSecs = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    await sharedPreferences.setInt(
      KEY_LAST_DICTIONARY_DATA_CHECK_TIME_SECS,
      nowSecs,
    );
    printAndLog(
      "Recording that we just checked for data by setting KEY_LAST_DICTIONARY_DATA_CHECK_TIME to $nowSecs",
    );
  }

  // This is the top level function to call to download new data. Overall it will
  // download new data if appropriate (if it is time or forceDownload is set),
  // deserialize the data, write it to disk, and update the app state with the
  // new data. It will return the new data if it was downloaded, or null if it
  // was not. It updates the local kv data with the new version number and
  // records the time of the check.
  Future<NewData?> downloadAndApplyNewData(
    bool forceDownload, {
    Duration requestTimeout = kDataFetchTimeout,
  }) async {
    try {
      // Check for new data.
      NewData? newData = await _downloadNewDataIfAppropriate(
        forceDownload,
        requestTimeout,
      );
      if (newData == null) {
        if (forceDownload) {
          throw StateError(
            "forceDownload was true but no new data was downloaded, this should be impossible",
          );
        }
        printAndLog(
          "No new data was downloaded, not updating any downstream variables",
        );
        await recordLastCheckTime();
        return null;
      }

      // Deserialize the data before anything else. With a
      // backgroundEntriesParser this happens off the UI isolate, so the
      // loading screen keeps animating on a cold start and the app stays
      // responsive when a refresh lands mid-session; the "applying" status
      // below says what is going on either way.
      reportDownloadStatus(
        const DictionaryDownloadStatus(stage: DictionaryDownloadStage.applying),
      );
      Set<Entry> entries = await parseEntries(newData.data);
      printAndLog(
        "Successfully deserialized new data from the internet, ${entries.length} entries",
      );

      // Write the new data to disk.
      await _writeEntries(newData.data);

      // Update the app state with the new entries.
      setEntriesGlobal(entries);

      // Record the new version of data that we just downloaded. We do this right
      // at the end because if we crash before this point we will download the
      // data again next time.
      await sharedPreferences.setInt(
        KEY_DICTIONARY_DATA_CURRENT_VERSION,
        newData.newVersion,
      );
      printAndLog(
        "Set KEY_DICTIONARY_DATA_CURRENT_VERSION to ${newData.newVersion}.",
      );

      // Record that we just checked for new data.
      await recordLastCheckTime();

      printAndLog("downloadAndApplyNewData is done");

      return newData;
    } finally {
      // Clear the status on success and failure alike so the notifier never
      // claims a download is in flight when none is.
      reportDownloadStatus(null);
    }
  }
}

class NewData {
  // Raw JSON as a string.
  String data;
  // This was the value of KEY_DICTIONARY_DATA_CURRENT_VERSION before we did
  // anything.
  int oldVersion;
  int newVersion;

  NewData(this.data, this.oldVersion, this.newVersion);

  bool newDataIsActuallyNew() => oldVersion != newVersion;
}
