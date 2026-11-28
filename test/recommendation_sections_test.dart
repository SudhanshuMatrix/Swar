import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/recommendations/recommendation_repository.dart';
import 'package:sonivo/recommendations/recommendation_service.dart';
import 'package:sonivo/services/api_service.dart';
import 'package:sonivo/services/download_service.dart';
import 'package:sonivo/state/library_provider.dart';
import 'package:sonivo/state/player_provider.dart';
import 'package:sonivo/widgets/recommendation_sections.dart';
import 'package:sonivo/widgets/ui.dart';

class _Library extends LibraryProvider {
  @override
  bool isLiked(String trackId) => false;
}

class _Player extends ChangeNotifier implements PlayerProvider {
  List<Track> selected = [];
  bool offlineSelected = false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
  @override
  Future<void> playQueue(List<Track> tracks, int startIndex,
      {bool keepRadio = false, bool offlineOnly = false}) async {
    selected = tracks;
    offlineSelected = offlineOnly;
  }
}

class _Downloads extends DownloadService {
  _Downloads() : super(api: ApiService());
  final List<DownloadItem> records = [];
  @override
  List<DownloadItem> get items => records;
  @override
  String? localFileFor(String trackId) => records.any((item) =>
          item.track.id == trackId && item.status == DownloadStatus.completed)
      ? '/local-only.audio'
      : null;
  void complete(Track track) {
    records.add(DownloadItem(track: track, status: DownloadStatus.completed));
    notifyListeners();
  }

  void clear() {
    records.clear();
    notifyListeners();
  }
}

Widget _home(RecommendationService service, _Library library, _Player player,
        {_Downloads? downloads}) =>
    MultiProvider(
      providers: [
        ChangeNotifierProvider<RecommendationService>.value(value: service),
        ChangeNotifierProvider<LibraryProvider>.value(value: library),
        ChangeNotifierProvider<PlayerProvider>.value(value: player),
        if (downloads != null)
          ChangeNotifierProvider<DownloadService>.value(value: downloads),
      ],
      child: const MaterialApp(
          home: Scaffold(
        body: SingleChildScrollView(child: RecommendationSections()),
      )),
    );

void main() {
  testWidgets(
      'cold start explains local catalog and offline playback accurately',
      (tester) async {
    final service = RecommendationService(
        repository: RecommendationRepository.memory(), useIsolate: false);
    final library = _Library();
    addTearDown(service.dispose);
    addTearDown(library.dispose);
    await service.init();
    await tester.pumpWidget(_home(service, library, _Player()));
    await tester.pumpAndSettle();
    expect(find.textContaining('Search or browse songs'), findsOneWidget);
    expect(find.textContaining('unless downloaded'), findsOneWidget);
    await tester.tap(find.text('Downloaded only'));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('No downloaded recommendations'), findsOneWidget);
  });

  testWidgets(
      'recommendations display without remote artwork and play the local queue',
      (tester) async {
    final service = RecommendationService(
        repository: RecommendationRepository.memory(), useIsolate: false);
    final library = _Library();
    final player = _Player();
    addTearDown(service.dispose);
    addTearDown(library.dispose);
    await service.init();
    await service.ingestTracks([
      for (var i = 0; i < 5; i++)
        Track(
          id: 'saavn:$i',
          title: 'Song $i',
          artist: 'Artist $i',
          thumbnailUrl: 'https://artwork.example.test/$i.jpg',
          duration: const Duration(minutes: 3),
        ),
    ]);
    await tester.pumpWidget(_home(service, library, player));
    await tester.pumpAndSettle();
    expect(find.text('Made for You'), findsOneWidget);
    expect(find.byType(CachedNetworkImage), findsNothing);
    final play = find
        .byWidgetPredicate(
            (widget) => widget is InkWell && widget.child is Artwork)
        .first;
    await tester.tap(play);
    expect(player.selected, isNotEmpty);
    expect(player.selected.every((track) => track.recommendationGenerated),
        isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'download completion and removal update offline picks and playback scope',
      (tester) async {
    final service = RecommendationService(
        repository: RecommendationRepository.memory(), useIsolate: false);
    final library = _Library();
    final player = _Player();
    final downloads = _Downloads();
    addTearDown(service.dispose);
    addTearDown(library.dispose);
    addTearDown(downloads.dispose);
    service.downloadedIdsProvider =
        () => downloads.items.map((item) => item.track.id).toSet();
    const track = Track(
        id: 'saavn:offline',
        title: 'Offline song',
        artist: 'Artist',
        thumbnailUrl: '',
        duration: Duration(minutes: 3));
    await service.init();
    await service.ingestTracks([track]);
    await tester
        .pumpWidget(_home(service, library, player, downloads: downloads));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Downloaded only'));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('No downloaded recommendations'), findsOneWidget);
    downloads.complete(track);
    await tester.pumpAndSettle();
    expect(find.text('Made for You'), findsOneWidget);
    await tester.tap(find
        .byWidgetPredicate(
            (widget) => widget is InkWell && widget.child is Artwork)
        .first);
    expect(player.offlineSelected, isTrue);
    downloads.clear();
    await tester.pumpAndSettle();
    expect(
        find.textContaining('No downloaded recommendations'), findsOneWidget);
  });
}
