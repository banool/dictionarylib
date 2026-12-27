import 'package:dictionarylib/common.dart';
import 'package:dictionarylib/entry_types.dart';
import 'package:dictionarylib/l10n/app_localizations.dart';
import 'package:dictionarylib/material_ui_setup.dart';
import 'package:dictionarylib/tv_focus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '_helpers.dart';

class _RelatedWords extends Fake implements SubEntry {
  @override
  List<String> getRelatedWords() => ['water', 'rain', 'unknown'];
}

class _Word extends FakeEntry {
  _Word(super.key);

  @override
  String? getPhrase(Locale locale) {
    if (locale.languageCode == 'en') return getKey();
    if (getKey() == 'rain') return locale.languageCode == 'si' ? null : ' ';
    return locale.languageCode == 'si' ? 'වතුර' : 'தண்ணீர்';
  }
}

void main() {
  for (final tv in [false, true]) {
    testWidgets('localizes related labels but keeps their targets (TV: $tv)', (
      tester,
    ) async {
      final previous = isAndroidTv;
      addTearDown(() => isAndroidTv = previous);
      isAndroidTv = tv;
      final water = _Word('water');
      final entries = {'water': water, 'rain': _Word('rain')};
      Entry? opened;

      Future<void> pump(Locale locale) async {
        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: dictLibLocalizationsDelegates,
            supportedLocales: DictLibLocalizations.supportedLocales,
            home: Scaffold(
              body: Builder(
                builder: (context) => Localizations.override(
                  context: context,
                  locale: locale,
                  child: Builder(
                    builder: (context) => getInnerRelatedEntriesWidget(
                      context: context,
                      subEntry: _RelatedWords(),
                      shouldUseHorizontalDisplay: false,
                      getRelatedEntry: (key) => entries[key],
                      navigateToEntryPage:
                          (
                            context,
                            entry,
                            showSaveButtons, {
                            focusVideo,
                            saveToList,
                          }) async {
                            opened = entry;
                          },
                    )!,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pump(const Locale('si'));
      expect(find.textContaining('වතුර', findRichText: true), findsOneWidget);
      expect(find.textContaining('rain', findRichText: true), findsOneWidget);
      expect(
        find.textContaining('unknown', findRichText: true),
        findsOneWidget,
      );
      await tester.tapOnText(find.textRange.ofSubstring('වතුර'));
      expect(opened, same(water));
      await pump(const Locale('ta'));
      expect(find.textContaining('rain', findRichText: true), findsOneWidget);
      expect(
        find.textContaining('தண்ணீர்', findRichText: true),
        findsOneWidget,
      );
      await pump(const Locale('en'));
      expect(find.textContaining('water', findRichText: true), findsOneWidget);
    });
  }
}
