import 'dart:convert';
import 'dart:math' as math;

import '../models/track.dart';
import 'recommendation_models.dart';

class SongFeatures {
  static final _cache = <String, SongFeatures>{};
  final String trackId;
  final Map<String, double> terms;
  final List<String> artists;
  final Set<String> genres;

  SongFeatures._(this.trackId, this.terms, this.artists, this.genres);

  factory SongFeatures.fromTrack(Track track) {
    final cacheKey = jsonEncode([
      track.id,
      track.artist,
      track.genre,
      track.language,
      track.album,
      track.title,
      track.year
    ]);
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      _cache[cacheKey] = cached;
      return cached;
    }
    final terms = <String, double>{};
    void add(String field, String value, double weight) {
      final normal = normalizeFeature(value);
      if (normal.isEmpty) return;
      terms['$field:$normal'] = (terms['$field:$normal'] ?? 0) + weight;
    }

    final artists = normalizedArtists(track.artist);
    for (final artist in artists) {
      add('artist', artist, 4);
    }
    final genres = track.genre
        .split(RegExp(r'[,;|]'))
        .map(normalizeFeature)
        .where((value) => value.isNotEmpty)
        .toSet();
    for (final genre in genres) {
      add('genre', genre, 3);
    }
    add('language', track.language, 1.7);
    add('album', track.album, 2);
    const stopwords = {'the', 'a', 'an', 'and', 'official', 'audio', 'video'};
    for (final token in normalizeFeature(track.title).split(' ')) {
      if (token.length > 1 && !stopwords.contains(token)) {
        add('title', token, .8);
      }
    }
    if (track.year != null && track.year! > 0) {
      add('year', '${track.year! ~/ 5}', .5);
    }
    final feature = SongFeatures._(
        canonicalTrackId(track.id),
        Map.unmodifiable(terms),
        List.unmodifiable(artists),
        Set.unmodifiable(genres));
    _cache[cacheKey] = feature;
    if (_cache.length > 2000) _cache.remove(_cache.keys.first);
    return feature;
  }
}

/// Field-weighted TF-IDF with unit vectors. The corpus and all comparisons
/// stay local. Each vector is built once per ranking snapshot.
class ContentSimilarity {
  final Map<String, SongFeatures> features;
  final Map<String, Map<String, double>> vectors = {};
  final Map<String, double> _idf = {};
  final _similarities = <(String, String), double>{};

  ContentSimilarity(Iterable<Track> tracks)
      : features = {
          for (final track in tracks)
            canonicalTrackId(track.id): SongFeatures.fromTrack(track)
        } {
    final frequencies = <String, int>{};
    for (final feature in features.values) {
      for (final term in feature.terms.keys) {
        frequencies[term] = (frequencies[term] ?? 0) + 1;
      }
    }
    for (final term in frequencies.entries) {
      _idf[term.key] = math.log((features.length + 1) / (term.value + 1)) + 1;
    }
    for (final feature in features.values) {
      vectors[feature.trackId] = vectorize(feature);
    }
  }

  Map<String, double> vectorize(SongFeatures feature) => normalizeVector({
        for (final term in feature.terms.entries)
          term.key: term.value * (_idf[term.key] ?? 1),
      });

  double similarity(String firstId, String secondId) {
    final a = canonicalTrackId(firstId);
    final b = canonicalTrackId(secondId);
    final key = a.compareTo(b) < 0 ? (a, b) : (b, a);
    final hit = _similarities.remove(key);
    if (hit != null) {
      _similarities[key] = hit;
      return hit;
    }
    final score = cosine(vectors[a] ?? const {}, vectors[b] ?? const {});
    _similarities[key] = score;
    if (_similarities.length > 1024) {
      _similarities.remove(_similarities.keys.first);
    }
    return score;
  }

  static Map<String, double> normalizeVector(Map<String, double> vector) {
    final norm = math.sqrt(
        vector.values.fold<double>(0, (sum, value) => sum + value * value));
    if (norm == 0) return const {};
    return {for (final entry in vector.entries) entry.key: entry.value / norm};
  }

  static double cosine(Map<String, double> first, Map<String, double> second) {
    if (first.isEmpty || second.isEmpty) return 0;
    // Vectors may be user-provided, so this also supports unnormalized input.
    var dot = 0.0;
    var firstNorm = 0.0;
    var secondNorm = 0.0;
    for (final entry in first.entries) {
      dot += entry.value * (second[entry.key] ?? 0);
      firstNorm += entry.value * entry.value;
    }
    for (final value in second.values) {
      secondNorm += value * value;
    }
    if (firstNorm == 0 || secondNorm == 0) return 0;
    return (dot / math.sqrt(firstNorm * secondNorm)).clamp(-1.0, 1.0);
  }
}
