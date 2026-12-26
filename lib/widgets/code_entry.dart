import 'package:flutter/material.dart';

import '../services/scanner_service.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';

/// Касса на компьютере: камеры нет, поэтому код — сканером-«пистолетом» или
/// с клавиатуры. [onCode] — окно остаётся открытым для следующих кодов
/// (приход товара), без него — закрывается с первым кодом.
Future<String?> showCodeEntry(BuildContext context, {required String title, ScanHandler? onCode}) =>
    showDialog<String>(context: context, builder: (_) => _CodeEntry(title: title, onCode: onCode));

class _CodeEntry extends StatefulWidget {
  final String title;
  final ScanHandler? onCode;
  const _CodeEntry({required this.title, this.onCode});

  @override
  State<_CodeEntry> createState() => _CodeEntryState();
}

class _CodeEntryState extends State<_CodeEntry> {
  final _text = TextEditingController();
  final _focus = FocusNode();
  ScanNote? _note;
  bool _busy = false;
  int _count = 0;

  @override
  void dispose() {
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _take(String raw) async {
    final code = raw.trim();
    if (code.isEmpty || _busy) return;
    final handler = widget.onCode;
    if (handler == null) {
      Navigator.of(context).pop(code);
      return;
    }
    setState(() => _busy = true);
    ScanNote? note;
    try {
      note = await handler(context, code);
    } catch (e) {
      note = ScanNote(humanError(e), ok: false);
    }
    if (!mounted) return;
    _text.clear();
    setState(() {
      _busy = false;
      _note = note;
      if (note?.ok ?? true) _count++;
    });
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final note = _note;
    return HidScannerListener(
      onCode: _take,
      child: AlertDialog(
        scrollable: true,
        title: Text(widget.title),
        content: SizedBox(
          width: 420,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Наведите сканер на код или введите цифры и нажмите Enter.',
                style: TextStyle(color: AppColors.textMuted, height: 1.4)),
            const SizedBox(height: 14),
            TextField(
              key: const Key('code-entry'),
              controller: _text,
              focusNode: _focus,
              autofocus: true,
              enabled: !_busy,
              decoration: const InputDecoration(labelText: 'Код', prefixIcon: Icon(Icons.qr_code_scanner)),
              onSubmitted: _take,
            ),
            if (note != null) ...[
              const SizedBox(height: 12),
              Text(note.text,
                  style: TextStyle(color: note.ok ? AppColors.success : AppColors.warning, fontWeight: FontWeight.w600)),
            ],
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(widget.onCode == null ? 'Отмена' : (_count == 0 ? 'Закрыть' : 'Готово')),
          ),
          FilledButton(onPressed: _busy ? null : () => _take(_text.text), child: const Text('Принять')),
        ],
      ),
    );
  }
}
