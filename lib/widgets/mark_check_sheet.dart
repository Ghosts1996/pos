import 'package:flutter/material.dart';

import '../services/marks_journal.dart';
import '../services/scanner_service.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';

/// «Проверить марку» (SaaS): сканер или камера — и ответ, что это за упаковка
/// и можно ли её продать. Ничего не записывает и в счёт не добавляет.
Future<void> showMarkCheck(BuildContext context, {String code = ''}) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => MarkCheckSheet(code: code),
    );

class MarkCheckSheet extends StatefulWidget {
  final String code;
  final Future<MarkCheck> Function(String raw)? check;
  const MarkCheckSheet({super.key, this.code = '', this.check});

  @override
  State<MarkCheckSheet> createState() => _MarkCheckSheetState();
}

class _MarkCheckSheetState extends State<MarkCheckSheet> {
  MarkCheck? _answer;
  String? _error;
  String _code = '';
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    if (widget.code.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => _ask(widget.code));
  }

  Future<void> _ask(String raw) async {
    if (_busy || raw.trim().isEmpty) return;
    setState(() {
      _busy = true;
      _code = raw;
      _answer = null;
      _error = null;
    });
    try {
      final a = await (widget.check ?? MarksJournal.check)(raw);
      if (mounted) setState(() => _answer = a);
    } catch (e) {
      if (mounted) setState(() => _error = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _camera() async {
    final raw = await showCameraScanner(context, title: 'Марка или код на упаковке');
    if (raw != null && mounted) await _ask(raw);
  }

  @override
  Widget build(BuildContext context) {
    final a = _answer;
    return HidScannerListener(
      onCode: _ask,
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 0, 20, 16 + MediaQuery.viewInsetsOf(context).bottom),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
            const Text('Проверить марку', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w700, letterSpacing: -0.4)),
            const SizedBox(height: 6),
            Text('«Честный знак» или акцизная марка. В счёт ничего не добавится.',
                style: TextStyle(fontSize: 14.5, height: 1.4, color: AppColors.textMuted)),
            const SizedBox(height: 16),
            if (_busy)
              const Padding(padding: EdgeInsets.symmetric(vertical: 28), child: Center(child: CircularProgressIndicator()))
            else if (_error != null) ...[
              _card(AppColors.danger, Icons.cloud_off_rounded, 'Не удалось проверить', _error!, const []),
              const SizedBox(height: 10),
              OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size(0, 50)),
                onPressed: () => _ask(_code),
                child: const Text('Повторить'),
              ),
            ] else if (a != null)
              _card(a.ok ? AppColors.success : AppColors.danger, a.ok ? Icons.check_circle_rounded : Icons.block_rounded, a.title, a.text, a.facts)
            else
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Row(children: [
                  Icon(Icons.qr_code_scanner_rounded, size: 30, color: AppColors.accent),
                  const SizedBox(width: 14),
                  const Expanded(child: Text('Наведите сканер на код или откройте камеру', style: TextStyle(fontSize: 15.5, height: 1.35))),
                ]),
              ),
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const Key('mark-camera'),
              style: FilledButton.styleFrom(minimumSize: const Size(0, 54)),
              onPressed: _busy ? null : _camera,
              icon: const Icon(Icons.photo_camera_outlined),
              label: Text(a == null && _error == null ? 'Сканировать камерой' : 'Проверить другую'),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _card(Color color, IconData icon, String title, String text, List<(String, String)> facts) => Container(
        key: const Key('mark-answer'),
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(color: AppColors.wash(color, 0.12), borderRadius: BorderRadius.circular(22)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Icon(icon, color: color, size: 26),
            const SizedBox(width: 12),
            Expanded(child: Text(title, style: const TextStyle(fontSize: 18.5, height: 1.25, fontWeight: FontWeight.w700))),
          ]),
          const SizedBox(height: 8),
          Text(text, style: const TextStyle(fontSize: 15, height: 1.4)),
          if (facts.isNotEmpty) ...[
            const SizedBox(height: 12),
            MarkFacts(facts),
          ],
        ]),
      );
}

/// «Товар — Кола 0,33» строками; длинный номер переносится, а не режется.
class MarkFacts extends StatelessWidget {
  final List<(String, String)> facts;
  const MarkFacts(this.facts, {super.key});

  /// Длинный номер без пробелов можно перенести, слова — нет.
  static String _soft(String v) => v.replaceAllMapped(
      RegExp(r'[0-9A-Za-z+/=_-]{15,}'), (m) => m[0]!.replaceAllMapped(RegExp('.{5}'), (x) => '${x[0]}\u200b'));

  @override
  Widget build(BuildContext context) => Column(children: [
        for (final (k, v) in facts)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(flex: 2, child: Text(k, style: TextStyle(fontSize: 14, color: AppColors.textMuted))),
              const SizedBox(width: 10),
              Expanded(
                flex: 3,
                child: Text(_soft(v), style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600)),
              ),
            ]),
          ),
      ]);
}
