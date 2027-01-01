import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../../build_info.dart';
import '../../models/inventory_models.dart';
import '../../services/app_lock.dart';
import '../../services/egais_service.dart';
import '../../services/firestore_service.dart';
import '../../services/gateway_api.dart';
import '../../services/invoice_photo_service.dart';
import '../../services/people_directory.dart';
import '../../services/receipts_journal.dart';
import '../../services/receiving_draft.dart';
import '../../services/scanner_service.dart';
import '../../services/vet_certificates.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../../utils/invoice_code.dart';
import '../../utils/money.dart';
import '../../utils/parse.dart';
import '../../utils/stock_codes.dart';
import '../../utils/scan_code.dart';
import '../../widgets/editor_parts.dart';
import '../../widgets/egais_setup_sheet.dart';
import '../../widgets/receiving_line.dart';
import '../../widgets/scan_resolver.dart';
import '../../widgets/stock_picker.dart';
import '../../widgets/supplier_pay.dart';
import 'egais_waybills_screen.dart';
import 'receipts_journal_screen.dart';
import '../../utils/ask_date.dart';

/// Приход товара (касса, только SaaS): Админ → Склад → «Приход товара».
///
/// Сканер или камера узнают, что привезли, и считают упаковки; накладная —
/// по фото, из ЕГАИС, по QR ветсертификата или вручную. Строки можно
/// поправить, потом «Провести приход» — остатки, средняя цена закупки, сроки
/// годности и коды упаковок записываются разом.
class ReceivingScreen extends StatefulWidget {
  /// Готовые строки: принятая накладная ЕГАИС. null — начинаем с чистого листа.
  final InvoiceDoc? doc;

  /// Код, с которого начать: QR ветсертификата отсканировали на складе.
  final String? scan;
  const ReceivingScreen({super.key, this.doc, this.scan});

  @override
  State<ReceivingScreen> createState() => _ReceivingScreenState();
}

/// Что сканировали последним — чтобы два кода одной упаковки не посчитать дважды.
typedef _Last = ({String itemId, bool once, DateTime at});

class _ReceivingScreenState extends State<ReceivingScreen> {
  final _fs = FirestoreService();
  final _scroll = ScrollController();
  StreamSubscription<List<InventoryItem>>? _sub;
  List<InventoryItem>? _stock;
  Map<String, InventoryItem> _byId = const {};
  late InvoiceDoc? _doc = widget.doc;
  (InvoiceDoc, DateTime)? _saved;
  bool _reading = false, _posting = false, _dup = false;

  /// Накладная ЕГАИС на товар, который уже поставили на склад сами.
  bool _linkOnly = false;

  /// Строк этой накладной уже связано со складом — в приход не идут.
  int _linked = 0;
  StreamSubscription<Object?>? _shiftSub;
  String? _shift, _asked;
  double _advance = 0;
  int? _term;
  String? _error;
  ScanNote? _note;
  Timer? _noteTimer, _draftTimer;
  InvoiceLine? _fresh;
  _Last? _last;
  Future<void> _queue = Future.value();

  /// Черновик ведём только у прихода, начатого здесь: накладная ЕГАИС
  /// никуда не денется — её откроют снова.
  bool get _drafts => widget.doc == null;

  @override
  void initState() {
    super.initState();
    _sub = _fs.inventoryItemsStream().listen(_onStock, onError: (Object _) {});
    _shiftSub = _fs.openShiftStream().listen((s) {
      if (mounted) setState(() => _shift = s?.id);
    }, onError: (Object _) {});
    unawaited(_askSupplier());
    if (_drafts) {
      ReceivingDraft.load().then((d) {
        if (mounted && d != null && _doc == null) setState(() => _saved = d);
      });
    } else {
      _checkDup();
    }
  }

  void _onStock(List<InventoryItem> items) {
    if (!mounted) return;
    final first = _stock == null;
    setState(() {
      _stock = items;
      _byId = {for (final i in items) if (i.active) i.id: i};
      if (first && widget.doc != null) widget.doc!.matchTo(items);
    });
    if (first && widget.scan != null) _onHid(widget.scan!);
  }

  @override
  void dispose() {
    _shiftSub?.cancel();
    _sub?.cancel();
    _noteTimer?.cancel();
    if (_draftTimer?.isActive ?? false) {
      _draftTimer!.cancel();
      if (_doc != null) unawaited(ReceivingDraft.save(_doc!));
    }
    _scroll.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ строки

  /// Строки изменились: перерисовать и отложить черновик.
  void _touch([VoidCallback? change]) {
    if (!mounted) return;
    setState(() => change?.call());
    if (!_drafts) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(const Duration(milliseconds: 600), () {
      if (_doc != null) unawaited(ReceivingDraft.save(_doc!));
    });
  }

  void _start(InvoiceDoc doc) {
    _error = null;
    _dup = _linkOnly = false;
    _linked = 0;
    _saved = null;
    _doc = doc;
    _touch();
    unawaited(_askSupplier());
  }

  Future<void> _checkDup() async {
    final doc = _doc;
    if (doc == null) return;
    final dropped = await InvoicePhotoService.dropLinked(doc);
    final dup = await InvoicePhotoService.alreadyPosted(doc);
    if (mounted && (dup || dropped > 0)) {
      setState(() {
        _dup = dup;
        _linked = dropped;
      });
    }
  }

  void _show(ScanNote note) {
    note.ok ? HapticFeedback.mediumImpact() : HapticFeedback.heavyImpact();
    SystemSound.play(note.ok ? SystemSoundType.click : SystemSoundType.alert);
    _noteTimer?.cancel();
    _noteTimer = Timer(Duration(seconds: note.ok ? 3 : 7), () {
      if (mounted) setState(() => _note = null);
    });
    setState(() => _note = note);
  }

  // ------------------------------------------------------------ сканер

  /// «Пистолет»: коды приходят быстрее, чем касса отвечает, — по очереди.
  void _onHid(String raw) {
    _queue = _queue.then((_) async {
      if (!mounted) return;
      final note = await _accept(context, raw);
      if (mounted && note != null) _show(note);
    });
  }

  Future<void> _camera() => showCameraScannerLoop(context, title: 'Приход товара', onCode: (ctx, raw) => _accept(ctx, raw, camera: true));

  Future<ScanNote?> _accept(BuildContext ctx, String raw, {bool camera = false}) async {
    final stock = _stock;
    if (stock == null) return const ScanNote('Склад ещё загружается — отсканируйте ещё раз', ok: false);
    final code = ScanCode.parse(raw);
    if (code.kind == ScanKind.vet) return _fromVet(code.uuid);
    // Код с накладной, счёта или чека: заполняем шапку, товара в нём нет.
    final paper = code.kind == ScanKind.barcode ? null : InvoiceCode.parse(raw);
    if (paper != null && (paper.memo.isNotEmpty || paper.number.toUpperCase().startsWith('TTN'))) {
      final doc = _doc ?? InvoiceDoc.scan();
      final got = await InvoicePhotoService.fillHead(doc, paper);
      if (!mounted) return null;
      if (_doc == null) {
        _start(doc);
      } else {
        _touch();
        unawaited(_askSupplier());
      }
      unawaited(_checkDup());
      return ScanNote('Накладная: $got', ok: true);
    }
    if (_doc?.hasMark(code) ?? false) return const ScanNote('Эта упаковка уже посчитана', ok: false);
    try {
      // Товар может быть понятен из самой накладной: алкокод, GTIN.
      final (known, _) = await identifyScan(code);
      final line = _doc?.lineFor(known), own = _byId[line?.itemId];
      if (line != null && own == null) {
        _doc!.addKnown(line, known);
        _fresh = line;
        _touch();
        return _counted(line);
      }
      if (!ctx.mounted) return null;
      final found = await resolveScan(ctx, known, stock, service: _fs, known: own, pack: own == null ? null : line!.perOne(own));
      if (found == null || found.qty == null || !mounted) return null;
      return _count(known, found.item, found.qty!, camera: camera);
    } catch (e) {
      return ScanNote(scanErrorText(e), ok: false);
    }
  }

  ScanNote? _count(ScanCode code, InventoryItem item, double qty, {required bool camera}) {
    // Код могли привязать только что — склад пришлёт его мигом позже.
    _stock = [for (final i in _stock!) i.id == item.id ? item : i, if (!_byId.containsKey(item.id)) item];
    _byId = {..._byId, item.id: item};
    final doc = _doc ?? InvoiceDoc.scan();
    final now = DateTime.now(), last = _last;
    _last = (itemId: item.id, once: code.once, at: now);
    // На упаковке рядом штрихкод и код маркировки: камера видит сначала
    // один, потом другой. Это одна упаковка — запоминаем номер, не считаем.
    if (camera && last != null && last.itemId == item.id && last.once != code.once && now.difference(last.at) < const Duration(seconds: 3)) {
      if (code.once) {
        for (final l in doc.lines) {
          if (l.itemId == item.id && !l.skip) {
            l.marks.add(code.onceKey);
            break;
          }
        }
      }
      return null;
    }
    final line = doc.addScan(code, item, qty);
    if (line == null) return const ScanNote('Эта упаковка уже посчитана', ok: false);
    if (_doc == null) _start(doc);
    _fresh = line;
    _touch();
    return _counted(line);
  }

  /// «Кола 0,33 · 12 шт» — и список к началу, где эта строка.
  ScanNote _counted(InvoiceLine line) {
    if (_scroll.hasClients) _scroll.animateTo(0, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    final item = _byId[line.itemId], unit = lineUnit(line, item).label;
    final name = item?.name ?? line.name;
    return ScanNote(line.fixed
        ? '$name · отсканировано ${qtyText(line.scanned)} из ${qtyText(line.qty)} $unit'
        : '$name · ${qtyText(line.qty)} $unit');
  }

  // ------------------------------------------------- ветсертификат

  Future<ScanNote?> _fromVet(String uuid) async {
    if (_doc?.lines.any((l) => l.vet == uuid) ?? false) return const ScanNote('Этот ветсертификат уже добавлен', ok: false);
    setState(() => _reading = true);
    try {
      final cert = await VetCertificates.load(uuid);
      if (await InvoicePhotoService.vetPosted(uuid)) {
        return ScanNote('По этому ветсертификату приход уже проводили: ${cert.line.name}', ok: false);
      }
      if (!mounted) return null;
      final doc = _doc ?? InvoiceDoc.scan();
      final one = InvoiceDoc(lines: [cert.line])..matchTo(_stock ?? const []);
      doc.lines.insert(0, one.lines.first);
      if (doc.supplier.isEmpty) doc.supplier = cert.supplier;
      _fresh = one.lines.first;
      _doc == null ? _start(doc) : _touch();
      return ScanNote('${cert.line.name} · ${qtyText(cert.line.qty)} ${cert.line.unitLabel}${cert.closed ? '. Сертификат уже погашен' : ''}');
    } catch (e) {
      return ScanNote(humanError(e), ok: false);
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  // ------------------------------------------------- накладная по фото

  Future<List<XFile>> _takePhotos(ImageSource source) async {
    final picker = ImagePicker();
    if (source == ImageSource.gallery) {
      final many = await AppLock.instance
          .whileAway(() => picker.pickMultiImage(maxWidth: 2400, maxHeight: 2400, imageQuality: 92, limit: 4));
      return many.take(4).toList();
    }
    final shots = <XFile>[];
    while (shots.length < 4) {
      final photo = await AppLock.instance
          .whileAway(() => picker.pickImage(source: source, maxWidth: 2400, maxHeight: 2400, imageQuality: 92));
      if (photo == null) break;
      shots.add(photo);
      if (shots.length >= 4 || !mounted) break;
      final more = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Страниц: ${shots.length}'),
          content: const Text('Накладная на нескольких листах — снимите следующую страницу. Все страницы читаются вместе.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Ещё страница')),
            FilledButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Распознать')),
          ],
        ),
      );
      if (more != true) break;
    }
    return shots;
  }

  Future<void> _photo(ImageSource source) async {
    final photos = await _takePhotos(source);
    if (photos.isEmpty || !mounted) return;
    setState(() {
      _reading = true;
      _error = null;
    });
    try {
      final doc = await InvoicePhotoService.recognize(photos);
      doc.matchTo(_stock ?? const []);
      if (!mounted) return;
      _start(doc);
      await _checkDup();
    } on GatewayException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = 'Не получилось прочитать накладную. ${humanError(e)}');
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  // ------------------------------------------------------------ правка

  InvoiceLine _blank() => InvoiceLine(name: '', qty: 1, unitLabel: '', price: 0);

  Future<void> _addLine() async {
    final doc = _doc ?? InvoiceDoc.manual();
    final item = await pickStockProduct(context, _active, service: _fs);
    if (item == null || !mounted) return;
    final line = _blank()
      ..name = item.name
      ..itemId = item.id
      ..unit = item.unit
      ..unitLabel = item.unit.label;
    doc.lines.insert(0, line);
    _fresh = line;
    _doc == null ? _start(doc) : _touch();
  }

  List<InventoryItem> get _active =>
      _byId.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  Future<void> _open(InvoiceLine line) async {
    final action = await showLineSheet(context, line, _byId[line.itemId]);
    if (!mounted) return;
    switch (action) {
      case LineAction.remove:
        _remove(line);
      case LineAction.pick:
        await _pickFor(line);
      case LineAction.done || null:
        _touch();
    }
  }

  Future<void> _pickFor(InvoiceLine line) async {
    final item = await pickStockProduct(context, _active, forName: line.name, service: _fs);
    if (item == null || !mounted) return;
    final was = _byId[line.itemId];
    _touch(() {
      line
        ..itemId = item.id
        ..unit = line.unit ?? item.unit
        ..newUnit = null
        ..skip = false;
      if (line.name.trim().isEmpty) line.name = item.name;
      _byId = {..._byId, item.id: item};
    });
    // Сканером ошиблись продуктом — код переезжает к правильному.
    if (was == null || was.id == item.id || line.keys.isEmpty) return;
    for (final key in line.keys) {
      await _fs.bindStockCode(item, key, qty: was.codeQty[key], from: was);
    }
    if (mounted) _show(ScanNote('Код запомнили за «${item.name}»'));
  }

  Future<void> _packFor(InvoiceLine line) async {
    final item = _byId[line.itemId] ?? line.asNew;
    final v = await askPack(context, item, const ScanCode(ScanKind.barcode, raw: ''));
    if (v != null) _touch(() => line.pack = v);
  }

  void _remove(InvoiceLine line) {
    final doc = _doc;
    if (doc == null) return;
    final at = doc.lines.indexOf(line);
    if (at < 0) return;
    _touch(() => doc.lines.removeAt(at));
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(SnackBar(
        content: Text('Убрали: ${line.name.trim().isEmpty ? 'строка без названия' : line.name}'),
        action: SnackBarAction(label: 'Вернуть', onPressed: () => _touch(() => doc.lines.insert(at.clamp(0, doc.lines.length), line))),
      ));
  }

  Future<void> _editHead() async {
    final doc = _doc;
    if (doc == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 640),
      builder: (_) => _HeadSheet(doc: doc, suppliers: _fs.recentSuppliers(), photo: _takePhotos),
    );
    _touch();
    unawaited(_askSupplier());
    await _checkDup();
  }

  Future<void> _reset() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Начать заново?'),
        content: const Text('Строки этого прихода удалятся. Коды, которые касса запомнила, останутся.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Начать заново')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    _draftTimer?.cancel();
    await ReceivingDraft.clear();
    if (mounted) {
      setState(() {
        _doc = null;
        _dup = _linkOnly = false;
        _linked = 0;
        _fresh = null;
      });
    }
  }

  // ------------------------------------------------------------ провести

  /// Товары накладной, что уже лежат на складе, но с ЕГАИС ещё не связаны:
  /// скорее всего их завели руками — приход удвоил бы остаток.
  List<InventoryItem> _likelyThere(InvoiceDoc doc) => doc.via != 'egais' || _linkOnly || _dup
      ? const []
      : {
          for (final l in doc.active)
            if (_byId[l.itemId] case final InventoryItem i when i.quantity > 0 && l.codes.isNotEmpty && !l.codes.any(codesOf(i).contains)) i.id: i,
        }.values.toList();

  Future<void> _link(InvoiceDoc doc) async {
    setState(() => _posting = true);
    try {
      final n = await InvoicePhotoService.link(doc, _byId), left = doc.active.length - n;
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.of(context).pop(true);
      messenger.showSnackBar(SnackBar(
        duration: const Duration(seconds: 6),
        content: Text('Связали товаров: $n. Остатки не изменились, в следующих накладных касса узнает их сама.${left > 0 ? ' Ещё не приняты строки: $left — откройте накладную и проведите их приходом.' : ''}'),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _posting = false);
      _show(ScanNote(e is StateError ? e.message : 'Не получилось связать. ${humanError(e)}', ok: false));
    }
  }

  Future<void> _post() async {
    final doc = _doc;
    if (doc == null || _posting) return;
    if (_linkOnly) return _link(doc);
    if (doc.credit && doc.total <= 0) {
      return _show(const ScanNote('Впишите цены или суммы строк: без них долг поставщику получится 0 ₽', ok: false));
    }
    // Пока проверяли строки, ту же накладную могли провести на другой кассе.
    setState(() => _posting = true);
    final dup = _dup ||
        await InvoicePhotoService.alreadyPosted(doc).timeout(const Duration(seconds: 5), onTimeout: () => false);
    if (!mounted) return;
    setState(() {
      _posting = false;
      _dup = dup;
    });
    if (dup) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Накладная уже проводилась'),
          content: Text('Накладная № ${doc.number} от ${doc.date} уже есть в приходах. Провести ещё раз?'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Провести')),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    setState(() => _posting = true);
    final total = doc.total;
    final vets = [for (final l in doc.active) if (l.vet.isNotEmpty) l.vet];
    try {
      final (n, created) = await InvoicePhotoService.post(doc, _byId, shiftId: _shift ?? '', employeeName: Pd.actorName);
      var used = 0.0;
      if (doc.credit) used = await ReceiptsJournal.useAdvances(doc.supplier, employeeName: Pd.actorName).catchError((Object _) => 0.0);
      _draftTimer?.cancel();
      if (_drafts) await ReceivingDraft.clear();
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      final vetText = vets.isEmpty ? '' : await _closeVets(vets);
      if (!mounted) return;
      Navigator.of(context).pop(true);
      messenger.showSnackBar(SnackBar(
        duration: Duration(seconds: vetText.isEmpty ? 4 : 8),
        content: Text([
          'Приход проведён: строк $n${total > 0 ? ' на ${rub(total)}' : ''}${created > 0 ? ', новых продуктов — $created' : ''}.',
          if (used > 0) 'Зачли предоплату ${rub(used)}.',
          if (vetText.isNotEmpty) vetText,
        ].join(' ')),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _posting = false);
      _show(ScanNote(e is StateError ? e.message : 'Приход не проведён. ${humanError(e)}', ok: false));
    }
  }

  /// Продукцию приняли — сертификаты нужно погасить в «Меркурии».
  Future<String> _closeVets(List<String> uuids) async {
    if (!VetCertificates.canClose) return 'Погасите ветсертификаты: кабинет → «Склад» → «Меркурий».';
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Погасить ветсертификаты?'),
        content: Text('Сертификатов: ${uuids.length}. Продукция принята полностью — «Меркурий» отметит её принятой. '
            'Привезли меньше или не то — откажитесь и оформите расхождение в «Меркурий.ХС».'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Не сейчас')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Погасить')),
        ],
      ),
    );
    if (ok != true) return 'Погасите ветсертификаты в течение рабочего дня.';
    try {
      return await VetCertificates.close(uuids);
    } catch (e) {
      return 'Ветсертификаты не погашены: ${humanError(e, lower: true)}';
    }
  }

  // ------------------------------------------------------------ экран

  @override
  Widget build(BuildContext context) {
    final doc = _doc;
    return HidScannerListener(
      enabled: kSaasMode,
      onCode: _onHid,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Приход товара'),
          actions: [
            if (doc == null)
              IconButton(
                key: const Key('receive-journal'),
                tooltip: 'Журнал поступлений',
                icon: const Icon(Icons.receipt_long_outlined),
                onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const ReceiptsJournalScreen())),
              ),
            if (doc != null && !isWindowsApp)
              IconButton(
                key: const Key('receive-camera'),
                tooltip: 'Сканировать камерой',
                icon: const Icon(Icons.qr_code_scanner_rounded),
                onPressed: _camera,
              ),
            if (doc != null && _drafts)
              IconButton(
                key: const Key('receive-reset'),
                tooltip: 'Начать заново',
                icon: const Icon(Icons.restart_alt_rounded),
                onPressed: _posting ? null : _reset,
              ),
          ],
        ),
        body: _stock == null || _reading
            ? _waiting()
            : CenteredBody(
                maxWidth: 760,
                child: Column(
                  children: [
                    AnimatedSize(
                      duration: const Duration(milliseconds: 180),
                      alignment: Alignment.topCenter,
                      child: _note == null ? const SizedBox(width: double.infinity) : _noteBar(_note!),
                    ),
                    Expanded(child: doc == null ? _sources() : _review(doc)),
                  ],
                ),
              ),
        bottomNavigationBar: doc == null || _stock == null || _reading ? null : _bar(doc),
      ),
    );
  }

  Widget _waiting() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const CircularProgressIndicator(),
            if (_reading) ...[
              const SizedBox(height: 16),
              Text('Читаю документ…\nобычно до минуты',
                  textAlign: TextAlign.center, style: TextStyle(height: 1.4, color: AppColors.textMuted)),
            ],
          ]),
        ),
      );

  Widget _noteBar(ScanNote n) {
    final color = n.ok ? AppColors.success : AppColors.warning;
    return Container(
      key: const Key('receive-note'),
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
      decoration: BoxDecoration(color: AppColors.wash(color, .13), borderRadius: BorderRadius.circular(18)),
      child: Row(children: [
        Icon(n.ok ? Icons.check_circle_rounded : Icons.error_rounded, size: 20, color: color),
        const SizedBox(width: 10),
        Expanded(
          child: Text(n.text, style: TextStyle(fontSize: 14, height: 1.3, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
        ),
      ]),
    );
  }

  Widget _sources() {
    final saved = _saved;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 32),
      children: [
        if (saved != null) _draftCard(saved.$1, saved.$2),
        _scanCard(),
        const SizedBox(height: 10),
        // Без сканера и документа: продукт со склада руками, и без интернета.
        FilledButton.icon(
          key: const Key('receive-manual'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(54)),
          onPressed: _addLine,
          icon: const Icon(Icons.add_rounded, size: 21),
          label: const Text('Добавить продукт'),
        ),
        const SizedBox(height: 22),
        EditorSection(
          title: 'Из документа',
          padding: const EdgeInsets.symmetric(horizontal: 6),
          children: [
            _SourceRow(
              key: const Key('receive-photo'),
              icon: Icons.photo_camera_outlined,
              title: 'Фото накладной',
              text: 'Поставщик, товары и цены прочитаются сами, до 4 страниц',
              onTap: () => _photo(isWindowsApp ? ImageSource.gallery : ImageSource.camera),
            ),
            if (!isWindowsApp)
              _SourceRow(
                key: const Key('receive-gallery'),
                icon: Icons.photo_library_outlined,
                title: 'Готовый снимок',
                text: 'Накладную прислали в чат или на почту',
                onTap: () => _photo(ImageSource.gallery),
              ),
            _SourceRow(
              key: const Key('receive-egais'),
              icon: Icons.wine_bar_outlined,
              title: 'Накладная ЕГАИС',
              text: activeEgaisService == null ? 'Не подключён. Что нужно для подключения' : 'Алкоголь: примите накладную — и сразу на склад',
              onTap: () => activeEgaisService == null
                  ? showEgaisSetup(context)
                  : Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => EgaisWaybillsScreen(service: activeEgaisService!))),
              last: true,
            ),
          ],
        ),
        if (_error != null) Text(_error!, style: TextStyle(height: 1.4, color: AppColors.danger)),
        const EditorHint(
          'Молоко, мясо, рыба: отсканируйте QR на ветсертификате «Меркурия» — товар, вес и срок годности подставятся сами. '
          'Электронные накладные из ЭДО приходят в кабинет: «Склад» → «Приход по накладной».',
          padding: EdgeInsets.symmetric(horizontal: 4),
        ),
      ],
    );
  }

  Widget _scanCard() => Material(
        color: AppColors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22), side: BorderSide(color: AppColors.border)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(children: [
                Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(color: AppColors.wash(AppColors.brass, .16), shape: BoxShape.circle),
                  child: Icon(Icons.qr_code_scanner_rounded, size: 25, color: AppColors.accent),
                ),
                const SizedBox(width: 14),
                const Expanded(
                  child: Text('Сканируйте товар', style: TextStyle(fontSize: 19, height: 1.25, fontWeight: FontWeight.w600)),
                ),
              ]),
              const SizedBox(height: 12),
              Text(
                'Сканер уже ждёт — просто сканируйте упаковки одну за другой. Касса узнаёт штрихкод, «Честный знак», '
                'акцизную марку, короб и этикетку весов.',
                style: TextStyle(fontSize: 13.5, height: 1.4, color: AppColors.textMuted),
              ),
              if (!isWindowsApp) ...[
                const SizedBox(height: 16),
                FilledButton.icon(
                  key: const Key('receive-camera-start'),
                  style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(52), padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12)),
                  onPressed: _camera,
                  icon: const Icon(Icons.photo_camera_rounded, size: 20),
                  label: const Text('Сканировать камерой'),
                ),
              ],
            ],
          ),
        ),
      );

  Widget _draftCard(InvoiceDoc doc, DateTime at) {
    String two(int v) => v.toString().padLeft(2, '0');
    final when = '${two(at.day)}.${two(at.month)} в ${two(at.hour)}:${two(at.minute)}';
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.fromLTRB(16, 14, 10, 8),
      decoration: BoxDecoration(color: AppColors.wash(AppColors.brass, .13), borderRadius: BorderRadius.circular(20)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Есть незаконченный приход', style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
          const SizedBox(height: 3),
          Text(
            ['$when, строк: ${doc.lines.length}', if (doc.supplier.isNotEmpty) doc.supplier].join(' · '),
            style: TextStyle(fontSize: 13, color: AppColors.textMuted),
          ),
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              TextButton(
                key: const Key('receive-draft-drop'),
                style: TextButton.styleFrom(minimumSize: const Size(48, 48), foregroundColor: AppColors.textMuted),
                onPressed: () {
                  unawaited(ReceivingDraft.clear());
                  setState(() => _saved = null);
                },
                child: const Text('Удалить'),
              ),
              TextButton(
                key: const Key('receive-draft-open'),
                style: TextButton.styleFrom(minimumSize: const Size(48, 48), foregroundColor: AppColors.accent),
                onPressed: () {
                  _start(doc);
                  _checkDup();
                },
                child: const Text('Продолжить'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _viaNote(InvoiceDoc doc) => switch (doc.via) {
        'ocr' => 'Прочитано без ИИ — сверьте названия, количество и цены с бумагой. Строки, где числа не сошлись, не попали: добавьте их сами.',
        'text' || 'ai' => 'Прочитано с фото — сверьте количество и цены с бумагой.',
        'order' => 'Строки из вашего заказа. Сверьте количество и цены с накладной — и проводите.',
        'egais' => 'Строки из накладной ЕГАИС. Сканируйте бутылки — касса отметит, все ли приехали.',
        _ => '',
      };

  Widget _review(InvoiceDoc doc) {
    final note = _viaNote(doc);
    final ups = doc.lines.where((l) => (lineJump(l, _byId[l.itemId]) ?? 0) > 5).length;
    return ListView.builder(
      controller: _scroll,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: doc.lines.length + 1,
      itemBuilder: (_, i) {
        if (i == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _headCard(doc),
              if (InvoicePhotoService.egaisRegOf(doc) != null) ..._linkCard(doc),
              const SizedBox(height: 8),
              if (!_linkOnly) ReceivePay(
                doc: doc,
                drawer: _shift != null,
                advance: _advance,
                onMode: (credit, part) => _setCredit(doc, credit, part),
                onChanged: () {
                  setState(() {});
                  _touch();
                },
              ),
              const SizedBox(height: 10),
              // Наверху: в длинной накладной кнопку под строками не найти.
              if (!_linkOnly) Row(children: [
                if (!isWindowsApp) ...[
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('receive-scan'),
                      style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52), padding: const EdgeInsets.symmetric(horizontal: 12)),
                      onPressed: _camera,
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
                      label: const FittedBox(fit: BoxFit.scaleDown, child: Text('Сканировать')),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: FilledButton.icon(
                    key: const Key('receive-add'),
                    style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52), padding: const EdgeInsets.symmetric(horizontal: 12)),
                    onPressed: _addLine,
                    icon: const Icon(Icons.add_rounded, size: 20),
                    label: const FittedBox(fit: BoxFit.scaleDown, child: Text('Добавить продукт')),
                  ),
                ),
              ]),
              if (doc.paper > 0 && doc.total > 0 && (doc.paper - doc.total).abs() >= 0.01)
                EditorHint('На бумаге ${rub(doc.paper)}, в строках ${rub(doc.total)}: ${doc.paper > doc.total ? 'не хватает' : 'лишние'} ${rub((doc.paper - doc.total).abs())}. Проверьте количество и цены.', color: AppColors.danger),
              if (_dup) EditorHint('Эта накладная уже проводилась — проверьте, не второй ли раз.', color: AppColors.danger),
              if (_linked > 0) EditorHint('Уже связано со складом строк: $_linked. Здесь остались те, что ещё не приняты.'),
              if (_linkOnly)
                const EditorHint('Сверху — название из накладной, под ним — ваш товар. Не тот или не нашёлся — нажмите на строку и выберите.')
              else if (note.isNotEmpty)
                EditorHint(note),
              if (doc.credit && doc.total > 0 && doc.active.any((l) => l.sum <= 0)) EditorHint('Есть строки без цены: в долг они не войдут.', color: AppColors.danger),
              if (ups > 0 && !_linkOnly) EditorHint('Подорожало больше чем на 5 %: $ups', color: AppColors.danger),
              const SizedBox(height: 12),
            ],
          );
        }
        final line = doc.lines[i - 1];
        return ReceivingLineCard(
          key: ObjectKey(line),
          line: line,
          item: _byId[line.itemId],
          fresh: identical(line, _fresh),
          linkOnly: _linkOnly,
          onChanged: _touch,
          onOpen: () => _linkOnly ? _pickFor(line) : _open(line),
          onRemove: () => _remove(line),
          onPack: () => _packFor(line),
        );
      },
    );
  }

  /// «В долг» — сразу спрашиваем, у кого взяли: иначе долг потом не найти.
  /// Срок подставляем такой, как этот поставщик давал в прошлый раз.
  Future<void> _setCredit(InvoiceDoc doc, bool credit, bool part) async {
    setState(() {
      doc.credit = credit;
      doc.paidNow = part ? doc.paidNow ?? 0 : null;
      if (credit && !part) doc.fromDrawer = false;
    });
    _touch();
    if (credit && doc.supplier.isEmpty) await _editHead();
    await _askSupplier();
    // Поставщика узнали раньше, чем выбрали «В долг», — срок уже известен.
    if (mounted && doc.credit && doc.payDays == null && _term != null) setState(() => doc.payDays = _term);
  }

  /// Что знаем о поставщике: предоплата у него и срок, который он давал.
  Future<void> _askSupplier() async {
    final doc = _doc, s = doc?.supplier ?? '';
    if (doc == null || s == _asked) return;
    _asked = s;
    _term = null;
    final b = s.isEmpty ? null : await ReceiptsJournal.load(s).then<SupplierBook?>((b) => b).catchError((Object _) => null);
    if (!mounted || _asked != s) return;
    setState(() {
      _advance = b?.free ?? 0;
      _term = b?.term;
      if (doc.credit && doc.payDays == null) doc.payDays = _term;
    });
  }

  /// «Товар уже на складе»: приход не удвоит то, что завели руками.
  List<Widget> _linkCard(InvoiceDoc doc) {
    final there = _likelyThere(doc);
    return [
      const SizedBox(height: 8),
      Material(
        color: AppColors.surface,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: BorderSide(color: AppColors.border)),
        child: SwitchListTile(
          key: const Key('receive-link-only'),
          contentPadding: const EdgeInsets.fromLTRB(16, 4, 12, 4),
          title: const Text('Товар уже стоит на складе', style: TextStyle(fontWeight: FontWeight.w600)),
          subtitle: Text('Свяжем накладную с вашими товарами, количество не прибавим', style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
          value: _linkOnly,
          onChanged: _posting ? null : (v) => setState(() => _linkOnly = v),
        ),
      ),
      if (there.isNotEmpty)
        EditorHint(
          'Уже есть на складе: ${there.take(3).map((i) => '${i.name}, ${qtyText(i.quantity)} ${i.unit.label}').join('; ')}${there.length > 3 ? ' и ещё ${there.length - 3}' : ''}. '
          'Если это те же бутылки, включите переключатель выше, иначе остаток удвоится.',
          color: AppColors.danger,
        ),
    ];
  }

  Widget _headCard(InvoiceDoc doc) {
    final numbered = doc.number.isNotEmpty || doc.date.isNotEmpty;
    return Material(
      color: AppColors.surface,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: BorderSide(color: AppColors.border)),
      child: InkWell(
        key: const Key('receive-head'),
        onTap: _editHead,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(doc.supplier.isEmpty ? 'Поставщик не указан' : doc.supplier,
                    style: TextStyle(
                        fontSize: 15.5,
                        height: 1.25,
                        fontWeight: FontWeight.w600,
                        color: doc.supplier.isEmpty ? AppColors.textMuted : AppColors.textPrimary)),
                const SizedBox(height: 2),
                Text(
                  numbered
                      ? '№ ${doc.number.isEmpty ? '—' : doc.number} от ${doc.date.isEmpty ? '—' : doc.date}${doc.inn.isNotEmpty ? ' · ИНН ${doc.inn}' : ''}'
                      : doc.supplier.isEmpty
                          ? 'Поставщик и номер накладной — если нужны'
                          : 'Номер накладной не указан',
                  style: TextStyle(fontSize: 13, color: AppColors.textMuted),
                ),
              ]),
            ),
            const SizedBox(width: 8),
            Icon(Icons.edit_outlined, size: 20, color: AppColors.accent),
          ]),
        ),
      ),
    );
  }

  Widget _bar(InvoiceDoc doc) {
    final n = _linkOnly ? doc.active.where((l) => _byId[l.itemId] != null).length : doc.active.length, total = doc.total;
    return Material(
      color: AppColors.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(border: Border(top: BorderSide(color: AppColors.border))),
        child: SafeArea(
          top: false,
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                child: Row(children: [
                  if (total > 0 && !_linkOnly) ...[
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.38),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('НА СУММУ', style: AppFonts.overline),
                          const SizedBox(height: 2),
                          Text(rub(total),
                              key: const Key('receive-total'),
                              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, fontFeatures: AppFonts.tabular)),
                        ]),
                      ),
                    ),
                    const SizedBox(width: 14),
                  ],
                  Expanded(
                    child: FilledButton(
                      key: const Key('receive-post'),
                      style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                      onPressed: _posting || n == 0 ? null : _post,
                      child: _posting
                          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                          : FittedBox(fit: BoxFit.scaleDown, child: Text(_linkOnly ? (n == 0 ? 'Выберите товары' : 'Связать товары: $n') : n == 0 ? 'Нет строк' : 'Провести приход · $n')),
                    ),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Строка «откуда взять накладную».
class _SourceRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String text;
  final VoidCallback onTap;
  final bool last;
  const _SourceRow({super.key, required this.icon, required this.title, required this.text, required this.onTap, this.last = false});

  @override
  Widget build(BuildContext context) => InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(border: last ? null : Border(bottom: BorderSide(color: AppColors.palette.divider))),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 66),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(10, 11, 6, 11),
              child: Row(children: [
                Icon(icon, size: 24, color: AppColors.accent),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                    Text(title, style: const TextStyle(fontSize: 15.5, height: 1.25, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(text, style: TextStyle(fontSize: 13, height: 1.35, color: AppColors.textMuted)),
                  ]),
                ),
                Icon(Icons.chevron_right_rounded, color: AppColors.textMuted),
              ]),
            ),
          ),
        ),
      );
}

/// Поставщик, номер и дата накладной.
class _HeadSheet extends StatefulWidget {
  final InvoiceDoc doc;
  final Future<List<String>> suppliers;
  final Future<List<XFile>> Function(ImageSource) photo;
  const _HeadSheet({required this.doc, required this.suppliers, required this.photo});

  @override
  State<_HeadSheet> createState() => _HeadSheetState();
}

class _HeadSheetState extends State<_HeadSheet> {
  List<String> _known = const [];
  InvoiceDoc get doc => widget.doc;
  late final _name = TextEditingController(text: doc.supplier);
  late final _number = TextEditingController(text: doc.number);
  late final _date = TextEditingController(text: doc.date);
  final _nameFocus = FocusNode();
  bool _busy = false;
  ScanNote? _note;

  @override
  void initState() {
    super.initState();
    widget.suppliers.then((v) {
      if (mounted) setState(() => _known = v);
    });
  }

  @override
  void dispose() {
    _name.dispose();
    _number.dispose();
    _date.dispose();
    _nameFocus.dispose();
    super.dispose();
  }

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final d = await askDay(
      context: context,
      initialDate: now,
      firstDate: now.subtract(const Duration(days: 365)),
      lastDate: now.add(const Duration(days: 1)),
      helpText: 'Дата накладной',
      cancelText: 'Отмена',
      confirmText: 'Готово',
    );
    if (d == null || !mounted) return;
    _date.text = doc.date = '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}.${d.year}';
  }

  void _shown(ScanNote note) {
    if (!mounted) return;
    setState(() {
      _name.text = doc.supplier;
      _number.text = doc.number;
      _date.text = doc.date;
      _note = note;
    });
  }

  /// Код с бумаги: счёт, чек, штрихкод номера.
  Future<void> _code(String raw) async {
    final c = InvoiceCode.parse(raw);
    if (c == null) {
      return _shown(ScanNote(
          raw.contains('://')
              ? 'В этом QR только ссылка, поставщика и номера в нём нет. Снимите накладную кнопкой «По фото»'
              : ScanCode.parse(raw).kind == ScanKind.other
                  ? 'В этом коде нет ни поставщика, ни номера. Снимите накладную кнопкой «По фото»'
                  : 'Это код товара. Закройте окно и сканируйте товар на экране прихода',
          ok: false));
    }
    final got = await InvoicePhotoService.fillHead(doc, c);
    _shown(ScanNote('Прочитано: $got', ok: true));
  }

  Future<void> _camera() async {
    final raw = await showCameraScanner(context, title: 'Код на накладной или чеке');
    if (raw != null && mounted) await _code(raw);
  }

  Future<void> _photo() async {
    final photos = await widget.photo(isWindowsApp ? ImageSource.gallery : ImageSource.camera);
    if (photos.isEmpty || !mounted) return;
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final d = await InvoicePhotoService.recognize(photos);
      final got = await InvoicePhotoService.fillHead(
          doc, InvoiceCode(supplier: d.supplier, inn: d.inn, number: d.number, date: d.date, memo: d.inn.isEmpty ? '' : 'inn:${d.inn}'));
      _shown(got.isEmpty ? const ScanNote('Поставщик и номер на снимке не читаются. Впишите их', ok: false) : ScanNote('Прочитано: $got', ok: true));
    } catch (e) {
      _shown(ScanNote(e is GatewayException ? e.message : humanError(e), ok: false));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final note = _note;
    final style = OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52), padding: const EdgeInsets.symmetric(horizontal: 12));
    return HidScannerListener(
      enabled: kSaasMode,
      onCode: _code,
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
        child: SafeArea(
          top: false,
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
            children: [
              const Text('Поставщик и накладная', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
              const SizedBox(height: 14),
              Row(children: [
                if (!isWindowsApp) ...[
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('head-scan'),
                      style: style,
                      onPressed: _busy ? null : _camera,
                      icon: const Icon(Icons.qr_code_scanner_rounded, size: 20),
                      label: const FittedBox(fit: BoxFit.scaleDown, child: Text('QR или штрихкод')),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('head-photo'),
                    style: style,
                    onPressed: _busy ? null : _photo,
                    icon: _busy ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.photo_camera_outlined, size: 20),
                    label: FittedBox(fit: BoxFit.scaleDown, child: Text(_busy ? 'Читаю…' : 'По фото')),
                  ),
                ),
              ]),
              EditorHint(
                note?.text ?? (isWindowsApp ? 'Сканером можно считать QR счёта или чека прямо в этом окне.' : 'QR счёта или чека, штрихкод номера. Сканером можно прямо в этом окне.'),
                color: note == null ? null : note.ok ? AppColors.success : AppColors.danger,
              ),
              const SizedBox(height: 14),
              RawAutocomplete<String>(
                textEditingController: _name,
                focusNode: _nameFocus,
                optionsBuilder: (v) => _known.where((s) => s != v.text && s.toLowerCase().contains(v.text.trim().toLowerCase())).take(6),
                onSelected: (v) => doc.supplier = v,
                fieldViewBuilder: (_, ctrl, focus, __) => TextField(
                  key: const Key('head-supplier'),
                  controller: ctrl,
                  focusNode: focus,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: const InputDecoration(labelText: 'Поставщик'),
                  onChanged: (v) => doc.supplier = v.trim(),
                ),
                optionsViewBuilder: (_, pick, options) => Align(
                  alignment: Alignment.topLeft,
                  child: Material(
                    elevation: 6,
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(16),
                    clipBehavior: Clip.antiAlias,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: 230, maxWidth: MediaQuery.sizeOf(context).width.clamp(0, 640) - 32),
                      child: ListView(
                        shrinkWrap: true,
                        padding: EdgeInsets.zero,
                        children: [for (final s in options) ListTile(title: Text(s), onTap: () => pick(s))],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: TextField(
                    key: const Key('head-number'),
                    controller: _number,
                    decoration: const InputDecoration(labelText: '№ накладной'),
                    onChanged: (v) => doc.number = v.trim(),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    key: const Key('head-date'),
                    controller: _date,
                    readOnly: true,
                    decoration: const InputDecoration(labelText: 'Дата', suffixIcon: Icon(Icons.event_outlined)),
                    onTap: _pickDate,
                  ),
                ),
              ]),
              const EditorHint('По номеру и поставщику касса заметит, если ту же накладную проводят второй раз.'),
              const SizedBox(height: 14),
              FilledButton(
                key: const Key('head-done'),
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(52)),
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Готово'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
