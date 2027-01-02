// Один рабочий день целиком, сквозной цепочкой на настоящих сервисах кассы и
// настоящем сервере данных: накладные (ЕГАИС, ЭДО) → склад → заготовки и
// техкарты → заказы → экран кухни → марки «Честного знака» → оплата всеми
// способами → кассовый чек (тег 1162) → списание → возвраты → списания боя,
// порчи и питания персонала → акты в ЕГАИС → Z-отчёт → сверка.
//
// Рядом идёт отдельный счётчик: свои деньги, граммы и марки, посчитанные не
// кодом кассы. В конце всё обязано сойтись до копейки, грамма и марки.
// Подставные только приборы и чужие серверы: касса с ОФД, «Честный знак»
// (ТС ПИоТ по HTTP), ЕГАИС с УТМ — по форматам из их описаний.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/full_day_simulation_test.dart
//   BILLS=300 SEED=5 — длиннее день и другая случайность
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 15))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/cash_op.dart';
import 'package:hookah_pos/models/fiscal_receipt.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/marking_code.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/discount_card.dart';
import 'package:hookah_pos/models/session_model.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/bill_receipt.dart';
import 'package:hookah_pos/services/chestny_znak_service.dart';
import 'package:hookah_pos/services/egais_bottles.dart';
import 'package:hookah_pos/services/egais_service.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/services/fiscal_queue.dart';
import 'package:hookah_pos/services/fiscal_refund.dart';
import 'package:hookah_pos/services/guest_link_service.dart';
import 'package:hookah_pos/services/invoice_photo_service.dart';
import 'package:hookah_pos/services/kassa_service.dart';
import 'package:hookah_pos/services/net_status.dart';
import 'package:hookah_pos/services/piot_service.dart';
import 'package:hookah_pos/services/receipt_lines.dart';
import 'package:hookah_pos/services/stock_writeoff.dart';
import 'package:hookah_pos/utils/egais_invoice.dart';
import 'package:hookah_pos/utils/scan_code.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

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
final _bills = int.parse(Platform.environment['BILLS'] ?? '60');
final _seed = int.parse(Platform.environment['SEED'] ?? '1');

int _kop(num v) => (v * 100).round();

/// Онлайн-касса с ОФД и «Честным знаком» за ней: чек с тем же номером второй
/// раз не пробивает, марки выводит из оборота по чеку и возвращает по возврату.
class _Ofd extends NoKassaService {
  _Ofd(this.rnd);
  final Random rnd;
  final receipts = <String, FiscalReceipt>{};
  final money = <String, int>{}; // вид оплаты → копейки, возвраты с минусом
  final marks = <String, int>{}; // марка → продана − возвращена
  final goods = <String, int>{}; // код товара (общепит) → штук
  final trouble = <String>[];
  var calls = 0;
  @override
  bool get isAvailable => true;

  @override
  Future<FiscalReceiptResult> sendReceipt(FiscalReceipt r) async {
    calls++;
    final dice = rnd.nextInt(14);
    if (dice == 0) return const FiscalReceiptResult.unreachable('касса не ответила');
    if (!receipts.containsKey(r.receiptId)) _take(r);
    if (dice == 1) return const FiscalReceiptResult.unreachable('ответ потерялся');
    return FiscalReceiptResult.success(fiscalDocumentNumber: '${receipts.length}');
  }

  void _take(FiscalReceipt r) {
    receipts[r.receiptId] = r;
    final k = r.refund ? -1 : 1;
    final lines = r.items.fold<int>(0, (a, i) => a + _kop(i.price * i.quantity)), paid = r.payments.fold<int>(0, (a, p) => a + _kop(p.amount));
    if (lines != paid) trouble.add('${r.receiptId}: строки $lines, оплаты $paid');
    for (final p in r.payments) {
      if (p.amount < 0) trouble.add('${r.receiptId}: оплата с минусом');
      money[p.type] = (money[p.type] ?? 0) + k * _kop(p.amount);
    }
    for (final i in r.items) {
      final code = i.markingCode ?? '';
      if (code.isEmpty) continue;
      if (i.horeca) {
        if (code.length != 14) trouble.add('${r.receiptId}: вместо кода товара $code');
        goods[code] = (goods[code] ?? 0) + k * i.quantity.round();
        continue;
      }
      if (i.quantity != 1) trouble.add('${r.receiptId}: одна марка на ${i.quantity} шт');
      final key = MarkingCode.tryParse(code)!.uniqueKey;
      final n = marks[key] = (marks[key] ?? 0) + k;
      if (n < 0 || n > 1) trouble.add('${r.receiptId}: марка $key выведена $n раз');
      if (!code.contains('\u001d') && code.startsWith('01')) trouble.add('${r.receiptId}: код без разделителя GS');
    }
  }
}

/// ТС ПИоТ: отвечает о каждом коде; проданное помнит по ОФД.
class _Piot {
  _Piot(this.ofd, this.rnd);
  final _Ofd ofd;
  final Random rnd;
  late HttpServer server;
  final bad = <String>{};
  var asked = 0;
  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      asked++;
      // Изредка молчит дольше полутора секунд — касса не ждёт.
      if (rnd.nextInt(25) == 0) await Future<void>.delayed(const Duration(milliseconds: 1700));
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'codesResponse': [
          {
            'code': 0, 'reqId': 'rq-$asked', 'reqTimestamp': 1794560000000 + asked, //
            'codes': [
              for (final c in body['codes'] as List)
                () {
                  final raw = _decode('$c'), key = MarkingCode.tryParse(raw)?.uniqueKey ?? raw;
                  return {
                    'cis': raw, 'found': true, 'valid': true, 'verified': true, 'realizable': true, 'utilised': true,
                    'isBlocked': bad.contains(key), 'sold': (ofd.marks[key] ?? 0) > 0, 'errorCode': 0, //
                  };
                }(),
            ],
          },
        ],
      }));
      await req.response.close().catchError((Object _) {});
    });
  }

  static String _decode(String c) {
    if (MarkingCode.tryParse(c) != null) return c;
    try {
      return utf8.decode(base64Decode(c));
    } catch (_) {
      return c;
    }
  }
}

/// ЕГАИС за УТМ: свой учёт бутылок на складе и в зале.
class _Egais {
  late HttpServer server;
  final tickets = <String, String>{}, queue = <({String id, String doc, String xml})>[];
  final stock = <String, int>{}, shop = <String, int>{}, f2OfMark = <String, String>{}, acts = <String, int>{};
  final gone = <String>{};
  var n = 0;
  bool down = false;
  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join(), res = req.response;
      if (down) {
        res.statusCode = 503;
        return res.close();
      }
      if (req.method == 'GET') {
        final id = req.uri.pathSegments.last, base = 'http://127.0.0.1:${server.port}/opt/out';
        res.write(id == 'out' ? '<A>${[for (final k in tickets.keys) '<url replyId="$k">$base/Ticket/$k</url>'].join()}</A>' : tickets[id] ?? '');
        return res.close();
      }
      final id = 'req-${++n}';
      queue.add((id: id, doc: req.uri.pathSegments.last, xml: body));
      res.write('<A><url>$id</url></A>');
      return res.close();
    });
  }

  void work() {
    while (queue.isNotEmpty) {
      final q = queue.removeAt(0);
      var ok = true;
      if (q.doc == 'TransferToShop') {
        final f2 = RegExp('<[a-z]+:F2RegId>([^<]+)<').firstMatch(q.xml)![1]!;
        final qty = num.parse(RegExp('<tts:Quantity>([^<]+)<').firstMatch(q.xml)![1]!).toInt();
        ok = (stock[f2] ?? 0) >= qty;
        if (ok) {
          stock[f2] = stock[f2]! - qty;
          shop[f2] = (shop[f2] ?? 0) + qty;
        }
      } else {
        for (final m in RegExp('<MarkCode>([^<]+)</MarkCode>').allMatches(q.xml)) {
          final mark = m[1]!, f2 = f2OfMark[mark]!;
          acts[mark] = (acts[mark] ?? 0) + 1;
          ok = ok && !gone.contains(mark) && (shop[f2] ?? 0) > 0;
          if (ok) {
            shop[f2] = shop[f2]! - 1;
            gone.add(mark);
          }
        }
      }
      tickets[q.id] = '<x><Conclusion>Accepted</Conclusion><OperationResult><OperationResult>${ok ? 'Accepted' : 'Rejected'}'
          '</OperationResult><OperationComment></OperationComment></OperationResult></x>';
    }
  }
}

String _waybill(String id, List<String> marks, double price) => '''<ns:Documents xmlns:ns="x" xmlns:wb="y" xmlns:pref="p" xmlns:oref="o" xmlns:ce="c">
<ns:Document><ns:WayBill_v4><wb:Identity>W$id</wb:Identity>
<wb:Header><wb:NUMBER>N$id</wb:NUMBER><wb:Date>2027-01-02</wb:Date><wb:Shipper><oref:UL><oref:ShortName>Алкоторг</oref:ShortName></oref:UL></wb:Shipper></wb:Header><wb:Content>
<wb:Position><wb:Identity>1</wb:Identity><wb:Product><pref:FullName>Виски День</pref:FullName><pref:AlcCode>0300000000077</pref:AlcCode>
<pref:Capacity>0.7</pref:Capacity><pref:AlcVolume>40</pref:AlcVolume><pref:ProductVCode>229</pref:ProductVCode>
<pref:Producer><oref:UL><oref:ClientRegId>010000000009</oref:ClientRegId><oref:FullName>Завод</oref:FullName></oref:UL></pref:Producer></wb:Product>
<wb:Quantity>${marks.length}</wb:Quantity><wb:Price>$price</wb:Price><wb:InformF2><ce:MarkInfo><ce:boxpos><ce:amclist>
${marks.map((m) => '<ce:amc>$m</ce:amc>').join()}</ce:amclist></ce:boxpos></ce:MarkInfo></wb:InformF2></wb:Position>
</wb:Content></ns:WayBill_v4></ns:Document></ns:Documents>''';

String _gtin(String d13) => '$d13${[for (var i = 0; i < 10; i++) i].firstWhere((i) => ScanCode.checkDigitOk('$d13$i'))}';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  final run = '${DateTime.now().microsecondsSinceEpoch}';
  late LocalEngine engine;
  late FirestoreService fs;

  Future<void> post(String path, Object body) => http.post(Uri.parse('$_url$path'), body: jsonEncode(body));
  Future<void> sent() async {
    for (var i = 0; i < 600 && engine.pending.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(engine.pending, isEmpty, reason: 'очередь записей ушла');
  }

  Future<void> net(bool on) async {
    await post('/__offline', {'on': !on});
    NetStatus.online.value = on;
    if (on) engine.reconnectNow();
  }

  Future<List<Map<String, dynamic>>> all(String col, {LocalFirestore? from}) async {
    final c = from == null ? AppScope.col(col) : from.collection('tenants/${AppScope.tenantId}/$col');
    return [for (final d in (await c.get(const GetOptions(source: Source.server))).docs) {...d.data(), 'id': d.id}];
  }

  void use(LocalEngine e) {
    engine = e..start();
    AppDb.debugUse(LocalFirestore(e), engine: e);
    fs = FirestoreService();
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    FieldValueRecorder.install();
    use(LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('day'), auth: _TestAuth()));
  });
  tearDownAll(() => engine.dispose());

  for (final horeca in [true, false]) {
    test('день целиком, $_bills счетов, «Честный знак» — ${horeca ? 'общепит' : 'магазин, марка в чеке'}', () async {
      final rnd = Random(_seed * 2 + (horeca ? 1 : 0));
      final t = 'day$run${horeca ? 'h' : 's'}';
      await post('/__seed', {'path': 'tenants/$t', 'data': {'name': 'День', 'slug': t, 'status': 'active'}});
      await post('/__seed', {'path': 'tenantMembers/${t}_ownerA', 'data': {'tenantId': t, 'userId': 'ownerA', 'role': 'owner', 'status': 'active'}});
      await post('/__events', {'tenant': t});
      AppScope.enterTenant(t);
      final ofd = _Ofd(rnd), piot = _Piot(ofd, rnd), egais = _Egais();
      await piot.start();
      await egais.start();
      final utm = EgaisUtmService(utmHost: '127.0.0.1', utmPort: egais.server.port, fsrarId: '030000000001');
      kassaService = ofd;
      czHoreca = horeca;
      activePiot = PiotService(url: 'http://127.0.0.1:${piot.server.port}');
      addTearDown(() async {
        kassaService = NoKassaService();
        activePiot = null;
        czHoreca = true;
        await piot.server.close(force: true);
        await egais.server.close(force: true);
        await net(true);
      });
      final cz = ChestnyZnakService(), link = GuestLinkService();

      // Свой учёт: продукт → сколько должно быть (в его единицах) и какие
      // движения каждого вида.
      final due = <String, double>{};
      final flow = <String, Map<String, double>>{};
      void move(String id, String kind, double v) {
        due[id] = (due[id] ?? 0) + v;
        (flow[id] ??= {})[kind] = (flow[id]![kind] ?? 0) + v;
      }

      // ------------------------------------------------- справочники и приход
      await AppScope.col('menuCategories').doc('k').set({'name': 'Кухня', 'kind': 'kitchen', 'order': 1});
      await AppScope.col('menuCategories').doc('b').set({'name': 'Бар', 'kind': 'bar', 'order': 2});
      await AppScope.col('clients').doc('g1').set({'name': 'Гость', 'bonusBalance': 5000, 'totalSpent': 0, 'visits': 0});
      final shiftId = await fs.openShiftIfNeeded('Анна', employeeId: 'e1');

      final cola14 = _gtin('0${'4' * 12}'), cig14 = _gtin('0${'6' * 12}');
      String colaMark(int n) => '01$cola14' '215${n.toString().padLeft(6, 'a')}\u001d93dGVz';
      String cigMark(int n) => '$cig14${'N${n.toString().padLeft(6, '0')}'}ACVUdGVz';
      final colaShelf = [for (var i = 0; i < 24; i++) colaMark(i)], cigShelf = [for (var i = 0; i < 10; i++) cigMark(i)];
      var colaNo = colaShelf.length, cigNo = cigShelf.length;

      Future<Map<String, InventoryItem>> stock() async => {for (final i in await fs.inventoryItemsStream().first) i.id: i};
      final upd = InvoiceDoc(supplier: 'ООО Опт', number: '17', date: '02.01.2027', via: 'edo', lines: [
        InvoiceLine(name: 'Мука', qty: 50, unitLabel: 'кг', unit: InventoryUnit.kg, price: 60),
        InvoiceLine(name: 'Томаты', qty: 40, unitLabel: 'кг', unit: InventoryUnit.kg, price: 180),
        InvoiceLine(name: 'Сыр', qty: 12000, unitLabel: 'г', unit: InventoryUnit.g, price: 0.72, total: 8640),
        InvoiceLine(name: 'Молоко', qty: 60, unitLabel: 'л', unit: InventoryUnit.l, price: 85),
        InvoiceLine(name: 'Кофе', qty: 7, unitLabel: 'кг', unit: InventoryUnit.kg, price: 1490.9, total: 10436.33),
        InvoiceLine(name: 'Кола 0,33', qty: 24, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 52, codes: [cola14],
            marks: {for (final m in colaShelf) ScanCode.parse(m).onceKey}),
        InvoiceLine(name: 'Сигареты', qty: 10, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 140, codes: [cig14],
            marks: {for (final m in cigShelf) ScanCode.parse(m).onceKey}),
      ]);
      expect(await InvoicePhotoService.alreadyPosted(upd), isFalse);
      await InvoicePhotoService.post(upd, {}, employeeName: 'Анна');
      await sent();
      expect(await InvoicePhotoService.alreadyPosted(upd), isTrue, reason: 'та же накладная второй раз не проводится');

      final marks = [for (var i = 0; i < 6; i++) 'D$i$run${horeca ? 'H' : 'S'}'.padRight(68, 'X')];
      final wb = EgaisWaybill.parse(_waybill(t, marks, 1400))!
          .withReg(EgaisRegInfo(identity: 'W$t', number: 'N$t', regId: 'TTN-$t', informF2ByPosition: {'1': 'FB-$t'}));
      egais.stock['FB-$t'] = marks.length;
      for (final m in marks) {
        egais.f2OfMark[m] = 'FB-$t';
      }
      await EgaisBottles.registerWaybill(wb);
      await AppScope.col('settings').doc('egaisActs').set({'acts': {wb.regId: {'kind': 'accepted', 'number': 'N$t'}}}, SetOptions(merge: true));
      await InvoicePhotoService.post(invoiceFromWaybill(wb), await stock(), employeeName: 'Анна');
      await sent();
      // УТМ лежал, когда переводили в зал: документ не потерян, перевод — потом.
      egais.down = true;
      await expectLater(EgaisBottles.transferWaybill(utm, wb), throwsA(isA<EgaisException>()));
      egais.down = false;
      await EgaisBottles.transferWaybill(utm, wb);
      egais.work();
      await EgaisBottles.applyTickets(utm);

      final byName = {for (final i in (await stock()).values) i.name: i};
      String idOf(String start) => byName.entries.firstWhere((e) => e.key.startsWith(start)).value.id;
      final flour = idOf('Мука'), tomato = idOf('Томаты'), cheese = idOf('Сыр'), milk = idOf('Молоко'), coffee = idOf('Кофе');
      final cola = idOf('Кола'), cig = idOf('Сигареты'), whisky = idOf('Виски');
      for (final (id, v) in [(flour, 50.0), (tomato, 40.0), (cheese, 12000.0), (milk, 60.0), (coffee, 7.0), (cola, 24.0), (cig, 10.0), (whisky, 4.2)]) {
        move(id, 'receipt', v);
      }
      MenuItemComponent part(String id, double w, [InventoryUnit u = InventoryUnit.g, double loss = 0]) =>
          MenuItemComponent(inventoryItemId: id, weight: w, weightUnit: u, lossPercent: loss);

      // Заготовки: тесто готовят заранее, соус — «под заказ», внутри блюда.
      final dough = await fs.addInventoryItem(InventoryItem(id: '', name: 'Тесто', unit: InventoryUnit.kg, recipeOutput: 10,
          recipe: [part(flour, 6, InventoryUnit.kg), part(milk, 4000, InventoryUnit.ml)]));
      final sauce = await fs.addInventoryItem(InventoryItem(id: '', name: 'Соус', unit: InventoryUnit.g, recipeOutput: 800, madeToOrder: true,
          recipe: [part(tomato, 1, InventoryUnit.kg), part(cheese, 80)]));
      await sent();
      Future<void> bake() async {
        await fs.producePrepared((await stock())[dough]!, 10, employeeName: 'Повар');
        move(flour, 'production', -6);
        move(milk, 'production', -4);
        move(dough, 'production', 10);
      }

      await bake();

      MenuItem item(String id, String cat, String name, double price, {List<MenuItemComponent> recipe = const [], String from = '', double w = 0,
              InventoryUnit u = InventoryUnit.g, bool byWeight = false, bool tobacco = false, String vat = '', List<ModifierGroup> mods = const []}) =>
          MenuItem(id: id, categoryId: cat, name: name, price: price, components: recipe, inventoryItemId: from, weight: w, weightUnit: u,
              byWeight: byWeight, tobacco: tobacco, vat: vat, modifierGroups: mods);
      final menu = {
        for (final m in [
          item('pizza', 'k', 'Пицца', 689.9, vat: 'vat5', recipe: [part(dough, 250), part(sauce, 80), part(cheese, 90)], mods: [
            ModifierGroup(name: 'Борт', options: [ModifierOption(name: 'Сырный', price: 99.5, inventoryItemId: cheese, weight: 40, weightUnit: InventoryUnit.g)]),
          ]),
          item('salad', 'k', 'Салат на вес', 890, byWeight: true, recipe: [part(tomato, 600, InventoryUnit.g, 20), part(cheese, 0.2, InventoryUnit.kg)]),
          item('latte', 'b', 'Латте', 249, vat: 'vat22', recipe: [part(milk, 200, InventoryUnit.ml), part(coffee, 18)]),
          item('cola', 'b', 'Кола', 189, from: cola),
          item('whisky', 'b', 'Виски 50', 430.33, from: whisky, w: 50, u: InventoryUnit.ml),
          item('cig', 'b', 'Сигареты', 210, from: cig, tobacco: true),
        ])
          m.id: m,
      };
      for (final m in menu.values) {
        await AppScope.col('menuItems').doc(m.id).set(m.toMap());
      }

      /// Сколько чего уходит на одну штуку строки — посчитано здесь, не кассой.
      void draw(OrderItem l, int qty, String kind, double k) {
        switch (l.menuItemId) {
          case 'pizza':
            move(dough, kind, k * .25 * qty);
            move(tomato, kind, k * .1 * qty); // 80 г соуса = 100 г томатов и 8 г сыра
            move(cheese, kind, k * (90 + 8 + (l.mods.contains('Сырный') ? 40 : 0)) * qty);
          case 'salad':
            final kg = double.parse(l.mods.last.split(' ').first.replaceAll(',', '.'));
            move(tomato, kind, k * .75 * kg * qty); // 600 г после чистки = 750 г
            move(cheese, kind, k * 200 * kg * qty);
          case 'latte':
            move(milk, kind, k * .2 * qty);
            move(coffee, kind, k * .018 * qty);
          case 'cola':
            move(cola, kind, k * qty);
          case 'whisky':
            move(whisky, kind, k * .05 * qty);
          case 'cig':
            move(cig, kind, k * qty);
        }
      }

      // ---------------------------------------------------------------- зал
      final paid = <String, int>{'cash': 0, 'card': 0, 'bonus': 0};
      final refunds = <String, int>{'cash': 0, 'card': 0, 'bonus': 0};
      var sold = 0, back = 0, tables = 0, splits = 0, reopened = 0, losses = 0, offline = 0, dropped = 0, voided = 0, refusedMarks = 0;
      final liveMarks = <String>{}; // марки, которые должны быть выведены
      final gtinQty = <String, int>{};
      final seen = <String>{};

      Future<SessionModel> fresh(String id) async => SessionModel.fromDoc(await AppScope.col('sessions').doc(id).get(const GetOptions(source: Source.server)));
      Future<Map<String, MenuItem>> cards() async => menu;

      /// Сканер у стойки: то с GS, то без, то с префиксом «]d2».
      String scanned(String mark) => switch (rnd.nextInt(3)) { 0 => mark, 1 => mark.replaceAll('\u001d', ''), _ => mark.startsWith('01') ? ']d2$mark' : mark };

      Future<void> scan(String sid, String item, String mark) async {
        final code = MarkingCode.tryParse(scanned(mark))!;
        var c = await cz.sellCheck(code, receiptId: sid);
        // Возврат этой упаковки ещё ждёт кассу — в «Честном знаке» она продана.
        for (var k = 0; k < 40 && c.problem != null && FiscalQueue.pending.value > 0; k++) {
          await FiscalQueue.flush();
          c = await cz.sellCheck(code, receiptId: sid);
        }
        expect(c.problem, isNull, reason: 'свободную марку ${code.serial} продать можно; её чеки: '
            '${[for (final r in ofd.receipts.values) if (r.items.any((i) => (i.markingCode ?? '').contains(code.serial))) r.receiptId]}, очередь ${FiscalQueue.pending.value}, счёт $sid');
        await cz.attachToReceipt(code, receiptId: sid, menuItemId: item, itemName: menu[item]!.name, permit: c.permit);
        // Та же упаковка второй раз — отказ: и здесь, и в другом счёте.
        if (rnd.nextInt(4) == 0) {
          for (final other in [sid, 'другой']) {
            expect((await cz.sellCheck(MarkingCode.tryParse(scanned(mark))!, receiptId: other)).problem, isNotNull);
            refusedMarks++;
          }
        }
      }

      String take(List<String> shelf) => shelf.removeAt(rnd.nextInt(shelf.length));
      final onBill = <String, List<(String, String)>>{}; // счёт → (позиция, марка)

      /// Дописать в счёт: маркированное — со сканом.
      Future<void> add(String sid, String id, {List<String> mods = const [], double kg = 0, int qty = 1}) async {
        await fs.addOrderItem(sid, menu[id]!, qty: qty, mods: mods, weightKg: kg, employeeId: 'e1');
        if (id == 'cig' || id == 'cola' && !horeca) {
          for (var k = 0; k < qty; k++) {
            final m = take(id == 'cola' ? colaShelf : cigShelf);
            await scan(sid, id, m);
            (onBill[sid] ??= []).add((id, m));
          }
        }
      }

      Future<List<FiscalReceipt>> receipt(SessionModel s, CheckMoney money) async => [
            buildCheck(s,
                menuOf: (id) => menu[id],
                codes: await cz.codesForReceiptDetailed(s.id, qty: qtyByItem(s.orderItems)),
                gtins: await fs.gtinsOf(s),
                money: money),
          ];

      /// Оплата как на экране: чек, деньги, закрытие, остаток чека.
      Future<void> pay(String sid) async {
        await engine.waitForPendingWrites();
        var s = await fresh(sid);
        final total = _kop(s.totalWithDiscount);
        var bonus = 0;
        final way = rnd.nextInt(6);
        if (way == 5) {
          final want = s.orderItems.where((l) => !l.noPromo).fold<double>(0, (a, l) => a + l.price * l.qty) * (1 - s.discountPercent / 100);
          bonus = _kop(await link.redeemBonuses(clientUid: 'g1', sessionId: sid, requested: min(300, (want * .5).floorToDouble())));
        }
        final rest = total - bonus;
        final cash = switch (way) { 0 || 5 => rest, 1 || 2 => 0, _ => rnd.nextInt(rest + 1) };
        final card = rest - cash;
        // Каждая марка в счёте — со сканом, касса ничего лишнего не просит.
        expect(await fs.unscannedMarked(s), isEmpty);
        final money = CheckMoney(cash: cash / 100, card: card / 100, bonus: bonus / 100);
        final blind = rnd.nextInt(8) == 0;
        BillReceipt? bill;
        final parts = await receipt(s, money);
        if (blind) {
          offline++;
          await net(false);
        } else {
          for (var k = 0; k < 40 && (bill == null || bill.unsure); k++) {
            bill = bill == null ? (await BillReceipt.issue(s, parts, number: 1, by: 'Анна')).$1 : (await BillReceipt.send(s, bill, by: 'Анна')).$1;
          }
          expect(bill!.unsure, isFalse);
          if (rnd.nextInt(6) == 0) {
            dropped++;
            await post('/__dropReply', {'count': 1});
          }
        }
        final ok = await fs.closeSessionWithPayment(sid, s.tableId, cash: cash / 100, card: card / 100, comp: 0, bonusSpent: bonus / 100,
            orderItems: s.orderItems, employeeName: 'Анна', expectedTotal: s.totalWithDiscount, loyaltyClientUid: bonus > 0 ? 'g1' : '');
        expect(ok, isTrue);
        for (final r in BillReceipt.settle(bill, parts)) {
          final res = await FiscalQueue.send(r);
          expect(res.success || res.queued, isTrue);
        }
        if (blind) await net(true);
        await sent();
        // Второе нажатие «Оплатить» ничего не меняет.
        if (rnd.nextInt(5) == 0) {
          expect(await fs.closeSessionWithPayment(sid, s.tableId, cash: total / 100, card: 0, comp: 0, orderItems: s.orderItems, employeeName: 'Анна', expectedTotal: s.totalWithDiscount), isFalse);
        }
        await fs.saveFiscalReceipt(sid, parts.first.toJson());
        if (bonus > 0) {
          await link.accrueBonuses(clientUid: 'g1', sessionId: sid, paidAmount: rest / 100, billTotal: total / 100, bonusSpent: bonus / 100, items: s.orderItems);
        }
        s = await fresh(sid);
        expect(s.status, 'closed');
        paid['cash'] = paid['cash']! + cash;
        paid['card'] = paid['card']! + card;
        paid['bonus'] = paid['bonus']! + bonus;
        sold += total;
        for (final l in s.orderItems) {
          draw(l, l.qty, 'sale', -1);
          if (l.menuItemId == 'cola' && horeca) gtinQty[cola14] = (gtinQty[cola14] ?? 0) + l.qty;
        }
        liveMarks.addAll([for (final (_, m) in onBill[sid] ?? const <(String, String)>[]) MarkingCode.tryParse(m)!.uniqueKey]);
      }

      void unsell(SessionModel s) {
        final c = _kop(s.paymentCash), k = _kop(s.paymentCard), b = _kop(s.totalWithDiscount) - c - k;
        refunds['cash'] = refunds['cash']! + c;
        refunds['card'] = refunds['card']! + k;
        refunds['bonus'] = refunds['bonus']! + b;
        back += _kop(s.totalWithDiscount);
        for (final l in s.orderItems) {
          if (l.menuItemId == 'cola' && horeca) gtinQty[cola14] = gtinQty[cola14]! - l.qty;
        }
        for (final (_, m) in onBill[s.id] ?? const <(String, String)>[]) {
          liveMarks.remove(MarkingCode.tryParse(m)!.uniqueKey);
        }
      }

      // Бармен вскрывает бутылку, когда прошлая кончилась.
      final bar = [...marks];
      var poured = 0.0;
      Future<void> openBottles() async {
        final used = -(flow[whisky]?['sale'] ?? 0) - (flow[whisky]?['refund'] ?? 0);
        while (used > poured + 1e-9) {
          poured += .7;
          final m = bar.removeAt(0);
          await EgaisBottles.open(utm, m, employeeName: 'Бар');
          await expectLater(EgaisBottles.open(utm, m, employeeName: 'Бар'), throwsA(isA<EgaisException>()), reason: 'бутылку вскрывают один раз');
          egais.work();
          await EgaisBottles.applyTickets(utm);
        }
      }

      final opened = <String>[];
      for (var n = 0; n < _bills; n++) {
        // Довезли напитки и сигареты, замесили тесто.
        if (colaShelf.length < 8 || cigShelf.length < 4) {
          final c = [for (var i = 0; i < 24; i++) colaMark(colaNo++)], g = [for (var i = 0; i < 10; i++) cigMark(cigNo++)];
          await InvoicePhotoService.post(InvoiceDoc(supplier: 'ООО Опт', number: 'д$n', date: '02.01.2027', via: 'edo', lines: [
            InvoiceLine(name: 'Кола 0,33', itemId: cola, qty: 24, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 55.5, codes: [cola14], marks: {for (final m in c) ScanCode.parse(m).onceKey}),
            InvoiceLine(name: 'Сигареты', itemId: cig, qty: 10, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 141, codes: [cig14], marks: {for (final m in g) ScanCode.parse(m).onceKey}),
          ]), await stock(), employeeName: 'Анна');
          colaShelf.addAll(c);
          cigShelf.addAll(g);
          move(cola, 'receipt', 24);
          move(cig, 'receipt', 10);
        }
        if (due[cheese]! < 2500 || due[tomato]! < 3 || due[milk]! < 9 || due[flour]! < 7) {
          await InvoicePhotoService.post(InvoiceDoc(supplier: 'ООО Опт', number: 'е$n', date: '02.01.2027', via: 'edo', lines: [
            InvoiceLine(name: 'Сыр', itemId: cheese, qty: 8, unitLabel: 'кг', unit: InventoryUnit.kg, price: 733.33),
            InvoiceLine(name: 'Томаты', itemId: tomato, qty: 20000, unitLabel: 'г', unit: InventoryUnit.g, price: .19, total: 3800),
            InvoiceLine(name: 'Молоко', itemId: milk, qty: 30, unitLabel: 'л', unit: InventoryUnit.l, price: 86.1),
            InvoiceLine(name: 'Мука', itemId: flour, qty: 20, unitLabel: 'кг', unit: InventoryUnit.kg, price: 61),
          ]), await stock(), employeeName: 'Анна');
          for (final (id, v) in [(cheese, 8000.0), (tomato, 20.0), (milk, 30.0), (flour, 20.0)]) {
            move(id, 'receipt', v);
          }
        }
        if (due[dough]! < 2) await bake();

        final table = TableModel(id: 'd${tables++}', name: 'Стол $tables', x: .1, y: .1, maxOpenSessions: 4);
        await fs.addTable(table);
        final sid = await fs.openSession(table: table, employeeName: 'Анна', employeeId: 'e1', guests: 2);
        await add(sid, 'pizza', qty: 1 + rnd.nextInt(2), mods: rnd.nextBool() ? const ['Сырный'] : const []);
        for (var k = 0; k < 1 + rnd.nextInt(4); k++) {
          switch (rnd.nextInt(6)) {
            case 0:
              await add(sid, 'salad', kg: (50 + rnd.nextInt(600)) / 1000);
            case 1:
              await add(sid, 'latte', qty: 1 + rnd.nextInt(3));
            case 2:
              await add(sid, 'cola', qty: 1 + rnd.nextInt(2));
            case 3 when (due[whisky] ?? 0) > .3:
              await add(sid, 'whisky', qty: 1 + rnd.nextInt(2));
            case 4:
              await add(sid, 'cig');
            default:
              await add(sid, 'pizza');
          }
        }
        if (rnd.nextInt(3) == 0) await fs.applyDiscountCard(sid, DiscountCard(id: 'c', cardNumber: '7', guestName: '', discountPercent: [5.0, 7.0, 10.0][rnd.nextInt(3)]));
        await engine.waitForPendingWrites();

        // Экран кухни: принял, приготовил, отдал — каждая строка один раз.
        var s = await fresh(sid);
        final lines = {for (final l in s.orderItems) l.lineId};
        expect(s.orderItems.every((l) => l.pending == l.qty), isTrue, reason: 'кухня видит всё, что заказали');
        await fs.markItemsAccepted(sid, lines);
        await fs.markItemsReady(sid, lines);
        await fs.markItemsReady(sid, lines);
        if (rnd.nextInt(7) == 0) {
          // Пиццу приготовили, а гость отказался: из счёта — вон, продукты — в потери.
          final l = s.orderItems.firstWhere((l) => l.menuItemId == 'pizza');
          if (s.orderItems.fold<int>(0, (a, x) => a + x.qty) > 1) {
            await fs.changeOrderItemQty(sid, l.lineId, -1, employeeId: 'e1');
            await fs.writeOffVoidedItem(l, why: 'Отказ гостя', employeeName: 'Анна');
            draw(l, 1, 'void', -1);
            voided++;
          }
        }
        await fs.markItemsServed(sid, lines);
        await engine.waitForPendingWrites();
        s = await fresh(sid);
        expect(s.orderItems.every((l) => l.pending == 0 && l.toServe == 0), isTrue, reason: 'на кухне ничего не зависло');

        // Делят счёт на двоих — марки едут за своими позициями.
        final pieces = [sid];
        if (rnd.nextInt(5) == 0 && s.orderItems.length > 1) {
          final l = s.orderItems.last;
          final other = await fs.splitOffItems(sessionId: sid, tableId: table.id, moveQty: {FirestoreService.splitKey(l): l.qty}, employeeName: 'Анна');
          final mine = onBill[sid] ?? [];
          onBill[other] = [for (final x in mine) if (x.$1 == l.menuItemId) x];
          onBill[sid] = [for (final x in mine) if (x.$1 != l.menuItemId) x];
          pieces.add(other);
          splits++;
        }
        for (final p in pieces) {
          await pay(p);
          opened.add(p);
        }
        await openBottles();

        // Возвраты: продукты на склад, в потери или «вернуть часть» —
        // чек переоткрыли, одну позицию убрали, остальное оплатили снова.
        final dice = rnd.nextInt(9);
        if (dice < 3) {
          final id = opened.removeAt(rnd.nextInt(opened.length)), old = await fresh(id);
          if (dice == 2 && old.orderItems.length > 1) {
            final next = await fs.reopenSession(old, employeeName: 'Анна', employeeId: 'e1');
            expect(await sendFiscalRefund(old, fs: fs), isNull);
            await sent();
            unsell(old);
            for (final l in old.orderItems) {
              draw(l, l.qty, 'refund', 1);
            }
            final s2 = await fresh(next), gone = s2.orderItems.last;
            final had = onBill[id] ?? <(String, String)>[];
            await fs.removeOrderItem(next, gone.lineId);
            await engine.waitForPendingWrites();
            for (final x in had) {
              if (x.$1 == gone.menuItemId) {
                (x.$1 == 'cola' ? colaShelf : cigShelf).add(x.$2);
              } else {
                await scan(next, x.$1, x.$2);
                (onBill[next] ??= []).add(x);
              }
            }
            await pay(next);
            reopened++;
          } else {
            expect(await fs.refundSession(id, employeeName: 'Анна', employeeId: 'e1'), isTrue);
            expect(await fs.refundSession(id, employeeName: 'Анна', employeeId: 'e1'), isFalse, reason: 'второй раз не вернуть');
            expect(await sendFiscalRefund(old, fs: fs), isNull);
            unsell(old);
            if (dice == 0) {
              await fs.restockRefundedSession(id, employeeName: 'Анна');
              expect(await fs.restockRefundedSession(id, employeeName: 'Анна'), 0);
              for (final l in old.orderItems) {
                draw(l, l.qty, 'refund', 1);
              }
            } else {
              expect(await fs.writeOffRefundedSession(id, employeeName: 'Анна'), isTrue);
              losses++;
            }
            for (final x in onBill[id] ?? const <(String, String)>[]) {
              // Упаковка вернулась на полку — её продадут снова; открытую — нет.
              if (dice == 0) (x.$1 == 'cola' ? colaShelf : cigShelf).add(x.$2);
            }
          }
          await sent();
        }
        if (n % 20 == 7) {
          final what = [('Бой / брак', cola, 1.0), ('Порча / истёк срок', milk, .5), ('Питание персонала', cheese, 120.0)];
          for (final (why, id, q) in what) {
            await StockWriteOff.post(WriteOffDoc()..add((await stock())[id]!, q), await stock(), reason: why, employeeName: 'Анна');
            move(id, 'writeoff', -q);
          }
          if (!horeca) colaShelf.removeLast();
        }
        expect(seen.add(sid), isTrue);
      }

      // Кофе кончился — касса сама снимает латте с продажи, привезли — возвращает.
      Future<void> onSale(String id, bool want) async {
        for (var k = 0; k < 100; k++) {
          final d = (await AppScope.col('menuItems').doc(id).get(const GetOptions(source: Source.server))).data()!;
          if ((d['available'] != false) == want) return;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        fail('$id: ${want ? 'не вернулось в продажу' : 'продаётся без продукта на складе'}');
      }

      await onSale('latte', true);
      await StockWriteOff.post(WriteOffDoc()..add((await stock())[coffee]!, due[coffee]!), await stock(), reason: 'Порча / истёк срок', employeeName: 'Анна');
      move(coffee, 'writeoff', -due[coffee]!);
      await onSale('latte', false);
      await InvoicePhotoService.post(InvoiceDoc(supplier: 'ООО Опт', number: 'к', date: '02.01.2027', via: 'edo', lines: [
        InvoiceLine(name: 'Кофе', itemId: coffee, qty: 1, unitLabel: 'кг', unit: InventoryUnit.kg, price: 1500),
      ]), await stock(), employeeName: 'Анна');
      move(coffee, 'receipt', 1);
      await onSale('latte', true);
      await onSale('pizza', true);

      // --------------------------------------------------------------- сверка
      for (var k = 0; k < 40 && FiscalQueue.pending.value > 0; k++) {
        await FiscalQueue.flush();
      }
      expect(FiscalQueue.pending.value, 0, reason: 'все чеки дошли до кассы');
      await sent();
      expect(await fs.finishPendingStock(), 0, reason: 'недосписанных чеков нет');
      expect(ofd.trouble, isEmpty);

      // Деньги: касса с ОФД = оплаты в счетах = свой расчёт.
      final sessions = await all('sessions');
      final closed = [for (final s in sessions) if (s['status'] == 'closed') s];
      int sum(Iterable<Map<String, dynamic>> l, String f) => l.fold(0, (a, s) => a + _kop((s[f] ?? 0) as num));
      final returned = [for (final s in closed) if (s['refunded'] == true) s];
      expect(sum(closed, 'paymentCash'), paid['cash']);
      expect(sum(closed, 'paymentCard'), paid['card']);
      expect(ofd.money['cash'] ?? 0, paid['cash']! - refunds['cash']!, reason: 'наличные в ОФД');
      expect(ofd.money['card'] ?? 0, paid['card']! - refunds['card']!, reason: 'безналичные в ОФД');
      expect(ofd.money.keys.toSet().difference({'cash', 'card', 'prepayment'}), isEmpty);
      expect(ofd.money['prepayment'] ?? 0, 0, reason: 'бонусы — скидка в цене, а не оплата');

      // Марки: выведены ровно те, что у гостей, каждая один раз.
      expect({for (final e in ofd.marks.entries) if (e.value == 1) e.key}, liveMarks);
      if (horeca) expect(ofd.goods[cola14] ?? 0, gtinQty[cola14] ?? 0);
      if (!horeca) expect(colaShelf.length, due[cola]!.round(), reason: 'марок на полке = остаток');
      expect(cigShelf.length, due[cig]!.round());

      // Склад: остаток = приход − расход, и по каждому виду движения тоже.
      final left = {for (final i in await all('inventoryItems')) i['id'] as String: i};
      final moves = await all('inventoryMovements');
      for (final e in due.entries) {
        final i = left[e.key]!, q = (i['quantity'] as num).toDouble();
        expect(q, closeTo(e.value, 1e-6), reason: '${i['name']}: в базе $q, должно быть ${e.value}; ${flow[e.key]}');
        final own = moves.where((m) => m['itemId'] == e.key);
        expect(own.fold<double>(0, (a, m) => a + (m['delta'] as num)), closeTo(q, 1e-6), reason: 'журнал склада = остаток, ${i['name']}');
        double of(bool Function(Map<String, dynamic>) f) => own.where(f).fold(0, (a, m) => a + (m['delta'] as num));
        expect(of((m) => m['type'] == 'receipt'), closeTo(flow[e.key]!['receipt'] ?? 0, 1e-6));
        expect(of((m) => m['type'] == 'refund'), greaterThanOrEqualTo((flow[e.key]!['refund'] ?? 0) - 1e-6));
      }
      expect((left[sauce]!['quantity'] as num), 0, reason: 'соус «под заказ» сам со склада не уходит');

      // ЕГАИС: вскрыто столько, сколько налито, каждая бутылка одним актом.
      final bottles = await all('egaisBottles');
      expect({for (final b in bottles) if (b['status'] == 'writtenOff') b['amc']}, egais.gone);
      expect(egais.acts.values.every((n) => n == 1), isTrue);
      expect(egais.stock['FB-$t'], 0);
      expect(egais.shop['FB-$t'], marks.length - egais.gone.length);
      expect((due[whisky]! / .7).ceil(), lessThanOrEqualTo(egais.shop['FB-$t']! + 1));

      // Смена: наличные в ящике и Z-отчёт.
      final ops = [for (final o in await all('cashOps')) if (o['cancelled'] != true) o];
      expect(sum(ops.where((o) => o['type'] == CashOpType.refund.name), 'amount'), refunds['cash']);
      await fs.closeShift(shiftId, 'Анна', employeeId: 'e1');
      await sent();
      final z = (await fs.closedShifts()).firstWhere((s) => s.id == shiftId).z!;
      expect(z.number, 1);
      expect([z.salesCount, _kop(z.salesTotal), _kop(z.salesCash), _kop(z.salesCard)], [closed.length, sold, paid['cash'], paid['card']], reason: 'Z-отчёт');
      expect([z.refundsCount, _kop(z.refundsTotal), _kop(z.refundsCash), _kop(z.expectedCash)], [returned.length, back, refunds['cash'], paid['cash']! - refunds['cash']!]);

      // Гость: баллы = было + начислено − потрачено.
      final guest = (await AppScope.col('clients').doc('g1').get(const GetOptions(source: Source.server))).data()!;
      final bonusOps = (await all('bonusOperations')).fold<double>(0, (a, o) {
        final v = ((o['bonus'] ?? o['amount']) as num).toDouble();
        return o['type'] == 'accrual' || o['type'] == 'redeem_cancelled' ? a + v : a - v;
      });
      expect((guest['bonusBalance'] as num).toDouble(), closeTo(5000 + bonusOps, 0.005));

      // Внешние системы (вебхуки, коннекторы): каждый чек — одна продажа, потом
      // возврат, со своим настоящим временем, даже если касса была без связи.
      final heard = (jsonDecode((await http.post(Uri.parse('$_url/__events'), body: jsonEncode({'tenant': t, 'read': true}))).body) as Map)['events'] as List;
      List<Map<String, dynamic>> events(String type) => [for (final e in heard) if (e['type'] == type) Map<String, dynamic>.from(e as Map)];
      final sales = events('order.closed'), backs = events('order.refunded');
      expect([for (final e in sales) e['data']['id']]..sort(), [for (final s in closed) s['id']]..sort(), reason: 'каждая продажа — одно событие');
      expect([for (final e in backs) e['data']['id']]..sort(), [for (final s in returned) s['id']]..sort(), reason: 'каждый возврат — одно событие');
      expect(sales.fold<int>(0, (a, e) => a + _kop(e['data']['paid'] as num)), sum(closed, 'paymentCash') + sum(closed, 'paymentCard'), reason: 'деньги в событиях');
      final closedAt = {for (final s in closed) s['id']: (s['closedAt'] as Timestamp).millisecondsSinceEpoch};
      for (final e in sales) {
        expect(DateTime.parse(e['createdAt'] as String).millisecondsSinceEpoch, closedAt[e['data']['id']], reason: 'время продажи, а не прихода');
      }
      for (final e in backs) {
        expect(e['seq'] as num, greaterThan(sales.firstWhere((s) => s['data']['id'] == e['data']['id'])['seq'] as num), reason: 'возврат после продажи');
      }
      expect(events('shift.closed').length, 1);

      // Вторая касса с чистой памятью и кабинет видят то же самое.
      final second = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('day2'), auth: _TestAuth())..start();
      final there = LocalFirestore(second);
      expect((await all('sessions', from: there)).length, sessions.length);
      expect((await all('marking_codes_sold', from: there)).length, (await all('marking_codes_sold')).length);
      second.dispose();

      Object? plain(Object? v) => v is Timestamp
          ? v.millisecondsSinceEpoch
          : v is Map
              ? {for (final e in v.entries) '${e.key}': plain(e.value)}
              : v is List
                  ? [for (final x in v) plain(x)]
                  : v;
      final dump = File('${Directory.systemTemp.path}/day-$t.json')
        ..writeAsStringSync(jsonEncode(plain({'sessions': closed, 'refunds': returned, 'moves': moves, 'items': left.values.toList(), 'cashOps': ops})));
      final node = await Process.run('node', ['saas-gateway/tools/day-check.js', dump.path]);
      expect(node.exitCode, 0, reason: '${node.stdout}${node.stderr}');
      dump.deleteSync();
      final web = jsonDecode('${node.stdout}') as Map;
      expect(_kop(web['revenue'] as num), sold, reason: 'выручка в кабинете');
      expect(_kop(web['refunded'] as num), back);
      expect([_kop(web['cash'] as num), _kop(web['card'] as num), _kop(web['cashRefunds'] as num)], [paid['cash'], paid['card'], refunds['cash']]);
      expect(web['bad'], isEmpty, reason: 'себестоимость и партии');

      // ignore: avoid_print
      print('${horeca ? 'общепит' : 'магазин'}: счетов ${closed.length}, выручка ${sold / 100} ₽, возвращено ${back / 100} ₽, чеков в ОФД ${ofd.receipts.length} '
          '(запросов ${ofd.calls}), марок ${ofd.marks.length}, отказов на повтор $refusedMarks, проверок ЧЗ ${piot.asked}, делили $splits, '
          'переоткрыли $reopened, в потери $losses, отмен после кухни $voided, без связи $offline, потерянных ответов $dropped, бутылок вскрыто ${egais.gone.length}; '
          'себестоимость ${web['cogs']} ₽, потери ${web['losses']} ₽, Z-отчёт сошёлся');
      await cards();
    });
  }
}
