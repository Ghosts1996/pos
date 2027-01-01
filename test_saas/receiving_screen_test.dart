// «Приход товара» в кассе: сканер узнаёт продукт и считает упаковки, новый код
// спрашивает один раз, короб и бутылка при учёте в литрах, накладная ЕГАИС,
// ветсертификат «Меркурия», черновик, проведение.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/receiving_screen_test.dart
// Снимки посмотреть глазами: SHOTS=<папка> … --update-goldens
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/invoice_doc.dart';
import 'package:hookah_pos/screens/admin/receiving_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/egais_bottles.dart';
import 'package:hookah_pos/services/egais_service.dart';
import 'package:hookah_pos/services/product_hints.dart';
import 'package:hookah_pos/services/scanner_service.dart';
import 'package:hookah_pos/services/vet_certificates.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/egais_invoice.dart';
import 'package:hookah_pos/utils/scan_code.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/close_screen.dart';
import 'support/harness_lock.dart';

class _TestAuth implements EngineAuth {
  _TestAuth(this.uid);
  @override
  final String uid;
  @override
  Future<String?> token({bool force = false}) async => 'test:$uid';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

String _ean(String d) => '$d${[for (var i = 0; i < 10; i++) i].firstWhere((i) => ScanCode.checkDigitOk('$d$i'))}';

final _cola = _ean('460700912345'), _box = _ean('1460700912345'), _kvas = _ean('460111122233'), _gin = _ean('501111122233');
String _mark(String n) => '010${_cola}215aabb9311bb${n}93dGVz';
const _vet = 'aaaaaaaa-1111-2222-3333-bbbbbbbbbbbb';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  final asked = <String>[];

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    final l = FontLoader('Onest');
    for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      l.addFont(Future.value(ByteData.sublistView(File('assets/fonts/Onest-$w.ttf').readAsBytesSync())));
    }
    await l.load();
    final icons = File('build/unit_test_assets/fonts/MaterialIcons-Regular.otf');
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync())))).load();
    }
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('rcv'), auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    // Повторный прогон на том же сервере: убираем заведённое прошлым.
    const mine = {'Квас хлебный 1,5 л', 'Ром тёмный 0,7 л', 'Пиво светлое'};
    for (final d in (await AppScope.col('inventoryItems').get()).docs) {
      if (d.id.startsWith('rcv-') || mine.contains(d.data()['name'])) await d.reference.delete();
    }
    for (final d in (await AppScope.col('inventoryMovements').get()).docs) {
      final m = d.data();
      if ('${m['itemId']}'.startsWith('rcv-') || mine.contains(m['itemName'])) await d.reference.delete();
    }
    for (final i in [
      InventoryItem(id: 'rcv-cola', name: 'Кола 0,33 ж/б', category: 'Напитки', unit: InventoryUnit.pcs, quantity: 4, costPrice: 50, gtin: _cola),
      InventoryItem(id: 'rcv-gin', name: 'Джин сухой', category: 'Алкоголь', unit: InventoryUnit.ml, quantity: 300, costPrice: 1500),
      InventoryItem(id: 'rcv-milk', name: 'Ряженка «Заря» 4 %', category: 'Молочное', unit: InventoryUnit.l, quantity: 2, costPrice: 90),
    ]) {
      await AppScope.col('inventoryItems').doc(i.id).set(i.toMap());
    }
    ProductHints.gatewayPost = (path, body, _) async {
      asked.add('${(body['codes'] as List).single}');
      return {
        'items': {
          if (asked.last == '0$_kvas') asked.last: {'name': 'Квас хлебный 1,5 л', 'category': 'Напитки', 'unit': 'pcs', 'from': 'base'},
        },
      };
    };
  });
  tearDownAll(() => engine.dispose());
  setUp(() async => SharedPreferences.setMockInitialValues({}));

  Future<void> wait(WidgetTester t, [int n = 10]) async {
    for (var i = 0; i < n; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await t.pump(const Duration(milliseconds: 60));
    }
  }

  Future<void> open(WidgetTester t, {InvoiceDoc? doc, Size size = const Size(390, 844), double scale = 1}) async {
    t.view.physicalSize = size * 2;
    t.view.devicePixelRatio = 2;
    t.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(() {
      t.view.reset();
      t.platformDispatcher.clearTextScaleFactorTestValue();
    });
    final nav = GlobalKey<NavigatorState>();
    await t.pumpWidget(MaterialApp(navigatorKey: nav, theme: AppTheme.current, home: const Scaffold(body: Text('склад'))));
    nav.currentState!.push(MaterialPageRoute<void>(builder: (_) => ReceivingScreen(doc: doc)));
    await wait(t);
  }

  /// Сканер: код приходит в верхний экран, как с настоящего «пистолета».
  Future<void> scan(WidgetTester t, String code) async {
    t.widget<HidScannerListener>(find.byType(HidScannerListener).last).onCode(code);
    await wait(t, 8);
  }

  /// Закрыть экран и дождаться таймеров (сообщение, черновик, запись).
  Future<void> close(WidgetTester t) async {
    await closeScreen(t); // и часовой таймер входа
  }

  Future<void> shot(WidgetTester t, String name) async {
    final dir = Platform.environment['SHOTS'];
    if (dir == null) return;
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/$name.png'));
  }

  Future<InventoryItem> stock(WidgetTester t, String id) async => (await t.runAsync(
        () async => InventoryItem.fromDoc(await AppScope.col('inventoryItems').doc(id).get()),
      ))!;

  Finder qty(String key) => find.descendant(of: find.byKey(ValueKey('receive-qty-$key')), matching: find.byType(EditableText));
  String qtyValue(WidgetTester t, String key) => t.widget<EditableText>(qty(key)).controller.text;

  testWidgets('знакомый код считается сам, та же банка — один раз; короб спросит и запомнит; приход проведён', (t) async {
    await open(t);
    expect(find.text('Сканируйте товар'), findsOneWidget);
    await shot(t, 'receive-start');
    await scan(t, _cola);
    expect(qtyValue(t, 'rcv-cola'), '1');
    expect(find.text('на складе 4 → станет 5 шт'), findsOneWidget);
    await scan(t, _mark('01'));
    await scan(t, _mark('01'));
    expect(find.textContaining('уже посчитана'), findsOneWidget);
    expect(qtyValue(t, 'rcv-cola'), '2');

    await scan(t, _box);
    expect(find.text('Сколько штук в коробе?'), findsOneWidget);
    await t.enterText(find.byKey(const Key('pack-qty')), '24');
    await t.tap(find.byKey(const Key('pack-ok')));
    await wait(t);
    expect(qtyValue(t, 'rcv-cola'), '26');
    await scan(t, _box);
    expect(qtyValue(t, 'rcv-cola'), '50', reason: 'второй короб — уже без вопросов');

    await t.enterText(find.byKey(const ValueKey('receive-price-rcv-cola')), '56');
    await wait(t, 2);
    expect(find.textContaining('дороже на 12'), findsOneWidget);
    expect(find.text('2 800 ₽'), findsOneWidget);
    await shot(t, 'receive-lines');
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 14);
    expect(find.text('склад'), findsOneWidget, reason: 'экран закрылся');
    final cola = await stock(t, 'rcv-cola');
    expect([cola.quantity, cola.costPrice, cola.isMarked], [54, 55.56, true]);
    expect(cola.codeQty, {_box: 24.0});
    final moves = (await t.runAsync(() => AppScope.col('inventoryMovements').where('itemId', isEqualTo: 'rcv-cola').get()))!;
    expect(moves.docs.single.data(), containsPair('unitCost', 56));
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty, reason: 'черновик убран');
    await close(t);
  });

  testWidgets('новый код: справочник подсказывает, продукт заводится в одно касание и дальше узнаётся', (t) async {
    asked.clear();
    await open(t);
    await scan(t, _kvas);
    expect(find.text('Новый код — что это?'), findsOneWidget);
    expect(find.text('Похоже, это Квас хлебный 1,5 л'), findsOneWidget);
    await shot(t, 'receive-new-code');
    await t.tap(find.text('Завести'));
    await wait(t);
    expect(find.text('Квас хлебный 1,5 л'), findsWidgets);
    expect(find.byKey(const Key('new-product-qty')), findsNothing, reason: 'количество впишут в приход');
    await shot(t, 'receive-new-product');
    await t.tap(find.text('Создать'));
    await wait(t);
    expect(find.textContaining('на складе 0 → станет 1 шт'), findsOneWidget);
    await scan(t, _kvas);
    expect(find.textContaining('на складе 0 → станет 2 шт'), findsOneWidget);
    expect(asked, ['0$_kvas'], reason: 'второй раз справочник не спрашиваем');

    // Кодом джина отметили не тот продукт — выбираем заново, код переезжает.
    await scan(t, _gin);
    await t.enterText(find.byKey(const Key('stock-pick-search')), 'ряженка заря');
    await wait(t, 3);
    await t.tap(find.byKey(const ValueKey('stock-pick-rcv-milk')));
    await wait(t);
    expect(find.text('Сколько в одной упаковке?'), findsOneWidget, reason: 'молоко ведут в литрах');
    await t.enterText(find.byKey(const Key('pack-qty')), '0,7');
    await t.tap(find.byKey(const Key('pack-ok')));
    await wait(t);
    expect(find.textContaining('+0,7 л'), findsOneWidget);
    await t.tap(find.text('Ряженка «Заря» 4 %'));
    await wait(t);
    await t.tap(find.byKey(const Key('line-product')));
    await wait(t);
    await t.enterText(find.byKey(const Key('stock-pick-search')), 'джин сухой');
    await wait(t, 3);
    await t.tap(find.byKey(const ValueKey('stock-pick-rcv-gin')));
    await wait(t);
    expect((await stock(t, 'rcv-milk')).codes, isEmpty);
    expect((await stock(t, 'rcv-gin')).codes, ['0$_gin']);
    await close(t);
  });

  testWidgets('позвали в зал — черновик ждёт; не те коды объясняются словами', (t) async {
    await open(t);
    await scan(t, 'https://example.org/promo');
    expect(find.textContaining('ссылка, а не код'), findsOneWidget);
    await scan(t, 'A' * 150);
    expect(find.textContaining('Новая акцизная марка'), findsOneWidget);
    expect(find.text('Сканируйте товар'), findsOneWidget, reason: 'приход не начался');
    await scan(t, _cola);
    await wait(t, 12);
    await t.pumpWidget(const SizedBox());
    await open(t);
    expect(find.text('Есть незаконченный приход'), findsOneWidget);
    await shot(t, 'receive-draft');
    await t.tap(find.byKey(const Key('receive-draft-open')));
    await wait(t);
    expect(qtyValue(t, 'rcv-cola'), '1');
    // «−» на единице убирает строку, «Вернуть» — возвращает.
    await t.tap(find.bySemanticsLabel('Меньше'));
    await wait(t, 4);
    expect(find.byKey(const ValueKey('receive-qty-rcv-cola')), findsNothing);
    await t.tap(find.text('Вернуть'));
    await wait(t, 4);
    expect(qtyValue(t, 'rcv-cola'), '1');
    await close(t);
  });

  testWidgets('QR счёта и чека заполняют шапку; сумма с бумаги сверяется со строками; поставщика узнаём по коду', (t) async {
    await open(t, doc: InvoiceDoc(lines: [InvoiceLine(name: 'Молоко', unitLabel: 'шт', unit: InventoryUnit.pcs, qty: 7, price: 0, itemId: 'rcv-cola')..setSum(1000)], via: 'scan'));
    await scan(t, 't=20261224T1200&s=1200.00&fn=7380440801234567&i=512&fp=1&n=1');
    expect(find.text('№ 512 от 24.12.2026'), findsOneWidget);
    expect(find.textContaining('не хватает 200 ₽'), findsOneWidget);
    // Имени в чеке нет — вписали один раз.
    await t.tap(find.byKey(const Key('receive-head')));
    await wait(t);
    await t.enterText(find.byKey(const Key('head-supplier')), 'Рынок у дома');
    await shot(t, 'receive-head');
    await scan(t, 'ST00012|Name=ООО «Край»|PayeeINN=7701234567|Sum=100000|Purpose=Счёт № 15 от 20.12.2026');
    expect(find.textContaining('Прочитано: ООО «Край» № 15'), findsOneWidget);
    await scan(t, _cola);
    expect(find.textContaining('Это код товара'), findsOneWidget);
    await scan(t, 't=20261224T1200&s=1000.00&fn=7380440801234567&i=513&fp=1&n=1');
    await t.enterText(find.byKey(const Key('head-supplier')), 'Рынок у дома');
    await t.tap(find.byKey(const Key('head-done')));
    await wait(t);
    expect(find.textContaining('не хватает'), findsNothing);
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 14);
    await open(t, doc: InvoiceDoc(lines: [], via: 'scan'));
    await scan(t, 't=20261225T1200&s=1.00&fn=7380440801234567&i=600&fp=1&n=1');
    expect(find.text('Рынок у дома'), findsOneWidget, reason: 'тот же магазин — имя подставилось');
    await close(t);
  });

  final waybill = EgaisWaybill(url: 'u', identity: 'w1', number: '77', date: '2026-12-24', shipper: 'ООО «Сомелье»', regId: 'TTN-77', positions: [
    EgaisPosition(
      identity: '1',
      name: 'Джин сухой «Ривер»',
      quantity: 6,
      price: 900,
      product: const EgaisProduct(alcCode: '0100000003940000012', capacity: '0.5000', unitType: 'Packed', alcVolume: '40'),
      marks: ['B' * 150],
    ),
    const EgaisPosition(
      identity: '2',
      name: 'Ром тёмный',
      quantity: 2,
      price: 1400,
      product: EgaisProduct(alcCode: '0100000003940000077', capacity: '0.7000', unitType: 'Packed', alcVolume: '40'),
    ),
    const EgaisPosition(
      identity: '3',
      name: 'Пиво светлое',
      quantity: 3,
      price: 2000,
      product: EgaisProduct(alcCode: '0100000003940000099', unitType: 'Unpacked', alcVolume: '4.5'),
    ),
  ]);

  testWidgets('накладная ЕГАИС: бутылки в мл, крепкое новое — в литрах, кеги из декалитров; сканер сверяет', (t) async {
    await t.runAsync(() => EgaisBottles.registerWaybill(waybill));
    await open(t, doc: invoiceFromWaybill(waybill));
    expect(find.text('ООО «Сомелье»'), findsOneWidget);
    expect(find.text('+3000 мл · на складе 300 → станет 3300 мл'), findsOneWidget);
    expect(find.text('новый продукт · +1,4 л'), findsOneWidget);
    await t.scrollUntilVisible(find.text('новый продукт · +30 л'), 200, scrollable: find.byType(Scrollable).first);
    await t.drag(find.byType(ListView).first, const Offset(0, 1500));
    await wait(t, 4);
    await scan(t, 'B' * 150);
    expect(find.text('отсканировано 1 из 6'), findsOneWidget, reason: 'новую марку узнали по накладной');
    expect(qtyValue(t, 'rcv-gin'), '6', reason: 'количество — из накладной');
    await shot(t, 'receive-egais');
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 14);
    final gin = await stock(t, 'rcv-gin');
    expect([gin.quantity, gin.costPrice], [3300, 1772.73], reason: '0,3 л по 1500 и 3 л по 1800');
    expect(gin.codes, contains('0100000003940000012'));
    final all = (await t.runAsync(() => AppScope.col('inventoryItems').where('category', isEqualTo: 'Алкоголь').get()))!;
    final made = {for (final d in all.docs) d.data()['name']: InventoryItem.fromDoc(d)};
    final rum = made['Ром тёмный 0,7 л']!, beer = made['Пиво светлое']!;
    expect([rum.unit, rum.quantity, rum.costPrice, rum.codes], [InventoryUnit.l, 1.4, 2000, ['0100000003940000077']]);
    expect([beer.unit, beer.quantity, beer.costPrice], [InventoryUnit.l, 30, 200]);

    await open(t, doc: invoiceFromWaybill(waybill));
    expect(find.textContaining('уже проводилась'), findsOneWidget);
    await close(t);
  });

  testWidgets('товар завели руками: накладная ЕГАИС связывается с ним, остаток не удваивается', (t) async {
    await t.runAsync(() async {
      for (final i in [
        InventoryItem(id: 'rcv-tek', name: 'Текила белая Агава', category: 'Крепкое', unit: InventoryUnit.ml, quantity: 1400, costPrice: 2500),
        InventoryItem(id: 'rcv-vod', name: 'Наша водка', category: 'Крепкое', unit: InventoryUnit.pcs, quantity: 6, costPrice: 400),
      ]) {
        await AppScope.col('inventoryItems').doc(i.id).set(i.toMap());
      }
    });
    EgaisPosition pos(String id, String name, String code, num q) => EgaisPosition(
        identity: id, name: name, quantity: q, price: 900, product: EgaisProduct(alcCode: code, capacity: '0.7000', unitType: 'Packed', alcVolume: '40'));
    final wb = EgaisWaybill(url: 'u1', regId: 'TTN-LINK-${DateTime.now().microsecondsSinceEpoch}', identity: 'x', number: '385', date: '2026-12-29', shipper: 'ООО «Опт»', positions: [
      pos('1', 'Напиток спиртной «Текила белая Агава»', '0100000003940000501', 2),
      pos('2', 'Водка «Кристальная»', '0100000003940000502', 6),
    ]);
    await open(t, doc: invoiceFromWaybill(wb));
    expect(find.textContaining('Текила белая Агава, 1400 мл. Если это те же бутылки'), findsOneWidget, reason: 'предупреждаем до прихода');
    await t.tap(find.byKey(const Key('receive-link-only')));
    await wait(t, 3);
    expect(find.textContaining('Если это те же бутылки'), findsNothing);
    expect(find.textContaining('1400 мл, остаток не изменится'), findsOneWidget);
    expect(find.text('Связать товары: 1'), findsOneWidget);
    await shot(t, 'receive-link');
    // Своё название с накладной не похоже — показываем, какой это товар.
    await t.scrollUntilVisible(find.text('Выбрать товар на складе'), 200, scrollable: find.byType(Scrollable).first);
    await t.tap(find.text('Выбрать товар на складе'));
    await wait(t);
    await t.enterText(find.byType(EditableText).last, 'наша водка');
    await wait(t);
    await t.tap(find.text('Наша водка').last);
    await wait(t);
    expect(find.text('Связать товары: 2'), findsOneWidget);
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 14);
    final tek = await stock(t, 'rcv-tek'), vod = await stock(t, 'rcv-vod');
    expect([tek.quantity, tek.costPrice, tek.codes, tek.codeQty['0100000003940000501']], [1400, 2500, ['0100000003940000501'], 700]);
    expect([vod.quantity, vod.codes], [6, ['0100000003940000502']]);
    final moves = (await t.runAsync(() => AppScope.col('inventoryMovements').where('itemId', whereIn: ['rcv-tek', 'rcv-vod']).get()))!;
    expect(moves.docs, isEmpty, reason: 'прихода не было');
    // Открыли ещё раз — касса помнит, что накладную уже связали.
    await open(t, doc: invoiceFromWaybill(wb));
    expect(find.textContaining('уже проводилась'), findsOneWidget);
    // Следующая накладная: товар узнан, предупреждать не о чем.
    await open(t, doc: invoiceFromWaybill(EgaisWaybill(url: 'u2', regId: 'TTN-NEXT', identity: 'y', number: '386', date: '2026-12-30', shipper: 'ООО «Опт»', positions: [pos('1', 'Водка «Кристальная»', '0100000003940000502', 3)])));
    expect(find.textContaining('Если это те же бутылки'), findsNothing);
    expect(find.textContaining('на складе 6 → станет 9 шт'), findsOneWidget);
    await close(t);
  });

  testWidgets('связали часть накладной: в приход идут только остальные строки', (t) async {
    await t.runAsync(() => AppScope.col('inventoryItems').doc('rcv-gin').set(
        InventoryItem(id: 'rcv-gin', name: 'Джин Лондонский', category: 'Крепкое', unit: InventoryUnit.pcs, quantity: 4, costPrice: 1500).toMap()));
    EgaisPosition pos(String id, String name, String code, num q) => EgaisPosition(
        identity: id, name: name, quantity: q, price: 900, product: EgaisProduct(alcCode: code, capacity: '0.7000', unitType: 'Packed', alcVolume: '40'));
    final wb = EgaisWaybill(url: 'u3', regId: 'TTN-PART-${DateTime.now().microsecondsSinceEpoch}', identity: 'z', number: '390', date: '2026-12-30', shipper: 'ООО «Опт»', positions: [
      pos('1', 'Джин Лондонский', '0100000003940000601', 4),
      pos('2', 'Абсент Зелёная фея', '0100000003940000602', 3),
    ]);
    await open(t, doc: invoiceFromWaybill(wb));
    await t.tap(find.byKey(const Key('receive-link-only')));
    await wait(t, 3);
    expect(find.text('Связать товары: 1'), findsOneWidget);
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 14);
    // Открыли снова: джин уже на складе, ждёт прихода только абсент.
    await open(t, doc: invoiceFromWaybill(wb));
    expect(find.textContaining('Уже связано со складом строк: 1'), findsOneWidget);
    expect(find.textContaining('уже проводилась'), findsNothing);
    expect(find.text('Провести приход · 1'), findsOneWidget);
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 16);
    expect((await stock(t, 'rcv-gin')).quantity, 4, reason: 'связанное не прибавили');
    final abs = (await t.runAsync(() => AppScope.col('inventoryItems').where('name', isEqualTo: 'Абсент Зелёная фея 0,7 л').get()))!;
    expect([for (final d in abs.docs) d.data()['quantity']], [2.1], reason: '3 бутылки по 0,7 л');
    await close(t);
  });

  testWidgets('ветсертификат: строка с весом и сроком, второй раз не добавить, после прихода — погасить', (t) async {
    final calls = <String>[];
    VetCertificates.gatewayPost = (path, body, _) async {
      calls.add('${body['action']}');
      if (body['action'] == 'accept') return {'done': [{'uuid': _vet}], 'failed': []};
      return {
        'canAccept': true,
        'doc': {'uuid': _vet, 'product': 'Ряженка «Заря» фасованная 4 %', 'volume': 24, 'unit': 'л', 'supplier': 'Молзавод', 'expires': '30.12.2026', 'closed': false},
      };
    };
    await open(t);
    final qr = 'https://mercury.vetrf.ru/pub/operatorui?_action=findVetDocumentFormByUuid&uuid=$_vet';
    await scan(t, qr);
    expect(find.text('Молзавод'), findsOneWidget);
    expect(find.text('годен до 30.12.2026'), findsOneWidget);
    expect(find.text('на складе 2 → станет 26 л'), findsOneWidget);
    await scan(t, qr);
    expect(find.textContaining('уже добавлен'), findsOneWidget);
    await shot(t, 'receive-vet');
    await t.tap(find.byKey(const Key('receive-post')));
    await wait(t, 12);
    expect(find.text('Погасить ветсертификаты?'), findsOneWidget);
    await t.tap(find.text('Погасить'));
    await wait(t, 12);
    expect(calls, ['doc', 'accept']);
    expect(find.textContaining('Ветсертификат погашен'), findsOneWidget);
    await open(t);
    await scan(t, qr);
    expect(find.textContaining('приход уже проводили'), findsOneWidget);
    await close(t);
  });

  for (final (label, size) in const [('телефон', Size(360, 640)), ('Эвотор', Size(450, 768)), ('моноблок', Size(1366, 768))]) {
    for (final scale in [1.0, 1.3, 1.6]) {
      testWidgets('$label · шрифт ×$scale — всё помещается', (t) async {
        final doc = InvoiceDoc(supplier: 'ООО «Большой поставщик продуктов и напитков»', number: '12345-ЮГ', date: '24.12.2026', lines: [
          InvoiceLine(name: 'Кола', qty: 1234.5, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 12345.67, itemId: 'rcv-cola', expires: DateTime(2027, 2, 12), scanned: 3, fixed: true),
          InvoiceLine(name: 'Сыр мягкий с белой плесенью, упаковка поставщика', qty: 3, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 700, newUnit: InventoryUnit.kg),
          InvoiceLine(name: '', qty: 1, unitLabel: '', price: 0),
          InvoiceLine(name: 'Молоко', qty: 6, unitLabel: 'шт', unit: InventoryUnit.pcs, price: 80, extra: true),
        ]);
        await open(t, doc: doc, size: size, scale: scale);
        await shot(t, 'receive-$label-$scale');
        await t.drag(find.byType(ListView).first, const Offset(0, -900));
        await wait(t, 4);
        await shot(t, 'receive-$label-$scale-end');
        await t.pumpWidget(const SizedBox());
        await open(t, size: size, scale: scale);
        await shot(t, 'receive-$label-$scale-start');
        await close(t);
        expect(t.takeException(), isNull);
      });
    }
  }
}
