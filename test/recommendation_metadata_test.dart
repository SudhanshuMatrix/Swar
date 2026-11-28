import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/services/direct_catalog.dart';

void main() {
  test('optional catalog metadata survives JSON and local persistence', () {
    final track = Track.fromJson({
      'id': 'saavn:known',
      'title': 'A song',
      'genre': 'Jazz',
      'language': 'English',
      'year': '2020',
      'playCount': 42,
    });
    final restored = Track.fromMap(track.toMap());
    expect(restored.genre, 'Jazz');
    expect(restored.language, 'English');
    expect(restored.year, 2020);
    expect(restored.popularity, 42);
    expect(restored.recommendationGenerated, isFalse);
    final legacy = Track.fromMap({'id': 'old'});
    expect(legacy.genre, isEmpty);
    expect(legacy.language, isEmpty);
    expect(legacy.year, isNull);
    expect(legacy.popularity, isNull);
  });

  test('generated recommendation provenance survives local queue restore', () {
    const original = Track(
        id: 'yt:abcdefghijk',
        title: 'A song',
        artist: 'Artist',
        thumbnailUrl: 'https://example.test/private-selection.jpg',
        duration: Duration(minutes: 3),
        genre: 'Folk');
    final generated = original.asRecommendation();
    expect(original.artworkUrl, original.thumbnailUrl);
    expect(generated.artworkUrl, isEmpty);
    expect(generated.thumbnailUrl, original.thumbnailUrl);
    expect(generated.genre, 'Folk');
    expect(Track.fromMap(generated.toMap()).artworkUrl, isEmpty);
    // Remote metadata cannot assert local recommendation provenance.
    expect(
        Track.fromJson({'id': 'x', 'recommendationGenerated': true})
            .recommendationGenerated,
        isFalse);
  });

  test('direct search preserves only metadata actually supplied by provider',
      () async {
    final client = MockClient((request) async => http.Response(
        jsonEncode({
          'results':
              request.url.queryParameters['__call'] == 'search.getResults'
                  ? [
                      {
                        'id': 'metadata',
                        'title': 'Known',
                        'language': 'Hindi',
                        'year': '2024',
                        'play_count': '1234',
                        'more_info': {
                          'genre': 'Pop',
                          'encrypted_media_url': 'media'
                        }
                      },
                      {
                        'id': 'sparse',
                        'title': 'Sparse',
                        'more_info': {'encrypted_media_url': 'media'}
                      },
                    ]
                  : [],
        }),
        200));
    addTearDown(client.close);
    final result = await DirectCatalog(client).search('songs', 10,
        (saavnMedia: true, saavnDownloads: false, youtubeMusic: false));
    final known = result.results.songs.first;
    expect((known.genre, known.language, known.year, known.popularity),
        ('Pop', 'Hindi', 2024, 1234));
    final sparse = result.results.songs.last;
    expect((sparse.genre, sparse.language, sparse.year, sparse.popularity),
        ('', '', null, null));
  });
}
