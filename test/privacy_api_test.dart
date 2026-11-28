import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/services/api_service.dart';
import 'package:sonivo/services/download_service.dart';

Map<String, Object> _trackJson(String id) => {
      'id': 'saavn:$id',
      'title': id,
      'artist': 'Artist',
      'duration': 180,
      'playable': true,
    };

http.Response _json(Object value) => http.Response(jsonEncode(value), 200,
    headers: {'content-type': 'application/json'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('catalog retrieval stores metadata locally without uploading a profile',
      () async {
    final requests = <http.Request>[];
    final remembered = <String>{};
    final client = MockClient((request) async {
      requests.add(request);
      final path = Uri.decodeComponent(request.url.path);
      Object data;
      switch (path) {
        case '/v1/search':
          data = {
            'songs': {
              'results': [_trackJson('search')]
            },
            'artists': {'results': []},
            'playlists': {'results': []},
          };
        case '/search':
          return _json({
            'results': [_trackJson('legacy')]
          });
        case '/v1/artists/saavn:artist':
          data = {
            'id': 'saavn:artist',
            'name': 'Artist',
            'topSongs': [_trackJson('artist')]
          };
        case '/v1/artists/saavn:artist/songs':
          data = {
            'results': [_trackJson('discography')],
            'total': 1
          };
        case '/v1/playlists/saavn:playlist':
          data = {
            'id': 'saavn:playlist',
            'name': 'Playlist',
            'tracks': [_trackJson('playlist')]
          };
        case '/v1/search/deep':
          data = {
            'results': [_trackJson('deep')]
          };
        case '/track/saavn:stream':
          return _json({
            ..._trackJson('stream'),
            'audio_url': 'https://media.example/song.mp4'
          });
        default:
          fail('Unexpected outbound request: ${request.method} $path');
      }
      return _json({'success': true, 'data': data});
    });
    addTearDown(client.close);
    final api = ApiService(
      baseUrl: 'https://catalog.example',
      client: client,
      onCatalogTracks: (tracks) => remembered.addAll(tracks.map((t) => t.id)),
    );

    await api.searchAll('explicit search');
    await api.search('explicit legacy search');
    await api.artist('saavn:artist');
    await api.artistSongs('saavn:artist');
    await api.playlist('saavn:playlist');
    await api.deepSearch('explicit deep search');
    await api.resolveAudio('saavn:stream');

    expect(remembered, {
      'saavn:search',
      'saavn:legacy',
      'saavn:artist',
      'saavn:discography',
      'saavn:playlist',
      'saavn:deep',
      'saavn:stream',
    });
    expect(requests, hasLength(7));
    for (final request in requests) {
      expect(request.headers, isNot(contains('authorization')));
      expect(
          request.url.queryParameters.keys,
          isNot(anyElement(
              isIn(['session', 'skipped', 'exclude', 'profile', 'history']))));
      if (request.method == 'GET') {
        expect(request.body, isEmpty);
      } else {
        expect((jsonDecode(request.body) as Map).keys,
            unorderedEquals(['query', 'limit']));
      }
    }
  });

  test('a failing local metadata callback does not break catalog access',
      () async {
    final client = MockClient((_) async => _json({
          'results': [_trackJson('song')]
        }));
    addTearDown(client.close);
    final api = ApiService(
        baseUrl: 'https://catalog.example',
        client: client,
        onCatalogTracks: (_) => throw StateError('local storage full'));
    expect((await api.search('song')).single.id, 'saavn:song');
  });

  test('restoring, canceling and removing downloads never reports device state',
      () async {
    final dir = await Directory.systemTemp.createTemp('swar-private-downloads');
    Hive.init(dir.path);
    addTearDown(() async {
      await Hive.close();
      await dir.delete(recursive: true);
    });
    final box = await Hive.openBox('downloads');
    final track = Track.fromJson(_trackJson('missing'));
    await box.put(
        track.id,
        DownloadItem(
                track: track,
                status: DownloadStatus.completed,
                path: '${dir.path}/missing.audio',
                bytesDone: 100,
                bytesTotal: 100,
                sha256: 'local-file-hash')
            .toMap());
    final calls = <String>[];
    final client = MockClient((request) async {
      calls.add(request.url.path);
      fail('Download state must remain local');
    });
    addTearDown(client.close);
    final downloads = DownloadService(api: ApiService(client: client));
    addTearDown(downloads.dispose);

    await downloads.init();
    expect(downloads.statusOf(track.id), DownloadStatus.failed);
    await downloads.cancel(track.id);
    expect(downloads.statusOf(track.id), DownloadStatus.canceled);
    await downloads.remove(track.id);
    expect(downloads.item(track.id), isNull);
    expect(box.containsKey(track.id), isFalse);
    expect(calls, isEmpty);
  });
}
