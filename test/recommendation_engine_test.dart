import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/recommendations/content_similarity.dart';
import 'package:sonivo/recommendations/recommendation_engine.dart';
import 'package:sonivo/recommendations/recommendation_models.dart';

final _now = DateTime.utc(2026, 11, 28, 12);

Track _track(
  String id, {
  String? title,
  String artist = 'Artist',
  String genre = '',
  String language = '',
  String album = '',
  int? year,
  int? popularity,
  bool playable = true,
  int seconds = 200,
}) =>
    Track(
      id: id,
      title: title ?? 'Song $id',
      artist: artist,
      genre: genre,
      language: language,
      album: album,
      year: year,
      popularity: popularity,
      thumbnailUrl: '',
      duration: Duration(seconds: seconds),
      playable: playable,
    );

ListeningEvent _event(
  String id,
  Track track, {
  int minutesAgo = 1,
  int? audibleMs,
  bool completed = true,
  bool earlySkip = false,
  bool replay = false,
  String session = 'session',
}) =>
    ListeningEvent(
      id: id,
      trackId: track.id,
      timestamp: _now.subtract(Duration(minutes: minutesAgo)),
      audibleMs: audibleMs ?? track.duration.inMilliseconds,
      durationMs: track.duration.inMilliseconds,
      completed: completed,
      earlySkip: earlySkip,
      replay: replay,
      sessionId: session,
    );

void main() {
  const engine = RecommendationEngine();

  test('feature extraction uses present metadata without invented fields', () {
    final features = SongFeatures.fromTrack(_track('1',
        title: 'Night Home',
        artist: 'Joni Mitchell, Test Artist',
        genre: 'Folk; Jazz',
        language: 'English',
        album: 'Night Ride',
        year: 1991));
    expect(features.artists, ['joni mitchell', 'test artist']);
    expect(features.genres, {'folk', 'jazz'});
    expect(features.terms['artist:joni mitchell'], 4);
    expect(features.terms['language:english'], 1.7);
    final sparse = SongFeatures.fromTrack(_track('2', artist: '', title: ''));
    expect(sparse.terms, isEmpty);
    expect(sparse.genres, isEmpty);
  });

  test('cosine handles orthogonal, signed and zero vectors', () {
    expect(ContentSimilarity.cosine({'x': 3}, {'x': 7}), closeTo(1, 1e-10));
    expect(ContentSimilarity.cosine({'x': 3}, {'x': -7}), closeTo(-1, 1e-10));
    expect(ContentSimilarity.cosine({'x': 3}, {'y': 7}), 0);
    expect(ContentSimilarity.cosine({}, {'x': 7}), 0);
  });

  test('field-weighted TF-IDF favors shared artist and genre over title', () {
    final seed =
        _track('s', title: 'Night Home', artist: 'Singer', genre: 'folk');
    final related =
        _track('r', title: 'Another tune', artist: 'Singer', genre: 'folk');
    final titleOnly = _track('t',
        title: 'Night Home', artist: 'Someone else', genre: 'metal');
    final similarity = ContentSimilarity([seed, related, titleOnly]);
    expect(similarity.similarity('s', 's'), closeTo(1, 1e-10));
    expect(similarity.similarity('s', 'r'),
        greaterThan(similarity.similarity('s', 't')));
    expect(similarity.similarity('r', 's'), similarity.similarity('s', 'r'));
  });

  test('time decay has an explicit half-life and rejects future amplification',
      () {
    expect(RecommendationEngine.timeDecay(_now, _now), 1);
    expect(
        RecommendationEngine.timeDecay(
            _now.subtract(const Duration(days: 30)), _now),
        .5);
    expect(
        RecommendationEngine.timeDecay(
            _now.subtract(const Duration(days: 60)), _now),
        .25);
    expect(
        RecommendationEngine.timeDecay(_now.add(const Duration(days: 1)), _now),
        1);
  });

  test('completion, replay and skip signals ignore accidental/failed starts',
      () {
    final track = _track('signal');
    expect(engine.eventWeight(_event('c', track, audibleMs: 160000)), 2);
    expect(
        engine.eventWeight(_event('manual-change-at-85-percent', track,
            completed: false, audibleMs: 170000)),
        2);
    expect(engine.eventWeight(_event('seek', track, audibleMs: 5000)), 0);
    expect(
        engine.eventWeight(_event('accidental', track,
            completed: false, earlySkip: true, audibleMs: 500)),
        0);
    expect(
        engine.eventWeight(_event('skip', track,
            completed: false, earlySkip: true, audibleMs: 5000)),
        -3);
    expect(
        engine.eventWeight(_event('failed', track,
            completed: false, earlySkip: true, audibleMs: 0)),
        0);
    expect(
        engine.eventWeight(_event('replay', track,
            completed: false, replay: true, audibleMs: 10000)),
        3);
    expect(engine.eventWeight(_event('both', track, replay: true)), 5);
    expect(
        engine.eventWeight(_event('skip-priority', track,
            earlySkip: true, replay: true, audibleMs: 5000)),
        -3);
  });

  test('events round-trip without losing duration or session identity', () {
    final event = _event('persist', _track('t'), replay: true);
    final restored = ListeningEvent.fromMap(event.toMap());
    expect(restored.toMap(), event.toMap());
  });

  test('likes and playlist membership personalize locally', () {
    final favorite = _track('favorite', artist: 'Folk singer', genre: 'folk');
    final related = _track('related', artist: 'Folk singer', genre: 'folk');
    final stranger = _track('stranger', artist: 'Metal singer', genre: 'metal');
    final ranked = engine.recommend(RecommendationRequest(
      catalog: [favorite, related, stranger],
      likedIds: {favorite.id},
      playlistTrackIds: {favorite.id},
      excludeIds: {favorite.id},
      now: _now,
    ));
    expect(ranked.first.track.id, related.id);
    expect(ranked.first.components['preference'],
        greaterThan(ranked.last.components['preference']!));
  });

  test('repeated event IDs cannot double-count one playback attempt', () {
    final source = _track('source', artist: 'A');
    final a = _track('a', artist: 'A');
    final b = _track('b', artist: 'B');
    final event = _event('one-attempt', source);
    List<RecommendationResult> rank(List<ListeningEvent> events) =>
        engine.recommend(RecommendationRequest(
            catalog: [source, a, b],
            events: events,
            excludeIds: {source.id},
            now: _now));
    final once = rank([event]);
    final twice = rank([event, event]);
    expect(twice.map((r) => r.track.id), once.map((r) => r.track.id));
    expect(twice.map((r) => r.score), once.map((r) => r.score));
  });

  test('negative feedback lowers affinity for the skipped artist', () {
    final skipped = _track('skipped', artist: 'Skipped singer', genre: 'metal');
    final similar = _track('similar', artist: 'Skipped singer', genre: 'metal');
    final other = _track('other', artist: 'Other singer', genre: 'jazz');
    final ranked = engine.recommend(RecommendationRequest(
      catalog: [skipped, similar, other],
      excludeIds: {skipped.id},
      now: _now,
      events: [
        _event('negative', skipped,
            completed: false, earlySkip: true, audibleMs: 4000)
      ],
    ));
    expect(ranked.first.track.id, other.id);
  });

  test('newer preferences outweigh equal older interactions', () {
    final oldSeed = _track('old-seed', artist: 'Old');
    final newSeed = _track('new-seed', artist: 'New');
    final old = _track('old', artist: 'Old');
    final fresh = _track('fresh', artist: 'New');
    final ranked = engine.recommend(RecommendationRequest(
      catalog: [oldSeed, newSeed, old, fresh],
      likedIds: {oldSeed.id, newSeed.id},
      likedAt: {
        oldSeed.id: _now.subtract(const Duration(days: 90)),
        newSeed.id: _now
      },
      excludeIds: {oldSeed.id, newSeed.id},
      now: _now,
    ));
    expect(ranked.first.track.id, fresh.id);
  });

  test('current session relevance adapts without a server or long-term history',
      () {
    final seed = _track('session-seed', artist: 'Session', genre: 'jazz');
    final matching = _track('matching', artist: 'Session', genre: 'jazz');
    final different = _track('different', artist: 'Elsewhere', genre: 'rock');
    final ranked = engine.recommend(RecommendationRequest(
      catalog: [seed, different, matching],
      excludeIds: {seed.id},
      events: [_event('session-event', seed)],
      now: _now,
      sessionId: 'session',
    ));
    expect(ranked.first.track.id, matching.id);
    expect(ranked.first.components['session'],
        greaterThan(ranked.last.components['session']!));
  });

  test('item affinity uses observed same-session transitions', () {
    final seed = _track('seed', artist: 'A');
    final next = _track('next', artist: 'B');
    final other = _track('other', artist: 'C');
    const affinityOnly = RecommendationEngine(
        config: RecommendationConfig(
            contentWeight: 0,
            preferenceWeight: 0,
            sessionWeight: 0,
            itemAffinityWeight: 1,
            discoveryWeight: 0));
    final ranked = affinityOnly.recommend(RecommendationRequest(
      catalog: [seed, next, other],
      seed: seed,
      now: _now,
      events: [
        _event('1', seed, minutesAgo: 20),
        _event('2', next, minutesAgo: 15)
      ],
    ));
    expect(ranked.first.track.id, next.id);
    expect(ranked.first.components['itemAffinity'], 1);
    final sparse = engine.recommend(RecommendationRequest(
      catalog: [seed, next, other],
      seed: seed,
      now: _now,
      events: [
        _event('1', seed, minutesAgo: 20, session: 'x'),
        _event('2', next, minutesAgo: 15, session: 'y')
      ],
    ));
    expect(
        sparse.every((r) => !r.components.containsKey('itemAffinity')), isTrue);
  });

  test('cold start is deterministic and redistributes unavailable components',
      () {
    final tracks =
        List.generate(8, (i) => _track('cold-$i', artist: 'Singer $i'));
    final request = RecommendationRequest(catalog: tracks, now: _now);
    final first = engine.recommend(request);
    final second = engine.recommend(request);
    expect(first.map((r) => r.track.id), second.map((r) => r.track.id));
    expect(
        first.every((r) =>
            r.components.keys.length == 1 &&
            r.components.containsKey('discovery')),
        isTrue);
    expect(first.every((r) => r.score >= .8 && r.score <= 1), isTrue);
  });

  test('duplicate IDs, cross-provider recordings and exclusions are removed',
      () {
    final seed = _track('abcdefghijk', title: 'Known', artist: 'Singer');
    final duplicateId =
        _track('yt:abcdefghijk', title: 'Alternate metadata', artist: 'Singer');
    final duplicateRecording =
        _track('saavn:known', title: 'Known', artist: 'Singer', seconds: 201);
    final live = _track('saavn:live', title: 'Known Live', artist: 'Singer');
    final tracks = engine
        .recommend(RecommendationRequest(
          catalog: [seed, duplicateId, duplicateRecording, live],
          excludeIds: {'youtube:abcdefghijk'},
          now: _now,
        ))
        .map((r) => r.track.id)
        .toList();
    expect(tracks, [live.id]);
    expect(sameRecording(seed, duplicateRecording), isTrue);
    expect(sameRecording(seed, live), isFalse);
  });

  test('explicit dislike filters the same recording under another provider',
      () {
    final disliked = _track('dislike', title: 'No thanks', artist: 'Singer');
    final duplicate =
        _track('duplicate', title: 'No thanks', artist: 'Singer', seconds: 201);
    final other = _track('other', artist: 'Someone else');
    final ranked = engine.recommend(RecommendationRequest(
        catalog: [disliked, duplicate, other],
        dislikedIds: {disliked.id},
        now: _now));
    expect(ranked.map((r) => r.track.id), [other.id]);
  });

  test(
      'co-artist ordering deduplicates recordings but preserves named versions',
      () {
    final first =
        _track('saavn:artist-order', title: 'One Song', artist: 'A, B');
    final otherProvider = _track('yt:abcdefghijk',
        title: 'One Song', artist: 'B & A', seconds: 201);
    final live =
        _track('saavn:live-version', title: 'One Song Live', artist: 'B & A');
    expect(artistRecordingKey(first.artist),
        artistRecordingKey(otherProvider.artist));
    expect(sameRecording(first, otherProvider), isTrue);
    expect(sameRecording(first, live), isFalse);
    final ranked = engine.recommend(RecommendationRequest(
        catalog: [first, otherProvider, live], now: _now));
    expect(
        ranked.map((result) => result.track.id).toSet(), {first.id, live.id});
    final excluded = engine.recommend(RecommendationRequest(
        catalog: [first, otherProvider, live],
        excludeIds: {first.id},
        now: _now));
    expect(excluded.map((result) => result.track.id), [live.id]);
  });

  test('artist caps and genre reranking provide diversity without padding', () {
    final tracks = [
      for (var i = 0; i < 8; i++)
        _track('same-$i', artist: 'One singer', genre: 'rock'),
      _track('jazz', artist: 'Jazz singer', genre: 'jazz'),
      _track('folk', artist: 'Folk singer', genre: 'folk'),
    ];
    final ranked = engine.recommend(
        RecommendationRequest(catalog: tracks, limit: 10, now: _now));
    expect(ranked.where((r) => r.track.artist == 'One singer'), hasLength(2));
    expect(ranked.map((r) => r.track.genre).toSet(), hasLength(3));
    expect(ranked, hasLength(4));
  });

  test('offline-only requires locally downloaded and playable tracks', () {
    final known = _track('known');
    final downloaded = _track('offline', artist: 'Other');
    final unavailable =
        _track('unavailable', artist: 'Unavailable', playable: false);
    final ranked = engine.recommend(RecommendationRequest(
      catalog: [known, downloaded, unavailable],
      offlineOnly: true,
      downloadedIds: {downloaded.id, unavailable.id},
      now: _now,
    ));
    expect(ranked.map((r) => r.track.id), [downloaded.id]);
  });

  test('discovery is unheard while rediscovery uses known listening/favorites',
      () {
    final played = _track('played', artist: 'Played');
    final liked = _track('liked', artist: 'Liked');
    final unheard = _track('unheard', artist: 'Unheard');
    final catalog = [played, liked, unheard];
    final discovery = engine.recommend(RecommendationRequest(
        catalog: catalog,
        legacyPlayCounts: {played.id: 2},
        likedIds: {liked.id},
        mode: RecommendationMode.discovery,
        now: _now));
    expect(discovery.map((r) => r.track.id), isNot(contains(played.id)));
    final rediscover = engine.recommend(RecommendationRequest(
        catalog: catalog,
        legacyPlayCounts: {played.id: 2},
        likedIds: {liked.id},
        mode: RecommendationMode.rediscover,
        now: _now));
    expect(rediscover.map((r) => r.track.id).toSet(), {played.id, liked.id});
  });

  test('search reranking preserves retrieval relevance and removes duplicates',
      () {
    final tracks =
        List.generate(10, (i) => _track('search-$i', artist: 'Artist $i'));
    final ranked = engine.recommend(RecommendationRequest(
        catalog: tracks, mode: RecommendationMode.search, now: _now));
    expect(ranked.map((r) => r.track.id), tracks.map((t) => t.id));
  });

  test('search uses cached preference context without adding hidden candidates',
      () {
    final prior = _track('prior', artist: 'Favorite singer', genre: 'folk');
    final explicit = [
      _track('first', artist: 'Other singer', genre: 'metal'),
      _track('relevant', artist: 'Favorite singer', genre: 'folk'),
      for (var i = 2; i < 10; i++) _track('candidate-$i', artist: 'Singer $i'),
    ];
    final ranked = engine.recommend(RecommendationRequest(
      catalog: [...explicit, prior],
      candidateIds: explicit.map((track) => track.id).toSet(),
      likedIds: {prior.id},
      mode: RecommendationMode.search,
      now: _now,
    ));
    expect(ranked.map((result) => result.track.id).toSet(),
        explicit.map((track) => track.id).toSet());
    expect(ranked.first.track.id, 'relevant');
  });

  test(
      'synthetic holdout measures precision, recall, coverage, diversity and repeats',
      () {
    final tracks = [
      for (var i = 0; i < 20; i++)
        _track('folk-$i',
            artist: 'Folk singer $i', genre: 'folk', language: 'en'),
      for (var i = 0; i < 20; i++)
        _track('metal-$i',
            artist: 'Metal singer $i', genre: 'metal', language: 'de'),
    ];
    final relevant = tracks.take(20).skip(4).map((t) => t.id).toSet();
    final training = tracks.take(4).toList();
    final rank = engine.recommend(RecommendationRequest(
        catalog: tracks,
        likedIds: training.map((t) => t.id).toSet(),
        excludeIds: training.map((t) => t.id).toSet(),
        now: _now,
        limit: 10));
    final hits = rank.where((r) => relevant.contains(r.track.id)).length;
    final precision = hits / rank.length;
    final recall = hits / relevant.length;
    final coverage = rank.map((r) => r.track.id).toSet().length / tracks.length;
    final diversity =
        rank.map((r) => r.track.artist).toSet().length / rank.length;
    final repeatRate =
        rank.where((r) => training.any((t) => t.id == r.track.id)).length /
            rank.length;
    expect(precision, greaterThanOrEqualTo(.8));
    expect(recall, greaterThanOrEqualTo(.5));
    expect(coverage, .25);
    expect(diversity, 1);
    expect(repeatRate, 0);
    // ignore: avoid_print
    print('Synthetic holdout: precision@10=$precision recall@10=$recall '
        'catalogCoverage=$coverage artistDiversity=$diversity repeatRate=$repeatRate');
    // Synthetic relevance is useful for regression, not a claim of measured
    // listener satisfaction or real-world generalization.
  });

  test('bounded 2000-song local ranking stays practical on the test host', () {
    final tracks = List.generate(
        2000,
        (i) => _track('perf-$i',
            title: 'Track $i',
            artist: 'Artist ${i % 300}',
            genre: 'Genre ${i % 12}',
            album: 'Album ${i ~/ 10}',
            language: i.isEven ? 'en' : 'hi'));
    final events = List.generate(
        1000,
        (i) => _event('event-$i', tracks[i % tracks.length],
            minutesAgo: 1001 - i, session: 'session-${i ~/ 20}'));
    final watch = Stopwatch()..start();
    final ranked = engine.recommend(RecommendationRequest(
        catalog: tracks,
        events: events,
        likedIds: tracks.take(20).map((t) => t.id).toSet(),
        seed: tracks.first,
        limit: 30,
        now: _now));
    watch.stop();
    // ignore: avoid_print
    print('Local ranking benchmark: 2000 tracks / 1000 events / 30 results '
        'in ${watch.elapsedMilliseconds}ms on the test host');
    expect(ranked, hasLength(30));
    expect(ranked.map((r) => r.track.id).toSet(), hasLength(30));
    expect(
        ranked.every((r) => r.score.isFinite && r.score >= 0 && r.score <= 1),
        isTrue);
    // Generous CI bound catches accidental quadratic full-library scans.
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    final maximumArtistCount = ranked
        .map((r) => r.track.artist)
        .toSet()
        .map((artist) => ranked.where((r) => r.track.artist == artist).length)
        .reduce(math.max);
    expect(maximumArtistCount, lessThanOrEqualTo(2));
  });
}
