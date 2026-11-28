class Track {
  /// Swar internal id: "saavn:<id>" or "yt:<videoId>". Older saved tracks
  /// may hold a bare YouTube id; the backend still accepts those.
  final String id;
  final String title;
  final String artist;
  final String thumbnailUrl;
  final Duration duration;

  // Additive fields from the Swar backend. Older responses and saved
  // tracks simply leave them at their defaults.
  final String provider;
  final String album;
  final String genre;
  final String language;
  final int? year;

  /// Provider-supplied play count, when present; never a local listen count.
  final int? popularity;

  /// Local provenance only. Unselected recommendations must not fetch artwork
  /// or warm audio URLs, which would disclose the generated selection.
  final bool recommendationGenerated;

  /// Whether this server will hand out a stream for the track.
  final bool playable;

  /// Whether this server allows an offline copy of the track.
  final bool downloadable;

  /// YouTube video ID matched for full playback, when available.
  final String? youtubeId;

  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.thumbnailUrl,
    required this.duration,
    this.provider = '',
    this.album = '',
    this.genre = '',
    this.language = '',
    this.year,
    this.popularity,
    this.recommendationGenerated = false,
    this.playable = true,
    this.downloadable = false,
    this.youtubeId,
  });

  bool get isDeepSearchResult => provider == 'yt' || id.startsWith('yt:');

  String get artworkUrl => recommendationGenerated ? '' : thumbnailUrl;

  Track asRecommendation() => Track(
        id: id, title: title, artist: artist, thumbnailUrl: thumbnailUrl,
        duration: duration, provider: provider, album: album, genre: genre,
        language: language, year: year, popularity: popularity,
        playable: playable, downloadable: downloadable, youtubeId: youtubeId,
        recommendationGenerated: true,
      );

  static int? _number(Object? value) =>
      value is num ? value.toInt() : int.tryParse('$value');

  /// Parses both the legacy shape ({artist, thumbnail, duration}) and the
  /// /v1 shape ({artists: [...], images: [...], durationSec}).
  factory Track.fromJson(Map<String, dynamic> json) {
    var artist = json['artist'] as String?;
    if (artist == null && json['artists'] is List) {
      artist = (json['artists'] as List)
          .whereType<Map>()
          .map((a) => a['name'])
          .whereType<String>()
          .join(', ');
    }
    var thumbnail = json['thumbnail'] as String?;
    if (thumbnail == null && json['images'] is List && (json['images'] as List).isNotEmpty) {
      final images = (json['images'] as List).whereType<Map>().toList();
      thumbnail = images.isEmpty ? null : images.last['url'] as String?;
    }
    final rawDuration = json['duration'] ?? json['durationSec'];
    final seconds = rawDuration is int ? rawDuration : (rawDuration as num?)?.toInt() ?? 0;
    var album = json['album'];
    if (album is Map) album = album['name'];
    final download = json['download'];
    final ytId = (json['youtube_id'] as String?) ??
        (json['providerMeta'] is Map ? (json['providerMeta'] as Map)['youtube_id'] as String? : null) ??
        ((json['id'] as String?)?.startsWith('yt:') == true ? (json['id'] as String).substring(3) : null);
    return Track(
      id: json['id'] as String,
      title: (json['title'] as String?) ?? 'Unknown title',
      artist: artist ?? '',
      thumbnailUrl: thumbnail ?? '',
      duration: Duration(seconds: seconds),
      provider: (json['provider'] as String?) ?? '',
      album: album is String ? album : '',
      genre: (json['genre'] as String?) ?? '',
      language: (json['language'] as String?) ?? '',
      year: _number(json['year']),
      popularity: _number(json['playCount']),
      playable: (json['playable'] as bool?) ?? true,
      downloadable: (json['downloadable'] as bool?) ?? (download is Map ? download['eligible'] == true : false),
      youtubeId: ytId,
    );
  }

  Map<String, dynamic> toMap() => {
        'id': id,
        'title': title,
        'artist': artist,
        'thumbnail': thumbnailUrl,
        'duration': duration.inSeconds,
        'provider': provider,
        'album': album,
        'genre': genre,
        'language': language,
        'year': year,
        'popularity': popularity,
        'recommendationGenerated': recommendationGenerated,
        'playable': playable,
        'downloadable': downloadable,
        'youtube_id': youtubeId,
      };

  factory Track.fromMap(Map<dynamic, dynamic> map) {
    final rawDuration = map['duration'];
    final seconds = rawDuration is int ? rawDuration : (rawDuration as num?)?.toInt() ?? 0;
    return Track(
      id: map['id'] as String,
      title: (map['title'] as String?) ?? 'Unknown title',
      artist: (map['artist'] as String?) ?? '',
      thumbnailUrl: (map['thumbnail'] as String?) ?? '',
      duration: Duration(seconds: seconds),
      provider: (map['provider'] as String?) ?? '',
      album: (map['album'] as String?) ?? '',
      genre: (map['genre'] as String?) ?? '',
      language: (map['language'] as String?) ?? '',
      year: _number(map['year']),
      popularity: _number(map['popularity']),
      recommendationGenerated: map['recommendationGenerated'] == true,
      playable: (map['playable'] as bool?) ?? true,
      downloadable: (map['downloadable'] as bool?) ?? false,
      youtubeId: map['youtube_id'] as String?,
    );
  }

  @override
  bool operator ==(Object other) => other is Track && other.id == id;

  @override
  int get hashCode => id.hashCode;
}
