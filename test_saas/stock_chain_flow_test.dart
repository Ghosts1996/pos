// Сквозная проверка склада (SaaS) на настоящем сервере данных: приход по
// сканеру попадает ровно на тот продукт, чей код отсканировали; в чек блюдо
// попало — остаток не тронут; чек закрыт — списано ровно то, что продали, один
// раз. Даже если ответ сервера потерялся, кассу выключили посреди оплаты,
// другая касса успела закрыть чек или продукт удалили со склада.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/stock_chain_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/invoice_doc.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/chestny_znak_service.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:hookah_pos/services/sale_scan.dart';
import 'package:hookah_pos/utils/scan_code.dart';
import 'package:hookah_pos/utils/stock_codes.dart';
import 'package:hookah_pos/widgets/scan_resolver.dart' show ScanProblem;
import 'package:http/http.dart' as http;

import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';
const _t = 'tenants/tenantA';
final _tag = (DateTime.now().microsecondsSinceEpoch % 100000).toString().padLeft(5, '0');

String _ean(String d) => '$d${[for (var i = 0; i < 10; i++) i].firstWhere((i) => ScanCode.checkDigitOk('$d$i'))}';

final _cola33 = _ean('4607$_tag' '001'), _cola50 = _ean('4607$_tag' '002');
final _whisky = _ean('5011$_tag' '003'), _milk = _ean('4607$_tag' '004');

/// Код «Честного знака» на банке: GTIN тот же, номер у каждой свой.
String _mark(String ean, String serial) => '010${ean}215aabb9311bb${serial}93dGVz';

Future<void> _post(String path, Object body) => http.post(Uri.parse('$_url$path'), body: jsonEncode(body));

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late LocalFirestore db;
  late Directory tmp;
  late String cola33, cola50, whisky, milk, egg, dough;
  late FirestoreService fs;
  var tables = 0;

  void use(LocalEngine e) {
    engine = e;
    db = LocalFirestore(e);
    AppDb.debugUse(db, engine: e);
    fs = FirestoreService();
  }

  Future<Map<String, dynamic>> doc(String path) async =>
      (await db.doc('$_t/$path').get(const GetOptions(source: Source.server))).data() ?? const {};
  Future<double> left(String id) async => ((await doc('inventoryItems/$id'))['quantity'] as num).toDouble();

  /// Строки журнала склада по продукту: сколько раз и сколько.
  Future<List<double>> moves(String id, {String type = 'writeoff'}) async {
    final s = await db.collection('$_t/inventoryMovements').where('itemId', isEqualTo: id).get(const GetOptions(source: Source.server));
    return [for (final d in s.docs) if (d.data()['type'] == type) (d.data()['delta'] as num).toDouble()];
  }

  Future<String> product(String name, InventoryUnit unit, String code, {double min = 0}) => fs.addInventoryItem(
      InventoryItem(id: '', name: '$name $_tag', unit: unit, codes: code.isEmpty ? const [] : [ScanCode.parse(code).key], minQuantity: min));

  Future<MenuItem> dish(MenuItem m) async {
    final id = await fs.addMenuItem(m);
    return MenuItem.fromDoc(await db.doc('$_t/menuItems/$id').get());
  }

  /// Чек с позициями на своём столе.
  Future<SessionModel> check(Map<MenuItem, int> items) async {
    final t = TableModel(id: 'chain${_tag}_${tables++}', name: 'Стол $tables', x: 0.1, y: 0.1);
    await fs.addTable(t);
    final id = await fs.openSession(table: t, employeeName: 'Анна');
    for (final e in items.entries) {
      await fs.addOrderItem(id, e.key, qty: e.value);
    }
    await engine.waitForPendingWrites();
    final n = items.values.fold(0, (a, b) => a + b);
    return (await fs.sessionStream(id).firstWhere((s) => s != null && s.orderItems.fold<int>(0, (a, i) => a + i.qty) == n))!;
  }

  Future<bool> pay(SessionModel s, {bool training = false}) => fs.closeSessionWithPayment(s.id, s.tableId,
      cash: s.totalWithDiscount,
      card: 0,
      comp: 0,
      orderItems: s.orderItems,
      employeeName: 'Анна',
      expectedTotal: s.totalWithDiscount,
      training: training);

  /// Вся очередь этой кассы дошла до сервера.
  Future<void> sent() async {
    for (var i = 0; i < 300 && engine.pending.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(engine.pending, isEmpty, reason: 'очередь записей ушла');
  }

  setUpAll(() async {
    FieldValueRecorder.install();
    tmp = Directory.systemTemp.createTempSync('chain');
    use(LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth()));
    engine.start();
    AppScope.enterTenant('tenantA');
    // База общая с другими файлами: их недосписанные чеки доводим заранее.
    while (await fs.finishPendingStock() > 0) {}
    cola33 = await product('Кола 0,33', InventoryUnit.pcs, _cola33);
    cola50 = await product('Кола 0,5', InventoryUnit.pcs, _cola50);
    whisky = await product('Виски Стаффорд 0,7 л', InventoryUnit.l, _whisky);
    milk = await product('Молоко 1 л', InventoryUnit.l, _milk);
    egg = await product('Яйцо', InventoryUnit.pcs, '');
    dough = await product('Мука', InventoryUnit.kg, '');
  });
  tearDown(() async {
    await _post('/__offline', {'on': false});
    NetStatus.online.value = true;
    engine.lastRejected.value = null;
    engine.reconnectNow();
    await sent();
  });
  tearDownAll(() => engine.dispose());

  test('приход по сканеру: каждый код — на свой продукт, упаковки посчитаны верно', () async {
    final stock = {for (final d in (await db.collection('$_t/inventoryItems').get()).docs) d.id: InventoryItem.fromDoc(d)};
    final paper = InvoiceDoc.scan();
    final heard = [
      for (var i = 0; i < 24; i++) _mark(_cola33, i.toString().padLeft(2, '0')), // 24 банки, у каждой свой номер
      _mark(_cola33, '03'), // та же банка второй раз — не считаем
      for (var i = 0; i < 12; i++) _cola50, // штрихкод у всех одинаковый — считаем каждый
      _whisky, _whisky, // бутылки 0,7 л
      _milk, _milk, _milk,
    ];
    for (final raw in heard) {
      final code = ScanCode.parse(raw), m = matchScan(code, stock.values);
      expect(m, isNotNull, reason: raw);
      paper.addScan(code, m!.item, m.qty!);
    }
    expect({for (final l in paper.lines) l.itemId: l.qty}, {cola33: 24, cola50: 12, whisky: 2, milk: 3});
    await InvoicePhotoService.post(paper, stock, employeeName: 'Анна');
    await sent();
    expect(await left(cola33), 24);
    expect(await left(cola50), 12, reason: 'похожая банка 0,33 не прибавилась к 0,5');
    expect(await left(whisky), 1.4, reason: 'две бутылки по 0,7 л');
    expect(await left(milk), 3);
    expect(await moves(cola33, type: 'receipt'), [24]);
    await fs.adjustInventoryQuantity(itemId: egg, itemName: 'Яйцо', unit: InventoryUnit.pcs, delta: 30, type: 'receipt', employeeName: 'Анна');
    await fs.adjustInventoryQuantity(itemId: dough, itemName: 'Мука', unit: InventoryUnit.kg, delta: 5, type: 'receipt', employeeName: 'Анна');
  });

  test('в чек добавили — остаток не тронут; чек закрыт — списано точно и один раз', () async {
    final can = await dish(MenuItem(id: '', categoryId: 'c', name: 'Кола 0,33', price: 150, inventoryItemId: cola33));
    final shot = await dish(MenuItem(id: '', categoryId: 'c', name: 'Виски 50 мл', price: 400, inventoryItemId: whisky, weight: 50, weightUnit: InventoryUnit.ml));
    final cakes = await dish(MenuItem(id: '', categoryId: 'c', name: 'Сырники', price: 350, components: [
      MenuItemComponent(inventoryItemId: egg, weight: 0.5, weightUnit: InventoryUnit.pcs),
      MenuItemComponent(inventoryItemId: dough, weight: 62.5, weightUnit: InventoryUnit.g),
      MenuItemComponent(inventoryItemId: milk, weight: 15, weightUnit: InventoryUnit.ml),
    ]));
    final s = await check({can: 2, shot: 3, cakes: 3});
    expect([await left(cola33), await left(whisky), await left(egg), await left(dough), await left(milk)], [24, 1.4, 30, 5, 3],
        reason: 'позиции в чеке — это ещё не продажа');

    expect(await pay(s), isTrue);
    await sent();
    expect(await left(cola33), 22);
    expect(await left(cola50), 12, reason: 'кола 0,5 ни при чём');
    expect(await left(whisky), 1.25);
    expect(await left(egg), 28.5, reason: 'по половинке яйца на порцию');
    expect(await left(dough), 4.8125);
    expect(await left(milk), 2.955);
    expect((await doc('sessions/${s.id}'))['stockDone'], isTrue);

    expect(await pay(s), isFalse, reason: 'второе «Оплатить» чек не закрывает');
    await sent();
    for (final (id, d) in [(cola33, -2.0), (whisky, -0.15), (egg, -1.5), (dough, -0.1875), (milk, -0.045)]) {
      expect(await moves(id), [d], reason: 'одна строка журнала на продукт');
    }
    expect(await fs.finishPendingStock(), 0);
  });

  test('ответ сервера потерялся на закрытии: чек закрыт этой кассой, склад списан один раз', () async {
    final can = await dish(MenuItem(id: '', categoryId: 'c', name: 'Кола 0,5', price: 170, inventoryItemId: cola50));
    final s = await check({can: 1});
    final was = await left(cola50);
    await _post('/__dropReply', {'count': 1});
    expect(await pay(s), isTrue, reason: 'сервер записал, а ответ не дошёл — это не «закрыли на другой кассе»');
    await sent();
    expect(await left(cola50), was - 1);
    expect(await moves(cola50), [-1]);
    final d = await doc('sessions/${s.id}');
    expect([d['status'], d['paymentCash'], d['stockDone']], ['closed', 170, true]);
    expect(engine.lastRejected.value, isNull);
  });

  test('без связи чек закрыт, а его успела закрыть другая касса: чужая оплата цела, второго списания нет', () async {
    final can = await dish(MenuItem(id: '', categoryId: 'c', name: 'Кола большая', price: 170, inventoryItemId: cola50));
    final s = await check({can: 1});
    final other = {...jsonDecode(jsonEncode({'tableId': s.tableId, 'tableName': 'Стол', 'status': 'closed', 'paymentCard': 170, 'closeId': 'other', 'stockDone': true, 'orderItems': []})) as Map};
    final was = await left(cola50);
    await _post('/__offline', {'on': true});
    NetStatus.online.value = false;
    expect(await pay(s), isTrue, reason: 'кассир видит «оплачено»');
    await _post('/__seed', {'path': '$_t/sessions/${s.id}', 'data': other});
    await _post('/__offline', {'on': false});
    NetStatus.online.value = true;
    engine.reconnectNow();
    await sent();
    final d = await doc('sessions/${s.id}');
    expect([d['paymentCard'], d['paymentCash'], d['closeId']], [170, null, 'other']);
    expect(await left(cola50), was);
    expect(engine.lastRejected.value, contains('не заплатил ли гость дважды'));
  });

  test('то же, но кассу до связи перезапустили', () async {
    final can = await dish(MenuItem(id: '', categoryId: 'c', name: 'Кола литр', price: 170, inventoryItemId: cola50));
    final s = await check({can: 1}), free = await check({can: 1});
    final was = await left(cola50);
    await _post('/__offline', {'on': true});
    NetStatus.online.value = false;
    expect(await pay(s), isTrue);
    expect(await pay(free), isTrue);
    await engine.flushToDisk();
    engine.dispose();
    // Первый чек без нас закрыла другая касса, второй — никто.
    await _post('/__seed', {'path': '$_t/sessions/${s.id}', 'data': {'tableId': s.tableId, 'status': 'closed', 'paymentCard': 170, 'closeId': 'other', 'stockDone': true}});
    await _post('/__offline', {'on': false});
    NetStatus.online.value = true;
    use(LocalEngine(baseUrl: _url, storageDir: tmp, auth: _TestAuth()));
    await engine.load();
    engine.start();
    await sent();
    final d = await doc('sessions/${s.id}'), f = await doc('sessions/${free.id}');
    expect([d['paymentCard'], d['paymentCash']], [170, null], reason: 'чужая оплата не затёрта');
    expect([f['status'], f['paymentCash'], f['stockDone']], ['closed', 170, true]);
    expect(await left(cola50), was - 1, reason: 'списан только свой чек');
    expect(engine.lastRejected.value, contains('уже закрыли на другой кассе'));
  });

  test('продукт удалили, пока касса была без связи: чек закрыт, остальное списано', () async {
    final gone = await product('Сироп пробный', InventoryUnit.ml, '');
    await fs.adjustInventoryQuantity(itemId: gone, itemName: 'Сироп', unit: InventoryUnit.ml, delta: 500, type: 'receipt', employeeName: 'Анна');
    final latte = await dish(MenuItem(id: '', categoryId: 'c', name: 'Латте', price: 250, components: [
      MenuItemComponent(inventoryItemId: milk, weight: 200, weightUnit: InventoryUnit.ml),
      MenuItemComponent(inventoryItemId: gone, weight: 20, weightUnit: InventoryUnit.ml),
    ]));
    for (final online in [false, true]) {
      final s = await check({latte: 1});
      final was = await left(milk);
      if (!online) {
        await _post('/__offline', {'on': true});
        NetStatus.online.value = false;
        expect(await pay(s), isTrue);
        await _post('/__seed', {'path': '$_t/inventoryItems/$gone', 'delete': true});
        await _post('/__offline', {'on': false});
        NetStatus.online.value = true;
        engine.reconnectNow();
      } else {
        expect(await pay(s), isTrue);
      }
      await sent();
      final d = await doc('sessions/${s.id}');
      expect([d['status'], d['paymentCash'], d['stockDone']], ['closed', 250, true], reason: 'связь: $online');
      expect(await left(milk), closeTo(was - 0.2, 1e-9));
      expect(await doc('inventoryItems/$gone'), isEmpty, reason: 'удалённый продукт не воскрес');
      expect(engine.lastRejected.value, isNull);
    }
  });

  test('касса выключилась до списания: дежурная касса списывает потом, один раз', () async {
    final can = await dish(MenuItem(id: '', categoryId: 'c', name: 'Кола стекло', price: 190, inventoryItemId: cola33));
    final s = await check({can: 3});
    final was = await left(cola33);
    final at = Timestamp.fromDate(DateTime.now().subtract(const Duration(minutes: 5)));
    await db.doc('$_t/sessions/${s.id}').update({'status': 'closed', 'closedAt': at, 'paymentCash': 570, 'stockDone': false});
    expect(await Future.wait([fs.finishPendingStock(), fs.finishPendingStock()]), unorderedEquals([1, 0]), reason: 'две кассы разом');
    expect(await left(cola33), was - 3);
    expect(await fs.finishPendingStock(), 0);
    expect(await left(cola33), was - 3);
  });

  test('возврат кладёт продукты обратно один раз, отмена возврата списывает снова, учебный чек склад не трогает', () async {
    final can = await dish(MenuItem(id: '', categoryId: 'c', name: 'Кола возврат', price: 150, inventoryItemId: cola33));
    final s = await check({can: 2});
    final was = await left(cola33);
    await pay(s);
    await fs.refundSession(s.id, employeeName: 'Анна');
    expect(await fs.restockRefundedSession(s.id, employeeName: 'Анна'), 1);
    expect(await fs.restockRefundedSession(s.id, employeeName: 'Анна'), 0);
    expect(await left(cola33), was);
    await fs.undoRefundSession(s.id, employeeName: 'Анна');
    expect(await left(cola33), was - 2);

    final lesson = await check({can: 1});
    expect(await pay(lesson, training: true), isTrue);
    await sent();
    expect(await left(cola33), was - 2);
    expect(await fs.finishPendingStock(), 0);
  });

  test('скан в чеке: нужная позиция меню, а не похожая; порции одной бутылки — на выбор', () async {
    Future<List<String>> names(String raw) async => [for (final m in (await SaleScan.find(fs, raw)).items) m.name];
    Future<String> why(String raw) async {
      try {
        await SaleScan.find(fs, raw);
        return '';
      } on ScanProblem catch (e) {
        return e.message;
      }
    }

    final big = await names(_cola50);
    expect(big, containsAll(['Кола 0,5', 'Кола литр']));
    expect(big, isNot(contains('Кола 0,33')), reason: 'банка 0,33 и бутылка 0,5 — разные товары');
    await dish(MenuItem(id: '', categoryId: 'c', name: 'Виски 100 мл', price: 750, inventoryItemId: whisky, weight: 100, weightUnit: InventoryUnit.ml));
    expect(await names(_whisky), ['Виски 50 мл', 'Виски 100 мл']);
    expect(await why(_milk), contains('ни одна позиция меню'), reason: 'сырники и латте молоко только используют');
    expect(await why(_ean('4600${_tag}999')), contains('не привязан'));
    expect((await names(_mark(_cola33, '77'))).toSet(), containsAll(['Кола 0,33']));
    // Общепит вывел товар из оборота при приёмке — хватит штрихкода; магазин
    // продаёт каждую банку по её коду.
    expect(await why(_cola33), '');
    czHoreca = false;
    addTearDown(() => czHoreca = true);
    expect(await why(_cola33), contains('квадратный код'), reason: 'пришла по маркировке — штрихкода мало');
    expect(await why('${'A' * 68}'), contains('Вскрытие бутылок'));

    // Убрали из чека — код снова можно продать; пока в чеке — нельзя.
    final cz = ChestnyZnakService();
    final can = (await SaleScan.find(fs, _mark(_cola33, '77'))).items.first;
    final code = cz.parse(_mark(_cola33, '77'))!;
    final a = await check({can: 1}), b = await check({can: 1});
    expect(await cz.soldProblem(code, receiptId: a.id), isNull);
    await cz.attachToReceipt(code, receiptId: a.id, menuItemId: can.id, itemName: can.name);
    expect(await cz.soldProblem(code, receiptId: a.id), contains('уже в чеке'));
    expect(await cz.soldProblem(code, receiptId: b.id), contains('уже продан'));
    await fs.changeOrderItemQty(a.id, a.orderItems.first.lineId, -1);
    await sent();
    expect(await cz.soldProblem(code, receiptId: b.id), isNull);
  });

  test('товар привязан без количества: штучный — одна штука, наливной не угадываем', () async {
    final cup = await product('Стакан', InventoryUnit.pcs, '');
    await fs.adjustInventoryQuantity(itemId: cup, itemName: 'Стакан', unit: InventoryUnit.pcs, delta: 2, type: 'receipt', employeeName: 'Анна');
    final water = await dish(MenuItem(id: '', categoryId: 'c', name: 'Вода стакан', price: 50, inventoryItemId: cup));
    final rum = await dish(MenuItem(id: '', categoryId: 'c', name: 'Виски без граммовки', price: 300, inventoryItemId: whisky));
    final was = await left(whisky);
    await pay(await check({water: 1, rum: 1}));
    await sent();
    expect(await left(cup), 1);
    expect(await left(whisky), was);
    await pay(await check({water: 1}));
    await sent();
    expect(await left(cup), 0);
    for (var i = 0; i < 50 && (await doc('menuItems/${water.id}'))['available'] != false; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect((await doc('menuItems/${water.id}'))['available'], isFalse, reason: 'кончился — в стоп-лист');
  });
}
