import '../models/track.dart';

enum RecommendationMode { personalized, radio, rediscover, discovery, search }

/// One finalized playback attempt. IDs make collector retries idempotent.
/// Nothing in this model is intended for a network payload.
class ListeningEvent {
  final String id;
  final String trackId;
  final DateTime timestamp;
  final int audibleMs;
  final int durationMs;
  final bool completed;
  final bool earlySkip;
  final bool replay;
  final String sessionId;

  const ListeningEvent({
    required this.id,
    required this.trackId,
    required this.timestamp,
    this.audibleMs = 0,
    this.durationMs = 0,
    this.completed = false,
    this.earlySkip = false,
    this.replay = false,
    this.sessionId = '',
  });

  double get completion =>
      durationMs <= 0 ? 0 : (audibleMs / durationMs).clamp(0.0, 1.0);

  Map<String, dynamic> toMap() => {
        'id': id,
        'trackId': trackId,
        'timestamp': timestamp.millisecondsSinceEpoch,
        'audibleMs': audibleMs,
        'durationMs': durationMs,
        'completed': completed,
        'earlySkip': earlySkip,
        'replay': replay,
        'sessionId': sessionId,
      };

  factory ListeningEvent.fromMap(Map<dynamic, dynamic> value) => ListeningEvent(
        id: value['id'] as String,
        trackId: value['trackId'] as String,
        timestamp: DateTime.fromMillisecondsSinceEpoch(
            (value['timestamp'] as num).toInt()),
        audibleMs: (value['audibleMs'] as num?)?.toInt() ?? 0,
        durationMs: (value['durationMs'] as num?)?.toInt() ?? 0,
        completed: value['completed'] == true,
        earlySkip: value['earlySkip'] == true,
        replay: value['replay'] == true,
        sessionId: value['sessionId'] as String? ?? '',
      );
}

/// Tunable starting assumptions, not empirically optimal weights.
class RecommendationConfig {
  final double likeWeight;
  final double playlistWeight;
  final double replayWeight;
  final double completionWeight;
  final double earlySkipWeight;
  final double dislikeWeight;
  final double contentWeight;
  final double preferenceWeight;
  final double sessionWeight;
  final double itemAffinityWeight;
  final double discoveryWeight;
  final double halfLifeDays;
  final double completionThreshold;
  final int minSkipMs;
  final int earlySkipMs;
  final int maxPerArtist;
  final int maxCandidates;
  final int maxEvents;

  const RecommendationConfig({
    this.likeWeight = 5,
    this.playlistWeight = 4,
    this.replayWeight = 3,
    this.completionWeight = 2,
    this.earlySkipWeight = -3,
    this.dislikeWeight = -5,
    this.contentWeight = .30,
    this.preferenceWeight = .25,
    this.sessionWeight = .20,
    this.itemAffinityWeight = .15,
    this.discoveryWeight = .10,
    this.halfLifeDays = 30,
    this.completionThreshold = .8,
    this.minSkipMs = 2000,
    this.earlySkipMs = 10000,
    this.maxPerArtist = 2,
    this.maxCandidates = 5000,
    this.maxEvents = 5000,
  });
}

class RecommendationRequest {
  final List<Track> catalog;

  /// Optional explicit candidate subset; other catalog tracks supply local
  /// preference context but cannot be added to retrieved search results.
  final Set<String>? candidateIds;
  final List<ListeningEvent> events;
  final Set<String> likedIds;
  final Map<String, DateTime> likedAt;
  final Set<String> playlistTrackIds;
  final Set<String> dislikedIds;
  final Map<String, int> legacyPlayCounts;
  final Set<String> downloadedIds;
  final Track? seed;
  final Set<String> excludeIds;
  final int limit;
  final RecommendationMode mode;
  final bool offlineOnly;
  final DateTime? now;
  final String? sessionId;

  const RecommendationRequest({
    required this.catalog,
    this.candidateIds,
    this.events = const [],
    this.likedIds = const {},
    this.likedAt = const {},
    this.playlistTrackIds = const {},
    this.dislikedIds = const {},
    this.legacyPlayCounts = const {},
    this.downloadedIds = const {},
    this.seed,
    this.excludeIds = const {},
    this.limit = 20,
    this.mode = RecommendationMode.personalized,
    this.offlineOnly = false,
    this.now,
    this.sessionId,
  });
}

class RecommendationResult {
  final Track track;
  final double score;
  final Map<String, double> components;
  final String reason;

  RecommendationResult({
    required this.track,
    required this.score,
    required Map<String, double> components,
    required this.reason,
  }) : components = Map.unmodifiable(components);
}

final _youtubeId = RegExp(r'^[A-Za-z0-9_-]{11}$');
final _nonFeatureCharacters = RegExp(r'[^\p{L}\p{N}]+', unicode: true);
final _featureWhitespace = RegExp(r'\s+');
final _artistSeparator = RegExp(
    r'\s*(?:,|;|\|| & | feat\.? | featuring | with )\s*',
    caseSensitive: false);

String canonicalTrackId(String id) {
  final value = id.trim();
  if (value.startsWith('youtube:')) return 'yt:${value.substring(8)}';
  if (_youtubeId.hasMatch(value)) return 'yt:$value';
  return value;
}

String normalizeFeature(String text) => text
    .toLowerCase()
    .replaceAll(_nonFeatureCharacters, ' ')
    .trim()
    .replaceAll(_featureWhitespace, ' ');

/// Retains the provider's artist order for primary-artist diversity limits.
List<String> normalizedArtists(String artists) => artists
    .split(_artistSeparator)
    .map(normalizeFeature)
    .where((value) => value.isNotEmpty)
    .toSet()
    .toList();

/// Co-artist ordering varies between providers and is not a recording identity.
String artistRecordingKey(String artists) =>
    (normalizedArtists(artists)..sort()).join('|');

/// Close durations only deduplicate the same title AND artist. Different live,
/// remix, acoustic and other named versions retain their title distinctions.
bool sameRecording(Track a, Track b) {
  if (canonicalTrackId(a.id) == canonicalTrackId(b.id)) return true;
  final title = normalizeFeature(a.title);
  final artist = artistRecordingKey(a.artist);
  return title.isNotEmpty &&
      artist.isNotEmpty &&
      title == normalizeFeature(b.title) &&
      artist == artistRecordingKey(b.artist) &&
      a.duration.inMilliseconds > 0 &&
      b.duration.inMilliseconds > 0 &&
      (a.duration - b.duration).inMilliseconds.abs() <= 2000;
}
