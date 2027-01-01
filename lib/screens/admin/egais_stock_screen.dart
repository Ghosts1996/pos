import 'dart:async';

import 'package:flutter/material.dart';

import '../../data/server_clock.dart';
import '../../models/inventory_models.dart';
import '../../services/egais_bottles.dart';
import '../../services/egais_service.dart';
import '../../services/egais_stock.dart';
import '../../services/firestore_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/egais_invoice.dart';
import '../../utils/human_error.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/data_wait.dart';
import '../../widgets/egais_marks_list.dart';
import '../../widgets/empty_state_card.dart';
import '../../widgets/list_search_field.dart';
import 'receiving_screen.dart';

const _tab = [FontFeature.tabularFigures()];

String _when(DateTime d) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${two(d.day)}.${two(d.month)} в ${two(d.hour)}:${two(d.minute)}';
}

String _about(EgaisProduct p) => [
      if (p.packed && p.capacity.isNotEmpty) '${EgaisStock.qtyOf(num.tryParse(p.capacity.replaceAll(',', '.')) ?? 0)} л',
      if (p.alcVolume.isNotEmpty) '${EgaisStock.qtyOf(num.tryParse(p.alcVolume.replaceAll(',', '.')) ?? 0)} %',
      if (!p.packed) 'разливное',
    ].join(', ');

String _qty(EgaisRest r) => r.product.packed ? '${EgaisStock.qtyOf(r.quantity)} бут.' : '${EgaisStock.qtyOf(r.quantity)} дал';

/// Касса · Админ · «Склад» → «Ещё» → «Остатки ЕГАИС» (только SaaS, просьба
/// владельца 01.01.2027): что числится за заведением в ЕГАИС — на складе по
/// справкам А и Б и в торговом зале — и сходится ли это со складом кассы.
class EgaisStockScreen extends StatefulWidget {
  const EgaisStockScreen({super.key, required this.service});
  final EgaisUtmService? service;

  @override
  State<EgaisStockScreen> createState() => _EgaisStockScreenState();
}

class _EgaisStockScreenState extends State<EgaisStockScreen> {
  late final _view = EgaisStock.stream();
  late final _items = FirestoreService().inventoryItemsStream();
  String _q = '';
  EgaisStockView _last = const EgaisStockView();
  Timer? _poll;
  int _page = 0;
  bool _busy = false, _collecting = false;
  String? _problem;

  DateTime get _now => ServerClock.now() ?? DateTime.now();

  @override
  void initState() {
    super.initState();
    _collect();
    _poll = Timer.periodic(const Duration(seconds: 20), (_) {
      if (_last.anyWaiting(_now)) _collect(quiet: true);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _collect({bool quiet = false}) async {
    final utm = widget.service;
    if (utm == null || _collecting) return;
    _collecting = true;
    try {
      final n = await EgaisStock.collect(utm);
      if (!mounted) return;
      setState(() => _problem = null);
      if (n > 0) _say('По маркам из ЕГАИС записано бутылок: $n');
    } catch (e) {
      if (mounted && !quiet) setState(() => _problem = humanError(e));
    } finally {
      _collecting = false;
    }
  }

  void _say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _ask() async {
    setState(() => _busy = true);
    try {
      await EgaisStock.ask(widget.service!);
      if (mounted) setState(() => _problem = null);
    } catch (e) {
      if (mounted) setState(() => _problem = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _askForms(EgaisStockView v) async {
    setState(() => _busy = true);
    try {
      final total = v.formsToAsk(_now).length, n = await EgaisStock.askForms(widget.service!, v);
      if (!mounted) return;
      setState(() => _problem = null);
      _say(n < total
          ? 'Запросили справок: $n из $total. Придут ответы — нажмите ещё раз.'
          : 'Запросили справок: $n. Ответы придут за несколько минут.');
    } catch (e) {
      if (mounted) setState(() => _problem = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AppBackdrop(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(backgroundColor: Colors.transparent, title: const Text('Остатки ЕГАИС')),
          body: StreamBuilder<EgaisStockView>(
            stream: _view,
            builder: (context, v) => StreamBuilder<List<InventoryItem>>(
              stream: _items,
              builder: (context, i) {
                if (!v.hasData || !i.hasData) return DataWait(v.error ?? i.error);
                _last = v.data!;
                return _body(v.data!, EgaisMatch.build(v.data!, i.data!));
              },
            ),
          ),
        ),
      );

  Widget _body(EgaisStockView v, List<EgaisMatch> matches) {
    final q = _q;
    List<EgaisRest> only(List<EgaisRest> l) =>
        [for (final r in l) if (searchMatches(q, [r.name, r.product.alcCode, r.f1RegId, r.f2RegId])) r];
    final empty = v.warehouseAt == null && v.shopAt == null;
    final bad = matches.where((m) => !m.same).length;
    final rows = <Widget>[
      if (_page == 0)
        for (final r in only(v.warehouse)) _row(r.name, _about(r.product), _qty(r), note: _note(v, r), onTap: () => _open(r))
      else if (_page == 1)
        for (final r in only(v.shop))
          _row(r.name, _about(r.product), _qty(r),
              onTap: !r.product.packed
                  ? null
                  : () => showEgaisMarks(context,
                      title: r.name,
                      note: 'Марок этих бутылок касса пока не знает. Запросите их на вкладке «Склад» у этой продукции или отсканируйте при вскрытии.',
                      bottles: EgaisBottles.where(alcCode: r.product.alcCode)))
      else
        for (final m in matches) if (searchMatches(q, [m.rest.name, m.rest.product.alcCode])) _match(m),
    ];
    return ListView(padding: centeredListPadding(context, maxWidth: 760, horizontal: 14, top: 4, bottom: 28), children: [
      _head(v),
      if (!empty) ...[
        const SizedBox(height: 14),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final (n, t) in [(0, 'Склад, ${v.warehouse.length}'), (1, 'Торговый зал, ${v.shop.length}'), (2, bad == 0 ? 'Сверка' : 'Сверка, $bad')])
            ChoiceChip(key: ValueKey('egais-page-$n'), label: Text(t), selected: _page == n, onSelected: (_) => setState(() => _page = n)),
        ]),
        const SizedBox(height: 12),
        ListSearchField(hint: 'Название, алкокод или справка', onChanged: (t) => setState(() => _q = t)),
        const SizedBox(height: 10),
        if (_page == 2) _matchHead(matches, v),
        if (rows.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 28),
            child: Text(q.isNotEmpty ? 'Ничего не нашлось' : 'Здесь пусто: в ЕГАИС ничего не числится', textAlign: TextAlign.center, style: TextStyle(color: AppColors.textMuted)),
          )
        else
          RaisedPanel(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(children: [
              for (var i = 0; i < rows.length; i++) ...[if (i > 0) Divider(height: 1, indent: 18, endIndent: 18, color: AppColors.border), rows[i]],
            ]),
          ),
      ] else
        const Padding(
          padding: EdgeInsets.only(top: 14),
          child: EmptyStateCard(
            icon: Icons.liquor_outlined,
            title: 'Остатков ещё нет',
            text: 'Нажмите «Запросить остатки». ЕГАИС отвечает через несколько минут, список появится сам.',
          ),
        ),
    ]);
  }

  Widget _head(EgaisStockView v) {
    final waiting = v.isWaiting(_now);
    final at = v.warehouseAt ?? v.shopAt;
    final muted = TextStyle(fontSize: 14, height: 1.4, color: AppColors.textMuted);
    return RaisedPanel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(
          waiting
              ? 'Ждём ответ ЕГАИС. Обычно это несколько минут, экран можно закрыть.'
              : at == null
                  ? 'Касса спросит у ЕГАИС, что числится на складе и в торговом зале.'
                  : 'Ответ ЕГАИС получен ${_when(at)}',
          style: muted,
        ),
        for (final t in [if (v.refused.isNotEmpty && !waiting) 'ЕГАИС отказал: ${v.refused}', if (_problem != null) _problem!])
          Padding(padding: const EdgeInsets.only(top: 8), child: Text(t, key: const ValueKey('egais-stock-problem'), style: TextStyle(fontSize: 14, color: AppColors.danger))),
        const SizedBox(height: 14),
        if (waiting)
          const LinearProgressIndicator()
        else
          FilledButton.icon(
            key: const ValueKey('egais-stock-ask'),
            onPressed: widget.service == null || _busy ? null : _ask,
            icon: const Icon(Icons.sync_rounded),
            label: const Text('Запросить остатки'),
          ),
        if (!waiting && widget.service != null && v.formsToAsk(_now).isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: OutlinedButton.icon(
              key: const ValueKey('egais-forms-ask'),
              onPressed: _busy ? null : () => _askForms(v),
              icon: const Icon(Icons.description_outlined),
              label: Text('Запросить справки А и Б: ${v.formsToAsk(_now).length}', textAlign: TextAlign.center),
            ),
          ),
        if (widget.service == null)
          Padding(padding: const EdgeInsets.only(top: 10), child: Text('ЕГАИС не подключён: Админ → «Интеграции» → «ЕГАИС».', style: muted)),
      ]),
    );
  }

  String _note(EgaisStockView v, EgaisRest r) {
    final m = v.moveOf(r.f2RegId);
    if (m == null || m['restAt'] != EgaisStock.restAtOf(r)) return '';
    if (m['failed'] != null) return 'В зал не перевели: ${m['failed']}';
    if (m['unsure'] == true) return 'УТМ не ответил, прошёл ли перевод. Запросите остатки';
    return m['done'] == true ? 'Переведено в зал. Запросите остатки заново' : 'Перевод в зал отправлен';
  }

  Widget _row(String name, String about, String qty, {String note = '', VoidCallback? onTap, Color? color}) => ListTile(
        minTileHeight: 62,
        contentPadding: const EdgeInsets.symmetric(horizontal: 18),
        title: Text(name, maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, height: 1.25)),
        subtitle: Text([about, note].where((x) => x.isNotEmpty).join('\n'), style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
        trailing: Text(qty, style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, fontFeatures: _tab, color: color ?? AppColors.textPrimary)),
        onTap: onTap,
      );

  Widget _matchHead(List<EgaisMatch> all, EgaisStockView v) {
    final missing = [for (final m in all) if (m.item == null) m];
    final text = all.every((m) => m.same)
        ? 'Склад кассы и ЕГАИС сходятся.'
        : 'Справа — сколько числится в ЕГАИС, склад и зал вместе. Под названием — сколько в кассе. Разница меньше бутылки — это начатая, так и должно быть.';
    return Padding(
      padding: const EdgeInsets.only(bottom: 12, left: 4, right: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(text, style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted)),
        if (missing.isNotEmpty) ...[
          const SizedBox(height: 10),
          OutlinedButton.icon(
            key: const ValueKey('egais-stock-add'),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => ReceivingScreen(doc: invoiceFromRests(missing, _now)))),
            icon: const Icon(Icons.inventory_2_outlined),
            label: Text('Поставить на склад кассы: ${missing.length}'),
          ),
        ],
      ]),
    );
  }

  Widget _match(EgaisMatch m) {
    final unit = m.rest.product.packed ? 'бут.' : 'л';
    String n(num v) => EgaisStock.qtyOf(num.parse(v.toStringAsFixed(1)));
    return _row(
      m.rest.name,
      m.item == null
          ? 'На складе кассы такого продукта нет'
          : m.kassa == null
              ? 'В кассе «${m.item!.name}» учтён в других единицах — сравните сами'
              : 'В кассе: ${n(m.kassa!)} $unit, ${m.same ? 'сходится' : m.kassa! > m.egais ? 'в кассе больше на ${n(m.kassa! - m.egais)}' : 'в кассе меньше на ${n(m.egais - m.kassa!)}'}',
      '${n(m.egais)} $unit',
      color: m.same ? AppColors.success : AppColors.warning,
    );
  }

  Future<void> _open(EgaisRest r) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => _RestSheet(rest: r, view: EgaisStock.stream(), service: widget.service),
    );
  }
}

/// Строка склада: справки А и Б, марки бутылок, перевод в торговый зал.
class _RestSheet extends StatefulWidget {
  const _RestSheet({required this.rest, required this.view, required this.service});
  final EgaisRest rest;
  final Stream<EgaisStockView> view;
  final EgaisUtmService? service;

  @override
  State<_RestSheet> createState() => _RestSheetState();
}

class _RestSheetState extends State<_RestSheet> {
  late final _bottles = EgaisBottles.where(f2RegId: widget.rest.f2RegId);
  late final _acts = EgaisBottles.acts();
  late final _qty = TextEditingController(text: EgaisStock.qtyOf(widget.rest.quantity));
  bool _busy = false;
  String? _said, _bad;

  EgaisRest get r => widget.rest;

  @override
  void dispose() {
    _qty.dispose();
    super.dispose();
  }

  Future<void> _do(Future<String> Function() run) async {
    setState(() {
      _busy = true;
      _said = _bad = null;
    });
    try {
      final t = await run();
      if (mounted) setState(() => _said = t);
    } catch (e) {
      if (mounted) setState(() => _bad = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<EgaisStockView>(
        stream: widget.view,
        builder: (context, s) {
          final v = s.data ?? const EgaisStockView();
          final on = widget.service != null && !_busy;
          final now = ServerClock.now() ?? DateTime.now();
          return SafeArea(
            top: false,
            child: Padding(
              padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
              child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(20, 0, 20, 20), children: [
                Text(r.name, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, height: 1.2)),
                const SizedBox(height: 4),
                Text([_about(r.product), 'алкокод ${r.product.alcCode}'].where((x) => x.isNotEmpty).join(', '), style: TextStyle(color: AppColors.textMuted)),
                for (final (t, id) in [('Справка А', r.f1RegId), ('Справка Б', r.f2RegId)])
                  if (id.isNotEmpty) _form(t, id, v, on: on, waiting: EgaisStock.waiting(v.formAsk(id), now)),
                if (r.product.packed && r.f2RegId.isNotEmpty) _marks(v, on: on, waiting: EgaisStock.waiting(v.marksOf(r.f2RegId), now)),
                if (r.f2RegId.isNotEmpty) _move(v, on: on),
                if (_busy) const Padding(padding: EdgeInsets.only(top: 14), child: LinearProgressIndicator()),
                for (final (t, c) in [(_said, AppColors.success), (_bad, AppColors.danger)])
                  if (t != null) Padding(padding: const EdgeInsets.only(top: 14), child: Text(t, style: TextStyle(color: c, height: 1.35))),
              ]),
            ),
          );
        },
      );

  Widget _block(String title, List<Widget> children) => Padding(
        padding: const EdgeInsets.only(top: 18),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700)),
          ...children,
        ]),
      );

  Widget _muted(String t) => Padding(padding: const EdgeInsets.only(top: 4), child: Text(t, style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted)));

  Widget _form(String title, String id, EgaisStockView v, {required bool on, required bool waiting}) {
    final f = v.forms[id], failed = v.formAsk(id)?['failed'];
    return _block(title, [
      SelectableText(id, style: TextStyle(fontSize: 13.5, color: AppColors.textMuted, fontFeatures: _tab)),
      if (f != null && f.isNotEmpty)
        for (final e in f.entries)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text.rich(TextSpan(children: [TextSpan(text: '${e.key}: ', style: TextStyle(color: AppColors.textMuted)), TextSpan(text: e.value)]), style: const TextStyle(fontSize: 14, height: 1.35)),
          )
      else if (waiting)
        _muted('Ждём ответ ЕГАИС, появится здесь само')
      else ...[
        if (failed != null) _muted('ЕГАИС отказал: $failed'),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: ValueKey('egais-form-$id'),
            style: TextButton.styleFrom(padding: EdgeInsets.zero, minimumSize: const Size(48, 48)),
            onPressed: on
                ? () => _do(() async {
                      await EgaisStock.askForm(widget.service!, id);
                      return 'Запрос отправлен. Ответ придёт через несколько минут.';
                    })
                : null,
            child: const Text('Показать содержание'),
          ),
        ),
      ],
    ]);
  }

  Widget _marks(EgaisStockView v, {required bool on, required bool waiting}) => StreamBuilder(
        stream: _bottles,
        builder: (context, s) {
          final bottles = s.data ?? const <Map<String, dynamic>>[];
          final live = bottles.where((b) => b['status'] != 'writtenOff').length;
          final a = v.marksOf(r.f2RegId);
          return _block('Акцизные марки', [
            _muted(live >= r.quantity
                ? 'Касса знает марки всех бутылок — их можно списывать при вскрытии.'
                : 'Касса знает марки $live из ${EgaisStock.qtyOf(r.quantity)} бутылок. Без марки вскрытую бутылку не списать.'),
            if (a?['failed'] != null) _muted('ЕГАИС отказал: ${a!['failed']}'),
            if (a?['done'] == true && live < r.quantity) _muted('ЕГАИС передал марок: ${a!['count'] ?? 0}'),
            if (waiting) _muted('Ждём ответ ЕГАИС, бутылки запишутся сами'),
            if (live < r.quantity && !waiting)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: OutlinedButton.icon(
                  key: const ValueKey('egais-marks-ask'),
                  onPressed: on
                      ? () => _do(() async {
                            await EgaisStock.askMarks(widget.service!, r.f2RegId);
                            return 'Марки запрошены. Ответ придёт через несколько минут.';
                          })
                      : null,
                  icon: const Icon(Icons.qr_code_2_rounded),
                  label: const Text('Запросить марки'),
                ),
              ),
            if (bottles.isNotEmpty)
              StreamBuilder<Map<String, dynamic>>(stream: _acts, builder: (_, a) => EgaisMarksList(bottles: bottles, acts: a.data ?? const {})),
          ]);
        },
      );

  Widget _move(EgaisStockView v, {required bool on}) {
    final m = v.moveOf(r.f2RegId);
    final sent = m != null && m['failed'] == null && m['restAt'] == EgaisStock.restAtOf(r);
    return _block('Торговый зал', [
      if (sent)
        _muted(m['unsure'] == true
            ? 'УТМ не ответил: прошёл перевод или нет, покажут свежие остатки. Запросите их заново.'
            : m['done'] == true ? 'ЕГАИС провёл перевод. Запросите остатки заново, чтобы увидеть новое количество.' : 'Перевод отправлен, ждём квитанцию ЕГАИС.')
      else ...[
        _muted('Вскрытые бутылки списывают только из торгового зала.'),
        if (m?['failed'] != null) _muted('Прошлый перевод ЕГАИС не провёл: ${m!['failed']}'),
        const SizedBox(height: 10),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(
            width: 112,
            child: TextField(
              key: const ValueKey('egais-move-qty'),
              controller: _qty,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: InputDecoration(labelText: r.product.packed ? 'Бутылок' : 'Декалитров'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton(
              key: const ValueKey('egais-move'),
              onPressed: on ? () => _do(() => EgaisStock.moveToShop(widget.service!, r, num.tryParse(_qty.text.trim().replaceAll(',', '.')) ?? 0)) : null,
              child: const Text('В торговый зал', textAlign: TextAlign.center),
            ),
          ),
        ]),
      ],
    ]);
  }
}
