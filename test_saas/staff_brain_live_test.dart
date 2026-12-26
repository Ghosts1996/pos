// Ассистент зала без ИИ: свободные столы, брони, стоп-лист, закупка; какие
// данные уходят в ИИ под вопрос. На сервере данных.
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/staff_brain_live_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/inventory_models.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/models/table_model.dart';
import 'package:hookah_pos/services/ai/ai_agents.dart';
import 'package:hookah_pos/services/ai/ai_context_service.dart';
import 'package:hookah_pos/services/ai/staff_brain.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';

class _TestAuth implements EngineAuth {
  @override
  String get uid => 'ownerA';
  @override
  Future<String?> token({bool force = false}) async => 'test:ownerA';
  @override
  Stream<String> get uidChanges => const Stream.empty();
}

final _url = Platform.environment['LOCAL_DB_URL'] ?? '';

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  setUpAll(() async {
    FieldValueRecorder.install();
    engine = LocalEngine(baseUrl: _url, storageDir: Directory.systemTemp.createTempSync('brain'), auth: _TestAuth());
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
    for (final c in ['tables', 'reservations', 'inventoryItems', 'menuItems', 'menuCategories', 'sessions']) {
      for (final d in (await AppScope.col(c).get(const GetOptions(source: Source.server))).docs) {
        await d.reference.delete();
      }
    }
    final fs = FirestoreService();
    for (final (id, name, seats) in [('b1', '1', 2), ('b2', '2', 4), ('b3', 'VIP', 8)]) {
      await fs.addTable(TableModel(id: id, name: name, x: 0.1, y: 0.1, seats: seats));
    }
    await fs.openSession(table: TableModel(id: 'b1', name: '1', x: 0.1, y: 0.1, seats: 2), employeeName: 'Анна');
    await AppScope.col('reservations').doc('r1').set({
      'tableId': 'b2', 'tableName': '2', 'guestName': 'Мария', 'guestsCount': 3, 'status': 'confirmed',
      'startTime': Timestamp.fromDate(DateTime.now().add(const Duration(hours: 2))),
      'endTime': Timestamp.fromDate(DateTime.now().add(const Duration(hours: 4))),
    });
    final cream = await fs.addInventoryItem(InventoryItem(id: '', name: 'Сливки', category: '', unit: InventoryUnit.l, quantity: 0));
    await AppScope.col('menuCategories').doc('hot').set({'name': 'Горячее', 'order': 1});
    await AppScope.col('menuItems').doc('pasta').set(MenuItem(id: 'pasta', categoryId: 'hot', name: 'Карбонара', price: 590, description: 'Бекон, сливки',
        components: [MenuItemComponent(inventoryItemId: cream, weight: 100, weightUnit: InventoryUnit.ml)]).toMap());
    await engine.waitForPendingWrites().timeout(const Duration(seconds: 10));
  });
  tearDownAll(() => engine.dispose());

  Future<String?> ask(String q) => StaffBrain.instance.localAnswer(q);

  test('свободные столы: занятый не предлагаем, про близкую бронь говорим', () async {
    final all = await ask('Какие столы свободны?');
    expect(all, startsWith('Свободны 2 из 3:'));
    expect(all, contains('бронь в '));
    for (final q in ['Какие столы сейчас свободны?', 'Какие у нас столы ещё свободны', 'есть свободные большие столы?']) {
      expect(await ask(q), startsWith('Свободны 2 из 3:'), reason: q);
    }
    expect(await ask('Какой стол вечером свободен?'), isNull, reason: 'про вечер — по броням, не по залу сейчас');
    expect(all!.indexOf('VIP'), lessThan(all.indexOf('Стол 2')), reason: 'без брони — первым');
    final six = await ask('куда посадить 6 человек');
    expect(six, allOf(contains('На 6 подойдут'), contains('VIP'), isNot(contains('Стол 2'))));
    expect(await ask('куда посадить двоих?'), contains('Стол 2'));
    expect(await ask('есть свободный стол на 20 человек'), contains('можно сдвинуть'));
  });

  test('брони, стоп-лист, закупка', () async {
    expect(await ask('какие брони сегодня?'), allOf(contains('Стол 2'), contains('3 чел.'), isNot(contains('Мария'))));
    expect(await ask('что в стопе?'), contains('Карбонара'));
    expect(await ask('что нужно заказать?'), allOf(contains('Сливки: 1 л'), contains('не хватает на: Карбонара')));
  });

  test('ИИ получает только нужное: про блюдо — меню, про бронь — брони', () async {
    final ctx = AiContextService();
    final dish = await ctx.staffContext('что посоветовать из горячего без мяса?');
    expect(dish, allOf(contains('Карбонара — 590. Состав: Бекон, сливки'), isNot(contains('ЗАЛ СЕЙЧАС')), isNot(contains('БРОНИ'))));
    final book = await ctx.staffContext('успеют ли гости по броням к восьми?');
    expect(book, allOf(contains('БРОНИ'), isNot(contains('МЕНЮ'))));
    expect(book, isNot(contains('Мария')), reason: 'имена гостей в ИИ не уходят');
    expect(await ctx.staffContext('а завтра?', before: 'какие брони есть на вечер'), contains('БРОНИ'), reason: 'продолжение разговора');
  });

  test('каждый разбор собирается', () async {
    final to = DateTime.now(), from = to.subtract(const Duration(days: 7));
    for (final (kind, part) in [('sales', 'ПРОДАЖИ'), ('menu', 'Карбонара'), ('forecast', 'ОБЫЧНАЯ ЗАГРУЗКА'), ('shift', 'ЧЕКИ'), ('restock', 'Сливки'), ('marketing', 'ЗАГРУЗКА'), ('reviews', 'ОТЗЫВЫ'), ('hostess', 'БРОНИ')]) {
      final p = await AiService.instance.reportPrompt(kind, from: from, to: to);
      final all = p.system.join('\n');
      expect(all, contains(part), reason: kind);
      expect(all, isNot(contains('Анна')), reason: '$kind: имя сотрудника в ИИ не уходит');
      expect(p.system.last, startsWith('Сейчас: '), reason: '$kind: меняющееся — в конце');
    }
  });
}
