import '../models/track.dart';
import 'recommendation_models.dart';

/// Measures audible progress locally. Wall time while paused, buffering,
/// seeking, or outside the app is never treated as listening.
class ListeningEventCollector {
  ListeningEventCollector(
      {DateTime Function()? clock,
      String? sessionId,
      this.minAudibleMs = 2000,
      this.earlySkipMs = 10000,
      this.completionThreshold = .8})
      : _clock = clock ?? DateTime.now {
    this.sessionId = sessionId ?? 'local-${_clock().microsecondsSinceEpoch}';
  }

  final DateTime Function() _clock;
  final int minAudibleMs, earlySkipMs;
  final double completionThreshold;
  late String sessionId;
  String? _trackId;
  String? _eventId;
  DateTime? _startedAt;
  DateTime? _lastAt;
  Duration _position = Duration.zero;
  int _audibleMs = 0;
  int _durationMs = 0;
  int _sequence = 0;
  bool _playing = false;
  bool _buffering = true;
  bool _replay = false;
  final Set<String> _heard = {};

  String? get activeTrackId => _trackId;
  int get audibleMs => _audibleMs;

  void start(Track track,
      {Duration position = Duration.zero, bool resumed = false}) {
    final now = _clock();
    _trackId = track.id;
    _eventId = '$sessionId-${++_sequence}';
    _startedAt = now;
    _lastAt = now;
    _position = position;
    _audibleMs = 0;
    _durationMs = track.duration.inMilliseconds;
    _playing = false;
    _buffering = true;
    _replay = !resumed && _heard.contains(track.id);
  }

  void update({
    required Duration position,
    required bool playing,
    required bool buffering,
    Duration? duration,
  }) {
    if (_trackId == null) return;
    final now = _clock();
    final elapsed = now.difference(_lastAt ?? now).inMilliseconds;
    final progressed = (position - _position).inMilliseconds;
    // A discontinuity is a seek, not consumption. Small scheduling jitter
    // is accepted. A gap with no actual media progress earns no listening.
    if (_playing &&
        !_buffering &&
        elapsed > 0 &&
        progressed > 0 &&
        progressed <= elapsed + 1000) {
      _audibleMs += progressed.clamp(0, elapsed);
    }
    if (duration != null && duration > Duration.zero) {
      _durationMs = duration.inMilliseconds;
    }
    _lastAt = now;
    _position = position;
    _playing = playing;
    _buffering = buffering;
  }

  void seek(Duration position) {
    _lastAt = _clock();
    _position = position;
  }

  ListeningEvent? checkpoint() => _snapshot();

  ListeningEvent? finish({bool completed = false, bool userSkipped = false}) {
    final event = _snapshot(completed: completed, userSkipped: userSkipped);
    if (event != null) {
      _heard.add(event.trackId);
      if (_heard.length > 100) _heard.remove(_heard.first);
    }
    _trackId = null;
    _eventId = null;
    _startedAt = null;
    _lastAt = null;
    _playing = false;
    _buffering = true;
    return event;
  }

  ListeningEvent? _snapshot(
      {bool completed = false, bool userSkipped = false}) {
    if (_trackId == null ||
        _eventId == null ||
        _startedAt == null ||
        _audibleMs < minAudibleMs) {
      return null;
    }
    final qualifiedCompletion = completed &&
        _durationMs > 0 &&
        _audibleMs >= _durationMs * completionThreshold;
    final early = userSkipped &&
        !qualifiedCompletion &&
        _audibleMs < earlySkipMs &&
        (_durationMs <= 0 || _audibleMs < _durationMs * 0.5);
    return ListeningEvent(
      id: _eventId!,
      trackId: _trackId!,
      timestamp: _startedAt!,
      audibleMs: _audibleMs,
      durationMs: _durationMs,
      completed: qualifiedCompletion,
      earlySkip: early,
      replay: _replay,
      sessionId: sessionId,
    );
  }

  Map<String, dynamic> toMap() => {
        'version': 1,
        'sessionId': sessionId,
        'sequence': _sequence,
        'trackId': _trackId,
        'eventId': _eventId,
        'startedAt': _startedAt?.millisecondsSinceEpoch,
        'positionMs': _position.inMilliseconds,
        'audibleMs': _audibleMs,
        'durationMs': _durationMs,
        'replay': _replay,
        'heard': _heard.toList(),
      };

  /// Restored progress starts paused. Time while the app was closed is ignored.
  void restore(Map<String, dynamic> map) {
    if (map['version'] != 1) return;
    try {
      sessionId = map['sessionId'] as String;
      _sequence = (map['sequence'] as num?)?.toInt() ?? 0;
      _trackId = map['trackId'] as String?;
      _eventId = map['eventId'] as String?;
      final started = (map['startedAt'] as num?)?.toInt();
      _startedAt =
          started == null ? null : DateTime.fromMillisecondsSinceEpoch(started);
      _position =
          Duration(milliseconds: (map['positionMs'] as num?)?.toInt() ?? 0);
      _audibleMs =
          ((map['audibleMs'] as num?)?.toInt() ?? 0).clamp(0, 86400000);
      _durationMs =
          ((map['durationMs'] as num?)?.toInt() ?? 0).clamp(0, 86400000);
      _replay = map['replay'] == true;
      _heard.addAll(
          (map['heard'] as List? ?? const []).whereType<String>().take(100));
      _lastAt = _clock();
      _playing = false;
      _buffering = true;
    } catch (_) {
      _trackId = null;
      _eventId = null;
      _startedAt = null;
    }
  }
}
