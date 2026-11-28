import 'package:flutter/foundation.dart' show mapEquals, setEquals;
import 'package:hive/hive.dart';

import '../models/playlist.dart';
import '../models/track.dart';
import '../services/library_service.dart';
import 'recommendation_models.dart';

/// Bounded, versioned private storage. This class has no transport or sync path.
class RecommendationRepository {
  RecommendationRepository(
      {this.namespace = 'swar_local_recommendations',
      this.memoryOnly = false,
      this.maxTracks = 2000,
      this.maxEvents = 3000,
      this.maxCacheEntries = 128,
      DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;
  RecommendationRepository.memory(
      {int maxTracks = 2000,
      int maxEvents = 3000,
      int maxCacheEntries = 128,
      DateTime Function()? clock})
      : this(
            memoryOnly: true,
            maxTracks: maxTracks,
            maxEvents: maxEvents,
            maxCacheEntries: maxCacheEntries,
            clock: clock);

  static const schemaVersion = 1;
  final String namespace;
  final bool memoryOnly;
  final int maxTracks, maxEvents, maxCacheEntries;
  final DateTime Function() _clock;
  final _tracks = <String, Track>{};
  final _events = <String, ListeningEvent>{};
  final _cache = <String, Object?>{};
  final Map<String, DateTime> _likedAt = {};
  final Set<String> _playlistIds = {};
  final Set<String> _disliked = {};
  final Map<String, int> _legacyCounts = {};
  final Map<String, Map<String, int>> _stats = {};
  final Set<String> _dirtyTracks = {}, _removedTracks = {};
  final Set<String> _dirtyEvents = {}, _removedEvents = {};
  final Set<String> _dirtyCache = {}, _removedCache = {};
  final Set<String> _dirtyStats = {};
  bool _prefsDirty = false, _sessionDirty = false, _metaDirty = false;
  Map<String, dynamic>? _session;
  Box? _metaBox, _trackBox, _eventBox, _cacheBox;
  bool _ready = false;
  bool _migrated = false;
  int _revision = 0;
  Future<void> _writes = Future.value();

  int get revision => _revision;
  List<Track> get tracks => List.unmodifiable(_tracks.values);
  List<ListeningEvent> get events => List.unmodifiable(_events.values);
  Set<String> get likedIds => Set.unmodifiable(_likedAt.keys);
  Map<String, DateTime> get likedAt => Map.unmodifiable(_likedAt);
  Set<String> get playlistTrackIds => Set.unmodifiable(_playlistIds);
  Set<String> get dislikedIds => Set.unmodifiable(_disliked);
  Map<String, int> get legacyPlayCounts => Map.unmodifiable(_legacyCounts);
  Map<String, dynamic>? get session =>
      _session == null ? null : Map.of(_session!);
  bool isDisliked(String id) => _disliked.contains(canonicalTrackId(id));

  Future<void> init() async {
    if (_ready) return;
    if (!memoryOnly) {
      _tracks.clear();
      _events.clear();
      _cache.clear();
      _stats.clear();
      _likedAt.clear();
      _playlistIds.clear();
      _disliked.clear();
      _legacyCounts.clear();
      _session = null;
      _clearDirty();
      _metaBox = await _open('${namespace}_meta');
      _trackBox = await _open('${namespace}_catalog');
      _eventBox = await _open('${namespace}_events');
      _cacheBox = await _open('${namespace}_cache');
      if (_metaBox!.get('schemaVersion') != schemaVersion) {
        // Never touch the original library boxes, including on incompatible
        // or corrupt private recommendation data.
        await Future.wait([
          _metaBox!.clear(),
          _trackBox!.clear(),
          _eventBox!.clear(),
          _cacheBox!.clear()
        ]);
        await _metaBox!.put('schemaVersion', schemaVersion);
      }
      _revision = _int(_metaBox!.get('revision'));
      _migrated = _metaBox!.get('migrated') == true;
      for (final key in _trackBox!.keys.toList()) {
        try {
          final track = Track.fromMap(_map(_trackBox!.get(key)));
          if (track.id.isNotEmpty) _tracks[track.id] = track;
        } catch (_) {
          if (key is String) _removedTracks.add(key);
        }
      }
      for (final key in _eventBox!.keys.toList()) {
        try {
          final event = ListeningEvent.fromMap(_map(_eventBox!.get(key)));
          if (event.id.isNotEmpty &&
              event.trackId.isNotEmpty &&
              event.audibleMs >= 0) {
            _events[event.id] = event;
          }
        } catch (_) {
          if (key is String) _removedEvents.add(key);
        }
      }
      final prefs = _map(_metaBox!.get('preferences'));
      for (final entry in _map(prefs['likedAt']).entries) {
        final at = _int(entry.value);
        if (at >= 0) {
          _likedAt[entry.key] = DateTime.fromMillisecondsSinceEpoch(at);
        }
      }
      _playlistIds.addAll(_strings(prefs['playlistIds']));
      _disliked.addAll(_strings(prefs['disliked']).map(canonicalTrackId));
      for (final entry in _map(prefs['legacyCounts']).entries) {
        final count = _int(entry.value);
        if (count > 0) _legacyCounts[entry.key] = count;
      }
      final rawSession = _metaBox!.get('session');
      if (rawSession is Map) _session = _map(rawSession);
      for (final key in _cacheBox!.keys.whereType<String>()) {
        _cache[key] = _cacheBox!.get(key);
      }
    }
    for (final event in _events.values) {
      _adjustStats(event, 1, markDirty: false);
    }
    _trimTracks();
    _trimEvents();
    while (_cache.length > maxCacheEntries * 3) {
      final key = _cache.keys.first;
      _cache.remove(key);
      _removedCache.add(key);
    }
    _ready = true;
    await _persist();
  }

  /// Imports current facts, never invents old listening events or timestamps.
  Future<void> migrateLibrary(LibraryService library) async {
    await init();
    if (_migrated) return;
    await ingestTracks(library.cachedTracks);
    _legacyCounts.addAll(library.playCounts);
    _prefsDirty = true;
    await updateLibrary(
        liked: library.getLiked(),
        playlists: library.getPlaylists(),
        likedAt: library.likedAt);
    _migrated = true;
    _touch();
    await _persist();
  }

  Future<void> ingestTracks(Iterable<Track> tracks) async {
    var changed = false;
    for (final track in tracks) {
      if (track.id.isEmpty) continue;
      final previous = _tracks[track.id];
      if (previous == null || !mapEquals(previous.toMap(), track.toMap())) {
        _tracks.remove(track.id);
        _tracks[track.id] = track;
        _dirtyTracks.add(track.id);
        _removedTracks.remove(track.id);
        changed = true;
      }
    }
    if (!changed) return;
    _trimTracks();
    _touch();
    await _persist();
  }

  Future<void> updateLibrary(
      {required List<Track> liked,
      required List<Playlist> playlists,
      Map<String, DateTime>? likedAt}) async {
    await ingestTracks(
        [...liked, for (final playlist in playlists) ...playlist.tracks]);
    final ids = liked.map((t) => t.id).toSet();
    final playlistIds = {
      for (final p in playlists)
        for (final t in p.tracks) t.id
    };
    final nextLiked = {
      for (final id in ids) id: likedAt?[id] ?? _likedAt[id] ?? _clock()
    };
    if (mapEquals(nextLiked, _likedAt) &&
        setEquals(playlistIds, _playlistIds)) {
      return;
    }
    _likedAt
      ..clear()
      ..addAll(nextLiked);
    _playlistIds
      ..clear()
      ..addAll(playlistIds);
    _prefsDirty = true;
    _touch();
    await _persist();
  }

  /// Checkpoints replace the same event identity; retries cannot double count.
  Future<void> recordListening(ListeningEvent event) async {
    if (event.id.isEmpty || event.trackId.isEmpty || event.audibleMs < 2000) {
      return;
    }
    final previous = _events[event.id];
    if (previous != null &&
        canonicalTrackId(previous.trackId) != canonicalTrackId(event.trackId)) {
      return;
    }
    if (previous != null &&
        (previous.audibleMs > event.audibleMs ||
            (previous.completed && !event.completed) ||
            (previous.earlySkip && !event.earlySkip))) {
      return;
    }
    if (previous != null && mapEquals(previous.toMap(), event.toMap())) return;
    _events[event.id] = event;
    if (previous != null) _adjustStats(previous, -1);
    _adjustStats(event, 1);
    _dirtyEvents.add(event.id);
    _removedEvents.remove(event.id);
    _trimEvents();
    _touch();
    await _persist();
  }

  Future<void> setDisliked(Track track, bool disliked) async {
    await ingestTracks([track]);
    final id = canonicalTrackId(track.id);
    final changed = disliked ? _disliked.add(id) : _disliked.remove(id);
    if (!changed) return;
    _prefsDirty = true;
    _touch();
    await _persist();
  }

  Future<void> saveSession(Map<String, dynamic> value) async {
    _session = Map.of(value);
    _sessionDirty = true;
    await _persist();
  }

  Object? cached(String kind, String key) {
    final cacheKey = '$kind:$key';
    final value = _cache.remove(cacheKey);
    if (value != null) _cache[cacheKey] = value;
    return value;
  }

  Future<void> cache(String kind, String key, Object value) async {
    final cacheKey = '$kind:$key';
    _cache.remove(cacheKey);
    _cache[cacheKey] = value;
    _dirtyCache.add(cacheKey);
    _removedCache.remove(cacheKey);
    final keys = _cache.keys.where((k) => k.startsWith('$kind:')).toList();
    for (final old
        in keys.take((keys.length - maxCacheEntries).clamp(0, keys.length))) {
      _cache.remove(old);
      _dirtyCache.remove(old);
      _removedCache.add(old);
    }
    await _persist();
  }

  Map<String, Map<String, int>> get trackStats => {
        for (final entry in _stats.entries)
          entry.key: Map.unmodifiable(entry.value),
      };

  Future<void> flush() => _writes;

  Future<void> close() async {
    await flush();
    if (memoryOnly) return;
    await Future.wait([
      for (final box in [_metaBox, _trackBox, _eventBox, _cacheBox])
        if (box != null && box.isOpen) box.close()
    ]);
    _ready = false;
  }

  Future<void> _persist() {
    if (!_ready) return Future.value();
    if (memoryOnly) {
      _clearDirty();
      return Future.value();
    }
    final trackUpdates = {
      for (final key in _dirtyTracks)
        if (_tracks.containsKey(key)) key: _tracks[key]!.toMap()
    };
    final eventUpdates = {
      for (final key in _dirtyEvents)
        if (_events.containsKey(key)) key: _events[key]!.toMap()
    };
    final cacheUpdates = {
      for (final key in _dirtyCache)
        if (_cache.containsKey(key)) key: _cache[key]
    };
    final trackDeletes = _removedTracks.toList();
    final eventDeletes = _removedEvents.toList();
    final cacheDeletes = _removedCache.toList();
    final metaUpdates = <String, Object?>{
      if (_metaDirty) ...{
        'schemaVersion': schemaVersion,
        'revision': _revision,
        'migrated': _migrated
      },
      if (_prefsDirty)
        'preferences': {
          'likedAt': {
            for (final e in _likedAt.entries)
              e.key: e.value.millisecondsSinceEpoch
          },
          'playlistIds': _playlistIds.toList(),
          'disliked': _disliked.toList(),
          'legacyCounts': Map.of(_legacyCounts),
        },
      if (_sessionDirty) 'session': _session == null ? null : Map.of(_session!),
      for (final id in _dirtyStats)
        if (_stats.containsKey(id)) 'stats:$id': Map.of(_stats[id]!),
    };
    final statDeletes = [
      for (final id in _dirtyStats)
        if (!_stats.containsKey(id)) 'stats:$id'
    ];
    _clearDirty();
    // Only dirty records are written, in call order. Ranking-cache writes do
    // not rewrite catalog/history; checkpoints update one event and its stats.
    _writes = _writes.catchError((_) {}).then((_) async {
      if (metaUpdates.isNotEmpty) await _metaBox!.putAll(metaUpdates);
      if (statDeletes.isNotEmpty) await _metaBox!.deleteAll(statDeletes);
      await _writeChanges(_trackBox!, trackUpdates, trackDeletes);
      await _writeChanges(_eventBox!, eventUpdates, eventDeletes);
      await _writeChanges(_cacheBox!, cacheUpdates, cacheDeletes);
    });
    return _writes;
  }

  static Future<void> _writeChanges(
      Box box, Map<String, Object?> values, List<String> removed) async {
    if (removed.isNotEmpty) await box.deleteAll(removed);
    if (values.isNotEmpty) await box.putAll(values);
  }

  void _clearDirty() {
    _dirtyTracks.clear();
    _removedTracks.clear();
    _dirtyEvents.clear();
    _removedEvents.clear();
    _dirtyCache.clear();
    _removedCache.clear();
    _dirtyStats.clear();
    _prefsDirty = false;
    _sessionDirty = false;
    _metaDirty = false;
  }

  void _touch() {
    _revision++;
    _metaDirty = true;
  }

  void _trimTracks() {
    while (_tracks.length > maxTracks.clamp(1, 10000)) {
      final id = _tracks.keys.first;
      _tracks.remove(id);
      _dirtyTracks.remove(id);
      _removedTracks.add(id);
    }
  }

  void _trimEvents() {
    while (_events.length > maxEvents.clamp(1, 10000)) {
      final id = _events.keys.first;
      final event = _events.remove(id)!;
      _adjustStats(event, -1);
      _dirtyEvents.remove(id);
      _removedEvents.add(id);
    }
  }

  void _adjustStats(ListeningEvent event, int direction,
      {bool markDirty = true}) {
    final row = _stats.putIfAbsent(
        event.trackId,
        () => {
              'audibleMs': 0,
              'plays': 0,
              'completions': 0,
              'earlySkips': 0,
              'replays': 0,
            });
    row['audibleMs'] = row['audibleMs']! + direction * event.audibleMs;
    row['plays'] = row['plays']! + direction;
    if (event.completed) row['completions'] = row['completions']! + direction;
    if (event.earlySkip) row['earlySkips'] = row['earlySkips']! + direction;
    if (event.replay) row['replays'] = row['replays']! + direction;
    if (row['plays']! <= 0) _stats.remove(event.trackId);
    if (markDirty) _dirtyStats.add(event.trackId);
  }

  static Map<String, dynamic> _map(Object? value) => value is Map
      ? {
          for (final e in value.entries)
            if (e.key is String) e.key as String: e.value
        }
      : <String, dynamic>{};
  static int _int(Object? value) => value is num ? value.toInt() : 0;
  static Iterable<String> _strings(Object? value) =>
      value is List ? value.whereType<String>() : const <String>[];

  static Future<Box> _open(String name) => Hive.openBox(name,
      compactionStrategy: (entries, deleted) =>
          deleted > 100 && deleted > entries);
}
