import 'package:flutter_test/flutter_test.dart';
import 'package:sonivo/models/track.dart';
import 'package:sonivo/recommendations/listening_event_collector.dart';

const _track = Track(
    id: 'saavn:one',
    title: 'One',
    artist: 'Artist',
    thumbnailUrl: '',
    duration: Duration(seconds: 100));

void main() {
  late DateTime now;
  late ListeningEventCollector collector;
  setUp(() {
    now = DateTime(2026, 1, 1);
    collector = ListeningEventCollector(clock: () => now, sessionId: 'test');
    collector.start(_track);
  });
  void tick(int elapsed, int position,
      {bool playing = true, bool buffering = false}) {
    now = now.add(Duration(seconds: elapsed));
    collector.update(
        position: Duration(seconds: position),
        playing: playing,
        buffering: buffering);
  }

  test('audible progress excludes pauses, buffering, and seeks', () {
    tick(0, 0);
    tick(5, 5, playing: false);
    tick(30, 5);
    tick(5, 10, buffering: true);
    tick(20, 10);
    collector.seek(const Duration(seconds: 80));
    tick(3, 83);
    final event = collector.finish(userSkipped: true)!;
    expect(event.audibleMs, 13000);
    expect(event.completed, isFalse);
    expect(event.earlySkip, isFalse);
  });

  test('seek discontinuities never count their position jump', () {
    tick(0, 0);
    tick(3, 3);
    tick(1, 99);
    final event = collector.finish(completed: true)!;
    expect(event.audibleMs, 3000);
    expect(event.completed, isFalse,
        reason: 'seeking to the end is not a full listen');
  });

  test('sparse background updates retain matching audible progress', () {
    tick(0, 0);
    tick(45, 45);
    tick(40, 85);
    final event = collector.finish(completed: true)!;
    expect(event.audibleMs, 85000);
    expect(event.completed, isTrue);
  });

  test('accidental taps are omitted and meaningful early skips are negative',
      () {
    tick(0, 0);
    tick(1, 1);
    expect(collector.finish(userSkipped: true), isNull);
    collector.start(_track);
    tick(0, 0);
    tick(3, 3);
    final event = collector.finish(userSkipped: true)!;
    expect(event.earlySkip, isTrue);
    expect(collector.finish(userSkipped: true), isNull);
  });

  test('checkpoints share identity and repeated playback gets a fresh event',
      () {
    tick(0, 0);
    tick(5, 5);
    final first = collector.checkpoint()!;
    tick(5, 10);
    final ended = collector.finish()!;
    expect(ended.id, first.id);
    expect(ended.audibleMs, 10000);
    collector.start(_track);
    tick(0, 0);
    tick(5, 5);
    final replay = collector.finish()!;
    expect(replay.id, isNot(first.id));
    expect(replay.replay, isTrue);
  });

  test('restored session preserves progress without crediting app downtime',
      () {
    tick(0, 0);
    tick(5, 5);
    final saved = collector.toMap();
    now = now.add(const Duration(days: 2));
    final restored = ListeningEventCollector(clock: () => now)..restore(saved);
    restored.update(
        position: const Duration(seconds: 5), playing: true, buffering: false);
    now = now.add(const Duration(seconds: 3));
    restored.update(
        position: const Duration(seconds: 8), playing: true, buffering: false);
    expect(restored.checkpoint()!.id, collector.checkpoint()!.id);
    expect(restored.finish()!.audibleMs, 8000);
  });

  test('resume after stop does not count as an intentional replay', () {
    tick(0, 0);
    tick(5, 5);
    collector.finish();
    collector.start(_track,
        position: const Duration(seconds: 5), resumed: true);
    tick(0, 5);
    tick(3, 8);
    expect(collector.finish()!.replay, isFalse);
  });
}
