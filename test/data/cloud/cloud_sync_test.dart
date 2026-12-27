import 'dart:convert';

import 'package:dawnplayer/data/cloud/cloud_store.dart';
import 'package:dawnplayer/data/link/link_store.dart';
import 'package:dawnplayer/data/link/shared_state.dart';
import 'package:dawnplayer/data/repositories/catalog_overrides_repository.dart';
import 'package:dawnplayer/domain/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fake_cloud.dart';
import '../../helpers/fake_device.dart';

Account _account(String id) => Account(
      id: id,
      type: AccountType.xtream,
      name: 'Line $id',
      serverUrl: 'http://panel.example',
      username: 'user',
      password: 'pw-$id',
      createdAt: DateTime.utc(2026),
    );

void main() {
  late FakeCloud cloud;
  late FakeDevice phone;
  late FakeDevice tv;
  late DateTime now;

  setUp(() async {
    now = DateTime.utc(2026, 12, 27, 20);
    cloud = await FakeCloud.start();
    phone = FakeDevice('phone', clock: () => now, cloudUrl: cloud.url);
    tv = FakeDevice('tv', clock: () => now, cloudUrl: cloud.url);
    await phone.accounts.saveAccount(_account('a'));
  });

  tearDown(() async {
    await phone.dispose();
    await tv.dispose();
    await cloud.close();
  });

  /// What pairing does, without a network between the two.
  Future<void> share() async {
    await phone.cloud!.ensure();
    await tv.cloud!.adopt(await phone.cloud!.share());
  }

  /// The two know each other and can talk on the home network.
  Future<void> pairAtHome() async {
    final key = List<int>.generate(32, (i) => i);
    final port = await tv.link.listen();
    await phone.link.addPeer(LinkPeer(
        id: 'tv', name: 'TV', key: key, host: '127.0.0.1', port: port));
    await tv.link.addPeer(LinkPeer(id: 'phone', name: 'Phone', key: key));
  }

  Future<void> watch(FakeDevice device, String key, int seconds) =>
      device.progress.savePosition(
          contentKey: key, positionSeconds: seconds, durationSeconds: 6000);

  Future<int?> position(FakeDevice device, String key) async =>
      (await device.progress.get(key))?.positionSeconds;

  test('a phone opened after the TV was closed knows where the film was',
      () async {
    await share();
    await tv.cloud!.sync();
    await watch(tv, 'a:movie:1', 2400);
    await tv.cloud!.sync();

    // The TV is off. Nothing on the home network answers.
    now = now.add(const Duration(hours: 1));
    final result = await phone.cloud!.sync();
    expect(result!.pulledProgress, greaterThan(0));
    expect(await position(phone, 'a:movie:1'), 2400);

    // And back: further on the phone, then the TV again.
    await watch(phone, 'a:movie:1', 4100);
    await phone.cloud!.sync();
    now = now.add(const Duration(hours: 1));
    await tv.cloud!.sync();
    expect(await position(tv, 'a:movie:1'), 4100);
  });

  test('everything paired devices share comes along', () async {
    await share();
    await phone.favorites.toggle('a:movie:7');
    await phone.overrides.setHidden(
        accountId: 'a',
        scope: OverrideScope.values.first,
        targetId: '12',
        hidden: true);
    now = now.add(const Duration(minutes: 1));
    await phone.setPreferences(const Preferences(
        titleLanguage: 'NL', preferredSubtitleLang: 'nl', tmdbApiKey: 'key'));
    await phone.cloud!.sync();
    await tv.cloud!.sync();

    expect((await tv.accounts.getAccounts()).single.password, 'pw-a');
    expect(await tv.favorites.isFavorite('a:movie:7'), isTrue);
    expect((await tv.overrides.records('a')).single.hidden, isTrue);
    final preferences = await tv.preferences.get();
    expect(preferences.titleLanguage, 'NL');
    expect(preferences.preferredSubtitleLang, 'nl');
    expect(preferences.tmdbApiKey, 'key');
  });

  test('the server cannot read any of it', () async {
    await share();
    await watch(phone, 'a:movie:1', 2400);
    await phone.cloud!.sync();

    final vault = cloud.vaults.values.nonNulls.single;
    final secret = base64Encode(phone.cloudStore.state.vault!.secret);
    expect(vault.sections, isNotEmpty);
    for (final (_, body) in vault.sections.values) {
      final bytes = latin1.decode(base64Decode(body));
      for (final word in ['pw-a', 'panel.example', 'movie', 'user']) {
        expect(bytes, isNot(contains(word)));
      }
    }
    expect(vault.token, isNot(contains(secret)));
    // Someone else's secret opens nothing, and leaves it alone.
    final stranger =
        FakeDevice('stranger', clock: () => now, cloudUrl: cloud.url);
    addTearDown(stranger.dispose);
    stranger.cloudStore.state = CloudState(
        vault: CloudVault(
            id: phone.cloudStore.state.vault!.id, secret: List.filled(32, 7)),
        changed: 1);
    final before = {...vault.sections};
    expect(await stranger.cloud!.sync(), isNull);
    expect(await stranger.accounts.getAccounts(), isEmpty);
    expect(cloud.onlySections, before);
  });

  test('two devices saving at the same moment both keep their change',
      () async {
    await share();
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    await watch(phone, 'a:movie:1', 100);
    await watch(tv, 'a:movie:2', 200);
    // The TV gets in between the phone's reading and writing.
    cloud.beforeNextWrite = () async => tv.cloud!.sync();
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    for (final device in [phone, tv]) {
      expect(await position(device, 'a:movie:1'), 100);
      expect(await position(device, 'a:movie:2'), 200);
    }
  });

  test('the newest position wins, whichever device is last to sync', () async {
    await share();
    await watch(tv, 'a:movie:1', 5000);
    now = now.add(const Duration(minutes: 5));
    await watch(phone, 'a:movie:1', 300); // Started again, on purpose.
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    await phone.cloud!.sync();
    expect(await position(phone, 'a:movie:1'), 300);
    expect(await position(tv, 'a:movie:1'), 300);
  });

  test('devices that agree stop writing', () async {
    await share();
    await phone.accounts.saveAccount(_account('b'));
    await watch(phone, 'a:movie:1', 100);
    await phone.favorites.toggle('a:movie:7');
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    // Deleted on one, kept on the other: they never become the same, and must
    // not keep correcting each other either.
    await tv.accounts.deleteAccount('b');
    await tv.cloud!.sync();
    await phone.cloud!.sync();
    cloud.requests.clear();
    for (var i = 0; i < 3; i++) {
      await tv.cloud!.sync();
      await phone.cloud!.sync();
    }
    expect(cloud.writes, isEmpty);
    // One small question each time.
    expect(cloud.requests.toSet(), {'GET vault'});
    expect((await phone.accounts.getAccounts()).length, 2);
    expect((await tv.accounts.getAccounts()).length, 1);
  });

  test('during a film only the last few positions are sent', () async {
    await share();
    for (var i = 0; i < 60; i++) {
      now = now.add(const Duration(minutes: 1));
      await watch(tv, 'a:movie:$i', 100 + i);
    }
    await tv.cloud!.sync();
    final whole = cloud.onlySections['progress']!.$2.length;
    tv.playing = true;
    cloud.requests.clear();
    now = now.add(const Duration(minutes: 1));
    await watch(tv, 'a:movie:3', 900);
    await tv.cloud!.sync();
    expect(cloud.requests, ['GET vault', 'PUT recent']);
    expect(cloud.onlySections['recent']!.$2.length, lessThan(whole));

    await phone.cloud!.sync();
    expect(await position(phone, 'a:movie:3'), 900);
    // The older ones came with the whole history.
    expect(await position(phone, 'a:movie:5'), 105);
  });

  test('without the server nothing is lost', () async {
    await share();
    cloud.failWith = 500;
    await watch(tv, 'a:movie:1', 2400);
    expect(await tv.cloud!.sync(), isNull);
    // A server that does not have this yet.
    cloud.failWith = 404;
    expect(await tv.cloud!.sync(), isNull);
    cloud.failWith = null;
    expect(await tv.cloud!.sync(), isNotNull);
    await phone.cloud!.sync();
    expect(await position(phone, 'a:movie:1'), 2400);
  });

  test('a vault the server cleared out is filled again', () async {
    await share();
    await watch(phone, 'a:movie:1', 100);
    await phone.cloud!.sync();
    cloud.vaults.clear();
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    expect(await position(tv, 'a:movie:1'), 100);
  });

  test('a call during a sync is not forgotten', () async {
    await share();
    await tv.cloud!.sync();
    final first = tv.cloud!.sync();
    await watch(tv, 'a:movie:1', 2400);
    await Future.wait([first, tv.cloud!.sync()]);
    await phone.cloud!.sync();
    expect(await position(phone, 'a:movie:1'), 2400);
  });

  test('turning it off erases it, and holds for the other device too',
      () async {
    await share();
    await pairAtHome();
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    await phone.cloud!.turnOff();
    expect(cloud.vaults.values.nonNulls, isEmpty);

    // The TV finds out from the server, and does not start another.
    expect(await tv.cloud!.sync(), isNull);
    await tv.cloud!.ensure();
    expect(await tv.cloud!.sync(), isNull);
    expect(cloud.vaults.values.nonNulls, isEmpty);

    // At home it hears why.
    await phone.link.syncAll();
    expect(tv.cloudStore.state.declined, isTrue);
    await phone.cloud!.ensure();
    expect(phone.cloudStore.state.vault, isNull);

    // On again, on the other device.
    now = now.add(const Duration(minutes: 1));
    await tv.cloud!.turnOn();
    await phone.link.syncAll();
    await watch(tv, 'a:movie:1', 2400);
    await tv.cloud!.sync();
    await phone.cloud!.sync();
    expect(phone.cloudStore.state.declined, isFalse);
    expect(await position(phone, 'a:movie:1'), 2400);
  });

  test('devices that were paired before this existed join at home', () async {
    await pairAtHome();
    await phone.cloud!.ensure();
    expect(tv.cloudStore.state.vault, isNull);
    await phone.link.syncAll();
    expect(tv.cloudStore.state.vault!.id, phone.cloudStore.state.vault!.id);
  });

  test('two phones and one TV end up in the same place', () async {
    final other = FakeDevice('other', clock: () => now, cloudUrl: cloud.url);
    addTearDown(other.dispose);
    await pairAtHome();
    await other.link.addPeer((await phone.link.peers()).single);
    await tv.link.addPeer(
        LinkPeer(id: 'other', name: 'Other', key: List.generate(32, (i) => i)));
    await phone.cloud!.ensure();
    now = now.add(const Duration(minutes: 1));
    await other.cloud!.ensure();
    for (var i = 0; i < 2; i++) {
      await phone.link.syncAll();
      await other.link.syncAll();
    }
    await watch(other, 'a:movie:1', 700);
    for (final device in [other, tv, phone]) {
      await device.cloud!.sync();
    }
    expect(await position(phone, 'a:movie:1'), 700);
    expect(await position(tv, 'a:movie:1'), 700);
  });

  test('an unpaired device can no longer see what the others leave', () async {
    await share();
    await pairAtHome();
    await phone.cloud!.sync();
    await tv.cloud!.sync();
    final old = tv.cloudStore.state.vault!.id;
    now = now.add(const Duration(minutes: 1));
    await phone.link.removePeer('tv');
    expect(phone.cloudStore.state.vault, isNull, reason: 'nobody left');
    expect(cloud.vaults[old], isNull);
    expect(await tv.cloud!.sync(), isNull);
  });

  test('with others left, they move on together', () async {
    await share();
    await phone.link.addPeer(LinkPeer(
        id: 'second', name: 'Second', key: List.filled(32, 1), port: 1));
    await pairAtHome();
    final old = phone.cloudStore.state.vault!.id;
    now = now.add(const Duration(minutes: 1));
    await phone.link.removePeer('second');
    final moved = phone.cloudStore.state.vault!.id;
    expect(moved, isNot(old));
    await phone.link.syncAll();
    expect(tv.cloudStore.state.vault!.id, moved);
  });

  test('an older version on the other side changes nothing', () async {
    final older = FakeDevice('tv', clock: () => now);
    addTearDown(older.dispose);
    final key = List<int>.generate(32, (i) => i);
    final port = await older.link.listen();
    await phone.link.addPeer(LinkPeer(
        id: 'tv', name: 'TV', key: key, host: '127.0.0.1', port: port));
    await older.link.addPeer(LinkPeer(id: 'phone', name: 'Phone', key: key));
    await phone.cloud!.ensure();
    await watch(phone, 'a:movie:1', 100);
    await phone.link.syncAll();
    expect(await position(older, 'a:movie:1'), 100);
    expect(phone.cloudStore.state.vault, isNotNull);
  });

  group('two contents as one', () {
    List<Object?> row(String key, int at, {int position = 1, String? series}) =>
        [key, position, 10, 0, at, series];

    test('the newest of each title, in a fixed order', () {
      final a = [row('b', 5), row('c', 5)];
      final b = [row('a', 1), row('b', 6, position: 2)];
      final both = SharedState.union('progress', a, b);
      expect(both, [row('a', 1), row('b', 6, position: 2), row('c', 5)]);
      expect(SharedState.union('progress', b, a), both);
      expect(SharedState.union('progress', both, a), both);
    });

    test('a series that one side knows is kept', () {
      final both = SharedState.union(
          'progress', [row('e', 1, series: '9')], [row('e', 2)]) as List;
      expect(both.single, row('e', 2, series: '9'));
      expect(
          SharedState.union(
              'progress', [row('e', 2)], [row('e', 1, series: '9')]),
          both);
    });

    test('a limit keeps the newest', () {
      final both = SharedState.union('progress', [row('a', 1), row('b', 3)],
          [row('c', 2)],
          limit: 2);
      expect(both, [row('b', 3), row('c', 2)]);
    });

    test('nothing with nothing is nothing', () {
      expect(SharedState.digestOf(SharedState.union('accounts', null, null)),
          SharedState.digestOf(null));
    });
  });
}
