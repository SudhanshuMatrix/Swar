import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/app_icons.dart';
import '../core/theme.dart';
import '../services/ytdlp/device_ytdlp.dart';

/// Local recommendation privacy and yt-dlp on this device.
class PlaybackSettingsTiles extends StatelessWidget {
  const PlaybackSettingsTiles({super.key});

  @override
  Widget build(BuildContext context) {
    const secondary = TextStyle(color: SonivoColors.textSecondary);
    return Column(
      children: [
        const ListTile(
          title: Text('Recommendations stay on this device', style: TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text('Listening history, likes, skips and recommendations are stored locally. '
              'Songs load when played; searches and online playback still contact their providers. '
              'Jam shares the songs and controls you choose to share.', style: secondary),
        ),
        if (DeviceYtDlp.supported) const _YtDlpTile(),
      ],
    );
  }
}

class _YtDlpTile extends StatelessWidget {
  const _YtDlpTile();

  String _ago(DateTime? t) {
    if (t == null) return 'never';
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 2) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} minutes ago';
    if (d.inDays < 1) return '${d.inHours} hours ago';
    return '${d.inDays} days ago';
  }

  @override
  Widget build(BuildContext context) {
    final yt = context.watch<DeviceYtDlp>();
    return ValueListenableBuilder<YtDlpSetup>(
      valueListenable: yt.setup,
      builder: (context, s, _) {
        final busy = s.phase == YtDlpPhase.downloading;
        final subtitle = busy
            ? 'Downloading${s.progress == null ? '…' : ' ${(s.progress! * 100).round()}%'}'
            : yt.installed
                ? 'Version ${yt.version ?? '?'} · checked ${_ago(yt.lastCheck)}. Updates itself in the background.'
                : (s.error ?? 'Not downloaded yet. Deep Search uses the server meanwhile.');
        return ListTile(
          leading: const CircleAvatar(
            backgroundColor: SonivoColors.surfaceHigh,
            child: Icon(PhosphorIconsRegular.globe, color: SonivoColors.accent),
          ),
          title: const Text('yt-dlp on this device', style: TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text(subtitle, style: const TextStyle(color: SonivoColors.textSecondary)),
          trailing: busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : TextButton(
                  onPressed: () async {
                    final ok = await yt.install();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text(ok ? 'yt-dlp ${yt.version ?? ''} is up to date.' : (yt.setup.value.error ?? 'Update failed.')),
                    ));
                  },
                  child: Text(yt.installed ? 'Update now' : 'Download'),
                ),
        );
      },
    );
  }
}
