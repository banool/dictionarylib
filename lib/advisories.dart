import 'package:material_ui/material_ui.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:http/http.dart' as http;

import 'l10n/app_localizations.dart';
import 'common.dart';
import 'globals.dart';

class Advisory {
  String date;
  List<String> lines;

  // Optional inclusive app-version bounds. An advisory is only shown when the
  // running app's version is within [minVersion, maxVersion]. Either (or both)
  // may be null, meaning "no lower/upper bound". See
  // advisoryAppliesToCurrentVersion.
  String? minVersion;
  String? maxVersion;

  MarkdownBody asMarkdown() {
    return MarkdownBody(data: lines.join("\n"));
  }

  Advisory({
    required this.date,
    required this.lines,
    this.minVersion,
    this.maxVersion,
  });
}

// Returns true if [advisory] should be shown to the running build, i.e. the
// app's version falls within the advisory's [Advisory.minVersion] /
// [Advisory.maxVersion] range (both inclusive, both optional). If we couldn't
// determine our own version we fail open and show it — better a stray
// announcement than silently swallowing an important one.
bool advisoryAppliesToCurrentVersion(Advisory advisory) {
  if (advisory.minVersion == null && advisory.maxVersion == null) {
    return true;
  }
  var current = packageInfo?.version;
  if (current == null) {
    return true;
  }
  if (advisory.minVersion != null &&
      compareVersions(current, advisory.minVersion!) < 0) {
    return false;
  }
  if (advisory.maxVersion != null &&
      compareVersions(current, advisory.maxVersion!) > 0) {
    return false;
  }
  return true;
}

// Compares two dotted version strings (e.g. "2.0.0") numerically, part by
// part. Returns a negative number if [a] is older than [b], zero if they're
// equal, a positive number if [a] is newer. Any "+build" suffix is ignored,
// missing trailing parts count as 0 (so "2.0" == "2.0.0"), and non-numeric
// parts count as 0 so a malformed bound can never accidentally hide an
// advisory.
int compareVersions(String a, String b) {
  List<int> parts(String v) => v
      .split("+")
      .first
      .split(".")
      .map((p) => int.tryParse(p.trim()) ?? 0)
      .toList();
  var pa = parts(a);
  var pb = parts(b);
  var length = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < length; i++) {
    var x = i < pa.length ? pa[i] : 0;
    var y = i < pb.length ? pb[i] : 0;
    if (x != y) {
      return x < y ? -1 : 1;
    }
  }
  return 0;
}

class AdvisoriesResponse {
  List<Advisory> advisories;
  bool newAdvisories;

  AdvisoriesResponse({required this.advisories, required this.newAdvisories});
}

/// Parses an advisories file into the advisories that apply to this build,
/// oldest first. Pure apart from the version filter, which reads [packageInfo].
List<Advisory> parseAdvisories(String rawData) {
  // Each advisory is a list of strings, the lines from within the section.
  List<Advisory> advisories = [];
  var inSection = false;
  List<String> currentLines = [];
  String? currentDate;
  String? currentMinVersion;
  String? currentMaxVersion;
  for (var line in rawData.split("\n")) {
    // Skip comment lines.
    if (line.startsWith("////")) {
      continue;
    }

    // Skip empty lines if we're not in a action.
    if (line.length == 1 && line.endsWith("\n") && !inSection) {
      continue;
    }

    // Handle the start of a section.
    if (line.startsWith("START===")) {
      inSection = true;
      continue;
    }

    // Handle the end of a section.
    if (line.startsWith("END===")) {
      var advisory = Advisory(
        date: currentDate!,
        lines: currentLines,
        minVersion: currentMinVersion,
        maxVersion: currentMaxVersion,
      );
      // Only keep advisories whose version range covers this build. One with
      // no MINVERSION/MAXVERSION applies to everyone.
      if (advisoryAppliesToCurrentVersion(advisory)) {
        advisories.add(advisory);
      }
      currentLines = [];
      currentDate = null;
      currentMinVersion = null;
      currentMaxVersion = null;
      inSection = false;
      continue;
    }

    // Handle the date.
    if (line.startsWith("DATE===")) {
      currentDate = line.substring("DATE===".length);
      continue;
    }

    // Handle the optional inclusive app-version bounds. These let a newer
    // announcement target newer app versions; older versions parsing the same
    // section simply skip it (see advisoryAppliesToCurrentVersion).
    if (line.startsWith("MINVERSION===")) {
      currentMinVersion = line.substring("MINVERSION===".length).trim();
      continue;
    }
    if (line.startsWith("MAXVERSION===")) {
      currentMaxVersion = line.substring("MAXVERSION===".length).trim();
      continue;
    }

    if (inSection) {
      currentLines.add(line);
    }
  }
  return advisories;
}

/// Whether [body] is an advisories file at all, as opposed to whatever a
/// captive portal or an error page answered with a 200. Every advisories file
/// has a comment header or at least one section, and neither marker turns up
/// in HTML. Keeps a bad answer from replacing the stored copy.
bool looksLikeAdvisoriesFile(String body) => body
    .split("\n")
    .any((line) => line.startsWith("////") || line.startsWith("START==="));

/// [advisories] with the "new" flag worked out against the number the person
/// has already been shown ([KEY_ADVISORY_VERSION], which [markAdvisoriesSeen]
/// advances).
AdvisoriesResponse _responseFor(List<Advisory> advisories) {
  int numKnownAdvisories = sharedPreferences.getInt(KEY_ADVISORY_VERSION) ?? 0;
  return AdvisoriesResponse(
    advisories: advisories,
    newAdvisories: numKnownAdvisories < advisories.length,
  );
}

/// The advisories as of the last successful fetch, read from storage with no
/// network. Null when nothing has been stored yet (a fresh install, or the
/// first launch of a build with this cache), or when the stored copy can't be
/// read. This is what the first screen is drawn from; [refreshAdvisories]
/// brings it up to date afterwards.
AdvisoriesResponse? loadCachedAdvisories() {
  try {
    final cached = sharedPreferences.getString(KEY_ADVISORIES_CACHE);
    if (cached == null) return null;
    final response = _responseFor(parseAdvisories(cached));
    printAndLog(
      "Loaded ${response.advisories.length} advisories from storage. There are new advisories: ${response.newAdvisories}",
    );
    return response;
  } catch (e) {
    printAndLog("Failed to read stored advisories: $e");
    return null;
  }
}

/// Fetches the advisories file and stores it for the next launch. Returns the
/// advisories, oldest first, and whether any are new to this person; null if
/// the fetch failed or didn't return an advisories file, in which case
/// whatever is stored is left as it was.
///
/// Nothing waits on this at startup (see setupDictionaryApp), so the timeout
/// only bounds how long a dead connection is held open.
Future<AdvisoriesResponse?> refreshAdvisories(
  Uri advisoriesFileUri, {
  Duration timeout = kBackgroundMetadataFetchTimeout,
}) async {
  printAndLog("Fetching advisories");

  String rawData;
  try {
    var result = await http.get(advisoriesFileUri).timeout(timeout);
    if (result.statusCode != 200) {
      throw Exception("HTTP ${result.statusCode}");
    }
    if (!looksLikeAdvisoriesFile(result.body)) {
      throw const FormatException("The response isn't an advisories file");
    }
    rawData = result.body;
  } catch (e) {
    printAndLog("Failed to get advisory: $e");
    return null;
  }

  final List<Advisory> advisories;
  try {
    advisories = parseAdvisories(rawData);
  } catch (e) {
    printAndLog("Failed to parse the fetched advisories: $e");
    return null;
  }

  await sharedPreferences.setString(KEY_ADVISORIES_CACHE, rawData);

  // If advisories were taken away, bring the seen count down with them, so
  // the next one added still counts as new.
  int numKnownAdvisories = sharedPreferences.getInt(KEY_ADVISORY_VERSION) ?? 0;
  if (numKnownAdvisories > advisories.length) {
    await sharedPreferences.setInt(KEY_ADVISORY_VERSION, advisories.length);
  }

  final response = _responseFor(advisories);
  printAndLog(
    "Fetched ${advisories.length} advisories. There are new advisories: ${response.newAdvisories}",
  );
  return response;
}

/// Records that the person has been shown every advisory there is right now,
/// so none of them counts as new at the next launch. Called when the News page
/// opens. The session's own flag ([AdvisoriesResponse.newAdvisories]) is left
/// for the caller, which keeps the page's "new" marker up while it is open.
Future<void> markAdvisoriesSeen() async {
  final response = advisoriesResponse;
  if (response == null) return;
  await sharedPreferences.setInt(
    KEY_ADVISORY_VERSION,
    response.advisories.length,
  );
}

void showAdvisoryDialog({BuildContext? context}) {
  showDialog(
    context: context ?? rootNavigatorKey.currentContext!,
    builder: (context) {
      final maxHeight = MediaQuery.of(context).size.height * 0.7;
      return AlertDialog(
        title: Text(
          DictLibLocalizations.of(context)?.newsTitle ?? "Advisories",
        ),
        content: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SingleChildScrollView(child: getAdvisoriesInner()),
        ),
      );
    },
  );
}

Widget getAdvisoriesInner() {
  var advisories = advisoriesResponse!.advisories.reversed.toList();

  List<Widget> children = [];
  for (var advisory in advisories) {
    children.add(
      Padding(
        padding: const EdgeInsets.only(left: 0),
        child: Text(advisory.date, textAlign: TextAlign.start),
      ),
    );
    children.add(advisory.asMarkdown());
    // Add padding between after each item. We remove the last padding later.
    children.add(const SizedBox(height: 40));
  }

  return Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: children.sublist(0, children.length - 1),
  );
}
