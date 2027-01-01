import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'net_status.dart';
import '../data/app_db.dart';
import '../models/cash_op.dart';
import '../models/inventory_models.dart';
import '../models/invoice_doc.dart';
import '../utils/money.dart';
import '../utils/parse.dart' show costKop, lineMoney, tidy;
import '../utils/recipe_math.dart' show averagedCost;
import '../utils/stock_expiry.dart' show ymdOf;
import 'app_scope.dart';
import 'audit_log_service.dart';
import 'firestore_service.dart';
import 'people_directory.dart';

double _r2(double v) => (v * 100).roundToDouble() / 100;

/// Поступление: одна накладная (или один приход со сканера и вручную).
class ReceiptDoc {
  final String id;
  final List<InventoryMovement> lines;
  const ReceiptDoc(this.id, this.lines);

  DateTime get at => lines.first.createdAt;
  String get supplier => lines.first.supplier;
  String get who => lines.first.employeeName;

  /// Строки для показа: отменённую, вместо которой вернули такую же, прячем.
  List<InventoryMovement> get shown {
    final back = {for (final l in lines) if (l.restores.isNotEmpty) l.restores};
    return [for (final l in lines) if (!back.contains(l.id)) l];
  }

  /// Строки, которые не отменили.
  List<InventoryMovement> get live => [for (final l in lines) if (!l.cancelled) l];
  double get sum => _r2(live.fold(0, (a, l) => a + lineSum(l)));

  // ---------- Оплата поставщику ----------

  bool get onCredit => lines.any((l) => l.onCredit);
  List<SupplierPay> get pays => [for (final l in lines) ...l.pays]..sort((a, b) => a.at.compareTo(b.at));
  double get paid => onCredit ? _r2(pays.fold(0, (a, p) => a + p.amount)) : sum;

  /// Сколько ещё должны по этой накладной.
  double get debt => onCredit && sum > paid ? _r2(sum - paid) : 0;

  String get payUntil => lines.map((l) => l.payUntil).firstWhere((x) => x.isNotEmpty, orElse: () => '');
  DateTime? get due => DateTime.tryParse(payUntil);

  /// Срок оплаты прошёл.
  bool late([DateTime? now]) {
    final n = now ?? DateTime.now(), d = due;
    return d != null && debt > 0 && d.isBefore(DateTime(n.year, n.month, n.day));
  }

  /// Долг, который был до начала учёта: товара за ним нет.
  bool get isOld => lines.first.type == 'oldDebt';

  /// Отдали больше, чем стоит товар: накладную после оплаты уменьшили или
  /// отменили. Эти деньги поставщик должен вернуть или зачесть.
  double get over => onCredit && paid > sum ? _r2(paid - sum) : 0;

  /// Сумма из накладной, пока её подтверждают количество и цена: исправили
  /// приход — считаем заново.
  static double lineSum(InventoryMovement l) => sumOf(l.unit.convertTo(l.delta, l.unit.priceUnit), l.unitCost, l.lineTotal);

  static double sumOf(double qty, double price, double total) => lineMoney(qty, price, total);

  /// «Накладная № 15 от 20.12.2026, ООО «Вода»» — без поставщика: он и так
  /// в заголовке; у прихода без номера — пусто.
  String get note {
    var s = lines.first.reason.trim();
    if (supplier.isNotEmpty) s = s.replaceFirst(', $supplier', '').replaceFirst(supplier, '').trim();
    return RegExp(r'^(приход|поступление)?[\s:,—-]*$', caseSensitive: false).hasMatch(s) ? '' : s;
  }
}

/// Журнал поступлений склада (только SaaS): что, когда и от кого пришло, и
/// исправление ошибок. Считает так же, как сервер (saas-gateway/stock.js,
/// fixPlan): остаток и средняя цена — как если бы приход провели правильно.
class ReceiptsJournal {
  static final _db = AppDb.instance;

  static Stream<List<InventoryMovement>> stream({int limit = 300}) => AppScope.col('inventoryMovements')
      .where('type', isEqualTo: 'receipt')
      .orderBy('createdAt', descending: true)
      .limit(limit)
      .snapshots()
      .map((s) => [for (final d in s.docs) InventoryMovement.fromDoc(d)]);

  /// Строки одной накладной проведены разом и с одним ключом. [whole] —
  /// строк меньше предела, то есть последняя накладная поместилась целиком.
  static List<ReceiptDoc> group(List<InventoryMovement> moves, {bool whole = true}) {
    final by = <String, List<InventoryMovement>>{};
    for (final m in moves) {
      final id = m.invoiceKey.isEmpty ? m.id : '${m.invoiceKey}@${m.createdAt.millisecondsSinceEpoch}';
      (by[id] ??= []).add(m);
    }
    final docs = [
      for (final e in by.entries) ReceiptDoc(e.key, e.value..sort((a, b) => a.itemName.toLowerCase().compareTo(b.itemName.toLowerCase()))),
    ];
    if (!whole && docs.length > 1) docs.removeLast();
    return docs;
  }

  static double _avg(double have, double old, double add, double cost) {
    if (cost <= 0) return old;
    if (have <= 0 || old <= 0) return costKop(cost);
    return costKop(averagedCost(have: have, oldCost: old, output: add, batchCost: cost));
  }

  /// Что станет с остатком и средней ценой, если приход [m] был на [qty] по
  /// [price]. cost == null — цену закупки после этого прихода уже меняли, её
  /// не трогаем.
  static ({double quantity, double? cost}) plan(InventoryMovement m, InventoryItem item, {required double qty, required double price}) {
    final have = m.resultingQty - m.delta;
    final was = _avg(have, m.prevCost, m.delta, m.unitCost);
    final next = _avg(have, m.prevCost, qty, price);
    return (
      quantity: tidy(item.quantity + m.unit.convertTo(qty - m.delta, item.unit)),
      cost: next > 0 && (was - item.costPrice).abs() < 0.006 && next != item.costPrice ? next : null,
    );
  }

  static void _online() {
    if (!NetStatus.online.value) throw StateError('Нет связи. Исправить приход можно, когда касса снова на связи');
  }

  static String reasonFor(String reason, String was, String now) {
    if (was.isEmpty || !reason.contains(was)) return reason;
    return now.isNotEmpty ? reason.replaceFirst(was, now) : reason.replaceFirst(', $was', '').replaceFirst(was, '').trim();
  }

  /// Исправить строку прихода. [expiresAt] — «ГГГГ-ММ-ДД», пусто — без срока,
  /// null — не менять. Бросает [ReceiptMinus], если часть прихода уже
  /// израсходована и остаток уйдёт в минус (без [force]).
  static Future<({double after, bool priceKept})> fix(
    InventoryMovement m, {
    required double qty,
    required double price,
    String? expiresAt,
    bool force = false,
    double returned = 0,
    required String employeeName,
  }) async {
    _online();
    if (qty <= 0) throw ArgumentError('Количество должно быть больше нуля');
    final moveRef = AppScope.col('inventoryMovements').doc(m.id);
    final itemRef = AppScope.col('inventoryItems').doc(m.itemId);
    late InventoryMovement was;
    late InventoryUnit unit;
    var after = 0.0;
    var kept = false;
    await _db.runTransaction((tx) async {
      // Остаток — первым: другая касса исправила приход между двумя чтениями —
      // увидим уже новую строку, а не «старый приход и новый остаток».
      final itemSnap = await tx.get(itemRef);
      final moveSnap = await tx.get(moveRef);
      if (!moveSnap.exists) throw StateError('Этого прихода уже нет');
      was = InventoryMovement.fromDoc(moveSnap);
      if (!was.canFixPrice) throw StateError('Эту строку уже отменили');
      final to = tidy(qty);
      if (!itemSnap.exists && to != was.delta) {
        throw StateError('Этого продукта уже нет на складе, количество исправить нельзя');
      }
      final now = Timestamp.fromDate(DateTime.now());
      final move = <String, dynamic>{
        if (price != was.unitCost) 'unitCost': price,
        if (expiresAt != null && expiresAt != was.expiresAt) 'expiresAt': expiresAt.isEmpty ? FieldValue.delete() : expiresAt,
        if (to != was.delta) ...{
          'delta': to,
          'resultingQty': tidy(was.resultingQty + to - was.delta),
          if (returned > 0) 'returned': tidy(was.returned + returned) else 'wasQty': was.wasQty ?? was.delta,
          'fixedAt': now,
        },
      };
      if (move.isNotEmpty) tx.update(moveRef, move);
      if (!itemSnap.exists) return;
      final item = InventoryItem.fromDoc(itemSnap);
      unit = item.unit;
      final p = plan(was, item, qty: to, price: price);
      after = p.quantity;
      if (to < was.delta && after < -1e-9 && !force) throw ReceiptMinus(item.name, after, unit);
      kept = p.cost == null && price != was.unitCost;
      if (to != was.delta || p.cost != null) {
        tx.update(itemRef, {if (to != was.delta) 'quantity': after, if (p.cost != null) 'costPrice': p.cost, 'updatedAt': now});
      }
    });
    if (was.onCredit) await _reopen(was);
    if (price != was.unitCost) {
      unawaited(AuditLogService.instance.log(action: 'stock_price_changed', employeeName: employeeName, details: {
        'itemId': m.itemId,
        'item': m.itemName,
        'unit': m.unit.priceUnit.name,
        'from': was.unitCost,
        'to': price,
        'receipt': true,
      }));
    }
    if (tidy(qty) != was.delta) {
      unawaited(AuditLogService.instance.log(action: returned > 0 ? 'stock_returned' : 'stock_receipt_fixed', employeeName: employeeName, details: {
        'itemId': m.itemId,
        'item': m.itemName,
        'unit': m.unit.name,
        'from': was.delta,
        'to': tidy(qty),
      }));
      try {
        await FirestoreService().syncStopList(m.itemId, after, unit);
      } catch (_) {}
    }
    return (after: after, priceKept: kept);
  }

  /// Дописать в проведённую накладную ещё один товар (или вернуть отменённую
  /// строку). [lineId] — от экрана: повтор после обрыва связи не задвоит.
  /// Накладная остаётся одной: у новой строки её время, номер и поставщик.
  static Future<void> addLine(
    ReceiptDoc doc, {
    required String lineId,
    required String itemId,
    required double qty,
    required double price,
    String? supplier,
    String expiresAt = '',
    String restores = '',
    required String employeeName,
  }) async {
    _online();
    if (!(qty > 0)) throw ArgumentError('Количество должно быть больше нуля');
    final headRef = _ref(doc.lines.first), moveRef = AppScope.col('inventoryMovements').doc(lineId);
    final itemRef = AppScope.col('inventoryItems').doc(itemId);
    final backRef = restores.isEmpty ? null : AppScope.col('inventoryMovements').doc(restores);
    InventoryItem? item;
    var after = 0.0;
    await _db.runTransaction((tx) async {
      final itemSnap = await tx.get(itemRef);
      final headSnap = await tx.get(headRef);
      final old = backRef == null ? null : (await tx.get(backRef)).data();
      if ((await tx.get(moveRef)).exists) return;
      if (!itemSnap.exists) throw StateError('Этого продукта уже нет на складе');
      final h = headSnap.data();
      if (h == null) throw StateError('Этого прихода уже нет');
      // «Вернуть» — один раз: вторая касса и кабинет ту же строку не поставят.
      if (backRef != null) {
        if (old == null || old['cancelled'] != true || old['restoredBy'] != null) {
          throw StateError('Эту строку уже вернули в накладную — откройте её заново');
        }
        tx.update(backRef, {'restoredBy': moveRef.id});
      }
      final it = item = InventoryItem.fromDoc(itemSnap);
      final now = Timestamp.fromDate(DateTime.now());
      final wasFrom = '${h['supplier'] ?? ''}', from = supplier?.trim() ?? wasFrom;
      // У прихода вручную номера нет: даём, чтобы строки держались вместе.
      final key = '${h['invoiceKey'] ?? ''}'.isEmpty ? 'manual|${headRef.id}' : h['invoiceKey'] as String;
      if (key != h['invoiceKey']) tx.update(headRef, {'invoiceKey': key});
      after = tidy(it.quantity + qty);
      final cost = _avg(it.quantity, it.costPrice, qty, price);
      tx.set(moveRef, {
        'itemId': itemId, 'itemName': it.name, 'unit': it.unit.name, 'type': 'receipt', 'delta': tidy(qty), 'resultingQty': after,
        'reason': reasonFor('${h['reason'] ?? ''}', wasFrom, from), 'createdAt': h['createdAt'], 'addedAt': now, 'employeeName': employeeName,
        'invoiceKey': key, if (from.isNotEmpty) 'supplier': from, 'unitCost': price, 'prevCost': it.costPrice,
        if (expiresAt.isNotEmpty) 'expiresAt': expiresAt,
        if (restores.isNotEmpty) 'restores': restores,
        for (final k in const ['supplierCode', 'onCredit', 'creditOpen', 'payUntil'])
          if (h[k] != null) k: h[k],
      });
      tx.update(itemRef, {'quantity': after, if (cost != it.costPrice) 'costPrice': cost, 'updatedAt': now});
    });
    final it = item;
    if (doc.onCredit) await _reopen(InventoryMovement.fromDoc(await moveRef.get(const GetOptions(source: Source.server))));
    if (it == null) return; // уже дописали
    unawaited(AuditLogService.instance.log(action: 'stock_receipt_added', employeeName: employeeName, details: {
      'itemId': itemId, 'item': it.name, 'unit': it.unit.name, 'from': 0, 'to': tidy(qty),
    }));
    try {
      await FirestoreService().syncStopList(itemId, after, it.unit);
    } catch (_) {}
  }

  /// Номер новой строки накладной. Оплаты лежат у строки с наименьшим номером
  /// ([_anchor]), поэтому дописанная всегда идёт последней.
  static String newLineId() => 'zzz${AppScope.col('inventoryMovements').doc().id}';

  /// Вернули поставщику часть товара (брак, пересорт): остаток и сумма
  /// накладной уменьшаются, вместе с ней — долг; уже заплатили — появится
  /// переплата, её зачтут. Вернули всё — отменяется вся строка.
  static Future<void> giveBack(InventoryMovement line, double qty, {bool force = false, required String employeeName}) async {
    if (!(qty > 0) || qty > line.delta + 1e-9) throw StateError('Вернуть можно не больше, чем пришло: ${line.unit.formatWithLabel(line.delta)}');
    // Оплатили сразу — запоминаем, сколько отдали: иначе вместе с товаром из
    // расчётов пропадут и деньги, которые поставщик должен вернуть.
    final doc = await _docOf(line);
    if (doc != null && !doc.onCredit && doc.sum > 0) {
      final batch = _db.batch(), ref = _anchor(doc);
      for (final l in doc.lines) {
        batch.update(_ref(l), {'onCredit': true, 'creditOpen': false});
      }
      batch.update(ref, {'pays': [SupplierPay(amount: doc.sum, at: doc.at).toMap()]});
      await batch.commit().timeout(const Duration(seconds: 15));
      line = InventoryMovement.fromDoc(await _ref(line).get(const GetOptions(source: Source.server)));
    }
    if (tidy(line.delta - qty) <= 0) {
      await cancel(ReceiptDoc(line.id, [line]), employeeName: employeeName);
      return;
    }
    await fix(line, qty: tidy(line.delta - qty), price: line.unitCost, returned: tidy(qty), force: force, employeeName: employeeName);
  }

  // ---------- Расчёты с поставщиками ----------

  /// Долги и предоплаты: всех поставщиков или одного ([supplier] — тогда и
  /// оплаченные накладные).
  static Stream<SupplierBook> book([String? supplier]) {
    late StreamController<SupplierBook> out;
    StreamSubscription<Object?>? a, b;
    List<ReceiptDoc>? docs;
    List<DocumentSnapshot<Map<String, dynamic>>>? ops;
    void emit() {
      if (docs == null || ops == null || out.isClosed) return;
      out.add(_bookOf(supplier, docs!, ops!));
    }

    out = StreamController<SupplierBook>(
      onListen: () {
        final q = supplier == null
            ? AppScope.col('inventoryMovements').where('creditOpen', isEqualTo: true)
            : AppScope.col('inventoryMovements').where('supplier', isEqualTo: supplier);
        a = q.snapshots().listen((s) {
          docs = _docsOf(s.docs);
          emit();
        }, onError: out.addError);
        b = AppScope.col('supplierOps').snapshots().listen((s) {
          ops = s.docs;
          emit();
        }, onError: out.addError);
      },
      onCancel: () async {
        await a?.cancel();
        await b?.cancel();
      },
    );
    return out.stream;
  }

  static List<ReceiptDoc> _docsOf(List<DocumentSnapshot<Map<String, dynamic>>> snap) =>
      group([for (final d in snap) InventoryMovement.fromDoc(d)].where((m) => m.type == 'receipt').toList()).where((d) => d.live.isNotEmpty || d.pays.isNotEmpty).toList();

  static SupplierBook _bookOf(String? supplier, List<ReceiptDoc> docs, List<DocumentSnapshot<Map<String, dynamic>>> ops) {
    final mine = [for (final d in ops) if (supplier == null || '${d.data()?['supplier'] ?? ''}' == supplier) d];
    final all = [
      ...docs,
      for (final d in mine)
        if (d.data()?['type'] == 'oldDebt' && d.data()?['cancelled'] != true) ReceiptDoc(d.id, [InventoryMovement.fromDoc(d)]),
    ]..sort((x, y) => x.at.compareTo(y.at));
    return SupplierBook(
      supplier == null ? [for (final d in all) if (d.debt > 0 || d.over > 0) d] : all,
      [for (final d in mine) if (d.data()?['type'] == 'advance' && d.data()?['cancelled'] != true) SupplierAdvance.fromDoc(d)],
    );
  }

  /// Неоплаченные накладные — все, даже давние.
  static Stream<List<ReceiptDoc>> debts() => book().map((b) => [for (final d in b.docs) if (d.debt > 0) d]);

  /// Все поступления одного поставщика, новые — первыми.
  static Stream<List<ReceiptDoc>> ofSupplier(String name) => book(name).map((b) => b.docs.reversed.toList());

  /// Чем заплатили при приёмке — одной пачкой с приходом (без связи — в
  /// очередь): всё или часть, из ящика — сразу выплатой смены. Заплатили всё не
  /// из кассы — накладная просто «оплачено», записывать нечего.
  static void payOnReceive(WriteBatch batch, InvoiceDoc doc, Map<String, Map<String, dynamic>> moves,
      {String shiftId = '', required String employeeName, required DateTime now}) {
    double sumAll() => _r2(moves.values.fold(0, (a, m) {
          final u = InventoryUnitX.fromName(m['unit'] as String?);
          return a + ReceiptDoc.sumOf(u.convertTo((m['delta'] as num).toDouble(), u.priceUnit), (m['unitCost'] as num?)?.toDouble() ?? 0, (m['lineTotal'] as num?)?.toDouble() ?? 0);
        }));
    final total = sumAll();
    final asked = doc.credit ? _r2(doc.paidNow ?? 0) : total;
    final paid = asked > total ? total : asked;
    final cash = doc.fromDrawer && shiftId.isNotEmpty && paid > 0;
    if (!doc.credit && !cash) return;
    final open = paid < total;
    final op = cash ? AppScope.col('cashOps').doc() : null;
    for (final m in moves.values) {
      m.addAll({
        'onCredit': true,
        'creditOpen': open,
        if (open && doc.payDays != null) 'payUntil': ymdOf(DateTime(now.year, now.month, now.day + doc.payDays!)),
      });
    }
    if (paid > 0) {
      final first = (moves.keys.toList()..sort()).first;
      moves[first]!['pays'] = [SupplierPay(amount: paid, at: now, by: Pd.who(employeeName), opId: op?.id ?? '').toMap()];
    }
    if (op != null) {
      batch.set(op, _payout(op.id, shiftId, paid, 'Оплата поставщику${doc.supplier.isEmpty ? '' : ' ${doc.supplier}'}', employeeName, now));
    }
  }

  /// Расчёты с поставщиком на сейчас, без подписки.
  static Future<SupplierBook> load(String supplier, [GetOptions? from]) async {
    final got = await Future.wait([
      for (final c in const ['inventoryMovements', 'supplierOps']) AppScope.col(c).where('supplier', isEqualTo: supplier).get(from),
    ]);
    return _bookOf(supplier, _docsOf(got[0].docs), got[1].docs);
  }

  /// Зачесть предоплаты этому поставщику в его долгах: старые — первыми.
  /// Возвращает, сколько зачли.
  static Future<double> useAdvances(String supplier, {required String employeeName}) async {
    if (supplier.isEmpty || !NetStatus.online.value) return 0;
    // Прямо с сервера: подписка в эту секунду ещё может помнить прежнее.
    final b = await load(supplier, const GetOptions(source: Source.server)).timeout(const Duration(seconds: 8));
    final due = [for (final d in b.docs) if (d.debt > 0) d];
    final left = {for (final d in due) d.id: d.debt};
    var used = 0.0;
    for (final a in b.advances) {
      var free = a.free;
      for (final d in due) {
        if (free < 0.005) break;
        final had = left[d.id]!;
        if (had < 0.005) continue;
        final rest = left[d.id] = await pay(d, free, from: a, employeeName: employeeName);
        free = _r2(free - (had - rest));
        used = _r2(used + had - rest);
      }
    }
    return used;
  }

  static DocumentReference<Map<String, dynamic>> _ref(InventoryMovement l) =>
      AppScope.col(l.type == 'oldDebt' ? 'supplierOps' : 'inventoryMovements').doc(l.id);

  static Future<void> setPayUntil(ReceiptDoc doc, String ymd) async {
    _online();
    final batch = _db.batch();
    for (final l in doc.lines) {
      batch.update(_ref(l), {'payUntil': ymd});
    }
    await batch.commit().timeout(const Duration(seconds: 15));
  }

  /// Долг, который был до начала учёта в программе.
  static Future<void> addOldDebt(String supplier, double amount, {String payUntil = '', String note = '', required String employeeName}) async {
    _online();
    await AppScope.col('supplierOps').doc().set({
      'type': 'oldDebt', 'supplier': supplier.trim(), 'itemName': 'Долг до начала учёта', 'unit': 'pcs', 'delta': 1, 'resultingQty': 0,
      'unitCost': _r2(amount), 'reason': note.trim(), 'employeeName': employeeName, 'createdAt': Timestamp.now(),
      'onCredit': true, 'creditOpen': true, if (payUntil.isNotEmpty) 'payUntil': payUntil,
    }).timeout(const Duration(seconds: 15));
    unawaited(AuditLogService.instance.log(action: 'supplier_debt', employeeName: employeeName, details: {'supplier': supplier, 'amount': amount, 'old': true}));
  }

  static Future<void> removeOldDebt(ReceiptDoc doc, {required String employeeName}) async {
    _online();
    if (doc.pays.isNotEmpty) throw StateError('По этому долгу уже платили — сначала отмените оплату');
    await _ref(doc.lines.first).update({'cancelled': true, 'creditOpen': false}).timeout(const Duration(seconds: 15));
    unawaited(AuditLogService.instance.log(action: 'supplier_debt_off', employeeName: employeeName, details: {'supplier': doc.supplier, 'amount': doc.sum}));
  }

  static Map<String, dynamic> _payout(String id, String shiftId, double amount, String comment, String name, DateTime at) => {
        ...CashOp(id: id, shiftId: shiftId, type: CashOpType.payout, amount: amount, comment: comment, employeeName: name, createdAt: at).toMap(),
        'supplierPay': true,
      };

  /// Предоплата: деньги отдали раньше товара. Зачтётся в следующих накладных.
  static Future<void> addAdvance(String supplier, double amount, {String shiftId = '', required String employeeName}) async {
    _online();
    final batch = _db.batch(), now = DateTime.now();
    final op = shiftId.isEmpty ? null : AppScope.col('cashOps').doc();
    batch.set(AppScope.col('supplierOps').doc(), {
      'type': 'advance', 'supplier': supplier.trim(), 'amount': _r2(amount), 'used': 0, 'createdAt': Timestamp.fromDate(now),
      'by': Pd.who(employeeName), if (op != null) 'opId': op.id,
    });
    // Слово «аванс» здесь нельзя: отчёты примут выплату за зарплату.
    if (op != null) batch.set(op, _payout(op.id, shiftId, _r2(amount), 'Предоплата поставщику ${supplier.trim()}', employeeName, now));
    await batch.commit().timeout(const Duration(seconds: 15));
    unawaited(AuditLogService.instance.log(action: 'supplier_paid', employeeName: employeeName, details: {'supplier': supplier, 'amount': amount, 'advance': true}));
  }

  static Future<void> removeAdvance(SupplierAdvance a, {required String employeeName}) async {
    _online();
    if (a.fromOver) throw StateError('Это переплата по накладной — отмените перенос в самой накладной');
    final ref = AppScope.col('supplierOps').doc(a.id);
    await _db.runTransaction((tx) async {
      final now = SupplierAdvance.fromDoc(await tx.get(ref));
      if (now.used > 0) throw StateError('Предоплата уже зачтена в накладной');
      final op = now.opId.isEmpty ? null : AppScope.col('cashOps').doc(now.opId);
      final open = op != null && (await tx.get(op)).data()?['cancelled'] == false;
      final mark = {'cancelled': true, 'cancelledBy': Pd.who(employeeName), 'cancelledAt': Timestamp.now()};
      tx.update(ref, mark);
      if (open) tx.update(op, mark);
    });
    unawaited(AuditLogService.instance.log(action: 'supplier_pay_undone', employeeName: employeeName, details: {'supplier': a.supplier, 'amount': a.amount}));
  }

  /// Переплату по накладной — в предоплату этому поставщику.
  static Future<void> moveOver(ReceiptDoc doc, {required String employeeName}) async {
    _online();
    final ref = _anchor(doc), adv = AppScope.col('supplierOps').doc(), now = DateTime.now();
    await _db.runTransaction((tx) async {
      final was = SupplierPay.listOf((await tx.get(ref)).data()?['pays']);
      final over = _r2(was.fold<double>(0, (a, p) => a + p.amount) - doc.sum);
      if (over <= 0) throw StateError('Переплаты по накладной уже нет');
      for (final l in doc.lines) {
        if (_ref(l).id != ref.id) tx.update(_ref(l), {'creditOpen': false});
      }
      tx.update(ref, {'creditOpen': false, 'pays': [...was.map((p) => p.toMap()), SupplierPay(amount: -over, at: now, by: Pd.who(employeeName), adv: adv.id).toMap()]});
      tx.set(adv, {'type': 'advance', 'supplier': doc.supplier, 'amount': over, 'used': 0, 'createdAt': Timestamp.fromDate(now), 'by': Pd.who(employeeName), 'fromOver': true});
    });
  }

  /// Поставщик вернул переплату деньгами; [shiftId] — положили в ящик.
  static Future<void> refundOver(ReceiptDoc doc, {String shiftId = '', required String employeeName}) async {
    _online();
    final ref = _anchor(doc), now = DateTime.now();
    final op = shiftId.isEmpty ? null : AppScope.col('cashOps').doc();
    await _db.runTransaction((tx) async {
      final was = SupplierPay.listOf((await tx.get(ref)).data()?['pays']);
      final over = _r2(was.fold<double>(0, (a, p) => a + p.amount) - doc.sum);
      if (over <= 0) throw StateError('Переплаты по накладной уже нет');
      for (final l in doc.lines) {
        if (_ref(l).id != ref.id) tx.update(_ref(l), {'creditOpen': false});
      }
      tx.update(ref, {'creditOpen': false, 'pays': [...was.map((p) => p.toMap()), SupplierPay(amount: -over, at: now, by: Pd.who(employeeName), opId: op?.id ?? '').toMap()]});
      if (op != null) {
        tx.set(op, {
          ...CashOp(id: op.id, shiftId: shiftId, type: CashOpType.deposit, amount: over, comment: 'Поставщик вернул деньги${doc.supplier.isEmpty ? '' : ': ${doc.supplier}'}', employeeName: employeeName, createdAt: now).toMap(),
          'supplierPay': true,
        });
      }
    });
    unawaited(AuditLogService.instance.log(action: 'supplier_refund', employeeName: employeeName, details: {'supplier': doc.supplier, 'amount': doc.over, if (op != null) 'cash': true}));
  }

  /// Количество или цену исправили после оплаты — накладная снова в долгах,
  /// если стала дороже, и уходит из них, если долга не осталось.
  static Future<void> _reopen(InventoryMovement line) async {
    final col = AppScope.col('inventoryMovements');
    final doc = await _docOf(line);
    if (doc == null) return;
    final batch = _db.batch();
    for (final l in doc.lines) {
      batch.update(col.doc(l.id), {'creditOpen': doc.debt > 0 || doc.over > 0});
    }
    await batch.commit().timeout(const Duration(seconds: 15));
  }

  /// Вся накладная этой строки — прямо с сервера.
  static Future<ReceiptDoc?> _docOf(InventoryMovement line) async {
    const fresh = GetOptions(source: Source.server);
    final col = AppScope.col('inventoryMovements');
    final rows = line.invoiceKey.isEmpty
        ? [InventoryMovement.fromDoc(await col.doc(line.id).get(fresh))]
        : [for (final d in (await col.where('invoiceKey', isEqualTo: line.invoiceKey).get(fresh)).docs) InventoryMovement.fromDoc(d)];
    return group([for (final m in rows) if (m.createdAt == line.createdAt) m]).firstOrNull;
  }

  /// Строка, у которой лежат оплаты: по ней же две кассы не заплатят дважды.
  static DocumentReference<Map<String, dynamic>> _anchor(ReceiptDoc doc) => _ref((doc.lines.toList()..sort((a, b) => a.id.compareTo(b.id))).first);

  /// Пометить накладную «в долг» (или вернуть «оплачено», пока не платили).
  static Future<void> setCredit(ReceiptDoc doc, bool credit, {required String employeeName}) async {
    _online();
    if (!credit && doc.pays.isNotEmpty) throw StateError('По накладной уже есть оплаты');
    final batch = _db.batch();
    for (final l in doc.lines) {
      batch.update(_ref(l), {'onCredit': credit, 'creditOpen': credit});
    }
    await batch.commit().timeout(const Duration(seconds: 15));
    unawaited(AuditLogService.instance.log(
        action: credit ? 'supplier_debt' : 'supplier_debt_off', employeeName: employeeName, details: {'supplier': doc.supplier, 'amount': doc.sum}));
  }

  /// Заплатить поставщику [amount] (не больше долга). [shiftId] — деньги взяли
  /// из ящика кассы этой смены: там появится выплата; [from] — зачесть
  /// предоплату. Возвращает остаток долга.
  static Future<double> pay(ReceiptDoc doc, double amount, {String shiftId = '', SupplierAdvance? from, required String employeeName}) async {
    _online();
    if (!(amount > 0)) throw ArgumentError('Сумма должна быть больше нуля');
    final ref = _anchor(doc), now = DateTime.now();
    final op = shiftId.isEmpty || from != null ? null : AppScope.col('cashOps').doc();
    final advRef = from == null ? null : AppScope.col('supplierOps').doc(from.id);
    var left = 0.0, took = 0.0;
    await _db.runTransaction((tx) async {
      final was = SupplierPay.listOf((await tx.get(ref)).data()?['pays']);
      final rest = _r2(doc.sum - was.fold<double>(0, (a, p) => a + p.amount));
      if (rest <= 0) throw StateError('Эту накладную уже оплатили');
      took = _r2(amount > rest ? rest : amount);
      if (advRef != null) {
        final a = SupplierAdvance.fromDoc(await tx.get(advRef));
        if (a.cancelled || a.free <= 0) throw StateError('Предоплату уже зачли');
        if (took > a.free) took = a.free;
        tx.update(advRef, {'used': _r2(a.used + took)});
      }
      left = _r2(rest - took);
      final pays = [...was, SupplierPay(amount: took, at: now, by: Pd.who(employeeName), opId: op?.id ?? '', adv: from?.id ?? '')];
      tx.update(ref, {'pays': [for (final p in pays) p.toMap()], 'onCredit': true, 'creditOpen': left > 0});
      for (final l in doc.lines) {
        if (l.id != ref.id) tx.update(_ref(l), {'onCredit': true, 'creditOpen': left > 0});
      }
      if (op != null) {
        tx.set(op, _payout(op.id, shiftId, took, 'Оплата поставщику${doc.supplier.isEmpty ? '' : ' ${doc.supplier}'}', employeeName, now));
      }
    });
    unawaited(AuditLogService.instance.log(
        action: 'supplier_paid', employeeName: employeeName, details: {'supplier': doc.supplier, 'amount': took, if (op != null) 'cash': true, if (from != null) 'advance': true}));
    return left;
  }

  /// Отменить последнюю оплату: долг вернётся, деньги из ящика — тоже.
  static Future<void> undoPay(ReceiptDoc doc, {required String employeeName}) async {
    _online();
    final ref = _anchor(doc);
    var amount = 0.0;
    await _db.runTransaction((tx) async {
      final was = SupplierPay.listOf((await tx.get(ref)).data()?['pays']);
      if (was.isEmpty) throw StateError('Оплат по этой накладной нет');
      final last = was.removeLast();
      amount = last.amount;
      final advRef = last.adv.isEmpty ? null : AppScope.col('supplierOps').doc(last.adv);
      final adv = advRef == null ? null : SupplierAdvance.fromDoc(await tx.get(advRef));
      if (adv != null && last.amount < 0 && adv.used > 0) throw StateError('Эту переплату уже зачли в другой накладной — сначала отмените зачёт там');
      final op = last.opId.isEmpty ? null : AppScope.col('cashOps').doc(last.opId);
      final opOpen = op != null && (await tx.get(op)).data()?['cancelled'] == false;
      if (adv != null) tx.update(advRef!, last.amount < 0 ? {'cancelled': true} : {'used': _r2(adv.used - last.amount)});
      final open = _r2(doc.sum - was.fold<double>(0, (a, p) => a + p.amount)) != 0;
      tx.update(ref, {'pays': [for (final p in was) p.toMap()], 'creditOpen': open});
      for (final l in doc.lines) {
        if (l.id != ref.id) tx.update(_ref(l), {'creditOpen': open});
      }
      if (opOpen) tx.update(op, {'cancelled': true, 'cancelledBy': Pd.who(employeeName), 'cancelledAt': Timestamp.fromDate(DateTime.now())});
    });
    unawaited(AuditLogService.instance.log(
        action: 'supplier_pay_undone', employeeName: employeeName, details: {'supplier': doc.supplier, 'amount': amount}));
  }

  /// Поставщик у всего поступления.
  static Future<void> setSupplier(ReceiptDoc doc, String supplier) async {
    _online();
    final name = supplier.trim();
    final batch = _db.batch();
    for (final l in doc.live) {
      batch.update(AppScope.col('inventoryMovements').doc(l.id), {'supplier': name, 'reason': reasonFor(l.reason, l.supplier, name)});
    }
    await batch.commit().timeout(const Duration(seconds: 15));
    if (name != doc.supplier) {
      unawaited(AuditLogService.instance.log(
          action: 'stock_supplier_changed', employeeName: Pd.actorName, details: {'from': doc.supplier, 'to': name, 'lines': doc.live.length}));
    }
  }

  /// Отменить поступление целиком: строки по одной, уже отменённые
  /// пропускаем — повторное нажатие ничего не задвоит.
  static Future<int> cancel(ReceiptDoc doc, {required String employeeName}) async {
    _online();
    var n = 0;
    for (final l in doc.live) {
      await FirestoreService().cancelInventoryMovement(l, employeeName: employeeName);
      n++;
    }
    // Уже платили — деньги за поставщиком: пусть видны в расчётах.
    if (doc.onCredit) await _reopen(doc.lines.first);
    return n;
  }
}

/// Предоплата поставщику: сколько отдали вперёд и сколько уже зачли.
class SupplierAdvance {
  final String id, supplier, opId;
  final double amount, used;
  final DateTime at;
  final bool fromOver, cancelled;
  const SupplierAdvance({required this.id, required this.supplier, required this.amount, this.used = 0, required this.at, this.opId = '', this.fromOver = false, this.cancelled = false});
  double get free => amount > used ? _r2(amount - used) : 0;

  factory SupplierAdvance.fromDoc(DocumentSnapshot<Map<String, dynamic>> d) {
    final m = d.data() ?? const {};
    return SupplierAdvance(
      id: d.id,
      supplier: '${m['supplier'] ?? ''}',
      amount: (m['amount'] as num?)?.toDouble() ?? 0,
      used: (m['used'] as num?)?.toDouble() ?? 0,
      at: (m['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      opId: '${m['opId'] ?? ''}',
      fromOver: m['fromOver'] == true,
      cancelled: m['cancelled'] == true,
    );
  }
}

/// Строка расчётов: привезли на [got] или отдали деньгами [paid].
typedef SupplierRow = ({DateTime at, ReceiptDoc? doc, SupplierAdvance? adv, double got, double paid});

/// Расчёты с поставщиками. Итог = всё, что привезли, минус все деньги.
class SupplierBook {
  final List<ReceiptDoc> docs;
  final List<SupplierAdvance> advances;
  const SupplierBook(this.docs, this.advances);

  double get debt => _r2(docs.fold(0, (a, d) => a + d.debt));
  double get over => _r2(docs.fold(0, (a, d) => a + d.over));
  double get free => _r2(advances.fold(0, (a, x) => a + x.free));

  /// Больше нуля — должны мы, меньше — нам.
  double get balance => _r2(debt - over - free);
  double get lateSum => _r2(docs.fold(0, (a, d) => a + (d.late() ? d.debt : 0)));

  /// Сколько отдать за [days] дней, включая просроченное.
  double dueWithin(int days, [DateTime? now]) {
    final n = now ?? DateTime.now(), to = DateTime(n.year, n.month, n.day + days);
    return _r2(docs.fold(0, (a, d) => a + (d.due != null && !d.due!.isAfter(to) ? d.debt : 0)));
  }

  /// На сколько дней поставщик давал в прошлый раз; null — без срока.
  int? get term {
    for (final d in docs.reversed) {
      final due = d.onCredit && !d.isOld ? d.due : null;
      if (due != null) return due.difference(DateTime(d.at.year, d.at.month, d.at.day)).inDays;
    }
    return null;
  }

  SupplierBook of(String supplier) => SupplierBook([for (final d in docs) if (d.supplier == supplier) d], [for (final a in advances) if (a.supplier == supplier) a]);

  /// Движение товара и денег, старые — первыми. Зачёт предоплаты — не деньги,
  /// его здесь нет.
  List<SupplierRow> get rows => [
        for (final d in docs) ...[
          if (d.sum > 0) (at: d.at, doc: d, adv: null, got: d.sum, paid: d.onCredit ? 0.0 : d.sum),
          for (final p in d.pays)
            if (p.adv.isEmpty) (at: p.at, doc: d, adv: null, got: 0.0, paid: p.amount),
        ],
        for (final a in advances)
          if (!a.fromOver) (at: a.at, doc: null, adv: a, got: 0.0, paid: a.amount),
      ]..sort((x, y) => x.at.compareTo(y.at));

  /// Акт сверки с [from]: что было до него, движение и что осталось.
  String act(String supplier, String venue, DateTime from, DateTime now) {
    String day(DateTime d) => '${'${d.day}'.padLeft(2, '0')}.${'${d.month}'.padLeft(2, '0')}.${d.year}';
    String side(double v) => v == 0 ? 'расчёты закрыты' : v > 0 ? 'мы должны вам ${rub(v)}' : 'вы должны нам ${rub(-v)}';
    final all = rows, own = [for (final r in all) if (!r.at.isBefore(from)) r];
    final before = _r2(all.where((r) => r.at.isBefore(from)).fold(0, (a, r) => a + r.got - r.paid));
    final got = _r2(own.fold(0, (a, r) => a + r.got)), paid = _r2(own.fold(0, (a, r) => a + r.paid));
    return [
      'Сверка расчётов${venue.isEmpty ? '' : ', $venue'}',
      'Поставщик: $supplier',
      'Период: ${day(own.isEmpty || from.year > 2001 ? from : own.first.at)} – ${day(now)}',
      '',
      'На начало: ${side(before)}',
      for (final r in own) ...[
        if (r.got > 0) '${day(r.at)}  ${r.doc!.isOld ? 'долг до начала учёта' : 'товар'}${r.doc!.note.isEmpty ? '' : ' (${r.doc!.note})'}: ${rub(r.got)}',
        if (r.paid < 0) '${day(r.at)}  вернули деньги: ${rub(-r.paid)}',
        if (r.paid > 0) '${day(r.at)}  ${r.adv != null ? 'предоплата' : 'оплата'}: ${rub(r.paid)}',
      ],
      '',
      'Привезли: ${rub(got)}',
      'Оплатили: ${rub(paid)}',
      'Итого: ${side(_r2(before + got - paid))}',
    ].join('\n');
  }
}

/// После исправления остаток стал бы меньше нуля.
class ReceiptMinus implements Exception {
  final String item;
  final double after;
  final InventoryUnit unit;
  const ReceiptMinus(this.item, this.after, this.unit);
}
