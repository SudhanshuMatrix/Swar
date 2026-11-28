import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/app_icons.dart';
import '../core/theme.dart';
import '../models/track.dart';
import '../recommendations/recommendation_models.dart';
import '../recommendations/recommendation_service.dart';
import '../services/download_service.dart';
import '../state/library_provider.dart';
import '../state/player_provider.dart';
import 'track_actions.dart';
import 'ui.dart';

/// Only local metadata is rendered here. In particular, recommendation artwork
/// never causes a network request merely because a recommendation is visible.
class RecommendationSections extends StatefulWidget {
  const RecommendationSections({super.key});

  @override
  State<RecommendationSections> createState() => _RecommendationSectionsState();
}

typedef _Section = ({String title, String subtitle, List<Track> tracks});

class _RecommendationSectionsState extends State<RecommendationSections> {
  RecommendationService? _service;
  int _revision = -1;
  String? _seedId;
  bool _downloadedOnly = false;
  bool _loadedDownloadedOnly = false;
  String _downloadedSignature = '';
  Future<List<_Section>>? _sections;

  Future<List<_Section>> _load(
      RecommendationService service, Track? seed) async {
    final offlineOnly = _downloadedOnly;
    final result = <_Section>[];
    final used = <String>{};
    Future<void> add(String title, String subtitle, RecommendationMode mode,
        {Track? because}) async {
      final tracks = await service.recommend(
        seed: because,
        mode: mode,
        limit: 12,
        excludeIds: used,
        offlineOnly: offlineOnly,
      );
      if (tracks.isEmpty) return;
      used.addAll(tracks.map((track) => track.id));
      result.add((title: title, subtitle: subtitle, tracks: tracks));
    }

    await add(
        'Made for You',
        _downloadedOnly
            ? 'Songs downloaded on this device'
            : 'Selected from songs known on this device',
        RecommendationMode.personalized);
    await add(
        'Rediscover Favorites',
        'Familiar songs you have not heard recently',
        RecommendationMode.rediscover);
    await add(
        'Explore Something New',
        'Songs in your local catalog you have not played',
        RecommendationMode.discovery);
    if (seed != null) {
      await add('Because You Listened To', seed.title, RecommendationMode.radio,
          because: seed);
    }
    return result;
  }

  @override
  Widget build(BuildContext context) {
    final service = context.watch<RecommendationService?>();
    if (service == null) return const SizedBox.shrink();
    final seed = context.watch<LibraryProvider>().recent.firstOrNull;
    final downloadedSignature =
        context.select<DownloadService?, String>((downloads) {
      final ids = downloads?.items
              .where((item) => item.status == DownloadStatus.completed)
              .map((item) => item.track.id)
              .toList() ??
          <String>[];
      ids.sort();
      return ids.join('|');
    });
    if (_service != service ||
        _revision != service.revision ||
        _seedId != seed?.id ||
        _loadedDownloadedOnly != _downloadedOnly ||
        _downloadedSignature != downloadedSignature) {
      _service = service;
      _revision = service.revision;
      _seedId = seed?.id;
      _loadedDownloadedOnly = _downloadedOnly;
      _downloadedSignature = downloadedSignature;
      _sections = _load(service, seed);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(
              Gaps.pagePadding(context), Gaps.lg, Gaps.pagePadding(context), 0),
          child: Row(
            children: [
              const Expanded(
                  child: Text('Personalized on this device',
                      style: TextStyle(
                          color: SonivoColors.textSecondary, fontSize: 12))),
              FilterChip(
                label: const Text('Downloaded only'),
                selected: _downloadedOnly,
                onSelected: (value) => setState(() => _downloadedOnly = value),
              ),
            ],
          ),
        ),
        FutureBuilder<List<_Section>>(
          key: ValueKey(
              '$_revision:$_seedId:$_downloadedOnly:$_downloadedSignature'),
          future: _sections,
          builder: (context, snapshot) {
            final sections = snapshot.data ?? const <_Section>[];
            if (sections.isEmpty) {
              return Padding(
                padding: EdgeInsets.fromLTRB(Gaps.pagePadding(context), Gaps.sm,
                    Gaps.pagePadding(context), Gaps.md),
                child: Text(
                  _downloadedOnly
                      ? 'No downloaded recommendations yet. Download songs to listen offline.'
                      : 'Search or browse songs to grow your local catalog. '
                          'Known songs still need internet to play unless downloaded.',
                  style: const TextStyle(
                      color: SonivoColors.textSecondary, fontSize: 13),
                ),
              );
            }
            return Column(
              children: [
                for (final section in sections) ...[
                  SectionHeader(section.title, subtitle: section.subtitle),
                  SizedBox(
                    height: 225,
                    child: ListView.separated(
                      scrollDirection: Axis.horizontal,
                      padding: EdgeInsets.symmetric(
                          horizontal: Gaps.pagePadding(context)),
                      itemCount: section.tracks.length,
                      separatorBuilder: (_, __) =>
                          const SizedBox(width: Gaps.md),
                      itemBuilder: (context, index) => _RecommendationCard(
                        track: section.tracks[index],
                        onPlay: () => context.read<PlayerProvider>().playQueue(
                            section.tracks, index,
                            offlineOnly: _downloadedOnly),
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ],
    );
  }
}

class _RecommendationCard extends StatelessWidget {
  const _RecommendationCard({required this.track, required this.onPlay});
  final Track track;
  final VoidCallback onPlay;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 150,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              onTap: onPlay,
              borderRadius: BorderRadius.circular(Gaps.radius),
              child: const Artwork(
                  url: '',
                  size: 146,
                  radius: Gaps.radius,
                  icon: PhosphorIconsRegular.musicNote),
            ),
            Row(
              children: [
                Expanded(
                    child: Text(track.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700))),
                SizedBox(width: 28, height: 32, child: TrackMenu(track: track)),
              ],
            ),
            Text(track.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    color: SonivoColors.textSecondary, fontSize: 12)),
          ],
        ),
      );
}
