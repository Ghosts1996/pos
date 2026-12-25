import 'package:flutter/material.dart';

import '../../services/egais_bottles.dart';
import '../../services/egais_service.dart';
import '../../services/scanner_service.dart';
import '../../theme/app_colors.dart';

/// Акт расхождений по маркированным бутылкам: сканируем те, что приехали,
/// остальные марки накладной уйдут в ЕГАИС как непринятые. Возвращает
/// «позиция → марки, которых нет».
class EgaisMarksCheckScreen extends StatefulWidget {
  final List<EgaisPosition> positions;

  /// Сколько приехало по позициям.
  final Map<String, num> real;
  const EgaisMarksCheckScreen({super.key, required this.positions, required this.real});

  @override
  State<EgaisMarksCheckScreen> createState() => _EgaisMarksCheckScreenState();
}

class _EgaisMarksCheckScreenState extends State<EgaisMarksCheckScreen> {
  final _field = TextEditingController();
  final _got = <String, Set<String>>{};
  String? _error;

  int _need(EgaisPosition p) => (widget.real[p.identity] ?? 0).toInt();
  int _have(EgaisPosition p) => _got[p.identity]?.length ?? 0;
  bool get _ready => widget.positions.every((p) => _have(p) == _need(p));

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _scan(String raw) {
    final mark = EgaisBottles.normalizeMark(raw);
    _field.clear();
    if (mark.isEmpty) return;
    String? error;
    final p = widget.positions.where((p) => p.marks.any((m) => EgaisBottles.normalizeMark(m) == mark)).firstOrNull;
    if (p == null) {
      error = EgaisBottles.markProblem(mark) ?? 'Этой марки нет в накладной — бутылку верните поставщику';
    } else if (_got[p.identity]?.contains(mark) == true) {
      error = 'Эту бутылку уже отсканировали';
    } else if (_have(p) >= _need(p)) {
      error = '${p.name}: вы указали, что приехало ${_need(p)}. Приехало больше — вернитесь и поправьте количество';
    } else {
      (_got[p.identity] ??= {}).add(mark);
    }
    setState(() => _error = error);
  }

  Future<void> _camera() async {
    final code = await showCameraScanner(context, title: 'Акцизная марка');
    if (code != null && mounted) _scan(code);
  }

  @override
  Widget build(BuildContext context) => HidScannerListener(
        onCode: _scan,
        child: Scaffold(
          appBar: AppBar(
            title: const Text('Какие бутылки приехали'),
            actions: [
              IconButton(tooltip: 'Камерой', icon: const Icon(Icons.qr_code_scanner_rounded), onPressed: _camera),
              const SizedBox(width: 8),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text('Отсканируйте марки бутылок, которые приехали. Остальные уйдут в ЕГАИС как непринятые.',
                  style: TextStyle(height: 1.45, color: AppColors.textMuted)),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('egais-check-mark'),
                controller: _field,
                decoration: InputDecoration(labelText: 'Акцизная марка', errorText: _error, errorMaxLines: 4),
                onSubmitted: _scan,
              ),
              const SizedBox(height: 16),
              for (final p in widget.positions)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: _have(p) == _need(p) ? AppColors.success : AppColors.border),
                  ),
                  child: Row(children: [
                    Expanded(child: Text(p.name, style: const TextStyle(fontSize: 15, height: 1.3, fontWeight: FontWeight.w600))),
                    const SizedBox(width: 12),
                    Text('${_have(p)} из ${_need(p)}',
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                            color: _have(p) == _need(p) ? AppColors.success : AppColors.textPrimary)),
                  ]),
                ),
            ],
          ),
          bottomNavigationBar: SafeArea(
            minimum: const EdgeInsets.fromLTRB(16, 8, 16, 16),
            child: FilledButton(
              key: const ValueKey('egais-check-done'),
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
              onPressed: !_ready
                  ? null
                  : () => Navigator.pop(context, {
                        for (final p in widget.positions)
                          p.identity: [
                            for (final m in p.marks)
                              if (!(_got[p.identity] ?? const {}).contains(EgaisBottles.normalizeMark(m))) m,
                          ],
                      }),
              child: const Text('Дальше'),
            ),
          ),
        ),
      );
}
