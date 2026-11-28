import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/services/api_service.dart';
import 'package:sonivo/services/catalog_search.dart';
import 'package:sonivo/state/library_provider.dart';
import 'package:sonivo/widgets/jam_picker.dart';

Track _track(String title, {bool playable = true}) => Track(
      id: 'saavn:$title',
      title: title,
      artist: 'Artist',
      thumbnailUrl: '',
      duration: const Duration(minutes: 3),
      playable: playable,
    );

CatalogResults _results(List<Track> songs) => (
      songs: songs,
      artists: [],
      playlists: [],
    );

class _SearchApi extends ApiService {
  final queries = <String>[];
  final responses = <Completer<CatalogResults>>[];

  @override
  Future<CatalogResults> searchAll(String query, {int limit = 30}) {
    queries.add(query);
    final response = Completer<CatalogResults>();
    responses.add(response);
    return response.future;
  }

  @override
  Future<List<Track>> search(String query, {int limit = 50}) =>
      throw StateError('The Jam picker must use the shared catalog search');
}

Future<void> _openPicker(WidgetTester tester, _SearchApi api) async {
  final library = LibraryProvider()..liked = [_track('Library song')];
  addTearDown(library.dispose);
  await tester.pumpWidget(MultiProvider(
    providers: [
      Provider<ApiService>.value(value: api),
      ChangeNotifierProvider<LibraryProvider>.value(value: library),
    ],
    child: MaterialApp(
      home: Scaffold(
        body: Builder(builder: (context) {
          return TextButton(
            onPressed: () => showJamSongPicker(context),
            child: const Text('Open picker'),
          );
        }),
      ),
    ),
  ));
  await tester.tap(find.text('Open picker'));
  await tester.pumpAndSettle();
}

Future<void> _submit(WidgetTester tester, String query) async {
  await tester.enterText(find.byType(TextField), query);
  await tester.testTextInput.receiveAction(TextInputAction.search);
  await tester.pump();
}

void main() {
  testWidgets('Jam uses shared catalog search and keeps playable songs',
      (tester) async {
    final api = _SearchApi();
    await _openPicker(tester, api);
    await _submit(tester, '  new song  ');

    expect(api.queries, ['new song']);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    api.responses.single.complete(_results([
      _track('New song'),
      _track('Unavailable song', playable: false),
    ]));
    await tester.pump();

    expect(find.text('New song'), findsOneWidget);
    expect(find.text('Unavailable song'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });

  for (final fail in [false, true]) {
    testWidgets(
        'an older ${fail ? 'error' : 'response'} keeps the new search loading',
        (tester) async {
      final api = _SearchApi();
      await _openPicker(tester, api);
      await _submit(tester, 'old');
      await _submit(tester, 'new');

      if (fail) {
        api.responses.first.completeError(
            const ApiException(400, 'invalid_request', 'Old error'));
      } else {
        api.responses.first.complete(_results([_track('Old song')]));
      }
      await tester.pump();

      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('Old song'), findsNothing);
      expect(find.textContaining('Old error'), findsNothing);
      api.responses.last.complete(_results([_track('New song')]));
      await tester.pump();
      expect(find.text('New song'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });
  }

  testWidgets('a late older response cannot replace new results',
      (tester) async {
    final api = _SearchApi();
    await _openPicker(tester, api);
    await _submit(tester, 'old');
    await _submit(tester, 'new');
    api.responses.last.complete(_results([_track('New song')]));
    await tester.pump();
    api.responses.first.complete(_results([_track('Old song')]));
    await tester.pump();

    expect(find.text('New song'), findsOneWidget);
    expect(find.text('Old song'), findsNothing);
  });

  testWidgets('clearing a pending search restores library suggestions',
      (tester) async {
    final api = _SearchApi();
    await _openPicker(tester, api);
    await _submit(tester, 'old');
    await tester.enterText(find.byType(TextField), '');
    await tester.pump();

    expect(find.text('Library song'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    api.responses.single.complete(_results([_track('Old song')]));
    await tester.pump();
    expect(find.text('Library song'), findsOneWidget);
    expect(find.text('Old song'), findsNothing);
    expect(api.queries, ['old']);
  });
}
