import 'package:flutter/material.dart';

import '../../services/egais_bottles.dart';
import '../../services/egais_service.dart';
import '../../services/egais_stock.dart';
import '../../services/firestore_service.dart';
import '../../services/scanner_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';

/// Вскрытие бутылок ЕГАИС: бармен вскрыл бутылку крепкого или вина —
/// сканирует её акцизную марку, касса показывает, что это за бутылка
/// (из принятой накладной), и по нажатию «Списать» отправляет акт списания
/// именно этой марки. Порции продаются как обычно — в ЕГАИС их не передают.
class EgaisBottlesScreen extends StatefulWidget {
  const EgaisBottlesScreen({super.key, required this.service, required this.employeeName});

  final EgaisUtmService service;
  final String employeeName;

  @override
  State<EgaisBottlesScreen> createState() => _EgaisBottlesScreenState();
}

class _EgaisBottlesScreenState extends State<EgaisBottlesScreen> {
  final _field = TextEditingController();
  final _focus = FocusNode();
  String _mark = '';
  Map<String, dynamic>? _bottle;
  String? _problem;
  String? _done;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // Что ответил ЕГАИС на прошлые списания: отказал — бутылку спишут снова.
    EgaisBottles.applyTickets(widget.service).catchError((Object _) {});
    _loadDue();
  }

  @override
  void dispose() {
    _field.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _check(String raw) async {
    final mark = EgaisBottles.normalizeMark(raw);
    if (mark.isEmpty) return;
    setState(() {
      _busy = true;
      _mark = mark;
      _bottle = null;
      _problem = null;
      _done = null;
    });
    try {
      final r = await EgaisBottles.lookup(mark);
      if (!mounted) return;
      setState(() {
        _bottle = r.bottle;
        _problem = r.problem;
      });
    } catch (e) {
      if (mounted) setState(() => _problem = 'Нет связи с сервером: ${humanError(e, lower: true)}');
    } finally {
      if (mounted) setState(() => _busy = false);
      _field.clear();
      _focus.requestFocus();
    }
  }

  Future<void> _camera() async {
    final code = await showCameraScanner(context, title: 'Акцизная марка');
    if (code != null && mounted) await _check(code);
  }

  /// Накладную принимали в другой программе: марку касса не знает, а бутылка
  /// в торговом зале числится. Показываем, что там есть, — человек выбирает.
  Future<void> _pickFromShop() async {
    final all = (await EgaisStock.stream().first).shop.where((r) => r.product.packed);
    if (!mounted) return;
    final code = EgaisStock.alcCodeOfMark(_mark);
    final own = [for (final r in all) if (r.product.alcCode == code) r];
    final list = own.isEmpty && code == null ? all.toList() : own;
    if (list.isEmpty) {
      setState(() => _problem = code == null
          ? 'Остатков торгового зала в кассе ещё нет. Админ → «Склад» → «Ещё» → «Остатки ЕГАИС» → «Запросить остатки».'
          : 'Продукции с алкокодом $code в торговом зале не числится. Запросите остатки ЕГАИС заново или проверьте, переведена ли она в зал.');
      return;
    }
    final rest = await showModalBottomSheet<EgaisRest>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) => SafeArea(
        top: false,
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(8, 0, 8, 12), children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text('Что это за бутылка?', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
          ),
          for (final r in list)
            ListTile(
              minTileHeight: 56,
              title: Text(r.name),
              subtitle: Text('${r.product.capacity.isEmpty ? '' : '${r.product.capacity} л, '.replaceAll('.', ',')}в зале: ${EgaisStock.qtyOf(r.quantity)}'),
              onTap: () => Navigator.pop(ctx, r),
            ),
        ]),
      ),
    );
    if (rest == null || !mounted) return;
    try {
      await EgaisStock.adopt(_mark, rest);
      if (mounted) await _check(_mark);
    } catch (e) {
      if (mounted) setState(() => _problem = humanError(e));
    }
  }

  Future<void> _writeOff() async {
    final b = _bottle;
    if (b == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Списать вскрытую бутылку?'),
        content: Text('${b['name']}${_volume(b)}\n\nВ ЕГАИС уйдёт акт списания «Реализация» с маркой этой бутылки. '
            'Отменить его нельзя — списывайте только ту бутылку, которую правда вскрыли.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Списать')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      final text = await EgaisBottles.open(widget.service, _mark, employeeName: widget.employeeName);
      if (mounted) {
        setState(() {
          _done = text;
          _bottle = null;
          _problem = null;
        });
        _loadDue();
      }
    } catch (e) {
      if (mounted) setState(() => _problem = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
      _focus.requestFocus();
    }
  }

  static String _volume(Map<String, dynamic> b) {
    final parts = [
      if ('${b['capacity'] ?? ''}'.isNotEmpty) '${b['capacity']} л'.replaceAll('.', ','),
      if ('${b['abv'] ?? ''}'.isNotEmpty) '${b['abv']}%'.replaceAll('.', ','),
    ];
    return parts.isEmpty ? '' : ' · ${parts.join(' · ')}';
  }

  Widget _howTo() => Card(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Как списывать', style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 6),
            const Text('1. Вскрыли бутылку крепкого или вина — сразу, в тот же день, отсканируйте её акцизную марку.\n'
                '2. Проверьте название и объём — это бутылка из принятой накладной.\n'
                '3. Нажмите «Списать». Уходит акт именно по этой марке.\n'
                'Порции (50 мл, бокал) продавайте как обычно: в ЕГАИС они не передаются. Пиво сюда не нужно.'),
          ]),
        ),
      );

  Widget _result() {
    if (_busy) return const Padding(padding: EdgeInsets.all(16), child: LinearProgressIndicator());
    if (_done != null) {
      return Card(
        color: AppColors.wash(AppColors.success, 0.12),
        child: ListTile(
            leading: Icon(Icons.check_circle, color: AppColors.success), title: Text(_done!, key: const ValueKey('egais-done'))),
      );
    }
    final b = _bottle;
    if (b == null && _problem == null) return const SizedBox.shrink();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (b != null) ...[
            Text('${b['name']}', style: Theme.of(context).textTheme.titleMedium),
            Text('Алкокод ${b['alcCode']}${_volume(b)}', style: TextStyle(color: AppColors.textMuted)),
            Text(
                b['waybillNo'] == null
                    ? 'Из остатков ЕГАИС'
                    : 'Накладная № ${b['waybillNo']} от ${b['waybillDate']}${'${b['shipper'] ?? ''}'.isEmpty ? '' : ' · ${b['shipper']}'}',
                style: TextStyle(color: AppColors.textMuted)),
            const SizedBox(height: 8),
          ],
          if (_problem != null)
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_problem!, key: const ValueKey('egais-problem'), style: TextStyle(color: AppColors.danger)),
              if (b == null && EgaisBottles.markProblem(_mark) == null)
                TextButton.icon(
                  key: const ValueKey('egais-from-shop'),
                  onPressed: _pickFromShop,
                  icon: const Icon(Icons.storefront_outlined),
                  label: const Text('Найти в остатках торгового зала'),
                ),
            ])
          else
            FilledButton.icon(
              key: const ValueKey('egais-writeoff'),
              onPressed: _writeOff,
              icon: const Icon(Icons.local_bar_outlined),
              label: const Text('Списать вскрытую бутылку'),
            ),
        ]),
      ),
    );
  }

  Widget _today() {
    final now = DateTime.now();
    return StreamBuilder<List<Map<String, dynamic>>>(
      stream: EgaisBottles.openedSince(DateTime(now.year, now.month, now.day)),
      builder: (context, snap) {
        final list = snap.data ?? const [];
        if (list.isEmpty) return const SizedBox.shrink();
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 16, 4, 6),
            child: Text('Сегодня вскрыто: ${list.length}', style: Theme.of(context).textTheme.titleSmall),
          ),
          for (final b in list)
            ListTile(
              dense: true,
              contentPadding: const EdgeInsets.symmetric(horizontal: 4),
              leading: Icon(
                  b['rejected'] != null
                      ? Icons.error_outline
                      : b['status'] == 'writtenOff'
                          ? Icons.check
                          : Icons.hourglass_top,
                  color: b['rejected'] != null
                      ? AppColors.danger
                      : b['status'] == 'writtenOff'
                          ? AppColors.success
                          : AppColors.warning),
              title: Text('${b['name']}${_volume(b)}'),
              subtitle: Text(b['rejected'] != null
                  ? 'ЕГАИС не провёл: ${b['rejected']}. Отсканируйте марку и спишите снова'
                  : '${_time(b['openedAt'])} · ${b['openedBy'] ?? ''}${b['proved'] == true ? ' · ЕГАИС подтвердил' : ''}'),
            ),
        ]);
      },
    );
  }

  static String _time(Object? ms) {
    if (ms is! num) return '';
    final d = DateTime.fromMillisecondsSinceEpoch(ms.toInt());
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  List<EgaisDue> _due = const [];
  Future<void> _loadDue() async {
    try {
      final items = await FirestoreService().inventoryItemsStream().first.timeout(const Duration(seconds: 10));
      final due = await EgaisDue.load(items);
      if (mounted) setState(() => _due = due);
    } catch (_) {/* подсказка необязательна */}
  }

  Widget _dueCard() => Container(
        key: const ValueKey('egais-due'),
        margin: const EdgeInsets.only(top: 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(color: AppColors.wash(AppColors.warning, .12), borderRadius: BorderRadius.circular(16)),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Похоже, вскрыли, а не отметили', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          for (final d in _due.take(8)) Text('${d.name}: ${d.bottles} бут.', style: const TextStyle(fontSize: 14, height: 1.4)),
          const SizedBox(height: 6),
          Text('По продажам этих бутылок на складе уже нет. Отсканируйте марки пустых бутылок.',
              style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Вскрытие бутылок ЕГАИС')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _howTo(),
          if (_due.isNotEmpty) _dueCard(),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: TextField(
                key: const ValueKey('egais-mark'),
                controller: _field,
                focusNode: _focus,
                autofocus: true,
                decoration: const InputDecoration(
                  labelText: 'Акцизная марка',
                  hintText: 'Сканер или вставьте код марки',
                  prefixIcon: Icon(Icons.qr_code_scanner),
                ),
                onSubmitted: _check,
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filledTonal(
              tooltip: 'Камерой',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: _busy ? null : _camera,
              icon: const Icon(Icons.photo_camera_outlined),
            ),
          ]),
          const SizedBox(height: 8),
          _result(),
          _today(),
        ],
      ),
    );
  }
}
