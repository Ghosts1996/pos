// Подкатегории меню на сервере данных: подкатегория берёт вид раздела,
// смена вида раздела меняет и подкатегории, перенос, удаление раздела
// уносит подкатегории и их позиции.
//   node saas-gateway/test-data-harness.js 8787 &
//   LOCAL_DB_URL=http://127.0.0.1:8787 flutter test --dart-define=SAAS_MODE=true test_saas/menu_subcategories_test.dart
// ignore_for_file: invalid_use_of_visible_for_testing_member
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/harness_lock.dart';
import 'package:hookah_pos/data/app_db.dart';
import 'package:hookah_pos/data/local_engine.dart';
import 'package:hookah_pos/data/local_firestore.dart';
import 'package:hookah_pos/models/menu_models.dart';
import 'package:hookah_pos/services/app_scope.dart';
import 'package:hookah_pos/services/firestore_service.dart';
import 'package:hookah_pos/utils/menu_tree.dart';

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

void main() {
  requireSaasHarness(url: _url);
  useHarnessExclusively(_url);
  late LocalEngine engine;

  setUpAll(() {
    FieldValueRecorder.install();
    final dir = Directory.systemTemp.createTempSync('subcats');
    engine = LocalEngine(baseUrl: _url, storageDir: dir, auth: _TestAuth('ownerA'));
    engine.start();
    AppDb.debugUse(LocalFirestore(engine), engine: engine);
    AppScope.enterTenant('tenantA');
  });
  tearDownAll(() => engine.dispose());

  Future<MenuCategory> cat(String id) async => MenuCategory.fromDoc(await AppScope.col('menuCategories').doc(id).get());

  test('раздел и подкатегории: вид, перенос, удаление', () async {
    final fs = FirestoreService();
    final beer = await fs.addCategory('Пиво тест');
    await fs.setCategoryKind(beer, 'bar');
    final light = await fs.addCategory('Светлое', parentId: beer);
    final dark = await fs.addCategory('Тёмное', parentId: beer);
    expect((await cat(light)).parentId, beer);
    expect((await cat(light)).kind, 'bar', reason: 'подкатегория берёт вид раздела');

    await fs.setCategoryKind(beer, 'kitchen');
    expect((await cat(dark)).kind, 'kitchen', reason: 'смена вида раздела меняет подкатегории');

    // Перенос: отдельным разделом и обратно.
    await fs.setCategoryParent(dark, '');
    expect((await cat(dark)).parentId, '');
    await fs.setCategoryParent(dark, beer);
    expect((await cat(dark)).parentId, beer);

    await AppScope.col('menuItems')
        .doc('subItem1')
        .set({'name': 'Лагер', 'price': 300, 'categoryId': light, 'available': true});
    await AppScope.col('menuItems')
        .doc('subItem2')
        .set({'name': 'Стаут', 'price': 350, 'categoryId': dark, 'available': true});
    final all = (await AppScope.col('menuCategories').get()).docs.map(MenuCategory.fromDoc).toList();
    final tree = MenuTree(all);
    expect(tree.tops.any((c) => c.id == light), isFalse);
    expect(tree.childrenOf(beer).map((c) => c.id).toSet(), {light, dark});
    expect(tree.fullName(all.firstWhere((c) => c.id == light)), 'Пиво тест · Светлое');

    await fs.deleteCategoryCascade(beer);
    for (final id in [beer, light, dark]) {
      expect((await AppScope.col('menuCategories').doc(id).get()).exists, isFalse, reason: id);
    }
    expect((await AppScope.col('menuItems').doc('subItem1').get()).exists, isFalse);
    expect((await AppScope.col('menuItems').doc('subItem2').get()).exists, isFalse);
  });
}
