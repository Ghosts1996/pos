import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:video_player/video_player.dart';

import '../services/cam_archive/archive_client.dart';
import '../theme/app_colors.dart';
import '../utils/adaptive.dart';
import '../utils/camera_links.dart';

/// Момент события из памяти устройства, которое пишет камеры в заведении.
/// Записи там нет — показываем [orElse]: запись с карты камеры или эфир.
class ArchiveMomentView extends StatefulWidget {
  final String host;
  final DateTime at;
  final bool active;
  final Widget Function() orElse;
  final ValueChanged<String>? onNote;
  const ArchiveMomentView({super.key, required this.host, required this.at, required this.orElse, this.active = true, this.onNote});

  /// Тесты: вместо сети и настоящего плеера.
  static Future<File?> Function(String host, DateTime at, void Function(String) say)? debugFetch;
  static Widget Function(File f)? debugPlayer;

  @override
  State<ArchiveMomentView> createState() => _ArchiveMomentViewState();
}

class _ArchiveMomentViewState extends State<ArchiveMomentView> {
  String _status = 'Ищем запись…';
  String? _error;
  bool _other = false;
  File? _file;
  VideoPlayerController? _c;
  int _run = 0;

  @override
  void initState() {
    super.initState();
    _go();
  }

  @override
  void didUpdateWidget(ArchiveMomentView old) {
    super.didUpdateWidget(old);
    if (!widget.active) _c?.pause();
  }

  @override
  void dispose() {
    _run++;
    _c?.dispose();
    _drop();
    super.dispose();
  }

  void _drop() {
    final f = _file;
    _file = null;
    // На Windows запись ещё смотрят в проигрывателе — уберём её позже.
    if (f != null && !isWindowsApp) unawaited(f.delete().then((_) {}, onError: (Object _) {}));
  }

  void _live() {
    _run++;
    _c?.pause();
    widget.onNote?.call('');
    setState(() => _other = true);
  }

  Future<void> _openOutside() async {
    final f = _file;
    if (f == null) return;
    final r = await OpenFilex.open(f.path, type: 'video/mp4');
    if (r.type != ResultType.done && mounted) {
      setState(() => _error = 'Запись есть, но открыть её нечем: поставьте программу VLC');
    }
  }

  static String _t(DateTime d) => [d.hour, d.minute, d.second].map((v) => '$v'.padLeft(2, '0')).join(':');

  Future<void> _go() async {
    final run = ++_run;
    setState(() {
      _error = null;
      _status = 'Ищем запись…';
    });
    void say(String s) {
      if (mounted && run == _run) setState(() => _status = s);
    }

    try {
      final f = ArchiveMomentView.debugFetch != null
          ? await ArchiveMomentView.debugFetch!(widget.host, widget.at, say)
          : await ArchiveClient.fetch(widget.host, widget.at, before: CameraPreroll.current, onStatus: say);
      if (!mounted || run != _run) {
        if (f != null) unawaited(f.delete().then((_) {}, onError: (Object _) {}));
        return;
      }
      if (f == null) {
        setState(() => _other = true);
        return;
      }
      _file = f;
      if (isWindowsApp && ArchiveMomentView.debugPlayer == null) {
        // Своего плеера у кассы на Windows нет — запись открывает система.
        await _openOutside();
      } else if (ArchiveMomentView.debugPlayer == null) {
        final c = VideoPlayerController.file(f);
        try {
          await c.initialize().timeout(const Duration(seconds: 15));
          await c.setVolume(0);
        } catch (_) {
          await c.dispose();
          throw 'Запись есть, но плеер её не открыл';
        }
        if (!mounted || run != _run) {
          await c.dispose();
          return;
        }
        _c = c;
        if (widget.active) await c.play();
      }
      if (!mounted) return;
      setState(() {});
      widget.onNote?.call('Запись из памяти устройства в заведении · событие в ${_t(widget.at.toLocal())}');
    } catch (e) {
      if (mounted && run == _run) setState(() => _error = e is String ? e.split('\n').first : 'Запись не скачалась');
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_other) return widget.orElse();
    if (_file != null && (_c != null || ArchiveMomentView.debugPlayer != null)) {
      return Stack(children: [
        Positioned.fill(child: _c == null ? ArchiveMomentView.debugPlayer!(_file!) : _Player(_c!)),
        Positioned(top: 6, left: 6, child: _chip(Icons.videocam, 'Эфир', () {
          _live();
        })),
      ]);
    }
    return Container(
      color: Colors.black,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(12),
      child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (_error == null && _file == null) ...[
            const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white70)),
            const SizedBox(height: 10),
          ],
          Text(_error ?? (_file != null ? 'Запись открыта в проигрывателе Windows' : _status),
              key: const ValueKey('arc-status'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 13, height: 1.3)),
          const SizedBox(height: 8),
          Wrap(alignment: WrapAlignment.center, spacing: 8, children: [
            if (_error != null) _btn('Повторить', _go),
            if (_file != null) _btn('Открыть ещё раз', _openOutside),
            _btn('Смотреть эфир', _live),
          ]),
        ]),
      ),
    );
  }

  Widget _btn(String t, VoidCallback f) =>
      TextButton(onPressed: f, style: TextButton.styleFrom(foregroundColor: AppColors.brass, minimumSize: const Size(0, 44)), child: Text(t));

  Widget _chip(IconData i, String t, VoidCallback f) => Material(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          key: const ValueKey('arc-to-live'),
          borderRadius: BorderRadius.circular(18),
          onTap: f,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(i, size: 15, color: Colors.white),
              const SizedBox(width: 5),
              Text(t, style: const TextStyle(color: Colors.white, fontSize: 12)),
            ]),
          ),
        ),
      );
}

class _Player extends StatelessWidget {
  final VideoPlayerController c;
  const _Player(this.c);

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: c,
        builder: (_, v, __) => GestureDetector(
          onTap: () async {
            if (v.isPlaying) return c.pause();
            if (v.position >= v.duration) await c.seekTo(Duration.zero);
            await c.play();
          },
          child: Container(
            color: Colors.black,
            child: Stack(alignment: Alignment.center, children: [
              AspectRatio(aspectRatio: v.size.isEmpty ? 16 / 9 : v.aspectRatio, child: VideoPlayer(c)),
              if (!v.isPlaying) const Icon(Icons.play_circle_fill, size: 54, color: Colors.white70),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: VideoProgressIndicator(c,
                    allowScrubbing: true,
                    padding: const EdgeInsets.only(top: 14, bottom: 2),
                    colors: VideoProgressColors(playedColor: AppColors.brass, bufferedColor: Colors.white24, backgroundColor: Colors.white12)),
              ),
            ]),
          ),
        ),
      );
}
