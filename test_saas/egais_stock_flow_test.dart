// Остатки ЕГАИС — весь путь на тестовом сервере данных и подставном УТМ:
// запрос → ответ → справки → марки → перевод в зал → списание по марке,
// сверка со складом кассы и приход того, чего на нём нет.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/egais_stock_flow_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member, invalid_use_of_protected_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:cloud_firestore/cloud_firestore.dart' show SetOptions;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/screens/admin/egais_stock_screen.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/device_hub.dart';
import 'package:hookah_pos/services/egais_bottles.dart';
import 'package:hookah_pos/services/egais_service.dart';
import 'package:hookah_pos/services/egais_stock.dart';
import 'package:hookah_pos/theme/app_theme.dart';
import 'package:hookah_pos/utils/egais_invoice.dart';

import 'support/close_screen.dart';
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
final _shots = Platform.environment['SHOTS'];

const _ns = 'xmlns:ns="http://fsrar.ru/WEGAIS/WB_DOC_SINGLE_01" xmlns:rst="r" xmlns:pref="p" xmlns:oref="o" xmlns:ce="c" xmlns:rfb="f"';
const _gin = '0300000000000000011', _rum = '0300000000000000022', _beer = '0300000000000000033';

String _product(String code, String name, {bool packed = true}) => '<rst:Product><pref:UnitType>${packed ? 'Packed' : 'Unpacked'}</pref:UnitType>'
    '<pref:FullName>$name</pref:FullName><pref:AlcCode>$code</pref:AlcCode>${packed ? '<pref:Capacity>0.7000</pref:Capacity>' : ''}'
    '<pref:AlcVolume>40.000</pref:AlcVolume><pref:ProductVCode>229</pref:ProductVCode>'
    '<pref:Producer><oref:UL><oref:ClientRegId>01</oref:ClientRegId><oref:FullName>Завод &amp; сыновья</oref:FullName></oref:UL></pref:Producer></rst:Product>';

String _wh(String date, int gin) => '<ns:Documents $_ns><ns:Document><ns:ReplyRests_v2><rst:RestsDate>$date</rst:RestsDate><rst:Products>'
    '<rst:StockPosition><rst:Quantity>$gin</rst:Quantity><rst:InformF1RegId>FA-1</rst:InformF1RegId><rst:InformF2RegId>FB-1</rst:InformF2RegId>${_product(_gin, 'Джин Северный')}</rst:StockPosition>'
    '</rst:Products></ns:ReplyRests_v2></ns:Document></ns:Documents>';

String _shop(String date, int gin) => '<ns:Documents $_ns><ns:Document><ns:ReplyRestsShop_v2><rst:RestsDate>$date</rst:RestsDate><rst:Products>'
    '${gin == 0 ? '' : '<rst:ShopPosition><rst:Quantity>$gin</rst:Quantity>${_product(_gin, 'Джин Северный')}</rst:ShopPosition>'}'
    '<rst:ShopPosition><rst:Quantity>2</rst:Quantity>${_product(_rum, 'Ром Южный')}</rst:ShopPosition>'
    '<rst:ShopPosition><rst:Quantity>3.5</rst:Quantity>${_product(_beer, 'Пиво светлое', packed: false)}</rst:ShopPosition>'
    '</rst:Products></ns:ReplyRestsShop_v2></ns:Document></ns:Documents>';

/// Старая марка: с четвёртого знака — алкокод в 36-ричной записи.
String _mark(String code, String tail) =>
    ('22N${BigInt.parse(code).toRadixString(36).toUpperCase().padLeft(16, '0')}$tail').padRight(68, 'Z').substring(0, 68);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;
  late HttpServer server;
  late EgaisUtmService utm;
  final sent = <(String, String)>[];
  final inbox = <({String type, String body, String reply})>[]; // входящие УТМ по порядку
  var fail = false, lost = false; // lost — УТМ принял документ, но связь оборвалась

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('egst'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final body = await utf8.decoder.bind(req).join();
      final base = 'http://127.0.0.1:${server.port}/opt/out';
      req.response.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
      if (req.method == 'GET') {
        final n = int.tryParse(req.uri.pathSegments.last);
        // УТМ 4.2: у остатков номера запроса нет, зато есть другие пометки.
        req.response.write(n != null
            ? inbox[n - 1].body
            : '<A>${[for (var i = 0; i < inbox.length; i++) '<url fileId="$i" ${inbox[i].reply.isEmpty ? '' : 'replyId="${inbox[i].reply}" '}timestamp="t">$base/${inbox[i].type}/${i + 1}</url>'].join()}</A>');
      } else if (fail) {
        req.response.write('<A><error>Ключ не найден</error></A>');
      } else if (lost) {
        sent.add((req.uri.pathSegments.last, body));
        (await req.response.detachSocket(writeHeaders: false)).destroy();
        return;
      } else {
        sent.add((req.uri.pathSegments.last, body));
        req.response.write('<A><url>req-${sent.length}</url></A>');
      }
      await req.response.close();
    });
    utm = EgaisUtmService(utmHost: '127.0.0.1', utmPort: server.port, fsrarId: '030000000001');
    for (final c in const ['egaisStock', 'egaisBottles']) {
      for (final d in (await AppScope.col(c).get()).docs) {
        // Удалять нельзя правилами — обнуляем прошлый прогон.
        await d.reference.set(c == 'egaisStock' ? {'rows': const <Object>[]} : {'old': true});
      }
    }
  });
  tearDownAll(() async {
    await server.close(force: true);
    engine.dispose();
  });

  Future<EgaisStockView> view() async => EgaisStock.stream().first;
  List<String> kinds() => [for (final s in sent) s.$1];
  String ticket(String op) => '<x><Conclusion>Accepted</Conclusion><OperationResult><OperationResult>$op</OperationResult>'
      '<OperationComment>Превышен остаток</OperationComment></OperationResult></x>';

  final m1 = _mark(_gin, 'A${DateTime.now().microsecondsSinceEpoch}'), m2 = _mark(_gin, 'B${DateTime.now().microsecondsSinceEpoch}');
  final m3 = _mark(_rum, 'C${DateTime.now().microsecondsSinceEpoch}');

  testWidgets('запрос → остатки → справки → марки → зал → списание', (t) async {
    await t.runAsync(() async {
      // УТМ не принял запрос — можно сразу повторить.
      fail = true;
      await expectLater(EgaisStock.ask(utm), throwsA(isA<EgaisException>()));
      fail = false;
      await EgaisStock.ask(utm);
      expect(kinds(), ['QueryRests_v2', 'QueryRestsShop_v2']);
      expect(sent.first.$2, contains('<ns:FSRAR_ID>030000000001</ns:FSRAR_ID>'));
      expect(sent.first.$2, contains('<ns:QueryRests_v2></ns:QueryRests_v2>'));
      await EgaisStock.ask(utm);
      expect(sent.length, 2, reason: 'ответа ждём — второй раз не спрашиваем');
      expect((await view()).isWaiting(DateTime.now()), isTrue);

      inbox.add((type: 'ReplyRests_v2', body: _wh('2027-01-01T10:00:00', 2), reply: ''));
      inbox.add((type: 'ReplyRestsShop_v2', body: _shop('2027-01-01T10:00:00', 0), reply: ''));
      await EgaisStock.collect(utm);
      var v = await view();
      expect(v.isWaiting(DateTime.now()), isFalse);
      expect([for (final r in v.warehouse) (r.name, r.quantity, r.f1RegId, r.f2RegId)], [('Джин Северный', 2, 'FA-1', 'FB-1')]);
      expect([for (final r in v.shop) (r.name, r.quantity, r.product.packed)], [('Пиво светлое', 3.5, false), ('Ром Южный', 2, true)]);
      expect(v.warehouse.first.product.producer['FullName'], 'Завод & сыновья');

      // Справка А.
      await EgaisStock.askForm(utm, 'FA-1');
      expect(sent.last.$1, 'QueryFormF1');
      expect(sent.last.$2, contains('<qf:FormRegId>FA-1</qf:FormRegId>'));
      inbox.add((type: 'ReplyForm1', reply: 'req-3', body: '<ns:Documents $_ns><x><rfb:InformF1RegId>FA-1</rfb:InformF1RegId>'
          '<rfb:OriginalClient><oref:UL><oref:ShortName>Завод</oref:ShortName></oref:UL></rfb:OriginalClient><rfb:BottlingDate>2026-10-05</rfb:BottlingDate></x></ns:Documents>'));
      // Все остальные справки — одной кнопкой; что ждём или знаем, не спрашиваем.
      expect((await view()).formsToAsk(DateTime.now()), ['FB-1']);
      expect(await EgaisStock.askForms(utm, await view()), 1);
      expect([sent.last.$1, (await view()).formsToAsk(DateTime.now())], ['QueryFormF2', isEmpty]);
      // Марки по справке Б: одну касса уже знает из накладной.
      await AppScope.col('egaisBottles').doc(EgaisBottles.idOf(m2)).set({'amc': m2, 'regId': 'TTN-1', 'waybillNo': '7', 'name': 'Джин', 'f2RegId': 'FB-1', 'product': v.warehouse.first.product.toMap()});
      await EgaisStock.askMarks(utm, 'FB-1');
      expect(sent.last.$2, contains('<qp:Name>ФОРМА2</qp:Name><qp:Value>FB-1</qp:Value>'));
      inbox.add((type: 'ReplyRestBCode', reply: '', body: '<ns:Documents $_ns><x><rst:Inform2RegId>FB-1</rst:Inform2RegId><rst:MarkInfo><ce:amc>$m1</ce:amc><ce:amc>$m2</ce:amc></rst:MarkInfo></x></ns:Documents>'));
      expect(await EgaisStock.collect(utm), 1, reason: 'известную бутылку не трогаем');
      expect(await EgaisStock.collect(utm), 0, reason: 'прочитанное второй раз не читаем');
      v = await view();
      expect(v.forms['FA-1'], {'Производитель или импортёр': 'Завод', 'Дата розлива': '05.10.2026'});
      expect(v.marksOf('FB-1')!['count'], 2);
      expect((await EgaisBottles.byMark(m2))!['waybillNo'], '7');
      expect((await EgaisBottles.lookup(m1)).problem, contains('Остатки ЕГАИС'));

      // В зал: больше остатка нельзя; отказ ЕГАИС — можно снова.
      final gin = v.warehouse.first;
      await expectLater(EgaisStock.moveToShop(utm, gin, 3), throwsA(isA<EgaisException>()));
      await EgaisStock.moveToShop(utm, gin, 2);
      expect(sent.last.$2, contains('<pref:F2RegId>FB-1</pref:F2RegId>'));
      await expectLater(EgaisStock.moveToShop(utm, gin, 2), throwsA(isA<EgaisException>()), reason: 'те же бутылки дважды не переводим');
      expect([(await EgaisBottles.lookup(m1)).problem, (await EgaisBottles.lookup(m2)).problem], [null, null]);
      inbox.add((type: 'Ticket', body: ticket('Rejected'), reply: 'req-${sent.length}'));
      await EgaisStock.collect(utm);
      expect((await view()).moveOf('FB-1')!['failed'], 'Превышен остаток');
      expect((await EgaisBottles.lookup(m1)).problem, contains('Остатки ЕГАИС'));
      await EgaisStock.moveToShop(utm, gin, 2);
      inbox.add((type: 'Ticket', body: ticket('Accepted'), reply: 'req-${sent.length}'));
      await EgaisStock.collect(utm);
      expect((await view()).moveOf('FB-1')!['done'], isTrue);

      // Вскрыли бутылку из остатков — акт с её маркой.
      await EgaisBottles.open(utm, m1, employeeName: 'Анна');
      expect(sent.last.$1, 'ActWriteOffShop_v2');
      expect(sent.last.$2, contains('<MarkCode>$m1</MarkCode>'));

      // Марка не из накладных: чужую продукцию к ней не привязать.
      expect(EgaisStock.alcCodeOfMark(m3), _rum);
      expect(EgaisStock.alcCodeOfMark('1' * 150), isNull);
      final rum = v.shop.last;
      await expectLater(EgaisStock.adopt(m3, gin), throwsA(isA<EgaisException>()));
      await EgaisStock.adopt(m3, rum);
      expect((await EgaisBottles.lookup(m3)).problem, isNull);
      await EgaisBottles.open(utm, m3, employeeName: 'Анна');
      await EgaisStock.adopt(m3, rum);
      expect((await EgaisBottles.lookup(m3)).problem, contains('уже списали'), reason: 'списанную второй раз не завести');

      // Новый ответ заменяет старый; опоздавший старый — нет.
      await EgaisStock.ask(utm);
      inbox.add((type: 'ReplyRests_v2', body: _wh('2027-01-02T10:00:00', 1), reply: ''));
      await EgaisStock.collect(utm);
      inbox.add((type: 'ReplyRests_v2', body: _wh('2027-01-01T09:00:00', 9), reply: ''));
      await EgaisStock.collect(utm);
      expect((await view()).warehouse.single.quantity, 1);
      // Справка Б так и не пришла — её можно запросить снова.
      await AppScope.col('egaisStock').doc('state').set({'formAsks': {'FB-1': {'at': 0}}}, SetOptions(merge: true));
      expect((await view()).formsToAsk(DateTime.now()), ['FB-1']);
      // ЕГАИС отказал в остатках — причина видна, спросить можно снова.
      inbox.add((type: 'Ticket', body: ticket('Rejected'), reply: 'req-${sent.length}'));
      await EgaisStock.collect(utm);
      expect([(await view()).refused, (await view()).isWaiting(DateTime.now())], ['Превышен остаток', false]);
    });
  });

  test('вскрыли, а не отметили: считаем по остатку склада', () {
    Map<String, dynamic> b(String code, {bool gone = false}) => {
          'alcCode': code,
          if (gone) 'status': 'writtenOff',
          'product': EgaisProduct(alcCode: code, fullName: code, capacity: '0.7000', unitType: 'Packed', alcVolume: '40').toMap(),
        };
    InventoryItem item(String code, double q, [InventoryUnit u = InventoryUnit.l]) =>
        InventoryItem.fromMap(code, {'name': code, 'unit': u.name, 'quantity': q, 'codes': [code], 'active': true});
    List<(String, int)> due(List<Map<String, dynamic>> l, List<InventoryItem> i) => [for (final d in EgaisDue.of(l, i)) (d.name, d.bottles)];
    final three = [b(_gin), b(_gin), b(_gin)];
    expect(due(three, [item(_gin, 2.1)]), isEmpty, reason: 'три целых');
    expect(due(three, [item(_gin, 2.1 - 0.01)]), isEmpty, reason: 'недолив — не вскрытая бутылка');
    expect(due(three, [item(_gin, 1.75)]), [(_gin, 1)], reason: 'третью уже разливают');
    expect(due([b(_gin, gone: true), b(_gin), b(_gin)], [item(_gin, 1.75)]), isEmpty, reason: 'вскрытую отметили');
    expect(due(three, [item(_gin, -0.2)]), [(_gin, 3)]);
    expect(due(three, [item(_gin, 9)]), isEmpty, reason: 'старые запасы без марок');
    expect(due(three, [item(_gin, 1, InventoryUnit.pcs)]), [(_gin, 2)], reason: 'продали целыми бутылками');
    expect(due(three, [item(_gin, 1, InventoryUnit.kg)]), isEmpty, reason: 'в килограммах не посчитать');
    expect(due(three, const []), isEmpty);
  });

  test('сверка со складом кассы и приход того, чего нет', () {
    EgaisRest rest(String code, String name, num q, {bool packed = true}) =>
        EgaisRest(product: EgaisProduct(alcCode: code, fullName: name, capacity: packed ? '0.7000' : '', unitType: packed ? 'Packed' : 'Unpacked', alcVolume: '40'), quantity: q);
    final v = EgaisStockView(warehouse: [rest(_gin, 'Джин', 2)], shop: [rest(_gin, 'Джин', 1), rest(_rum, 'Ром', 2), rest(_beer, 'Пиво', 3.5, packed: false)]);
    InventoryItem item(String code, InventoryUnit u, double q) => InventoryItem.fromMap(code, {'name': code, 'unit': u.name, 'quantity': q, 'codes': [code], 'active': true});
    List<EgaisMatch> go(List<InventoryItem> i) => EgaisMatch.build(v, i);

    // 2,5 бутылки джина: одна начата — сходится. Рома в кассе нет вовсе.
    var m = go([item(_gin, InventoryUnit.l, 0.7 * 2.5), item(_beer, InventoryUnit.l, 30)]);
    expect([for (final x in m) (x.rest.name, x.egais, x.kassa?.toStringAsFixed(1), x.same)],
        [('Ром', 2, null, false), ('Пиво', 35, '30.0', false), ('Джин', 3, '2.5', true)]);
    m = go([item(_gin, InventoryUnit.pcs, 3), item(_rum, InventoryUnit.kg, 2)]);
    expect([for (final x in m) (x.rest.name, x.kassa, x.same)], [('Пиво', null, false), ('Ром', null, false), ('Джин', 3.0, true)]);

    final missing = [for (final x in go(const [])) x];
    final inv = invoiceFromRests(missing, DateTime(2027, 1, 1));
    expect({for (final l in inv.lines) l.name: (l.qty, l.unit)}, {
      'Джин 0,7 л': (3.0, InventoryUnit.pcs),
      'Ром 0,7 л': (2.0, InventoryUnit.pcs),
      'Пиво': (35.0, InventoryUnit.l),
    });
    expect(inv.lines.every((l) => l.codes.length == 1), isTrue, reason: 'алкокод останется у продукта');
    expect(invoiceFromRests(missing.reversed.toList(), DateTime(2027, 1, 1)).key, inv.key);
  });

  test('айфон просит о тех же запросах кассу заведения', () {
    for (final p in const ['QueryRests_v2', 'QueryRestsShop_v2', 'QueryRestBCode', 'QueryFormF1', 'QueryFormF2']) {
      expect(DeviceHub.utmPathOk('POST', '/opt/in/$p'), isTrue, reason: p);
    }
    expect(DeviceHub.utmPathOk('POST', '/opt/in/WayBill_v4'), isFalse);
  });

  testWidgets('экран: склад, зал, сверка, карточка строки', (t) async {
    for (final f in const ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      final file = File('assets/fonts/Onest-$f.ttf');
      if (file.existsSync()) await (FontLoader('Onest')..addFont(Future.value(ByteData.view(file.readAsBytesSync().buffer)))).load();
    }
    for (final scale in const [1.0, 1.6]) {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      t.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(t.view.reset);
      addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
      final edge = GlobalKey();
      Future<void> settle() async {
        for (var i = 0; i < 12; i++) {
          await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
          await t.pump(const Duration(milliseconds: 60));
        }
      }

      Future<void> shot(String name) async {
        if (_shots == null) return;
        await t.runAsync(() async {
          final img = await (edge.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImage(pixelRatio: 2);
          final png = await img.toByteData(format: ui.ImageByteFormat.png);
          File('$_shots/egst_${name}_$scale.png').writeAsBytesSync(png!.buffer.asUint8List());
        });
      }

      await t.pumpWidget(RepaintBoundary(key: edge, child: MaterialApp(theme: AppTheme.current, home: EgaisStockScreen(service: utm))));
      await settle();
      expect(find.text('Джин Северный'), findsOneWidget);
      expect(find.text('1 бут.'), findsOneWidget);
      expect(find.byKey(const ValueKey('egais-forms-ask')), findsOneWidget);
      await shot('wh');
      await t.tap(find.text('Джин Северный'));
      await settle();
      expect(find.textContaining('05.10.2026'), findsOneWidget);
      expect(find.byKey(const ValueKey('egais-form-FB-1')), findsOneWidget);
      await shot('sheet');
      await t.scrollUntilVisible(find.byTooltip('Скопировать код марки').first, 120, scrollable: find.byType(Scrollable).last);
      expect(find.textContaining('вскрыта'), findsWidgets, reason: 'видно каждую марку и где бутылка');
      await t.drag(find.byType(ListView).last, const Offset(0, -900));
      await settle();
      expect(find.byKey(const ValueKey('egais-move')), findsOneWidget);
      await shot('sheet2');
      await t.binding.handlePopRoute();
      await settle();
      await t.ensureVisible(find.byKey(const ValueKey('egais-page-2')));
      await t.tap(find.byKey(const ValueKey('egais-page-2')));
      await settle();
      if (find.byKey(const ValueKey('egais-stock-add')).evaluate().isEmpty) {
        await t.drag(find.byType(ListView).first, const Offset(0, -420));
        await settle();
      }
      expect(find.byKey(const ValueKey('egais-stock-add')), findsOneWidget);
      await shot('match');
      expect(t.takeException(), isNull);
      await closeScreen(t);
    }
  });

  testWidgets('УТМ не ответил — второй раз перевод и акт сами не уходят', (t) async {
    await t.runAsync(() async {
      var day = 10;
      // Свежий остаток: прошлый запрос — раньше перевода, новый — позже.
      Future<void> rests(int n) async {
        await AppScope.col('egaisStock').doc('state').set({'asks': {'wh': {'at': DateTime.now().millisecondsSinceEpoch}}}, SetOptions(merge: true));
        inbox.add((type: 'ReplyRests_v2', body: _wh('2027-01-${day++}T10:00:00', n).replaceAll('FB-1', 'FB-9'), reply: ''));
        await EgaisStock.collect(utm);
      }

      await rests(5);
      final gin = (await view()).warehouse.single;
      final m = _mark(_gin, 'L${DateTime.now().microsecondsSinceEpoch}');
      await AppScope.col('egaisBottles').doc(EgaisBottles.idOf(m)).set({'amc': m, 'source': 'rests', 'f2RegId': 'FB-9', 'name': 'Джин', 'product': gin.product.toMap()});
      await expectLater(EgaisStock.moveToShop(utm, gin, 1.5), throwsA(isA<EgaisException>()), reason: 'полбутылки не переводят');
      final unsure = throwsA(isA<EgaisException>().having((e) => e.unsure, 'unsure', isTrue));
      lost = true;
      await expectLater(EgaisStock.moveToShop(utm, gin, 2), unsure);
      lost = false;
      var n = sent.length;
      await expectLater(EgaisStock.moveToShop(utm, gin, 2), throwsA(isA<EgaisException>()));
      expect(sent.length, n, reason: 'повтор задвоил бы перевод');
      expect((await EgaisBottles.lookup(m)).problem, contains('на складе ЕГАИС'));
      // Остаток прежний — документ не дошёл, переводим снова.
      await rests(5);
      expect((await view()).moveOf('FB-9')!['failed'], contains('не получил'));
      lost = true;
      await expectLater(EgaisStock.moveToShop(utm, gin, 2), unsure);
      lost = false;
      // Остаток уменьшился — перевод прошёл, бутылка в зале.
      await rests(3);
      expect([(await view()).moveOf('FB-9')!['done'], (await EgaisBottles.lookup(m)).problem], [true, null]);

      lost = true;
      await expectLater(EgaisBottles.open(utm, m, employeeName: 'Анна'), unsure);
      lost = false;
      n = sent.length;
      await expectLater(EgaisBottles.open(utm, m, employeeName: 'Анна'), throwsA(isA<EgaisException>()));
      expect(sent.length, n, reason: 'акт по той же бутылке сразу не повторяем');

      // УТМ выключен — точно не отправили, повторить можно сразу.
      final off = EgaisUtmService(utmHost: '127.0.0.1', utmPort: 1, fsrarId: '030000000001');
      await expectLater(EgaisStock.moveToShop(off, (await view()).warehouse.single, 1), throwsA(isA<EgaisException>().having((e) => e.unsure, 'unsure', isFalse)));
      await EgaisStock.moveToShop(utm, (await view()).warehouse.single, 1);

      // Документы — только со своего УТМ, чужой адрес не открываем.
      await expectLater(utm.fetch('http://192.0.2.1/secret'), throwsA(isA<EgaisException>()));
      expect(await utm.fetch('http://192.0.2.1:9/opt/out/ReplyRests_v2/1'), inbox.first.body);
    });
  });
}
