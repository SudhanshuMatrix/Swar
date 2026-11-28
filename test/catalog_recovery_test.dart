import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sonivo/core/constants.dart';
import 'package:sonivo/services/api_service.dart';

const _query = 'krsna';
final _hosted = Uri.parse(ApiConfig.hostedBaseUrl);

ApiService _api(
  Future<http.Response> Function(http.Request) respond, {
  String baseUrl = ApiConfig.hostedBaseUrl,
}) {
  final client = MockClient(respond);
  addTearDown(client.close);
  return ApiService(baseUrl: baseUrl, client: client);
}

http.Response _json(Object value, [int status = 200]) => http.Response(
      jsonEncode(value),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

http.Response _providerResponse(http.Request request) {
  expectSync(request.headers, isNot(contains('authorization')));
  if (request.url.host == 'music.youtube.com') {
    expectSync((jsonDecode(request.body) as Map)['query'], _query);
    return _json({'contents': []});
  }
  expectSync(request.url.host, 'www.jiosaavn.com');
  expectSync(request.url.queryParameters['q'], _query);
  return _json({
    'results': [
      if (request.url.queryParameters['__call'] == 'search.getResults')
        {
          'id': 'boomsong',
          'title': 'Boom Shaka',
          'more_info': {
            'primary_artists': r'KR$NA',
            'encrypted_media_url': 'provider-media-reference',
            'rights': {'cacheable': true},
          },
        },
    ],
  });
}

http.Response _directSearchStatus() => _json({
      'success': true,
      'data': {
        'directSearch': {
          'version': 1,
          'saavnMedia': true,
          'saavnDownloads': false,
          'youtubeMusic': true,
        },
      },
    });

http.Response _partialProviderResponse(http.Request request) {
  if (request.url.host == 'music.youtube.com') {
    return http.Response('upstream error', 503);
  }
  final call = request.url.queryParameters['__call'];
  if (call == 'search.getArtistResults') {
    return _json({
      'results': [
        {'id': 'artist1', 'name': r'KR$NA'}
      ]
    });
  }
  if (call == 'search.getPlaylistResults') {
    return _json({
      'results': [
        {'id': 'mix1', 'title': 'Direct mix'}
      ]
    });
  }
  return _providerResponse(request);
}

void main() {
  test('native hosted search works before the startup status request',
      () async {
    final api = _api((request) async {
      expect(request.url.host, isNot(_hosted.host));
      return _providerResponse(request);
    });

    final song = (await api.searchAll(_query)).songs.single;

    expect(song.id, 'saavn:boomsong');
    expect(song.artist, r'KR$NA');
    expect(song.downloadable, isFalse);
  }, skip: kIsWeb);

  for (final partial in [false, true]) {
    test(
        'empty server recovery preserves successful direct categories '
        '(partial: $partial)', () async {
      var serverSearches = 0;
      final api = _api((request) async {
        if (request.url.host != _hosted.host) {
          return _partialProviderResponse(request);
        }
        if (request.url.path == '/v1/status') return _directSearchStatus();
        expect(request.url.path, '/v1/search');
        serverSearches++;
        return _json({
          'success': true,
          'data': {
            'songs': {'results': []},
            'artists': {'results': []},
            'playlists': {'results': []},
            'partial': partial,
          },
        });
      });

      await api.status();
      final result = await api.searchAll(_query);

      expect(serverSearches, 1);
      expect(result.songs.map((song) => song.id), ['saavn:boomsong']);
      expect(result.artists.map((artist) => artist.id), ['saavn:artist1']);
      expect(result.playlists.map((playlist) => playlist.id), ['saavn:mix1']);
    }, skip: kIsWeb);
  }

  test('partial server recovery augments direct categories without duplicates',
      () async {
    final api = _api((request) async {
      if (request.url.host != _hosted.host) {
        return _partialProviderResponse(request);
      }
      if (request.url.path == '/v1/status') return _directSearchStatus();
      expect(request.url.path, '/v1/search');
      return _json({
        'success': true,
        'data': {
          'songs': {
            'results': [
              {'id': 'saavn:boomsong', 'title': 'Boom Shaka'},
              {'id': 'saavn:server-song', 'title': 'Server song'},
            ],
          },
          'artists': {
            'results': [
              {'id': 'saavn:server-artist', 'name': 'Server artist'},
            ],
          },
          'playlists': {
            'results': [
              {'id': 'saavn:mix1', 'name': 'Direct mix'},
              {'id': 'saavn:server-mix', 'name': 'Server mix'},
            ],
          },
          'partial': true,
        },
      });
    });

    await api.status();
    final result = await api.searchAll(_query);

    expect(result.songs.map((song) => song.id),
        unorderedEquals(['saavn:boomsong', 'saavn:server-song']));
    expect(result.artists.map((artist) => artist.id),
        unorderedEquals(['saavn:artist1', 'saavn:server-artist']));
    expect(result.playlists.map((playlist) => playlist.id),
        unorderedEquals(['saavn:mix1', 'saavn:server-mix']));
  }, skip: kIsWeb);

  test(
    'native hosted search works after startup status cannot connect',
    () async {
      final offline = http.ClientException('Connection refused');
      final paths = <String>[];
      final api = _api((request) async {
        if (request.url.host == _hosted.host) {
          paths.add(request.url.path);
          throw offline;
        }
        return _providerResponse(request);
      });

      await expectLater(api.status(), throwsA(same(offline)));
      final song = (await api.searchAll(_query)).songs.single;

      expect(paths, ['/v1/status']);
      expect(song.id, 'saavn:boomsong');
      expect(song.artist, r'KR$NA');
      expect(song.downloadable, isFalse);
    },
    skip: kIsWeb,
  );

  testWidgets('a stalled server recovery preserves native catalog results', (
    tester,
  ) async {
    final stalled = Completer<http.Response>();
    var providerReached = false;
    final api = _api((request) async {
      if (request.url.host == _hosted.host) return stalled.future;
      providerReached = true;
      return _partialProviderResponse(request);
    });

    final search = api.searchAll(_query);
    await tester.pump();
    await tester.pump(const Duration(seconds: 15));

    expect(providerReached, isTrue);
    expect((await search).songs.single.id, 'saavn:boomsong');
    stalled.complete(http.Response('', 504));
  }, skip: kIsWeb);

  test('a gateway failure preserves partial native provider results', () async {
    var serverSearches = 0;
    final api = _api((request) async {
      if (request.url.host == _hosted.host) {
        serverSearches++;
        return http.Response('Bad Gateway', 502);
      }
      return _partialProviderResponse(request);
    });

    expect((await api.searchAll(_query)).songs.single.id, 'saavn:boomsong');
    expect(serverSearches, 1);
  }, skip: kIsWeb);

  test(
    'startup status can opt out of native hosted search',
    () async {
      final api = _api((request) async {
        expect(request.url.host, _hosted.host);
        if (request.url.path == '/v1/status') {
          return _json({'success': true, 'data': {}});
        }
        return http.Response('Bad Gateway', 502);
      });

      await api.status();
      await expectLater(
        api.searchAll(_query),
        throwsA(isA<ApiException>().having((e) => e.status, 'status', 502)),
      );
    },
  );

  test(
    'an unreachable custom server does not send queries to providers',
    () async {
      final offline = http.ClientException('Connection refused');
      final api = _api((request) async {
        expect(request.url.host, 'custom.example');
        throw offline;
      }, baseUrl: 'https://custom.example');

      await expectLater(api.searchAll(_query), throwsA(same(offline)));
    },
  );

  test('an empty partial recovery preserves the connection error', () async {
    final offline = http.ClientException('Connection refused');
    var providerReached = false;
    final api = _api((request) async {
      if (request.url.host == _hosted.host) throw offline;
      providerReached = true;
      if (request.url.queryParameters['__call'] == 'search.getArtistResults') {
        return _json({'results': []});
      }
      return http.Response('', 503);
    });

    await expectLater(api.searchAll(_query), throwsA(same(offline)));
    expect(providerReached, isTrue);
    expect(api.cachedSearchAll(_query), isNull);
  }, skip: kIsWeb);

  for (final (status, code) in [(503, 'maintenance'), (429, 'rate_limited')]) {
    test('search respects the server response for $code', () async {
      final api = _api((request) async {
        expect(request.url.host, _hosted.host);
        if (request.url.path == '/v1/status') {
          return _json({'success': true, 'data': {}});
        }
        return _json({
          'success': false,
          'error': {'code': code},
        }, status);
      });

      await api.status();
      await expectLater(
        api.searchAll(_query),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', code)),
      );
    });
  }
}
