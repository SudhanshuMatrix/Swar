import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../models/playlist.dart';
import '../models/track.dart';
import '../services/library_service.dart';
import 'recommendation_engine.dart';
import 'recommendation_models.dart';
import 'recommendation_repository.dart';

List<Track> _rankLocally(RecommendationRequest request) =>
    const RecommendationEngine()
        .recommend(request)
        .map((result) => result.track.asRecommendation())
        .toList();

/// All personalization stays in this local service. It has no API client,
/// provider search, transport, telemetry, or automatic candidate fetcher.
class RecommendationService extends ChangeNotifier {
  RecommendationService(
      {RecommendationRepository? repository,
      DateTime Function()? clock,
      this.useIsolate = true})
      : _repository = repository ?? RecommendationRepository(),
        _clock = clock ?? DateTime.now;

  RecommendationRepository _repository;
  final DateTime Function() _clock;
  final bool useIsolate;
  Set<String> Function()? downloadedIdsProvider;
  Future<void>? _initializing;
  bool _initialized = false;
  bool _disposed = false;
  Future<void>? _refreshingHome;
  final _pending = <String, Future<List<Track>>>{};
  final _rankingCache = <String, List<Track>>{};
  List<Track> _home = const [];

  RecommendationRepository get repository => _repository;
  int get revision => _repository.revision;
  List<Track> get homeRecommendations => List.unmodifiable(_home);
  Map<String, dynamic>? get restoredSession => _repository.session;
  bool isDisliked(String id) => _repository.isDisliked(id);

  Future<void> init({LibraryService? library}) {
    if (_initialized) return Future.value();
    return _initializing ??= _initialize(library);
  }

  Future<void> _initialize(LibraryService? library) async {
    try {
      await _repository.init();
    } catch (_) {
      // An unavailable private store cannot break ordinary search/playback.
      // The fallback is still entirely local and never uploads recovery data.
      _repository = RecommendationRepository.memory();
      await _repository.init();
    }
    if (library != null) {
      try {
        await _repository.migrateLibrary(library);
      } catch (_) {}
    }
    _initialized = true;
  }

  Future<void> ingestTracks(Iterable<Track> tracks) async {
    await init();
    final before = revision;
    try {
      await _repository.ingestTracks(tracks);
    } catch (_) {}
    _changed(before);
  }

  Future<void> updateLibrary(
      {required List<Track> liked, required List<Playlist> playlists}) async {
    await init();
    final before = revision;
    try {
      await _repository.updateLibrary(liked: liked, playlists: playlists);
    } catch (_) {}
    _changed(before);
  }

  Future<void> recordListening(ListeningEvent event) async {
    await init();
    final before = revision;
    try {
      await _repository.recordListening(event);
    } catch (_) {}
    _changed(before);
  }

  Future<void> setDisliked(Track track, bool disliked) async {
    await init();
    final before = revision;
    try {
      await _repository.setDisliked(track, disliked);
    } catch (_) {}
    _changed(before);
  }

  Future<void> checkpointSession(Map<String, dynamic> value) async {
    await init();
    try {
      await _repository.saveSession(value);
    } catch (_) {}
  }

  void _changed(int before) {
    if (before == revision || _disposed) return;
    _rankingCache.clear();
    notifyListeners();
  }

  Set<String> _downloaded() {
    try {
      return Set.of(downloadedIdsProvider?.call() ?? const <String>{});
    } catch (_) {
      return {};
    }
  }

  Future<List<Track>> recommend(
      {Track? seed,
      Set<String> excludeIds = const {},
      int limit = 15,
      RecommendationMode mode = RecommendationMode.personalized,
      bool offlineOnly = false}) async {
    await init();
    if (limit <= 0) return const [];
    final now = _clock();
    final request = RecommendationRequest(
      catalog: _repository.tracks,
      events: _repository.events,
      likedIds: _repository.likedIds,
      likedAt: _repository.likedAt,
      playlistTrackIds: _repository.playlistTrackIds,
      dislikedIds: _repository.dislikedIds,
      legacyPlayCounts: _repository.legacyPlayCounts,
      downloadedIds: _downloaded(),
      seed: seed,
      excludeIds: Set.of(excludeIds),
      limit: limit.clamp(1, 100),
      mode: mode,
      offlineOnly: offlineOnly,
      now: now,
      sessionId: _repository.session?['sessionId'] as String?,
    );
    final atRevision = revision;
    final key = _cacheKey(request, atRevision);
    final cached = _rankingCache.remove(key);
    if (cached != null) {
      _rankingCache[key] = cached;
      return List.of(cached);
    }
    final existing = _pending[key];
    if (existing != null) return existing;
    final task = _recommend(request, key, atRevision);
    _pending[key] = task;
    try {
      return await task;
    } finally {
      _pending.remove(key);
    }
  }

  Future<List<Track>> _recommend(
      RecommendationRequest request, String key, int atRevision) async {
    final disk = _repository.cached('ranking', key);
    if (disk is List && disk.every((id) => id is String)) {
      final byId = {for (final track in request.catalog) track.id: track};
      final restored = disk
          .whereType<String>()
          .map((id) => byId[id])
          .whereType<Track>()
          .map((track) => track.asRecommendation())
          .toList();
      if (restored.length == disk.length) {
        _remember(key, restored);
        return restored;
      }
    }
    final ranked = await _run(request);
    if (atRevision != revision ||
        (request.offlineOnly &&
            !setEquals(request.downloadedIds, _downloaded()))) {
      // Never show or persist a ranking computed before a dislike/library edit.
      return recommend(
          seed: request.seed,
          excludeIds: request.excludeIds,
          limit: request.limit,
          mode: request.mode,
          offlineOnly: request.offlineOnly);
    }
    _remember(key, ranked);
    try {
      await _repository.cache('ranking', key, ranked.map((t) => t.id).toList());
    } catch (_) {}
    if (atRevision != revision ||
        (request.offlineOnly &&
            !setEquals(request.downloadedIds, _downloaded()))) {
      return recommend(
          seed: request.seed,
          excludeIds: request.excludeIds,
          limit: request.limit,
          mode: request.mode,
          offlineOnly: request.offlineOnly);
    }
    return List.of(ranked);
  }

  Future<List<Track>> _run(RecommendationRequest request) async {
    if (useIsolate &&
        !kIsWeb &&
        (request.catalog.length >= 100 || request.events.length >= 200)) {
      return compute(_rankLocally, request, debugLabel: 'local-music-ranking');
    }
    return _rankLocally(request);
  }

  /// Reorders only explicit search results. No private query is generated and
  /// no candidate is fetched or added. Exact searched songs remain reachable.
  Future<List<Track>> rerankSearch(List<Track> tracks) async {
    await init();
    if (tracks.length < 2) {
      return tracks.map((track) => track.asRecommendation()).toList();
    }
    try {
      final request = RecommendationRequest(
        catalog: [
          ...tracks,
          ..._repository.tracks
              .where((cached) => !tracks.any((track) => track.id == cached.id))
        ],
        candidateIds: tracks.map((track) => track.id).toSet(),
        events: _repository.events,
        likedIds: _repository.likedIds,
        likedAt: _repository.likedAt,
        playlistTrackIds: _repository.playlistTrackIds,
        legacyPlayCounts: _repository.legacyPlayCounts,
        limit: tracks.length,
        mode: RecommendationMode.search,
        now: _clock(),
      );
      final ranked = await _run(request);
      final byId = {for (final track in tracks) track.id: track};
      final seen = <String>{};
      return [
        for (final track in [...ranked, ...tracks])
          if (byId.containsKey(track.id) && seen.add(track.id))
            byId[track.id]!.asRecommendation(),
      ];
    } catch (_) {
      return tracks;
    }
  }

  Future<void> refreshHome() =>
      _refreshingHome ??= _refreshHome().whenComplete(() {
        _refreshingHome = null;
      });

  Future<void> _refreshHome() async {
    final tracks = await recommend();
    if (_disposed) return;
    _home = tracks;
    notifyListeners();
  }

  void _remember(String key, List<Track> value) {
    _rankingCache[key] = List.unmodifiable(value);
    while (_rankingCache.length > 32) {
      _rankingCache.remove(_rankingCache.keys.first);
    }
  }

  static String _cacheKey(RecommendationRequest request, int revision) {
    final excludes = request.excludeIds.toList()..sort();
    final downloaded = request.downloadedIds.toList()..sort();
    return sha256
        .convert(utf8.encode(jsonEncode([
          1,
          revision,
          request.mode.name,
          request.sessionId,
          request.seed?.id,
          request.limit,
          request.offlineOnly,
          excludes,
          downloaded,
          (request.now?.millisecondsSinceEpoch ?? 0) ~/ 900000,
        ])))
        .toString();
  }

  Future<void> flush() => _repository.flush();

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
