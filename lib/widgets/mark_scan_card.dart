import 'dart:async';

import 'package:flutter/material.dart';

import '../build_info.dart';
import '../models/menu_models.dart';
import '../models/session_model.dart';
import '../services/chestny_znak_service.dart';
import '../services/firestore_service.dart';
import '../services/piot_service.dart' show czHoreca;
import '../services/scanner_service.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/scan_code.dart';
import 'scan_resolver.dart';

/// Бутылки «Честного знака», про которые касса ещё не всё знает (SaaS).
///
/// Гость заказал воду из приложения или официант добавил её нажатием — код к
/// ней привязывают здесь, сканером или камерой, а не второй такой же строкой
/// из меню. В режиме общепита код нужен один раз на товар.
class MarkScanCard extends StatefulWidget {
  final SessionModel session;

  /// Слушать сканер-«пистолет»: на экране с одним заказом — да, в списке
  /// заказов один код достался бы всем карточкам.
  final bool listen;
  const MarkScanCard({super.key, required this.session, this.listen = true});

  @override
  State<MarkScanCard> createState() => _MarkScanCardState();
}

class _MarkScanCardState extends State<MarkScanCard> {
  final _fs = FirestoreService();
  List<({MenuItem item, int left})> _need = const [];
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(MarkScanCard old) {
    super.didUpdateWidget(old);
    if ('${qtyByItem(old.session.orderItems)}' != '${qtyByItem(widget.session.orderItems)}') _load();
  }

  Future<void> _load() async {
    if (!kSaasMode) return;
    try {
      final v = await _fs.marksNeeded(widget.session);
      if (mounted) setState(() => _need = v);
    } catch (_) {/* без связи — как было */}
  }

  void _say(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _camera() async {
    while (mounted && _need.isNotEmpty) {
      final code = await showCameraScanner(context, title: 'Код на упаковке');
      if (code == null || !mounted) return;
      if (!await _onCode(code)) return;
    }
  }

  /// true — код принят.
  Future<bool> _onCode(String raw) async {
    if (_busy || _need.isEmpty) return false;
    _busy = true;
    try {
      final code = ScanCode.parse(raw);
      final problem = scanProblem(code);
      if (problem != null) throw ScanProblem(problem);
      final cz = ChestnyZnakService();
      final mark = cz.parse(raw);
      if (mark == null && !czHoreca) {
        throw const ScanProblem('Нужен квадратный код «Честного знака» на упаковке, а не штрихкод.');
      }
      if (code.many) throw const ScanProblem('Это код короба. Отсканируйте одну упаковку из него.');
      final known = await _fs.findInventoryItemByGtin(code.key);
      var item = _need.where((n) => n.item.inventoryItemId == known?.id).firstOrNull?.item;
      if (item == null && known != null) throw ScanProblem('«${known.name}» в этом заказе нет, или код к нему уже есть.');
      if (item == null) {
        // Новый код: чей он, знает тот, кто держит бутылку.
        item = await _ask();
        if (item == null) return false;
        final product = await _fs.inventoryItemById(item.inventoryItemId);
        if (product == null) throw const ScanProblem('Продукт склада не найден — проверьте карточку блюда.');
        await _fs.bindStockCode(product, code.key, marked: true);
      }
      if (mark != null && !(czHoreca && !mark.tobacco)) {
        final check = await cz.sellCheck(mark, receiptId: widget.session.id);
        if (check.problem != null) throw ScanProblem(check.problem!);
        if (check.note != null) _say(check.note!);
        await cz.attachToReceipt(mark,
            receiptId: widget.session.id, menuItemId: item.id, itemName: item.name, permit: check.permit);
        if (check.late != null) unawaited(cz.settleLate(mark, check.late!, receiptId: widget.session.id, onRefused: _say));
      }
      await _load();
      _say(_need.isEmpty ? 'Код принят' : 'Код принят, осталось: ${_names()}');
      return true;
    } on ScanProblem catch (e) {
      _say(e.message);
    } catch (e) {
      _say('Код не записан: ${humanError(e, lower: true)}');
    } finally {
      _busy = false;
    }
    return false;
  }

  Future<MenuItem?> _ask() => showDialog<MenuItem>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: const Text('Новый код. Что это?'),
          children: [
            for (final n in _need)
              SimpleDialogOption(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                onPressed: () => Navigator.pop(ctx, n.item),
                child: Text(n.item.name, style: const TextStyle(fontSize: 16)),
              ),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Ничего из этого')),
          ],
        ),
      );

  String _names() => _need.map((n) => czHoreca ? n.item.name : '${n.item.name} × ${n.left}').join(', ');

  @override
  Widget build(BuildContext context) {
    if (_need.isEmpty) return const SizedBox.shrink();
    final card = Container(
      key: const ValueKey('mark-scan'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      decoration: BoxDecoration(color: AppColors.wash(AppColors.warning, .12), borderRadius: BorderRadius.circular(16)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(Icons.qr_code_scanner_rounded, size: 20, color: AppColors.warning),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              czHoreca
                  ? 'Касса не знает код товара: ${_names()}. Отсканируйте упаковку один раз — дальше он пойдёт в чек сам.'
                  : 'Отсканируйте код «Честного знака»: ${_names()}.',
              style: const TextStyle(fontSize: 13.5, height: 1.4),
            ),
          ),
        ]),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            key: const ValueKey('mark-scan-camera'),
            onPressed: _camera,
            icon: const Icon(Icons.photo_camera_outlined, size: 18),
            label: const Text('Сканировать'),
          ),
        ),
      ]),
    );
    return widget.listen ? HidScannerListener(onCode: _onCode, child: card) : card;
  }
}
