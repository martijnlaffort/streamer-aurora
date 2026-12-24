import '../../domain/models/models.dart';
import '../../features/player/player_request.dart';

/// A [PlayerRequest] in the form it travels in from phone to television: what
/// to play and from where, never a stream address. The television builds that
/// itself from its own copy of the playlist.
Map<String, dynamic> playerRequestToJson(PlayerRequest request) {
  // Around the starting point only: a daily show can have thousands of
  // episodes, and nobody watches past the next few hundred in one go.
  const before = 50, after = 250;
  final start = request.startIndex.clamp(0, request.queue.length - 1);
  final from = start > before ? start - before : 0;
  final to =
      start + after < request.queue.length ? start + after : request.queue.length;
  return {
    'queue': [for (final item in request.queue.sublist(from, to)) _item(item)],
    'start': start - from,
    'resume': ?request.resumeFromSeconds,
  };
}

Map<String, dynamic> _item(PlayerItem item) => {
      'account': item.streamRef.accountId,
      'type': item.streamRef.type.name,
      'stream': item.streamRef.streamId,
      'ext': ?item.streamRef.containerExt,
      if (item.streamRef.catchupStart != null)
        'catchup_start':
            item.streamRef.catchupStart!.toUtc().millisecondsSinceEpoch,
      'catchup_minutes': ?item.streamRef.catchupMinutes,
      'title': item.title,
      'subtitle': ?item.subtitle,
      'key': item.contentKey,
      if (item.isLive) 'live': true,
      'series': ?item.seriesId,
      if (item.pinnedStream) 'pinned': true,
      'season': ?item.season,
      'episode': ?item.episode,
      'episode_title': ?item.episodeTitle,
      'image': ?item.imageUrl,
      'seconds': ?item.durationSeconds,
    };

/// The reverse; null when there is nothing playable in [json].
PlayerRequest? playerRequestFromJson(Object? json) {
  if (json is! Map) return null;
  final raw = json['queue'];
  if (raw is! List) return null;
  final queue = <PlayerItem>[];
  for (final entry in raw) {
    final item = _itemFrom(entry);
    // Dropping one would shift every later index, so a bad entry spoils it.
    if (item == null) return null;
    queue.add(item);
  }
  if (queue.isEmpty) return null;
  final start = json['start'];
  return PlayerRequest(
    queue: queue,
    startIndex: start is int ? start.clamp(0, queue.length - 1) : 0,
    resumeFromSeconds: json['resume'] as int?,
  );
}

PlayerItem? _itemFrom(Object? json) {
  if (json is! Map) return null;
  final type = StreamType.values.asNameMap()[json['type']];
  final account = json['account'], stream = json['stream'];
  final title = json['title'], key = json['key'];
  if (type == null ||
      account is! String ||
      stream is! String ||
      title is! String ||
      key is! String) {
    return null;
  }
  final catchup = json['catchup_start'];
  return PlayerItem(
    streamRef: StreamRef(
      accountId: account,
      type: type,
      streamId: stream,
      containerExt: json['ext'] as String?,
      catchupStart: catchup is int
          ? DateTime.fromMillisecondsSinceEpoch(catchup, isUtc: true)
          : null,
      catchupMinutes: json['catchup_minutes'] as int?,
    ),
    title: title,
    subtitle: json['subtitle'] as String?,
    contentKey: key,
    isLive: json['live'] == true,
    seriesId: json['series'] as String?,
    pinnedStream: json['pinned'] == true,
    season: json['season'] as int?,
    episode: json['episode'] as int?,
    episodeTitle: json['episode_title'] as String?,
    imageUrl: json['image'] as String?,
    durationSeconds: json['seconds'] as int?,
  );
}
