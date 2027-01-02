import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'app_scope.dart';
import '../build_info.dart';
import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../data/app_db.dart';
import '../utils/recipe_math.dart';

/// Автоматический стоп-лист: снимает с продажи позиции, на которые не
/// хватает склада, и возвращает их при приходе, чтобы гость не видел в меню
/// того, чего нет. Возвращает только снятое им самим (autoStopped), а не
/// убранное администратором вручную.
class AutoStopListService {
  AutoStopListService._();
  static final AutoStopListService instance = AutoStopListService._();

  final _db = AppDb.instance;
  StreamSubscription? _sub;
  Timer? _pending;

  /// Не чаще одного пересчёта в минуту: склад «шумит» при ревизии.
  static const _cooldown = Duration(seconds: 60);

  /// Запускается один раз при входе сотрудника на POS.
  void start() {
    _sub?.cancel();
    _sub = AppScope.col('inventoryItems').snapshots().listen(
      (_) => _scheduleSync(),
      // Пока планшет не зарегистрирован как рабочее устройство, прав на
      // склад нет и стрим завершается ошибкой. Это не повод сыпать
      // необработанными исключениями в консоль при каждом старте.
      onError: (_) {},
    );
  }

  /// Дольше пересчёт не откладываем: в загруженный вечер чеки идут чаще раза в
  /// минуту, и «минуты тишины» не наступало бы никогда.
  static const _longest = Duration(minutes: 3);
  DateTime? _since;

  /// Откладывает пересчёт на [_cooldown], сдвигая уже запланированный, —
  /// так последнее изменение склада всегда будет учтено.
  void _scheduleSync() {
    final now = DateTime.now(), since = _since ??= now;
    if (_pending != null && now.difference(since) + _cooldown > _longest) return;
    _pending?.cancel();
    _pending = Timer(_cooldown, () {
      _pending = null;
      _since = null;
      unawaited(sync());
    });
  }

  void stop() {
    _sub?.cancel();
    _sub = null;
    _pending?.cancel();
    _pending = null;
    _since = null;
  }

  /// Полный пересчёт стоп-листа. Можно дёрнуть вручную из админки.
  /// Возвращает описание изменений для показа сотруднику.
  Future<List<String>> sync() async {
    final invSnap = await AppScope.col('inventoryItems').get();
    final stock = <String, InventoryItem>{
      for (final d in invSnap.docs) d.id: InventoryItem.fromDoc(d)
    };

    final menuSnap = await AppScope.col('menuItems').get();
    if (kSaasMode) return _syncSaas(menuSnap, stock);
    final changes = <String>[];
    final batch = _db.batch();

    for (final doc in menuSnap.docs) {
      final item = MenuItem.fromDoc(doc);
      if (!item.hasAnyInventoryLink) continue;

      final missing = _missingIngredients(item, stock);
      final data = doc.data();
      final autoStopped = data['autoStopped'] == true;

      if (missing.isNotEmpty && item.available) {
        batch.update(doc.reference, {
          'available': false,
          'autoStopped': true,
          'autoStopReason': 'Нет: ${missing.join(', ')}',
          'autoStoppedAt': Timestamp.fromDate(DateTime.now()),
        });
        changes.add('Стоп: ${item.name} (${missing.join(', ')})');
      } else if (missing.isEmpty && !item.available && autoStopped) {
        batch.update(doc.reference, {
          'available': true,
          'autoStopped': false,
          'autoStopReason': '',
        });
        changes.add('В продажу: ${item.name}');
      }
    }

    if (changes.isNotEmpty) {
      await batch.commit();
      await AppScope.col('staffNotes').add({
        'title': 'Автостоп-лист',
        'text': changes.join('\n'),
        'priority': 'warning',
        'source': 'auto_stoplist',
        'createdAt': Timestamp.fromDate(DateTime.now()),
        'read': false,
      });
    }
    return changes;
  }

  /// SaaS: те же правила и та же отметка (autoStoppedBy), что сразу после
  /// продажи и прихода ([FirestoreService.syncStopLists]). Раньше здесь был
  /// свой расчёт: весовой товар уходил в стоп-лист, когда оставалось меньше
  /// килограмма, а блюдо с заготовкой «под заказ» — потому что самой заготовки
  /// на складе ноль. Здесь — подстраховка для остатков, которые поменяли не с
  /// этой кассы: ревизия, перемещение между точками, перенос данных.
  Future<List<String>> _syncSaas(
      QuerySnapshot<Map<String, dynamic>> menu, Map<String, InventoryItem> stock) async {
    final changes = <String>[];
    var batch = _db.batch();
    var ops = 0;
    // Отметки прежних версий убираем: из-за них блюдо, снятое руками,
    // возвращалось в продажу само.
    final clean = {
      'autoStopped': FieldValue.delete(),
      'autoStopReason': FieldValue.delete(),
      'autoStoppedAt': FieldValue.delete(),
    };
    for (final doc in menu.docs) {
      final item = MenuItem.fromDoc(doc);
      if (item.linesFor(stock).isEmpty) continue;
      // Количество не вписано, а остаток ноль — прихода, скорее всего, не
      // было вовсе: сами такое не снимаем (кончится при продаже — снимет касса).
      if (item.bareLink && item.available && stock[item.inventoryItemId]!.quantity <= 0) continue;
      final data = doc.data();
      final by = (data['autoStoppedBy'] ?? '').toString();
      final old = data['autoStopped'] == true;
      Map<String, dynamic>? patch;
      if (item.available) {
        final short = shortProduct(item, stock, trackedOnly: true);
        if (short != null) {
          patch = {'available': false, 'autoStoppedBy': short, ...clean};
          changes.add('Стоп: ${item.name} (Нет: ${stock[short]!.name})');
        } else if (old) {
          patch = clean;
        }
      } else if (by.isNotEmpty || old) {
        // Вернуть — только когда хватает всего и ничего не выключено.
        final off = portionNeeds(item, stock, skipMissing: true)!.keys.where((id) => stock[id]?.active == false);
        final short = shortProduct(item, stock, trackedOnly: true) ?? (off.isEmpty ? null : off.first);
        if (short == null) {
          patch = {'available': true, 'autoStoppedBy': FieldValue.delete(), ...clean};
          changes.add('В продажу: ${item.name}');
        } else if (by != short || old) {
          patch = {'autoStoppedBy': short, ...clean};
        }
      }
      if (patch == null) continue;
      batch.update(doc.reference, patch);
      if (++ops >= 400) {
        await batch.commit();
        batch = _db.batch();
        ops = 0;
      }
    }
    if (ops > 0) await batch.commit();
    if (changes.isNotEmpty) {
      // Пересчёт идёт на каждой кассе — заметка на всех одна.
      final now = DateTime.now();
      final text = changes.join('\n');
      final key = text.codeUnits.fold<int>(17, (h, c) => (h * 31 + c) & 0x3fffffff).toRadixString(36);
      await AppScope.col('staffNotes').doc('autostop_${now.year}${now.month}${now.day}_$key').set({
        'title': 'Автостоп-лист',
        'text': text,
        'priority': 'warning',
        'source': 'auto_stoplist',
        'createdAt': Timestamp.fromDate(now),
        'read': false,
      });
    }
    return changes;
  }

  /// Ингредиенты, которых не хватает хотя бы на одну порцию.
  List<String> _missingIngredients(MenuItem item, Map<String, InventoryItem> stock) {
    final missing = <String>[];

    void check(String itemId, double need, InventoryUnit unit) {
      final inv = stock[itemId];
      if (inv == null) return; // связь битая — не трогаем позицию
      if (!inv.active) {
        missing.add(inv.name);
        return;
      }
      final needInStockUnit = _convert(need, unit, inv.unit);
      if (needInStockUnit == null) return; // единицы несопоставимы — пропускаем
      if (inv.quantity < needInStockUnit) missing.add(inv.name);
    }

    // На порцию: брутто с отходом, делённое на число порций рецепта.
    for (final c in item.perPortion) {
      check(c.inventoryItemId, c.weight, c.weightUnit);
    }
    return missing;
  }

  /// Перевод граммов/килограммов и миллилитров/литров. Штуки переводятся
  /// только в штуки; несовместимые пары дают null — такие позиции
  /// автоматика не трогает.
  double? _convert(double value, InventoryUnit from, InventoryUnit to) {
    if (from == to) return value;
    const toBase = {
      InventoryUnit.g: 1.0,
      InventoryUnit.kg: 1000.0,
      InventoryUnit.ml: 1.0,
      InventoryUnit.l: 1000.0,
      InventoryUnit.pcs: 1.0,
    };
    final massFrom = from == InventoryUnit.g || from == InventoryUnit.kg;
    final massTo = to == InventoryUnit.g || to == InventoryUnit.kg;
    final volFrom = from == InventoryUnit.ml || from == InventoryUnit.l;
    final volTo = to == InventoryUnit.ml || to == InventoryUnit.l;
    if (!((massFrom && massTo) || (volFrom && volTo))) return null;
    return value * toBase[from]! / toBase[to]!;
  }
}
