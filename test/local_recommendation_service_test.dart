import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sonivo/models/playlist.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/recommendations/recommendation_models.dart';
import 'package:sonivo/recommendations/recommendation_repository.dart';
import 'package:sonivo/recommendations/recommendation_service.dart';

Track _track(int id, {String? artist}) => Track(
    id: 'saavn:$id',
    title: 'Song $id',
    artist: artist ?? 'Artist $id',
    thumbnailUrl: 'https://images.invalid/$id.jpg',
    genre: id.isEven ? 'Pop' : 'Rock',
    language: 'English',
    duration: const Duration(minutes: 3));

void main() {
  RecommendationService service({bool isolate = false}) =>
      RecommendationService(
          repository: RecommendationRepository.memory(),
          clock: () => DateTime(2026, 11, 28),
          useIsolate: isolate);

  test('personalization, radio, home and reranking never open a network client',
      () async {
    var outgoing = 0;
    await HttpOverrides.runZoned(() async {
      final local = service();
      await local.init();
      await local.ingestTracks(List.generate(12, (i) => _track(i)));
      await local.updateLibrary(liked: [
        _track(1)
      ], playlists: [
        Playlist(
            id: 'private', name: 'My private playlist', tracks: [_track(2)]),
      ]);
      await local.recordListening(ListeningEvent(
          id: 'private-event',
          trackId: 'saavn:1',
          timestamp: DateTime(2026, 11, 28),
          audibleMs: 150000,
          durationMs: 180000,
          completed: true));
      await local.setDisliked(_track(3), true);
      await local.checkpointSession(
          {'sessionId': 'private-session', 'positionMs': 150000});
      await local.refreshHome();
      expect(local.homeRecommendations, isNotEmpty);
      expect(
          await local.recommend(
              seed: _track(1), mode: RecommendationMode.radio),
          isNotEmpty);
      expect(await local.rerankSearch([_track(2), _track(3)]), hasLength(2));
      expect(
          local.homeRecommendations
              .every((track) => track.recommendationGenerated),
          isTrue);
      expect(
          local.homeRecommendations.every((track) => track.artworkUrl.isEmpty),
          isTrue);
      local.dispose();
    }, createHttpClient: (_) {
      outgoing++;
      throw StateError('Personalization may not create a network client');
    });
    expect(outgoing, 0);
  });

  test(
      'dislike invalidates ranking cache and offline mode uses downloaded IDs only',
      () async {
    final local = service();
    await local.init();
    await local.ingestTracks(List.generate(8, (i) => _track(i)));
    local.downloadedIdsProvider = () => {'saavn:1', 'saavn:4'};
    final initial = await local.recommend(limit: 8);
    final before = local.revision;
    await local.setDisliked(initial.first, true);
    expect(local.revision, greaterThan(before));
    final refreshed = await local.recommend(limit: 8);
    expect(refreshed.map((t) => t.id), isNot(contains(initial.first.id)));
    final offline = await local.recommend(offlineOnly: true);
    expect(offline.every((track) => {'saavn:1', 'saavn:4'}.contains(track.id)),
        isTrue);
    expect(offline.map((track) => track.id), isNot(contains(initial.first.id)));
    local.dispose();
  });

  test('search reranking preserves explicitly retrieved IDs without expansion',
      () async {
    final local = service();
    await local.init();
    await local.ingestTracks([_track(99), _track(100)]);
    await local.updateLibrary(liked: [_track(99)], playlists: []);
    await local.setDisliked(_track(1), true);
    final result = await local.rerankSearch([_track(1), _track(2)]);
    expect(result.map((track) => track.id),
        unorderedEquals(['saavn:1', 'saavn:2']));
    expect(result.every((track) => track.recommendationGenerated), isTrue);
    local.dispose();
  });

  test('heavy native ranking accepts local snapshots and respects exclusions',
      () async {
    final local = service(isolate: true);
    await local.init();
    await local.ingestTracks(List.generate(110, (i) => _track(i)));
    final results = await Future.wait([
      local.recommend(excludeIds: {'saavn:0', 'saavn:1'}, limit: 10),
      local.recommend(excludeIds: {'saavn:0', 'saavn:1'}, limit: 10),
    ]);
    expect(results.first, hasLength(10));
    expect(results.first.map((track) => track.id),
        results.last.map((track) => track.id));
    expect(
        results.first.any((track) => {'saavn:0', 'saavn:1'}.contains(track.id)),
        isFalse);
    local.dispose();
  });
}
