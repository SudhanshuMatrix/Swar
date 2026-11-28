import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show SocketException, TlsException;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:hive_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;

import '../core/constants.dart';
import '../models/online_artist.dart';
import '../models/online_playlist.dart';
import '../models/track.dart';
import '../state/app_status.dart';
import 'catalog_search.dart';
import 'direct_catalog.dart';

class StreamResult {
  /// Empty when the server only knows the song's YouTube video.
  final String url;
  final Track track;

  /// [url] is the catalog's 30-second preview, not the full song.
  final bool isPreview;
  StreamResult({required this.url, required this.track, this.isPreview = false});
}

/// An error from the Swar backend with its stable [code]
/// (see server/docs/API.md) and a message safe to show to the user.
class ApiException implements Exception {
  final int status;
  final String code;
  final String message;
  const ApiException(this.status, this.code, this.message);

  @override
  String toString() => message;
}

class DeepSearchResult {
  final List<Track> tracks;
  final String notice;
  DeepSearchResult(this.tracks, this.notice);
}

class RadioStation {
  final String id;
  final String label;

  /// How the station was built, e.g. "provider_station_ranked" or
  /// "random_discovery". Shown so the app never over-claims.
  final String generation;
  final List<Track> tracks;
  RadioStation({required this.id, required this.label, required this.generation, required this.tracks});

  factory RadioStation.fromJson(Map<String, dynamic> j) => RadioStation(
        id: j['id'] as String,
        label: (j['label'] as String?) ?? 'Radio',
        generation: (j['generation'] as String?) ?? '',
        tracks: ((j['tracks'] as List?) ?? const []).cast<Map<String, dynamic>>().map(Track.fromJson).toList(),
      );
}

class DownloadEligibility {
  final bool eligible;
  final String reason;
  final String localId;

  /// The authorized source to download from, when eligible.
  final String? url;
  DownloadEligibility({required this.eligible, required this.reason, required this.localId, this.url});
}

/// Talks to the Swar Go backend (/server).
class ApiService {
  final String baseUrl;
  ApiService({String? baseUrl, http.Client? client})
      : baseUrl = baseUrl ?? ApiConfig.baseUrl,
        _http = client == null ? _sharedHttp : _StatusClient(client),
        _directCatalog = client == null ? _sharedCatalog : DirectCatalog(client),
        _searchOptions = client == null ? _sharedSearchOptions : {};

  static const _deviceBox = 'swar_device';

  /// One client for every request, so connections to the server are kept
  /// open and reused instead of paying a new TLS handshake each time.
  static final http.Client _sharedHttp = _StatusClient(http.Client());
  static final _sharedCatalog = DirectCatalog(http.Client());
  // Shared with AppStatus's startup request. A null entry means the server
  // answered but didn't advertise direct search (e.g. a custom catalog).
  static final _sharedSearchOptions = <String, DirectCatalogOptions?>{};
  final http.Client _http;
  final DirectCatalog _directCatalog;
  final Map<String, DirectCatalogOptions?> _searchOptions;
  static const _hostedRecovery = (
    saavnMedia: true,
    saavnDownloads: false,
    youtubeMusic: true,
  );
  static const _catalogRecoveryTimeout = Duration(seconds: 8);
  // Allow a cold start if the hosted server is the only source of results.
  static const _hostedCatalogTimeout = Duration(minutes: 1);
  static const _searchLimit = 30;
  late final _catalogSearch = CatalogSearch(_loadCatalog);
  DateTime? _retryDirectAt;
  String? _token;

  // ---- Device identity ----

  /// Returns a device token, registering this install on first use.
  /// No account or personal data: the server only knows a random device id.
  Future<String> deviceToken() async {
    if (_token != null) return _token!;
    final box = await Hive.openBox(_deviceBox);
    final saved = box.get('token') as String?;
    final savedFor = box.get('server') as String?;
    if (saved != null && savedFor == baseUrl) {
      return _token = saved;
    }
    final res = await _http.post(Uri.parse('$baseUrl/v1/auth/device'));
    final data = _data(res) as Map<String, dynamic>;
    _token = data['token'] as String;
    await box.put('token', _token);
    await box.put('server', baseUrl);
    return _token!;
  }

  Future<void> _forgetToken() async {
    _token = null;
    final box = await Hive.openBox(_deviceBox);
    await box.delete('token');
  }

  /// Sends an authenticated /v1 request, re-registering once if the server
  /// no longer knows the token (e.g. its secret changed).
  Future<dynamic> _authed(String method, String path, {Object? body}) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final token = await deviceToken();
      final req = http.Request(method, Uri.parse('$baseUrl$path'))..headers['Authorization'] = 'Bearer $token';
      if (body != null) {
        req.headers['Content-Type'] = 'application/json';
        req.body = jsonEncode(body);
      }
      final res = await http.Response.fromStream(await _http.send(req));
      if (res.statusCode == 401 && attempt == 0) {
        await _forgetToken();
        continue;
      }
      return _data(res);
    }
  }

  Future<dynamic> _public(String method, String path,
      {Object? body, Duration? timeout}) async {
    final abort = timeout == null ? null : Completer<void>();
    final req = http.AbortableRequest(method, Uri.parse('$baseUrl$path'),
        abortTrigger: abort?.future);
    if (body != null) {
      req.headers['Content-Type'] = 'application/json';
      req.body = jsonEncode(body);
    }
    final response = _http.send(req).then(http.Response.fromStream);
    if (timeout == null) return _data(await response);
    return _data(await response.timeout(timeout, onTimeout: () {
      abort!.complete();
      throw TimeoutException('Swar request timed out', timeout);
    }));
  }

  /// Unwraps the {success, data} envelope or throws [ApiException].
  dynamic _data(http.Response res) {
    Map<String, dynamic>? body;
    try {
      body = jsonDecode(res.body) as Map<String, dynamic>;
    } catch (_) {}
    if (res.statusCode >= 200 && res.statusCode < 300 && body != null && body['success'] == true) {
      return body['data'];
    }
    final err = body?['error'];
    final code = err is Map ? (err['code'] as String? ?? 'error') : (body?['code'] as String? ?? 'error');
    var msg = (body?['message'] as String?) ?? (err is String ? err : 'Request failed (${res.statusCode})');
    if (res.statusCode == 504 && (body == null || code == 'error')) {
      msg = 'The server timed out (504). Please try again in a moment.';
    }
    throw ApiException(res.statusCode, res.statusCode == 504 ? 'upstream_timeout' : code, msg);
  }

  /// Maintenance mode and the active popup (see [AppStatus]).
  Future<Map<String, dynamic>> status() async {
    final data = (await _public('GET', '/v1/status') as Map).cast<String, dynamic>();
    final search = data['directSearch'];
    if (search is Map && search['version'] == 1) {
      _searchOptions[baseUrl] = (
        saavnMedia: search['saavnMedia'] == true,
        saavnDownloads: search['saavnDownloads'] == true,
        youtubeMusic: search['youtubeMusic'] == true,
      );
    } else {
      _searchOptions[baseUrl] = null;
    }
    return data;
  }

  // ---- Catalog (legacy routes, unchanged contract) ----

  Future<List<Track>> search(String query, {int limit = 50}) async {
    final uri = Uri.parse('$baseUrl/search').replace(queryParameters: {
      'q': query,
      'limit': '$limit',
    });
    final res = await _http.get(uri);
    if (res.statusCode != 200) {
      throw _legacyError(res, 'Search failed');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final results = (data['results'] as List).cast<Map<String, dynamic>>();
    return results.map(Track.fromJson).toList();
  }

  ApiException _legacyError(http.Response res, String fallback) {
    if (res.statusCode == 504) {
      return const ApiException(504, 'upstream_timeout', 'The server timed out (504). Please try again in a moment.');
    }
    try {
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      return ApiException(res.statusCode, (body['code'] as String?) ?? 'error', (body['error'] as String?) ?? fallback);
    } catch (_) {
      return ApiException(res.statusCode, 'error', '$fallback (${res.statusCode})');
    }
  }

  static final _audioCache = LinkedHashMap<String, ({StreamResult result, DateTime expires})>();

  Future<StreamResult> resolveAudio(String trackId) async {
    final now = DateTime.now();
    final cached = _audioCache.remove(trackId);
    if (cached != null && now.isBefore(cached.expires)) {
      _audioCache[trackId] = cached;
      return cached.result;
    }
    final res = await _http.get(Uri.parse('$baseUrl/track/${Uri.encodeComponent(trackId)}'));
    if (res.statusCode != 200) {
      throw _legacyError(res, 'Could not resolve audio');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    var url = (data['audio_url'] as String?) ?? '';
    // Deep Search audio is relayed by the server and comes back as a path.
    if (url.startsWith('/')) url = '$baseUrl$url';
    final result = StreamResult(url: url, track: Track.fromJson(data), isPreview: data['preview'] == true);
    _audioCache[trackId] = (result: result, expires: now.add(const Duration(minutes: 30)));
    if (_audioCache.length > 100) _audioCache.remove(_audioCache.keys.first);
    return result;
  }

  /// Why the server's audio relay won't serve [url] (a Deep Search song),
  /// or null when it does. The player itself only reports "can't play".
  Future<ApiException?> relayProblem(String url) async {
    if (!url.contains('/v1/playback/')) return null;
    try {
      final res = await _http.get(Uri.parse(url), headers: {'Range': 'bytes=0-1'}).timeout(const Duration(seconds: 45));
      if (res.statusCode < 400) return null;
      _data(res);
    } on ApiException catch (e) {
      return e;
    } catch (_) {}
    return null;
  }

  Future<List<Track>> getRelated(String trackId) async {
    final res = await _http.get(Uri.parse('$baseUrl/related/${Uri.encodeComponent(trackId)}'));
    if (res.statusCode != 200) {
      throw _legacyError(res, 'Could not fetch related tracks');
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final results = (data['results'] as List).cast<Map<String, dynamic>>();
    return results.map(Track.fromJson).toList();
  }

  /// Ranked next songs for [seedId]. [session] is what played before it this
  /// session (newest first) and [skipped] what the listener skipped, so the
  /// server can follow the session's mood. Falls back to the simpler
  /// related list if the server is older.
  Future<List<Track>> recommendNext(String seedId,
      {List<String> session = const [],
      List<String> skipped = const [],
      List<String> exclude = const [],
      int limit = 10}) async {
    try {
      final data = await _authed('POST', '/v1/recommendations/next', body: {
        'seedTrackId': seedId,
        'session': session.take(50).toList(),
        'skipped': skipped.take(200).toList(),
        'exclude': exclude.take(500).toList(),
        'limit': limit,
      }) as Map<String, dynamic>;
      return ((data['results'] as List?) ?? const [])
          .whereType<Map<String, dynamic>>()
          .map((r) => Track.fromJson(r['track'] as Map<String, dynamic>))
          .toList();
    } on ApiException catch (e) {
      if (e.code == 'invalid_request' || e.status == 404) return getRelated(seedId);
      rethrow;
    }
  }

  /// Tells the server a song was played or skipped; it uses this to rank
  /// future recommendations. Best effort.
  Future<void> recordPlay(String trackId,
      {required DateTime startedAt, required Duration played, required bool skipped}) async {
    await _authed('POST', '/v1/library/history', body: {
      'events': [
        {
          'trackId': trackId,
          'playedAt': startedAt.millisecondsSinceEpoch,
          'msPlayed': played.inMilliseconds,
          'skipped': skipped,
        }
      ],
    });
  }

  // ---- Playlists from the catalog ----

  Future<List<OnlinePlaylist>> searchPlaylists(String query, {int limit = 10}) async {
    final q = Uri(queryParameters: {'q': query, 'type': 'playlists', 'limit': '$limit'}).query;
    final data = await _public('GET', '/v1/search?$q') as Map<String, dynamic>;
    final page = data['playlists'] as Map<String, dynamic>?;
    return ((page?['results'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(OnlinePlaylist.fromJson)
        .toList();
  }

  Future<List<OnlineArtist>> searchArtists(String query, {int limit = 10}) async {
    final q = Uri(queryParameters: {'q': query, 'type': 'artists', 'limit': '$limit'}).query;
    final data = await _public('GET', '/v1/search?$q') as Map<String, dynamic>;
    final page = data['artists'] as Map<String, dynamic>?;
    return rankArtists(((page?['results'] as List?) ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(OnlineArtist.fromJson)
        .toList());
  }

  ({List<Track> songs, List<OnlineArtist> artists}) cachedSuggestions(String query) =>
      _catalogSearch.suggestions(query, _searchLimit);

  CatalogResults? cachedSearchAll(String query, {int limit = _searchLimit}) =>
      _catalogSearch.cached(query, limit);

  Future<CatalogResults> searchAll(String query, {int limit = _searchLimit}) {
    return _catalogSearch.search(query, limit);
  }

  Future<({CatalogResults results, bool partial})> _loadCatalog(
    String query,
    int limit,
  ) async {
    if (query.isEmpty || query.runes.length > 200 ||
        query.runes.any((rune) => rune < 0x20 || rune == 0x7f) ||
        limit < 1 || limit > 100) {
      return _serverCatalog(query, limit);
    }

    // The hosted catalog can be searched on the device before startup status
    // arrives. A cold or unreachable Swar server must not gate native search.
    final options = _recoveryOptions;
    if (options == null) return _serverFirstCatalog(query, limit);

    final direct = await _searchDirect(query, limit, options);
    if (!direct.partial) return (results: direct.results, partial: false);

    final hasResults = _hasCatalogResults(direct.results);
    try {
      final server = await _serverCatalog(query, limit,
          timeout: hasResults ? _catalogRecoveryTimeout : null);
      return (
        results: _mergeCatalogResults(server.results, direct.results, limit),
        partial: server.partial || !_hasCatalogResults(server.results),
      );
    } on Exception catch (error) {
      if (!hasResults ||
          AppStatus.instance.maintenance ||
          !_catalogUnavailable(error)) {
        rethrow;
      }
      return (results: direct.results, partial: true);
    }
  }

  Future<({CatalogResults results, bool partial})> _serverFirstCatalog(
    String query,
    int limit,
  ) async {
    // Search can start before the startup status request has succeeded.
    final timeout = _recoveryOptions == null ? null : _catalogRecoveryTimeout;
    try {
      return await _serverCatalog(query, limit, timeout: timeout);
    } on Exception catch (error) {
      // Status may have arrived while the search request was pending.
      final options = _recoveryOptions;
      if (options == null || !_catalogUnavailable(error)) rethrow;
      final direct = await _searchDirect(query, limit, options);
      if (AppStatus.instance.maintenance ||
          (direct.partial && !_hasCatalogResults(direct.results))) {
        rethrow;
      }
      // Cache briefly so future searches can retry Swar.
      return (results: direct.results, partial: true);
    }
  }

  static bool _hasCatalogResults(CatalogResults results) =>
      results.songs.isNotEmpty ||
      results.artists.isNotEmpty ||
      results.playlists.isNotEmpty;

  // Providers can succeed on the device and fail on the server, or vice versa.
  // Keep both sets, preferring the server's metadata for shared identities.
  static CatalogResults _mergeCatalogResults(
    CatalogResults server,
    CatalogResults direct,
    int limit,
  ) {
    List<T> merge<T>(List<T> first, List<T> second, String Function(T) id) {
      final seen = <String>{};
      return [...first, ...second]
          .where((item) => seen.add(id(item)))
          .take(limit)
          .toList();
    }

    return (
      songs: merge(server.songs, direct.songs, (song) => song.id),
      artists: rankArtists(
          merge(server.artists, direct.artists, (artist) => artist.id)),
      playlists:
          merge(server.playlists, direct.playlists, (playlist) => playlist.id),
    );
  }

  bool get _canSearchDirect {
    final retryAt = _retryDirectAt;
    return !kIsWeb &&
        !AppStatus.instance.maintenance &&
        (retryAt == null || !DateTime.now().isBefore(retryAt));
  }

  DirectCatalogOptions? get _recoveryOptions {
    if (!_canSearchDirect) return null;
    if (_searchOptions.containsKey(baseUrl)) return _searchOptions[baseUrl];
    return baseUrl == ApiConfig.hostedBaseUrl ? _hostedRecovery : null;
  }

  static bool _catalogUnavailable(Exception error) =>
      error is http.ClientException ||
      error is SocketException ||
      error is TlsException ||
      error is TimeoutException ||
      (error is ApiException &&
          error.status >= 500 &&
          error.status < 600 &&
          error.code != 'maintenance' &&
          error.code != 'rate_limited');

  Future<({CatalogResults results, bool partial, bool failed})> _searchDirect(
    String query,
    int limit,
    DirectCatalogOptions options,
  ) async {
    final direct = await _directCatalog.search(query, limit, options);
    if (direct.failed) {
      _retryDirectAt = DateTime.now().add(const Duration(seconds: 30));
    }
    return direct;
  }

  Future<({CatalogResults results, bool partial})> _serverCatalog(
    String query,
    int limit, {
    Duration? timeout,
  }) async {
    final q = Uri(queryParameters: {'q': query, 'type': 'all', 'limit': '$limit'}).query;
    final data = await _public('GET', '/v1/search?$q',
        timeout: timeout ??
            (baseUrl == ApiConfig.hostedBaseUrl ? _hostedCatalogTimeout : null))
        as Map<String, dynamic>;
    Iterable<Map<String, dynamic>> results(String key) =>
        (((data[key] as Map<String, dynamic>?)?['results'] as List?) ?? const [])
            .whereType<Map<String, dynamic>>();
    return (
      results: (
        songs: results('songs').map(Track.fromJson).where((t) => t.playable).toList(),
        artists: rankArtists(results('artists').map(OnlineArtist.fromJson).toList()),
        playlists: results('playlists').map(OnlinePlaylist.fromJson).toList(),
      ),
      partial: data['partial'] == true,
    );
  }

  /// The artist's profile with their top songs.
  Future<OnlineArtist> artist(String id) async {
    final data = await _public('GET', '/v1/artists/${Uri.encodeComponent(id)}');
    return OnlineArtist.fromJson(data as Map<String, dynamic>);
  }

  /// One page of an artist's songs, most popular first, with the total the
  /// catalog reports for the artist.
  Future<({List<Track> tracks, int total})> artistSongs(String id, {int page = 0, int songCount = 50}) async {
    final data = await _public('GET', '/v1/artists/${Uri.encodeComponent(id)}/songs?page=$page&songCount=$songCount')
        as Map<String, dynamic>;
    final tracks =
        ((data['results'] as List?) ?? const []).whereType<Map<String, dynamic>>().map(Track.fromJson).toList();
    return (tracks: tracks, total: (data['total'] as num?)?.toInt() ?? 0);
  }

  Future<OnlinePlaylist> playlist(String id, {int limit = 100}) async {
    final data = await _public('GET', '/v1/playlists/${Uri.encodeComponent(id)}?limit=$limit');
    return OnlinePlaylist.fromJson(data as Map<String, dynamic>);
  }

  // ---- Deep Search ----

  /// Runs only when the user asks for it: the server starts yt-dlp for
  /// each call, so it is rate limited more strictly than normal search.
  ///
  /// With [youtube] false the server only searches the music catalogs
  /// (this device searched YouTube itself). Servers older than that option
  /// reject it; then the full search runs instead.
  Future<DeepSearchResult> deepSearch(String query, {int limit = 10, bool youtube = true}) async {
    Map<String, dynamic> data;
    try {
      data = await _public('POST', '/v1/search/deep', body: {
        'query': query,
        'limit': limit,
        if (!youtube) 'youtube': false,
      }) as Map<String, dynamic>;
    } on ApiException catch (e) {
      if (youtube || e.status != 400) rethrow;
      data = await _public('POST', '/v1/search/deep', body: {'query': query, 'limit': limit}) as Map<String, dynamic>;
    }
    final results = ((data['results'] as List?) ?? const []).cast<Map<String, dynamic>>();
    return DeepSearchResult(results.map(Track.fromJson).toList(), (data['notice'] as String?) ?? '');
  }

  // ---- Playback ----

  /// Warms the server's cache for the next one or two tracks.
  Future<void> prefetch(List<String> trackIds, {bool dataSaver = false}) async {
    if (trackIds.isEmpty) return;
    await _public('POST', '/v1/playback/prefetch',
        body: {'trackIds': trackIds.take(2).toList(), 'dataSaver': dataSaver});
  }

  // ---- Radio ----

  Future<RadioStation> startRadio(String kind, String seed, {int count = 15}) async {
    final data = await _authed('POST', '/v1/radio', body: {'kind': kind, 'seed': seed, 'count': count});
    return RadioStation.fromJson(data as Map<String, dynamic>);
  }

  Future<List<Track>> radioNext(String stationId, {int count = 10}) async {
    final data = await _authed('POST', '/v1/radio/$stationId/next', body: {'count': count});
    return RadioStation.fromJson(data as Map<String, dynamic>).tracks;
  }

  // ---- Downloads ----

  static int _extractBitrate(Map s) {
    final b = s['bitrateKbps'] ?? s['bitrate'];
    if (b is num) return b.toInt();
    final q = s['quality'];
    if (q is String) {
      final m = RegExp(r'(\d+)').firstMatch(q);
      if (m != null) return int.tryParse(m.group(1)!) ?? 0;
    }
    return 0;
  }

  /// Ensures top audio quality (e.g. 320kbps for Saavn songs) when downloading.
  static String ensureTopAudioQuality(String url) {
    if (url.contains('saavncdn.com')) {
      return url.replaceAll(RegExp(r'_(12|48|96|160)\.(mp4|m4a)'), '_320.\$2');
    }
    return url;
  }

  Future<DownloadEligibility> downloadEligibility(String trackId) async {
    final data =
        await _public('GET', '/v1/downloads/eligibility/${Uri.encodeComponent(trackId)}') as Map<String, dynamic>;
    String? url;
    final d = data['descriptor'];
    if (d is Map && d['sources'] is List) {
      final audio = (d['sources'] as List).whereType<Map>().where((s) => s['kind'] == 'audio').toList();
      // Highest quality the source offers for the offline copy.
      audio.sort((a, b) => _extractBitrate(b).compareTo(_extractBitrate(a)));
      if (audio.isNotEmpty) url = audio.first['url'] as String?;
    }
    if (url != null) {
      url = ensureTopAudioQuality(url);
    }
    return DownloadEligibility(
      eligible: data['eligible'] == true && url != null,
      reason: (data['reason'] as String?) ?? '',
      localId: (data['localId'] as String?) ?? trackId,
      url: url,
    );
  }

  /// Reports download status so the server-side record stays in step.
  Future<void> reportDownload(String trackId, String status,
      {int bytesTotal = 0, int bytesDone = 0, String sha256 = '', String error = ''}) async {
    await _authed('PUT', '/v1/downloads/${Uri.encodeComponent(trackId)}', body: {
      'status': status,
      'bytesTotal': bytesTotal,
      'bytesDone': bytesDone,
      'sha256': sha256,
      'error': error,
    });
  }

  Future<void> removeDownloadRecord(String trackId) async {
    await _authed('DELETE', '/v1/downloads/${Uri.encodeComponent(trackId)}');
  }

  // ---- Swar Jam ----

  Future<Map<String, dynamic>> createJam(String displayName,
      {bool allowParticipantAdd = true, bool allowVoting = false}) async {
    return await _authed('POST', '/v1/jams', body: {
      'displayName': displayName,
      'settings': {'allowParticipantAdd': allowParticipantAdd, 'allowVoting': allowVoting},
    }) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> joinJam(String code, String displayName) async {
    return await _authed('POST', '/v1/jams/join', body: {'code': code, 'displayName': displayName})
        as Map<String, dynamic>;
  }

  Future<void> leaveJam(String jamId) => _authed('POST', '/v1/jams/$jamId/leave');

  Future<void> endJam(String jamId) => _authed('POST', '/v1/jams/$jamId/end');

  Future<void> removeJamParticipant(String jamId, String participantId) =>
      _authed('DELETE', '/v1/jams/$jamId/participants/$participantId');

  /// WebSocket address for a Jam. The token goes in the query because
  /// WebSocket clients cannot always set headers; the server never logs it.
  Future<Uri> jamSocketUri(String jamId) async {
    final token = await deviceToken();
    final base = Uri.parse(baseUrl);
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '/v1/jams/$jamId/ws',
      queryParameters: {'access_token': token},
    );
  }
}

/// Passes the maintenance and popup headers of every response to
/// [AppStatus], so any request (a search, a song) notices a change.
class _StatusClient extends http.BaseClient {
  final http.Client _inner;
  _StatusClient(this._inner);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final res = await _inner.send(request);
    AppStatus.instance.observe(res.headers['x-swar-maintenance'], res.headers['x-swar-popup']);
    return res;
  }
}
