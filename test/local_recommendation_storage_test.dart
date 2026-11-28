import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:sonivo/models/playlist.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/recommendations/recommendation_models.dart';
import 'package:sonivo/recommendations/recommendation_repository.dart';
import 'package:sonivo/services/library_service.dart';

Track _track(String id) => Track(
    id: 'saavn:$id',
    title: 'Song $id',
    artist: 'Artist',
    thumbnailUrl: '',
    duration: const Duration(minutes: 3));
ListeningEvent _event(String id,
        {int audible = 5000, bool completed = false}) =>
    ListeningEvent(
        id: id,
        trackId: 'saavn:one',
        timestamp: DateTime(2026),
        audibleMs: audible,
        durationMs: 100000,
        completed: completed);

void main() {
  late Directory directory;
  var sequence = 0;
  final opened = <RecommendationRepository>[];
  RecommendationRepository repo(
      {int tracks = 2000,
      int events = 3000,
      int cache = 128,
      String? namespace}) {
    final value = RecommendationRepository(
        namespace: namespace ?? 'test_${sequence++}',
        maxTracks: tracks,
        maxEvents: events,
        maxCacheEntries: cache);
    opened.add(value);
    return value;
  }

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('swar_local_recs_');
    await LibraryService.instance.init(path: directory.path);
  });
  tearDown(() async {
    for (final repository in opened) {
      await repository.close();
    }
    opened.clear();
  });
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('event checkpoints upsert once and survive reopening with stats',
      () async {
    final first = repo(namespace: 'reopen');
    await first.init();
    await first.ingestTracks([_track('one')]);
    await first.recordListening(_event('attempt', audible: 5000));
    await first
        .recordListening(_event('attempt', audible: 85000, completed: true));
    await first.recordListening(_event('attempt', audible: 5000));
    await first.setDisliked(_track('one'), true);
    await first.saveSession({'sessionId': 'session', 'positionMs': 85000});
    await first.close();
    opened.remove(first);

    final restored = repo(namespace: 'reopen');
    await restored.init();
    expect(restored.tracks.single.id, 'saavn:one');
    expect(restored.events.single.audibleMs, 85000);
    expect(restored.trackStats['saavn:one']!['plays'], 1);
    expect(restored.trackStats['saavn:one']!['completions'], 1);
    expect(restored.isDisliked('saavn:one'), isTrue);
    expect(restored.session!['positionMs'], 85000);
  });

  test('catalog, events, aggregates and each cache kind are bounded', () async {
    final value = repo(tracks: 3, events: 2, cache: 2);
    await value.init();
    await value.ingestTracks(List.generate(8, (i) => _track('$i')));
    for (var i = 0; i < 5; i++) {
      await value.recordListening(_event('event$i'));
    }
    for (final kind in ['features', 'similarity', 'ranking']) {
      for (var i = 0; i < 5; i++) {
        await value.cache(kind, '$i', [i]);
      }
      expect(value.cached(kind, '0'), isNull);
      expect(value.cached(kind, '4'), [4]);
    }
    expect(value.tracks, hasLength(3));
    expect(value.events, hasLength(2));
    expect(value.trackStats['saavn:one']!['plays'], 2);
    expect(value.trackStats['saavn:one']!['audibleMs'], 10000);
  });

  test('migration imports actual library facts once without synthetic events',
      () async {
    final library = LibraryService.instance;
    final song = _track('legacy');
    await library.toggleLiked(song);
    await library.countPlay(song);
    await library.countPlay(song);
    final playlist = await library.createPlaylist('Local');
    await library.addTrackToPlaylist(playlist.id, song);
    final value = repo();
    await value.init();
    await value.migrateLibrary(library);
    expect(value.tracks.map((t) => t.id), contains(song.id));
    expect(value.likedAt[song.id], library.likedAt[song.id]);
    expect(value.playlistTrackIds, contains(song.id));
    expect(value.legacyPlayCounts[song.id], 2);
    expect(value.events, isEmpty);
    await library.countPlay(song);
    await value.migrateLibrary(library);
    expect(value.legacyPlayCounts[song.id], 2);
  });

  test('incompatible private schema resets only private data', () async {
    const namespace = 'future_schema';
    final meta = await Hive.openBox('${namespace}_meta');
    await meta.put('schemaVersion', 999);
    await meta.close();
    final catalog = await Hive.openBox('${namespace}_catalog');
    await catalog.put('old', _track('old').toMap());
    await catalog.close();
    final library = LibraryService.instance;
    await library.cacheTrack(_track('safe-library'));
    final value = repo(namespace: namespace);
    await value.init();
    expect(value.tracks, isEmpty);
    expect(
        library.cachedTracks.map((t) => t.id), contains('saavn:safe-library'));
  });

  test('one corrupt item does not discard valid local records', () async {
    const namespace = 'corruption';
    final meta = await Hive.openBox('${namespace}_meta');
    await meta.put('schemaVersion', RecommendationRepository.schemaVersion);
    await meta.close();
    final catalog = await Hive.openBox('${namespace}_catalog');
    await catalog.putAll({
      'bad': {'id': 123},
      'good': _track('good').toMap()
    });
    await catalog.close();
    final events = await Hive.openBox('${namespace}_events');
    await events.putAll({
      'bad': ['invalid'],
      'good': _event('good').toMap()
    });
    await events.close();
    final value = repo(namespace: namespace);
    await value.init();
    expect(value.tracks.single.id, 'saavn:good');
    expect(value.events.single.id, 'good');
  });

  test('new likes retain their actual timestamp after reopening', () async {
    final now = DateTime(2026, 11, 1);
    final value =
        RecommendationRepository(namespace: 'like_time', clock: () => now);
    opened.add(value);
    await value.init();
    await value
        .updateLibrary(liked: [_track('new-like')], playlists: <Playlist>[]);
    await value.close();
    opened.remove(value);
    final restored = repo(namespace: 'like_time');
    await restored.init();
    expect(restored.likedAt['saavn:new-like'], now);
  });

  test('dislikes use canonical IDs across legacy aliases and reopening',
      () async {
    const legacy = Track(
        id: 'ABCDEFGHIJK',
        title: 'Video',
        artist: 'Artist',
        thumbnailUrl: '',
        duration: const Duration(minutes: 3));
    final value = repo(namespace: 'canonical_dislikes');
    await value.init();
    await value.setDisliked(legacy, true);
    expect(value.isDisliked('yt:ABCDEFGHIJK'), isTrue);
    expect(value.isDisliked('youtube:ABCDEFGHIJK'), isTrue);
    await value.close();
    opened.remove(value);
    final restored = repo(namespace: 'canonical_dislikes');
    await restored.init();
    expect(restored.isDisliked(legacy.id), isTrue);
    expect(restored.dislikedIds, {'yt:ABCDEFGHIJK'});
    await restored.setDisliked(
        const Track(
            id: 'yt:ABCDEFGHIJK',
            title: 'Video',
            artist: 'Artist',
            thumbnailUrl: '',
            duration: const Duration(minutes: 3)),
        false);
    expect(restored.isDisliked(legacy.id), isFalse);
  });
}
