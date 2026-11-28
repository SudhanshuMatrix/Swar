import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:http/testing.dart';
import 'package:just_audio/just_audio.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/recommendations/listening_event_collector.dart';
import 'package:sonivo/recommendations/recommendation_models.dart';
import 'package:sonivo/recommendations/recommendation_service.dart';
import 'package:sonivo/services/api_service.dart';
import 'package:sonivo/services/audio_handler.dart';
import 'package:sonivo/services/download_service.dart';
import 'package:sonivo/services/jam_service.dart';
import 'package:sonivo/services/library_service.dart';
import 'package:sonivo/state/player_provider.dart';

Track _track(String id, {String thumbnailUrl = ''}) => Track(
    id: 'saavn:$id',
    title: id,
    artist: 'Artist',
    thumbnailUrl: thumbnailUrl,
    duration: const Duration(seconds: 100));

class _Player extends Fake implements AudioPlayer {
  final positions = StreamController<Duration>.broadcast(sync: true);
  final durations = StreamController<Duration?>.broadcast(sync: true);
  Duration currentPosition = Duration.zero;
  @override
  Stream<Duration> get positionStream => positions.stream;
  @override
  Stream<Duration?> get durationStream => durations.stream;
  @override
  Duration get position => currentPosition;
  void positionAt(Duration value) {
    currentPosition = value;
    positions.add(value);
  }

  @override
  Future<void> seek(Duration? position, {int? index}) async =>
      positionAt(position ?? Duration.zero);
  Future<void> close() async {
    await positions.close();
    await durations.close();
  }
}

class _Audio extends Fake implements SonivoAudioHandler {
  final _base = BaseAudioHandler();
  @override
  final _Player player = _Player();
  final loaded = <String>[];
  final mediaItems = <MediaItem>[];
  Completer<void>? seekGate;
  int playCalls = 0;
  @override
  Future<void> Function()? onSkipToNext;
  @override
  Future<void> Function()? onSkipToPrevious;
  @override
  get playbackState => _base.playbackState;
  void emit(
      {bool playing = true,
      AudioProcessingState processing = AudioProcessingState.ready}) {
    _base.playbackState.add(PlaybackState(
        playing: playing,
        processingState: processing,
        updatePosition: player.position));
  }

  @override
  Future<void> loadUrl(String url, MediaItem item,
      {Duration? startAt, Map<String, String>? headers}) async {
    loaded.add(item.id);
    mediaItems.add(item);
    player.positionAt(startAt ?? Duration.zero);
    player.durations.add(item.duration);
    emit(playing: false);
  }

  @override
  Future<void> play() async {
    playCalls++;
    emit();
  }

  @override
  Future<void> pause() async => emit(playing: false);
  @override
  Future<void> seek(Duration position) async {
    await seekGate?.future;
    await player.seek(position);
  }

  @override
  Future<void> stop() async =>
      emit(playing: false, processing: AudioProcessingState.idle);
}

class _Api extends ApiService {
  _Api() : this._(<String>[]);
  _Api._(List<String> requests)
      : unexpectedRequests = requests,
        super(
            baseUrl: 'https://forbidden.example',
            client: MockClient((request) async {
              requests.add('${request.method} ${request.url.path}');
              throw StateError('The player must not send behavioral requests');
            })) {
    addTearDown(() => expect(unexpectedRequests, isEmpty));
  }

  final List<String> unexpectedRequests;
  final resolved = <String>[];
  @override
  Future<StreamResult> resolveAudio(String trackId) async {
    resolved.add(trackId);
    return StreamResult(
        url: 'https://media.example/audio',
        track: _track(trackId.substring(6)));
  }
}

class _Recommendations extends Fake implements RecommendationService {
  final events = <String, ListeningEvent>{};
  final calls = <Set<String>>[];
  final offlineRequests = <bool>[];
  final seeds = <Track?>[];
  Future<List<Track>> Function()? next;
  Map<String, dynamic>? savedSession;
  Map<String, dynamic>? restored;
  @override
  Map<String, dynamic>? get restoredSession => restored;
  @override
  Future<void> checkpointSession(Map<String, dynamic> value) async {
    savedSession = value;
  }

  @override
  Future<void> recordListening(ListeningEvent event) async {
    events[event.id] = event;
  }

  @override
  Future<List<Track>> recommend(
      {Track? seed,
      Set<String> excludeIds = const {},
      int limit = 15,
      RecommendationMode mode = RecommendationMode.personalized,
      bool offlineOnly = false}) {
    calls.add(Set.of(excludeIds));
    offlineRequests.add(offlineOnly);
    seeds.add(seed);
    return next?.call() ?? Future.value([]);
  }
}

class _Downloads extends Fake implements DownloadService {
  _Downloads(this.localIds);
  final Set<String> localIds;
  @override
  String? localFileFor(String trackId) =>
      localIds.contains(trackId) ? '/local/$trackId.audio' : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('swar-private-player');
    await LibraryService.instance.init(path: dir.path);
  });
  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  test(
      'autoplay ranks locally and does not resolve candidates before selection',
      () async {
    final api = _Api();
    final audio = _Audio();
    final recommendations = _Recommendations()
      ..next = () async => [_track('candidate')];
    final player = PlayerProvider(
        api: api, audioHandler: audio, recommendations: recommendations);
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });

    await player.playSingle(_track('seed'));
    await Future<void>.delayed(Duration.zero);
    expect(player.queue.map((t) => t.id), ['saavn:seed', 'saavn:candidate']);
    expect(player.queue.last.recommendationGenerated, isTrue);
    expect(recommendations.calls.single, contains('saavn:seed'));
    player.prewarmTrack(player.queue.last);
    await Future<void>.delayed(Duration.zero);
    expect(api.resolved, ['saavn:seed']);
    expect(audio.loaded, ['saavn:seed']);
    await player.next();
    expect(api.resolved, ['saavn:seed', 'saavn:candidate']);
  });

  test('an in-flight local recommendation cannot append to a replaced queue',
      () async {
    final api = _Api();
    final audio = _Audio();
    final response = Completer<List<Track>>();
    final recommendations = _Recommendations()..next = () => response.future;
    final player = PlayerProvider(
        api: api, audioHandler: audio, recommendations: recommendations);
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });

    await player.playSingle(_track('old'));
    await player.playSingle(_track('new'));
    response.complete([_track('old recommendation')]);
    await Future<void>.delayed(Duration.zero);
    expect(player.queue.map((t) => t.id), ['saavn:new']);
  });

  test('joining a Jam discards local autoplay results', () async {
    final api = _Api();
    final audio = _Audio();
    final response = Completer<List<Track>>();
    final recommendations = _Recommendations()..next = () => response.future;
    final player = PlayerProvider(
        api: api, audioHandler: audio, recommendations: recommendations);
    final jam = JamController(api: api);
    addTearDown(jam.dispose);
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });

    await player.playSingle(_track('seed'));
    player.jam = jam..jamId = 'explicit-friends-jam';
    response.complete([_track('private candidate')]);
    await Future<void>.delayed(Duration.zero);
    expect(player.queue.map((t) => t.id), ['saavn:seed']);
  });

  test('audible checkpoints stay local and exclude pauses, buffering and seeks',
      () async {
    var now = DateTime(2026);
    final api = _Api();
    final audio = _Audio();
    final recommendations = _Recommendations();
    final player = PlayerProvider(
        api: api,
        audioHandler: audio,
        recommendations: recommendations,
        listeningCollector: ListeningEventCollector(clock: () => now));
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });
    await player.playSingle(_track('seed'));
    await Future<void>.delayed(Duration.zero);
    void tick(int position) {
      now = now.add(const Duration(seconds: 1));
      audio.player.positionAt(Duration(seconds: position));
    }

    tick(1);
    tick(2);
    tick(3);
    await player.flushListening();
    expect(recommendations.events.values.single.audibleMs, 3000);
    await audio.pause();
    await Future<void>.delayed(Duration.zero);
    now = now.add(const Duration(minutes: 1));
    await player.seek(const Duration(seconds: 70));
    await audio.play();
    await Future<void>.delayed(Duration.zero);
    tick(71);
    tick(72);
    audio.emit(processing: AudioProcessingState.buffering);
    await Future<void>.delayed(Duration.zero);
    tick(73);
    tick(74);
    audio.emit();
    await Future<void>.delayed(Duration.zero);
    tick(75);
    tick(76);
    player.markStopped();
    await Future<void>.delayed(Duration.zero);
    expect(recommendations.events, hasLength(1),
        reason: 'checkpoints replace one event');
    expect(recommendations.events.values.single.audibleMs, 7000);
    expect(recommendations.events.values.single.completed, isFalse);
    expect(recommendations.savedSession?['trackId'], isNull);
    expect(api.resolved, ['saavn:seed']);
  });

  test('completion and repeat create one local event per playback attempt',
      () async {
    var now = DateTime(2026);
    final api = _Api();
    final audio = _Audio();
    final recommendations = _Recommendations();
    final player = PlayerProvider(
        api: api,
        audioHandler: audio,
        recommendations: recommendations,
        listeningCollector: ListeningEventCollector(clock: () => now));
    addTearDown(audio.player.close);
    player.cycleRepeat();
    player.cycleRepeat();
    await player.playSingle(_track('repeat'));
    await Future<void>.delayed(Duration.zero);
    for (var second = 1; second <= 85; second++) {
      now = now.add(const Duration(seconds: 1));
      audio.player.positionAt(Duration(seconds: second));
    }
    audio.emit(processing: AudioProcessingState.completed);
    await Future<void>.delayed(Duration.zero);
    expect(recommendations.events.values.single.completed, isTrue);
    for (var second = 1; second <= 3; second++) {
      now = now.add(const Duration(seconds: 1));
      audio.player.positionAt(Duration(seconds: second));
    }
    player.markStopped();
    await Future<void>.delayed(Duration.zero);
    expect(recommendations.events, hasLength(2));
    expect(recommendations.events.values.last.replay, isTrue);
    expect(recommendations.events.values.last.audibleMs, 3000);
    player.dispose();
    expect(audio.player.positions.hasListener, isFalse);
    expect(audio.player.durations.hasListener, isFalse);
  });

  test(
      'restored playback keeps its identity and stop-resume does not earn a replay',
      () async {
    var now = DateTime(2026);
    final track = _track('restored');
    final previous = ListeningEventCollector(clock: () => now);
    previous.start(track);
    previous.update(position: Duration.zero, playing: true, buffering: false);
    for (var second = 1; second <= 3; second++) {
      now = now.add(const Duration(seconds: 1));
      previous.update(
          position: Duration(seconds: second), playing: true, buffering: false);
    }
    final identity = previous.checkpoint()!.id;
    await LibraryService.instance
        .saveSession([track], 0, const Duration(seconds: 10));
    final api = _Api();
    final audio = _Audio();
    final recommendations = _Recommendations()..restored = previous.toMap();
    final player = PlayerProvider(
        api: api,
        audioHandler: audio,
        recommendations: recommendations,
        listeningCollector: ListeningEventCollector(clock: () => now));
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });
    player.restoreSession();
    await player.playPause();
    await Future<void>.delayed(Duration.zero);
    now = now.add(const Duration(seconds: 1));
    audio.player.positionAt(const Duration(seconds: 11));
    await player.flushListening();
    expect(recommendations.events.keys.single, identity);
    expect(recommendations.events.values.single.audibleMs, 4000);
    expect(recommendations.events.values.single.replay, isFalse);

    player.markStopped();
    await player.playPause();
    await Future<void>.delayed(Duration.zero);
    for (var second = 12; second <= 13; second++) {
      now = now.add(const Duration(seconds: 1));
      audio.player.positionAt(Duration(seconds: second));
    }
    player.markStopped();
    await Future<void>.delayed(Duration.zero);
    expect(recommendations.events, hasLength(2));
    expect(recommendations.events.values.last.replay, isFalse);
    expect(recommendations.events.values.last.audibleMs, 2000);
  });

  test('downloaded-only autoplay stays scoped and missing files never stream',
      () async {
    final api = _Api();
    final audio = _Audio();
    final recommendations = _Recommendations()
      ..next = () async => [_track('offline')];
    final player = PlayerProvider(
        api: api, audioHandler: audio, recommendations: recommendations)
      ..downloads = _Downloads({'saavn:seed', 'saavn:offline'});
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });
    await player.playQueue(
        [_track('seed', thumbnailUrl: 'https://art.example/seed.jpg')], 0,
        offlineOnly: true);
    await Future<void>.delayed(Duration.zero);
    expect(
        player.queue.map((track) => track.id), ['saavn:seed', 'saavn:offline']);
    expect(recommendations.offlineRequests, everyElement(isTrue));
    expect(LibraryService.instance.loadSession()!.offlineOnly, isTrue);
    expect(audio.mediaItems.single.artUri, isNull);
    await player.next();
    expect(audio.loaded, ['saavn:seed', 'saavn:offline']);
    expect(api.resolved, isEmpty);
    await player.playQueue([_track('missing')], 0, offlineOnly: true);
    expect(player.errorMessage, contains('not downloaded'));
    expect(audio.loaded, ['saavn:seed', 'saavn:offline']);
    expect(api.resolved, isEmpty);
  });

  test('disposing during a repeat seek cannot restart playback', () async {
    final api = _Api();
    final audio = _Audio();
    final player = PlayerProvider(
        api: api, audioHandler: audio, recommendations: _Recommendations());
    addTearDown(audio.player.close);
    player.cycleRepeat();
    player.cycleRepeat();
    await player.playSingle(_track('repeat race'));
    await Future<void>.delayed(Duration.zero);
    final gate = Completer<void>();
    audio.seekGate = gate;
    audio.emit(processing: AudioProcessingState.completed);
    await Future<void>.delayed(Duration.zero);
    player.dispose();
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(audio.playCalls, 1);
    expect(audio.player.positions.hasListener, isFalse);
  });

  test('artist radio uses a local artist descriptor and keeps its anchor',
      () async {
    final api = _Api();
    final audio = _Audio();
    final recommendations = _Recommendations()
      ..next = () async => [_track('artist candidate')];
    final player = PlayerProvider(
        api: api, audioHandler: audio, recommendations: recommendations);
    addTearDown(() async {
      player.dispose();
      await audio.player.close();
    });
    await player.startRadio(_track('selected song'), kind: 'artist');
    await Future<void>.delayed(Duration.zero);
    expect(player.radioLabel, 'Artist radio: Artist');
    expect(player.queue.map((track) => track.id),
        ['saavn:selected song', 'saavn:artist candidate']);
    expect(player.queue.last.recommendationGenerated, isTrue);
    await player.next();
    await Future<void>.delayed(Duration.zero);
    expect(recommendations.seeds.length, greaterThan(1));
    for (final seed in recommendations.seeds) {
      expect(seed!.id, 'local-artist:artist');
      expect(seed.title, isEmpty);
      expect(seed.artist, 'Artist');
      expect(seed.genre, isEmpty);
    }
    expect(api.resolved, ['saavn:selected song', 'saavn:artist candidate']);
    await player.playSingle(_track('explicit replacement'));
    await Future<void>.delayed(Duration.zero);
    expect(player.radioLabel, isNull);
    expect(recommendations.seeds.last!.id, 'saavn:explicit replacement');
  });
}
