import 'dart:math' as math;

import '../models/track.dart';
import 'content_similarity.dart';
import 'recommendation_models.dart';

/// A pure, deterministic local ranker. It has no HTTP client, platform channel,
/// filesystem, or backend dependency. A service can run a snapshot in an isolate.
class RecommendationEngine {
  final RecommendationConfig config;
  const RecommendationEngine({this.config = const RecommendationConfig()});

  static double timeDecay(DateTime timestamp, DateTime now,
      {double halfLifeDays = 30}) {
    if (halfLifeDays <= 0) return 1;
    final age = math.max(0, now.difference(timestamp).inMilliseconds) /
        Duration.millisecondsPerDay;
    return math.pow(.5, age / halfLifeDays).toDouble();
  }

  /// A brief accidental start is not negative feedback, and a failed load is
  /// never a skip. Completion and replay are separate, once-per-attempt signals.
  double eventWeight(ListeningEvent event) {
    if (event.earlySkip) {
      return event.audibleMs >= config.minSkipMs &&
              event.audibleMs <= config.earlySkipMs
          ? config.earlySkipWeight
          : 0;
    }
    var weight = 0.0;
    if (event.durationMs > 0 &&
        event.completion >= config.completionThreshold) {
      weight += config.completionWeight;
    }
    if (event.replay && event.audibleMs >= config.earlySkipMs) {
      weight += config.replayWeight;
    }
    return weight;
  }

  List<RecommendationResult> recommend(RecommendationRequest request) {
    if (request.limit <= 0 || request.catalog.isEmpty) return const [];
    final now = request.now ?? DateTime.now();
    final limit = request.limit.clamp(1, 100);
    final tracks = <String, Track>{};
    for (final track in request.catalog.take(config.maxCandidates)) {
      tracks.putIfAbsent(canonicalTrackId(track.id), () => track);
    }
    final seed = request.seed;
    final corpus = [...tracks.values];
    if (seed != null && !tracks.containsKey(canonicalTrackId(seed.id))) {
      corpus.add(seed);
    }
    final content = ContentSimilarity(corpus);
    final eventsById = <String, ListeningEvent>{};
    for (final event in request.events) {
      if (event.timestamp.isAfter(now)) continue;
      final previous = eventsById[event.id];
      if (previous == null || event.audibleMs >= previous.audibleMs) {
        eventsById[event.id] = event;
      }
    }
    final events = eventsById.values.toList()
      ..sort((a, b) {
        final order = a.timestamp.compareTo(b.timestamp);
        return order != 0 ? order : a.id.compareTo(b.id);
      });
    final boundedEvents = events.length > config.maxEvents
        ? events.sublist(events.length - config.maxEvents)
        : events;
    Set<String> ids(Iterable<String> values) =>
        values.map(canonicalTrackId).toSet();
    final candidateIds =
        request.candidateIds == null ? null : ids(request.candidateIds!);
    final liked = ids(request.likedIds);
    final playlist = ids(request.playlistTrackIds);
    final disliked = ids(request.dislikedIds);
    final excluded = ids(request.excludeIds)..addAll(disliked);
    if (seed != null) excluded.add(canonicalTrackId(seed.id));
    final downloaded = ids(request.downloadedIds);
    final likedAt = {
      for (final entry in request.likedAt.entries)
        canonicalTrackId(entry.key): entry.value,
    };
    final signals = <String, double>{};
    void signal(String id, double value) {
      final key = canonicalTrackId(id);
      signals[key] = ((signals[key] ?? 0) + value).clamp(-20.0, 20.0);
    }

    for (final id in liked) {
      signal(
          id,
          config.likeWeight *
              (likedAt[id] == null
                  ? 1
                  : timeDecay(likedAt[id]!, now,
                      halfLifeDays: config.halfLifeDays)));
    }
    for (final id in playlist) {
      signal(id, config.playlistWeight);
    }
    for (final id in disliked) {
      signal(id, config.dislikeWeight);
    }
    final playCounts = <String, int>{};
    for (final entry in request.legacyPlayCounts.entries) {
      final id = canonicalTrackId(entry.key);
      final count = math.max(0, entry.value);
      playCounts[id] = count;
      // Historical counts lack timestamps and completion details. Use only a
      // weak bounded prior rather than fabricating historical listening events.
      if (count > 0) signal(id, math.min(2, math.log(1 + count)).toDouble());
    }
    final lastPlayed = <String, DateTime>{};
    for (final event in boundedEvents) {
      final id = canonicalTrackId(event.trackId);
      signal(
          id,
          eventWeight(event) *
              timeDecay(event.timestamp, now,
                  halfLifeDays: config.halfLifeDays));
      if (event.audibleMs >= config.minSkipMs) {
        playCounts[id] = (playCounts[id] ?? 0) + 1;
        lastPlayed[id] = event.timestamp;
      }
    }
    final preference = _profile(signals, content);
    final sessionEvents = boundedEvents.where((event) {
      return now.difference(event.timestamp) <= const Duration(minutes: 45) &&
          (request.sessionId == null || event.sessionId == request.sessionId);
    }).toList();
    final sessionSignals = <String, double>{};
    for (final event in sessionEvents.reversed.take(12)) {
      final id = canonicalTrackId(event.trackId);
      final weight = event.earlySkip
          ? eventWeight(event)
          : event.audibleMs >= config.earlySkipMs
              ? 1.0
              : 0.0;
      final recency = timeDecay(event.timestamp, now, halfLifeDays: .025);
      sessionSignals[id] = (sessionSignals[id] ?? 0) + weight * recency;
    }
    if (seed != null) {
      final id = canonicalTrackId(seed.id);
      sessionSignals[id] = (sessionSignals[id] ?? 0) + 3;
    }
    final session = _profile(sessionSignals, content);
    final seedVector = seed == null
        ? const <String, double>{}
        : content.vectors[canonicalTrackId(seed.id)] ?? const {};
    final affinity = _affinity(boundedEvents, seed, sessionEvents, now);
    final weights = _weights(request.mode);
    final recordingIndex = <String, List<int>>{};
    for (final id in excluded) {
      final track = tracks[id];
      if (track != null) _recordingSeen(track, recordingIndex, add: true);
    }
    if (seed != null) _recordingSeen(seed, recordingIndex, add: true);
    final popularity = tracks.values
        .map((track) => track.popularity)
        .whereType<int>()
        .where((value) => value >= 0)
        .toList();
    final minPopularity = popularity.isEmpty ? 0 : popularity.reduce(math.min);
    final maxPopularity = popularity.isEmpty ? 0 : popularity.reduce(math.max);
    final scored = <_Scored>[];
    final candidateCount = candidateIds == null
        ? tracks.length
        : tracks.keys.where(candidateIds.contains).length;
    var index = 0;
    for (final entry in tracks.entries) {
      final id = entry.key;
      final track = entry.value;
      if (candidateIds != null && !candidateIds.contains(id)) continue;
      final position = index++;
      if (!track.playable ||
          excluded.contains(id) ||
          (request.offlineOnly && !downloaded.contains(id)) ||
          _recordingSeen(track, recordingIndex, add: false)) {
        continue;
      }
      final played = playCounts[id] ?? 0;
      if (request.mode == RecommendationMode.discovery && played > 0) continue;
      if (request.mode == RecommendationMode.rediscover &&
          played == 0 &&
          !liked.contains(id)) {
        continue;
      }
      _recordingSeen(track, recordingIndex, add: true);
      final feature = content.features[id]!;
      final vector = content.vectors[id] ?? const <String, double>{};
      final components = <String, double>{};
      if (seedVector.isNotEmpty && vector.isNotEmpty) {
        components['content'] =
            content.similarity(seed!.id, track.id).clamp(0.0, 1.0);
      }
      if ((preference.isNotEmpty && vector.isNotEmpty) ||
          signals.containsKey(id)) {
        final similar = preference.isEmpty || vector.isEmpty
            ? .5
            : .5 + .5 * ContentSimilarity.cosine(preference, vector);
        final exact = signals[id] ?? 0;
        components['preference'] =
            (.8 * similar + .2 * (.5 + .5 * exact / (exact.abs() + 5)))
                .clamp(0.0, 1.0);
      }
      if (session.isNotEmpty && vector.isNotEmpty) {
        components['session'] =
            (.5 + .5 * ContentSimilarity.cosine(session, vector))
                .clamp(0.0, 1.0);
      }
      if (affinity.isNotEmpty) components['itemAffinity'] = affinity[id] ?? 0;
      final unheard = 1 / (1 + played);
      final popular = track.popularity != null && maxPopularity > minPopularity
          ? ((track.popularity! - minPopularity) /
                  (maxPopularity - minPopularity))
              .clamp(0.0, 1.0)
          : .5;
      final exploration =
          _stableFraction('$id:${now.year}:${now.month}:${now.day}');
      components['discovery'] =
          (.80 * unheard + .15 * exploration + .05 * popular).clamp(0.0, 1.0);
      var denominator = 0.0;
      var score = 0.0;
      for (final component in components.entries) {
        final rawWeight = weights[component.key] ?? 0;
        final weight = rawWeight.isFinite && rawWeight > 0 ? rawWeight : 0.0;
        score += component.value * weight;
        denominator += weight;
      }
      score = denominator > 0 ? score / denominator : 0;
      final last = lastPlayed[id];
      if (last != null) {
        final penalty = .30 * timeDecay(last, now, halfLifeDays: .16);
        score -= penalty;
        components['recentPenalty'] = penalty;
      }
      if (request.mode == RecommendationMode.search) {
        final retrievalRelevance = 1 - position / math.max(1, candidateCount);
        score = .70 * retrievalRelevance + .30 * score;
      }
      scored.add(_Scored(
          track,
          score.clamp(0.0, 1.0),
          components,
          feature.artists.isEmpty ? 'unknown:$id' : feature.artists.first,
          feature.genres));
    }
    return _diversify(scored, limit, request.mode, seed);
  }

  Map<String, double> _profile(
      Map<String, double> signals, ContentSimilarity content) {
    final profile = <String, double>{};
    for (final signal in signals.entries) {
      final vector = content.vectors[signal.key];
      if (vector == null || signal.value == 0) continue;
      for (final term in vector.entries) {
        profile[term.key] =
            (profile[term.key] ?? 0) + term.value * signal.value;
      }
    }
    return ContentSimilarity.normalizeVector(profile);
  }

  Map<String, double> _affinity(List<ListeningEvent> events, Track? seed,
      List<ListeningEvent> session, DateTime now) {
    final sources = <String>{};
    if (seed != null) sources.add(canonicalTrackId(seed.id));
    sources.addAll(session.reversed
        .take(3)
        .map((event) => canonicalTrackId(event.trackId)));
    if (sources.isEmpty) return const {};
    final affinity = <String, double>{};
    ListeningEvent? previous;
    for (final event in events) {
      if (event.earlySkip || event.audibleMs < 10000) {
        previous = null;
        continue;
      }
      if (previous != null &&
          previous.sessionId.isNotEmpty &&
          previous.sessionId == event.sessionId &&
          event.timestamp.difference(previous.timestamp) <=
              const Duration(minutes: 45)) {
        final from = canonicalTrackId(previous.trackId);
        final to = canonicalTrackId(event.trackId);
        if (from != to && sources.contains(from)) {
          affinity[to] = (affinity[to] ?? 0) +
              timeDecay(event.timestamp, now,
                  halfLifeDays: config.halfLifeDays);
        }
      }
      previous = event;
    }
    if (affinity.isEmpty) return const {};
    final maximum = affinity.values.reduce(math.max);
    return {
      for (final entry in affinity.entries) entry.key: entry.value / maximum
    };
  }

  Map<String, double> _weights(RecommendationMode mode) => switch (mode) {
        RecommendationMode.radio => {
            'content': config.contentWeight * 1.5,
            'preference': config.preferenceWeight * .6,
            'session': config.sessionWeight * .75,
            'itemAffinity': config.itemAffinityWeight * (4 / 3),
            'discovery': config.discoveryWeight * .5,
          },
        RecommendationMode.discovery => {
            'content': config.contentWeight * .5,
            'preference': config.preferenceWeight * .6,
            'session': config.sessionWeight * .5,
            'itemAffinity': config.itemAffinityWeight / 3,
            'discovery': config.discoveryWeight * 5.5,
          },
        _ => {
            'content': config.contentWeight,
            'preference': config.preferenceWeight,
            'session': config.sessionWeight,
            'itemAffinity': config.itemAffinityWeight,
            'discovery': config.discoveryWeight,
          },
      };

  List<RecommendationResult> _diversify(List<_Scored> candidates, int limit,
      RecommendationMode mode, Track? seed) {
    final result = <RecommendationResult>[];
    final artistCounts = <String, int>{};
    final genreCounts = <String, int>{};
    while (result.length < limit && candidates.isNotEmpty) {
      _Scored? best;
      var bestScore = double.negativeInfinity;
      for (final candidate in candidates) {
        final count = artistCounts[candidate.artist] ?? 0;
        if (mode != RecommendationMode.search && count >= config.maxPerArtist) {
          continue;
        }
        var diversity = .03 / (1 + count) - .06 * count;
        if (candidate.genres.isNotEmpty) {
          diversity += candidate.genres
              .map((genre) => .06 / (1 + (genreCounts[genre] ?? 0)))
              .reduce(math.max);
        }
        final adjusted = candidate.score +
            (mode == RecommendationMode.search ? 0 : diversity);
        if (adjusted > bestScore ||
            (adjusted == bestScore &&
                best != null &&
                candidate.track.id.compareTo(best.track.id) < 0)) {
          best = candidate;
          bestScore = adjusted;
        }
      }
      if (best == null) break; // A sparse catalog is not padded with repeats.
      candidates.remove(best);
      artistCounts[best.artist] = (artistCounts[best.artist] ?? 0) + 1;
      for (final genre in best.genres) {
        genreCounts[genre] = (genreCounts[genre] ?? 0) + 1;
      }
      result.add(RecommendationResult(
        track: best.track,
        score: best.score,
        components: best.components,
        reason: seed != null
            ? 'Similar to ${seed.title.isNotEmpty ? seed.title : seed.artist}'
            : mode == RecommendationMode.discovery
                ? 'Not played on this device'
                : mode == RecommendationMode.rediscover
                    ? 'From your local favorites and listening history'
                    : 'Ranked using music and preferences on this device',
      ));
    }
    return result;
  }

  bool _recordingSeen(Track track, Map<String, List<int>> seen,
      {required bool add}) {
    final title = normalizeFeature(track.title);
    final artist = artistRecordingKey(track.artist);
    if (title.isEmpty || artist.isEmpty || track.duration.inMilliseconds <= 0) {
      return false;
    }
    final key = '$title|$artist';
    final duration = track.duration.inMilliseconds;
    final duplicate = (seen[key] ?? const [])
        .any((value) => (value - duration).abs() <= 2000);
    if (add && !duplicate) seen.putIfAbsent(key, () => []).add(duration);
    return duplicate;
  }

  static double _stableFraction(String value) {
    var hash = 2166136261;
    for (final rune in value.runes) {
      hash = ((hash ^ rune) * 16777619) & 0x7fffffff;
    }
    return hash / 0x7fffffff;
  }
}

class _Scored {
  final Track track;
  final double score;
  final Map<String, double> components;
  final String artist;
  final Set<String> genres;
  _Scored(this.track, this.score, this.components, this.artist, this.genres);
}
