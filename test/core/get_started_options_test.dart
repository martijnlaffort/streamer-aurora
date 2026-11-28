import 'package:dawnplayer/core/platform/television.dart';
import 'package:dawnplayer/core/theme/app_theme.dart';
import 'package:dawnplayer/core/widgets/no_playlist_view.dart';
import 'package:dawnplayer/l10n/app_localizations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> pump(WidgetTester tester, {required bool tv}) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [isTelevisionProvider.overrideWith((ref) async => tv)],
      child: MaterialApp(
        theme: AppTheme.dark,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: NoPlaylistView()),
      ),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets('phone: a playlist or a media server, and no content included',
      (tester) async {
    await pump(tester, tv: false);

    expect(find.text('Add a playlist link or file'), findsOneWidget);
    expect(find.text('Connect a media server'), findsOneWidget);
    expect(find.text('Dawn Player includes no content.'), findsOneWidget);
    expect(
        find.text('Watch your own playlists and media server, all in one '
            'place.'),
        findsOneWidget);
    expect(find.text('Open a video file'), findsNothing);
    expect(find.byIcon(Icons.video_file_outlined), findsNothing);
    expect(find.text('Pair with your phone'), findsNothing);
  });

  testWidgets('TV: pairing first, then the same two, and no video files',
      (tester) async {
    await pump(tester, tv: true);

    expect(find.text('Pair with your phone'), findsOneWidget);
    expect(find.text('Add a playlist link or file'), findsOneWidget);
    expect(find.text('Connect a media server'), findsOneWidget);
    expect(find.text('Dawn Player includes no content.'), findsOneWidget);
    expect(find.text('Open a video file'), findsNothing);
    expect(find.byIcon(Icons.video_file_outlined), findsNothing);
  });
}
