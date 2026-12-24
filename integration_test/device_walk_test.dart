/// Walks the real app on an emulator, as a phone or as a television.
///
/// The test only opens screens, asks for screenshots and presses keys, by
/// printing marker lines that `tool/device_check/watch.sh` acts on through adb.
/// The key presses are therefore real ones, delivered by Android the way a
/// remote's are, and the screenshots include the video surface.
///
/// Run by `.github/workflows/device-check.yml` against `tool/mock_xtream.php`.
library;

import 'package:dawnplayer/app.dart';
import 'package:dawnplayer/core/router/app_router.dart';
import 'package:dawnplayer/data/db/app_database.dart' show CatalogKind;
import 'package:dawnplayer/data/providers.dart';
import 'package:dawnplayer/domain/models/models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';

const _server = String.fromEnvironment('DAWN_CHECK_SERVER',
    defaultValue: 'http://10.0.2.2:8082');
const _tv = bool.fromEnvironment('DAWN_FORCE_TV');

late WidgetTester _tester;

/// Lets the app run for [seconds] of real time. Not `tester.pump`, which waits
/// for a frame and so forever once the app is behind a system dialog.
Future<void> wait(num seconds) =>
    Future<void>.delayed(Duration(milliseconds: (seconds * 1000).round()));

/// Runs one step, and says which one it was when it does not come back.
Future<T> step<T>(String name, Future<T> Function() run,
    {int seconds = 90}) async {
  _marker('LOG:$name');
  return run().timeout(Duration(seconds: seconds), onTimeout: () async {
    await shot('stuck-${name.replaceAll(' ', '-')}');
    fail('"$name" did not finish in $seconds seconds');
  });
}

void _marker(String text) {
  // ignore: avoid_print
  print('DAWN_$text');
}

Future<void> shot(String name) async {
  _marker('SHOT:$name');
  await wait(3);
}

/// Presses remote keys (Android KEYCODE_ names, without the prefix).
Future<void> press(List<String> keys, {num settle = 1.2}) async {
  for (final key in keys) {
    _marker('KEY:$key');
    await wait(settle);
  }
}

/// Waits until [condition] holds, up to [seconds].
Future<bool> until(bool Function() condition, {int seconds = 30}) async {
  for (var i = 0; i < seconds * 2; i++) {
    if (condition()) return true;
    await wait(0.5);
  }
  return condition();
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('walk', (tester) async {
    _tester = tester;
    // A failed poster download is not what this run is about.
    final previous = FlutterError.onError;
    FlutterError.onError = (details) {
      final text = details.exceptionAsString();
      if (text.contains('HttpException') || text.contains('SocketException')) {
        return;
      }
      _marker('ERROR:${text.split('\n').first}');
      previous?.call(details);
    };

    MediaKit.ensureInitialized();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container, child: const DawnPlayerApp()));
    await wait(4);
    await shot('01-first-run');

    final account = Account(
      id: stableAccountId(
          type: AccountType.xtream, serverUrl: _server, username: 'demo'),
      type: AccountType.xtream,
      name: 'Test line',
      serverUrl: _server,
      username: 'demo',
      password: 'demo',
      createdAt: DateTime.now().toUtc(),
    );
    final accounts = container.read(accountRepositoryProvider);
    await step('save the account', () => accounts.saveAccount(account));
    await step(
        'make it active', () => accounts.setActiveAccount(account.id));
    container.invalidate(accountsProvider);
    container.invalidate(activeAccountProvider);
    final catalog = container.read(catalogRepositoryProvider);
    for (final kind in CatalogKind.values) {
      await step('fetch ${kind.name}',
          () => catalog.refreshCatalog(account, kinds: {kind}));
    }
    container.invalidate(activeHasLiveProvider);
    container.invalidate(activeHasSeriesProvider);
    _marker('LOG:catalogue ready');

    final router = container.read(appRouterProvider);
    router.go('/');
    await wait(4);
    await shot('02-home');

    router.go('/movies');
    await wait(4);
    await shot('03-movies');

    router.go('/search');
    await wait(2);
    await tester.enterText(find.byType(TextField).first, 'bunny');
    await wait(4);
    await shot('04-search-bunny');
    if (_tv) await press(['BACK', 'DPAD_DOWN', 'DPAD_DOWN']);

    // The film: play it, then reach the languages with the remote only.
    router.go('/');
    final films = await step(
        'find the film', () => catalog.searchMovies(account, 'EN - Big Buck'));
    router.push('/movie/${films.first.item.id}');
    await wait(4);
    await shot('05-film');
    if (_tv) {
      await press(['DPAD_CENTER']);
    } else {
      await tester.tap(find.text('Play').first);
    }
    await wait(14);
    await shot('06-playing');

    if (_tv) {
      await press(['DPAD_DOWN']);
      await shot('07-controls');
      await press(['DPAD_RIGHT', 'DPAD_RIGHT', 'DPAD_RIGHT'], settle: 0.7);
      await shot('08-controls-right');
      await press(['DPAD_CENTER']);
      await shot('09-languages');
      // Across to the subtitles, down to the picture subtitle at the end.
      await press(['DPAD_RIGHT', 'DPAD_DOWN', 'DPAD_DOWN', 'DPAD_DOWN',
          'DPAD_CENTER'], settle: 0.8);
      await shot('10-picture-subtitle-picked');
      await press(['BACK']);
      await wait(6);
      await shot('11-picture-subtitle');
    } else {
      await tester.tapAt(tester.getCenter(find.byType(Scaffold).last));
      await wait(1);
      await shot('07-controls');
      final button = find.byTooltip('Audio & subtitles');
      if (button.evaluate().isNotEmpty) {
        await tester.tap(button.first);
        await wait(1);
      }
      await shot('08-languages');
    }
    _marker('DONE');
    FlutterError.onError = previous;
  }, timeout: const Timeout(Duration(minutes: 12)));
}
