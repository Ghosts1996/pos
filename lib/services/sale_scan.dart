import '../models/inventory_models.dart';
import '../models/menu_models.dart';
import '../utils/scan_code.dart';
import '../utils/stock_codes.dart';
import '../widgets/scan_resolver.dart' show ScanProblem, scanProblem;
import 'firestore_service.dart';
import 'piot_service.dart';

/// Что продаём по отсканированному коду: продукт склада и позиции меню,
/// которые его списывают. Позиций может быть несколько («Виски 50 мл» и
/// «Виски 100 мл» из одной бутылки) — выбирает официант.
class SaleScan {
  final InventoryItem product;
  final List<MenuItem> items;

  /// Вес с этикетки весов, кг (0 — обычный товар).
  final double weightKg;
  const SaleScan(this.product, this.items, {this.weightKg = 0});

  /// [ScanProblem] — продать по этому коду нельзя, текст — для человека.
  static Future<SaleScan> find(FirestoreService fs, String raw) async {
    final code = ScanCode.parse(raw);
    if (code.kind == ScanKind.alcohol) {
      throw const ScanProblem('Это акцизная марка: её сканируют, когда бутылку вскрывают — меню ☰ → «Вскрытие бутылок ЕГАИС». '
          'Порцию добавьте из меню.');
    }
    if (code.kind == ScanKind.vet) throw const ScanProblem('Это ветеринарный документ «Меркурия» — он нужен в «Приходе товара», а не в чеке.');
    final bad = scanProblem(code);
    if (bad != null) throw ScanProblem(bad);
    final product = await fs.findInventoryItemByGtin(code.key);
    if (product == null) {
      throw ScanProblem('Код ${codeText(code.key)} не привязан ни к одному продукту. Склад → сканер: отсканируйте его и выберите товар.');
    }
    if (code.isBoxGtin || code.count > 1) {
      throw ScanProblem('Это код короба «${product.name}». Отсканируйте одну упаковку из него.');
    }
    if (product.isMarked && code.kind == ScanKind.barcode && !czHoreca) {
      throw ScanProblem('«${product.name}» продаётся по маркировке: отсканируйте квадратный код на упаковке, а не штрихкод.');
    }
    final all = await fs.menuItemsForStock(product.id);
    if (all.isEmpty) {
      throw ScanProblem('«${product.name}» есть на складе, но ни одна позиция меню его не списывает. Привяжите его в карточке блюда.');
    }
    final on = [for (final m in all) if (m.available) m];
    if (on.isEmpty) throw ScanProblem('«${all.first.name}» сейчас в стоп-листе.');
    return SaleScan(product, on, weightKg: code.weightKg);
  }
}
