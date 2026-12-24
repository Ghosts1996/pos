import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/inventory_models.dart';
import '../services/firestore_service.dart';
import '../services/scanner_service.dart';
import '../theme/app_colors.dart';
import '../utils/adaptive.dart';
import '../utils/scan_code.dart';
import '../utils/stock_codes.dart';
import 'editor_parts.dart';
import 'scan_resolver.dart';

/// Сколько продукта в упаковке с этим кодом: «1 шт», «24 шт», «0,7 л».
String codeAmount(InventoryItem item, String key) {
  final q = qtyOfScan(item, ScanCode(ScanKind.barcode, raw: key, key: key));
  if (key.length == 7 && q == null) return 'вес с этикетки';
  return q == null ? 'укажите, сколько' : item.unit.formatWithLabel(q);
}

/// Коды упаковок продукта: какие касса знает, сколько в каждой; добавить
/// сканером или камерой, поправить, убрать.
Future<void> showStockCodes(BuildContext context, InventoryItem item, {FirestoreService? service}) => showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => _CodesSheet(item: item, fs: service ?? FirestoreService()),
    );

/// Привязать к [item] отсканированный код. Числится за другим продуктом —
/// спросит, перенести ли; короб — сколько внутри. Возвращает итог для
/// человека, null — передумали.
Future<String?> addStockCode(BuildContext context, InventoryItem item, String raw, FirestoreService fs) async {
  final code = ScanCode.parse(raw);
  final problem = scanProblem(code);
  if (problem != null) return problem;
  if (codesOf(item).contains(code.key)) return 'Этот код уже за «${item.name}»';
  final other = await fs.findInventoryItemByGtin(code.key);
  if (!context.mounted) return null;
  if (other != null && other.id != item.id) {
    final move = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Код уже занят'),
        content: Text('Код ${codeText(code.key)} числится за «${other.name}». Перенести его к «${item.name}»?'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Оставить')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Перенести')),
        ],
      ),
    );
    if (move != true || !context.mounted) return null;
  }
  double? qty;
  if (code.many || qtyOfScan(item, code) == null) {
    qty = await askPack(context, item, code, guess: packGuess(item, code, null));
    if (qty == null) return null;
  }
  await fs.bindStockCode(item, code.key, qty: qty, marked: code.kind == ScanKind.mark, from: other);
  return 'Код запомнили за «${item.name}»';
}

class _CodesSheet extends StatefulWidget {
  final InventoryItem item;
  final FirestoreService fs;
  const _CodesSheet({required this.item, required this.fs});

  @override
  State<_CodesSheet> createState() => _CodesSheetState();
}

class _CodesSheetState extends State<_CodesSheet> {
  late final Stream<InventoryItem?> _live = widget.fs.inventoryItemStream(widget.item.id);
  String? _note;
  bool _busy = false;

  Future<void> _run(Future<String?> Function() job) async {
    if (_busy) return;
    _busy = true;
    String? note;
    try {
      note = await job();
    } catch (e) {
      note = scanErrorText(e);
    }
    _busy = false;
    if (mounted) setState(() => _note = note);
  }

  Future<void> _camera(InventoryItem item) async {
    final raw = await showCameraScanner(context, title: 'Код на упаковке');
    if (raw != null && mounted) await _run(() => addStockCode(context, item, raw, widget.fs));
  }

  Future<void> _amount(InventoryItem item, String key) => _run(() async {
        final code = ScanCode(ScanKind.barcode, raw: key, key: key);
        final qty = await askPack(context, item, code, guess: qtyOfScan(item, code) ?? 0);
        if (qty == null) return null;
        await widget.fs.bindStockCode(item, key, qty: qty);
        return 'Запомнили: ${item.unit.formatWithLabel(qty)}';
      });

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<InventoryItem?>(
      stream: _live,
      initialData: widget.item,
      builder: (context, snap) {
        final item = snap.data ?? widget.item;
        final codes = codesOf(item).toList();
        return HidScannerListener(
          enabled: kSaasMode,
          onCode: (raw) => _run(() => addStockCode(context, item, raw, widget.fs)),
          child: SafeArea(
            top: false,
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
              children: [
                const Text('Коды упаковок', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
                const SizedBox(height: 4),
                Text(
                  'По ним касса узнаёт «${item.name}» в приходе и при продаже. Код может быть не один: бутылка, упаковка, короб.',
                  style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted),
                ),
                const SizedBox(height: 10),
                for (final key in codes)
                  DecoratedBox(
                    decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.palette.divider))),
                    child: Row(children: [
                      Expanded(
                        child: InkWell(
                          onTap: () => _amount(item, key),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 58),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(codeText(key), style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600)),
                                const SizedBox(height: 2),
                                Text('в упаковке: ${codeAmount(item, key)}', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
                              ],
                            ),
                          ),
                        ),
                      ),
                      IconButton(
                        key: ValueKey('code-remove-$key'),
                        tooltip: 'Убрать код',
                        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                        icon: Icon(Icons.close_rounded, color: AppColors.textMuted),
                        onPressed: () => _run(() async {
                          await widget.fs.unbindStockCode(item, key);
                          return 'Код ${codeText(key)} убран';
                        }),
                      ),
                    ]),
                  ),
                if (codes.isEmpty) EditorHint('Кодов пока нет.'),
                if (_note != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(_note!, key: const Key('codes-note'), style: TextStyle(height: 1.35, fontWeight: FontWeight.w600, color: AppColors.accent)),
                  ),
                const SizedBox(height: 14),
                if (!isWindowsApp)
                  FilledButton.icon(
                    key: const Key('codes-camera'),
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                    onPressed: () => _camera(item),
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
                    label: const Text('Добавить камерой'),
                  ),
                const EditorHint('Сканер-«пистолет» уже ждёт: отсканируйте упаковку — код добавится.'),
              ],
            ),
          ),
        );
      },
    );
  }
}
