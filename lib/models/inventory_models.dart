import 'package:cloud_firestore/cloud_firestore.dart';
import '../build_info.dart';
import 'egais_models.dart';
import 'menu_models.dart' show MenuItemComponent;
import '../services/people_directory.dart';

/// Единицы измерения остатков склада. Одного набора достаточно, чтобы вести
/// в общем журнале и граммовку табака, и миллилитры/литры сиропов, ликёров,
/// пива в кегах, и штуки — банки пива, бутылки, угли, чашки, крышки и любые
/// другие штучные позиции. При добавлении позиции админ просто выбирает
/// подходящую единицу — сама складская логика (остаток, движения,
/// инвентаризация) от выбора единицы не зависит.
enum InventoryUnit { g, kg, ml, l, pcs }

extension InventoryUnitX on InventoryUnit {
  String get label {
    switch (this) {
      case InventoryUnit.g:
        return 'г';
      case InventoryUnit.kg:
        return 'кг';
      case InventoryUnit.ml:
        return 'мл';
      case InventoryUnit.l:
        return 'л';
      case InventoryUnit.pcs:
        return 'шт';
    }
  }

  String get fullLabel {
    switch (this) {
      case InventoryUnit.g:
        return 'граммы (г)';
      case InventoryUnit.kg:
        return 'килограммы (кг)';
      case InventoryUnit.ml:
        return 'миллилитры (мл)';
      case InventoryUnit.l:
        return 'литры (л)';
      case InventoryUnit.pcs:
        return 'штуки (шт)';
    }
  }

  /// Шаг быстрых кнопок +/- на карточке позиции — подобран так, чтобы не
  /// приходилось по 20 раз нажимать для типичного прихода/расхода этой
  /// единицы (граммы табака шагают десятками, литры — целыми и т.д.).
  double get quickStep {
    switch (this) {
      case InventoryUnit.g:
        return 10;
      case InventoryUnit.kg:
        return 0.5;
      case InventoryUnit.ml:
        return 50;
      case InventoryUnit.l:
        return 1;
      case InventoryUnit.pcs:
        return 1;
    }
  }

  /// Сколько знаков после запятой разумно показывать/вводить для единицы —
  /// дробные килограммы и литры (0.5 кг, 1.5 л) имеют смысл, дробные граммы,
  /// миллилитры и штуки — нет.
  int get decimals => (this == InventoryUnit.kg || this == InventoryUnit.l) ? 3 : 0;

  static InventoryUnit fromName(String? name) => InventoryUnit.values
      .firstWhere((u) => u.name == name, orElse: () => InventoryUnit.pcs);

  /// Переводит [value] из этой единицы в [target]: граммовка позиции меню
  /// может быть в мл, а склад — в литрах, и без перевода списание ушло бы в
  /// 1000 раз мимо. Пары: г ↔ кг, мл ↔ л. Несовместимые единицы — ошибка
  /// настройки, значение возвращаем как есть.
  double convertTo(double value, InventoryUnit target) {
    if (this == target) return value;
    switch (this) {
      case InventoryUnit.g:
        if (target == InventoryUnit.kg) return value / 1000;
        return value;
      case InventoryUnit.kg:
        if (target == InventoryUnit.g) return value * 1000;
        return value;
      case InventoryUnit.ml:
        if (target == InventoryUnit.l) return value / 1000;
        return value;
      case InventoryUnit.l:
        if (target == InventoryUnit.ml) return value * 1000;
        return value;
      case InventoryUnit.pcs:
        return value;
    }
  }

  /// Компактное отображение числа без лишних нулей после запятой —
  /// "1.5 кг", а не "1.500 кг"; "10 г", а не "10.000 г".
  String format(double value) {
    var s = value.toStringAsFixed(decimals);
    if (decimals > 0 && s.contains('.')) {
      s = s.replaceFirst(RegExp(r'0+$'), '');
      s = s.replaceFirst(RegExp(r'\.$'), '');
    }
    return s;
  }

  /// Для показа: «9,8 кг» — с запятой, как в накладной.
  String formatWithLabel(double value) => '${format(value).replaceAll('.', ',')} $label';

  /// Масса с массой, объём с объёмом, штуки со штуками. Остальные пары
  /// не переводятся: «50 г» яйца со склада в штуках списало бы 50 шт.
  bool compatibleWith(InventoryUnit other) => family == other.family;

  /// 0 — масса, 1 — объём, 2 — штуки.
  int get family => switch (this) {
        InventoryUnit.g || InventoryUnit.kg => 0,
        InventoryUnit.ml || InventoryUnit.l => 1,
        InventoryUnit.pcs => 2,
      };

  /// Единицы, в которых можно записать продукт со склада в этой единице.
  List<InventoryUnit> get compatibleUnits => InventoryUnit.values.where(compatibleWith).toList();

  /// В чём удобно задавать цену закупки: граммы — за кг, мл — за литр.
  InventoryUnit get priceUnit => this == InventoryUnit.g
      ? InventoryUnit.kg
      : this == InventoryUnit.ml
          ? InventoryUnit.l
          : this;
}

/// Позиция склада — любой отслеживаемый ресурс: сорт табака в граммах,
/// сироп/алкоголь в мл или л, банки/бутылки пива в штуках, угли, расходники
/// и т.п. Список позиций полностью произвольный — админ заводит и убирает
/// то, что нужно именно этому заведению.
class InventoryItem {
  final String id;
  final String name;

  /// Произвольная категория для группировки в списке ("Табак", "Пиво",
  /// "Бар", "Расходники" и т.д.) — не отдельный справочник, просто текст,
  /// чтобы не заставлять админа заранее ничего настраивать.
  final String category;
  final InventoryUnit unit;

  /// Текущий остаток в единицах [unit].
  final double quantity;

  /// Порог "мало на складе" в тех же единицах. 0 — порог не задан, позиция
  /// никогда не подсвечивается как заканчивающаяся.
  final double minQuantity;

  /// Отслеживается ли позиция сейчас. Позволяет админу временно убрать
  /// позицию из активного учёта и инвентаризаций, не теряя её остаток и
  /// историю движений (в отличие от полного удаления).
  final bool active;

  final String note;
  final DateTime? updatedAt;

  /// Алкогольные реквизиты для ЕГАИС (алкокод, крепость, объём тары) —
  /// заполняется только если [alcohol.isAlcohol] == true, для остальных
  /// позиций (табак, снеки) остаётся значением по умолчанию.
  final AlcoholInfo alcohol;

  /// Товар подлежит обязательной маркировке «Честный ЗНАК» — при продаже
  /// такой позиции экран оплаты потребует отсканировать код DataMatrix,
  /// а не просто выбрать позицию из меню.
  final bool isMarked;

  /// GTIN позиции — по нему отсканированный код маркировки (см.
  /// [MarkingCode.gtin]) сверяется с конкретной позицией номенклатуры.
  final String gtin;

  /// Цена закупки, ₽ за [InventoryUnit.priceUnit] (за кг, литр или штуку).
  /// 0 — не задана: себестоимость блюд с этим продуктом не считается.
  final double costPrice;

  /// Рецепт заготовки (полуфабриката): бульон, соус, тесто, борщ кастрюлей.
  /// Готовят заранее кнопкой «Приготовить»: продукты рецепта списываются,
  /// а заготовка приходуется. Блюда меню списывают уже саму заготовку.
  final List<MenuItemComponent> recipe;

  /// Сколько заготовки получается по [recipe], в единицах [unit]
  /// («из этого выходит 10 л»).
  /// Мульти-склад (SaaS, кабинет · «Склад» → «Перемещение»): сколько из
  /// общего остатка выдано в цеха — bar / kitchen / hookah. Основной склад =
  /// [quantity] − сумма. В [toMap] не пишется: правит только перемещение и
  /// списание приращениями, обычное сохранение карточки его не затирает.
  final Map<String, double> zones;
  final double recipeOutput;

  /// SaaS: заготовка «под заказ» (соус, тесто, крем — их не держат на
  /// складе кастрюлей): при продаже блюда списываются продукты её рецепта,
  /// а если в рецепте снова такая заготовка — и её продукты, на любую
  /// глубину (вложенные техкарты). Обычная заготовка списывается сама.
  final bool madeToOrder;

  /// SaaS: коды упаковок этого продукта — по ним касса узнаёт его сканером:
  /// штрихкод или GTIN маркировки (14 цифр), алкокод (19), код с этикетки
  /// весов (7), свой код. Кодов бывает несколько: бутылка, упаковка по 6,
  /// короб, новая партия с другим штрихкодом. Первый — и в [gtin] (его знают
  /// старые версии). В [toMap] не пишутся: их меняют отдельной записью
  /// (FirestoreService.bindStockCode), чтобы две кассы не затёрли друг друга.
  final List<String> codes;

  /// Сколько продукта в одной упаковке с этим кодом, в единицах [unit]:
  /// короб — 24 шт, бутылка при учёте в литрах — 0.7. Нет записи — 1 шт или
  /// объём из названия (utils/stock_codes.dart).
  final Map<String, double> codeQty;

  InventoryItem({
    required this.id,
    required this.name,
    this.category = '',
    required this.unit,
    this.quantity = 0,
    this.minQuantity = 0,
    this.active = true,
    this.note = '',
    this.updatedAt,
    this.alcohol = const AlcoholInfo(),
    this.isMarked = false,
    this.gtin = '',
    this.costPrice = 0,
    this.recipe = const [],
    this.recipeOutput = 0,
    this.zones = const {},
    this.madeToOrder = false,
    this.codes = const [],
    this.codeQty = const {},
  });

  /// Позиция — заготовка со своим рецептом.
  bool get isPrepared => recipe.isNotEmpty && recipeOutput > 0;

  /// Продажа раскрывает рецепт этой заготовки (см. [madeToOrder]).
  bool get expandsOnSale => kSaasMode && madeToOrder && isPrepared;

  /// Стоимость [amount] в единицах [amountUnit] по цене закупки, ₽.
  double costOf(double amount, InventoryUnit amountUnit) =>
      costPrice <= 0 ? 0 : amountUnit.convertTo(amount, unit.priceUnit) * costPrice;

  /// Мало на складе — только если порог явно задан админом.
  bool get isLow => minQuantity > 0 && quantity <= minQuantity;

  factory InventoryItem.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    return InventoryItem(
      id: doc.id,
      name: data['name'] ?? '',
      category: data['category'] ?? '',
      unit: InventoryUnitX.fromName(data['unit'] as String?),
      quantity: (data['quantity'] as num?)?.toDouble() ?? 0,
      minQuantity: (data['minQuantity'] as num?)?.toDouble() ?? 0,
      active: data['active'] ?? true,
      note: data['note'] ?? '',
      updatedAt: (data['updatedAt'] as Timestamp?)?.toDate(),
      alcohol: AlcoholInfo.fromMap(data['alcohol'] as Map<String, dynamic>?),
      isMarked: data['isMarked'] ?? false,
      gtin: data['gtin'] ?? '',
      costPrice: (data['costPrice'] as num?)?.toDouble() ?? 0,
      recipe: ((data['recipe'] as List?) ?? const [])
          .whereType<Map>()
          .map((e) => MenuItemComponent.fromMap(Map<String, dynamic>.from(e)))
          .where((c) => c.inventoryItemId.isNotEmpty && c.weight > 0)
          .toList(),
      recipeOutput: (data['recipeOutput'] as num?)?.toDouble() ?? 0,
      madeToOrder: data['madeToOrder'] == true,
      codes: [
        if (data['codes'] is List)
          for (final c in data['codes'] as List)
            if ('$c'.isNotEmpty) '$c',
      ],
      codeQty: {
        if (data['codeQty'] is Map)
          for (final e in (data['codeQty'] as Map).entries)
            if (e.value is num && (e.value as num) > 0) '${e.key}': (e.value as num).toDouble(),
      },
      zones: {
        if (data['zones'] is Map)
          for (final e in (data['zones'] as Map).entries)
            if (e.value is num) '${e.key}': (e.value as num).toDouble(),
      },
    );
  }

  Map<String, dynamic> toMap() => {
        'name': name,
        'category': category,
        'unit': unit.name,
        'quantity': quantity,
        'minQuantity': minQuantity,
        'active': active,
        'note': note,
        'updatedAt': Timestamp.fromDate(DateTime.now()),
        'alcohol': alcohol.toMap(),
        'isMarked': isMarked,
        'gtin': gtin,
        'costPrice': costPrice,
        'recipe': recipe.map((c) => c.toMap()).toList(),
        'recipeOutput': recipeOutput,
        if (kSaasMode) 'madeToOrder': madeToOrder,
      };

  /// Тот же продукт с номером из базы (после создания).
  InventoryItem withId(String id) => InventoryItem(
        id: id,
        name: name,
        category: category,
        unit: unit,
        quantity: quantity,
        minQuantity: minQuantity,
        active: active,
        note: note,
        alcohol: alcohol,
        isMarked: isMarked,
        gtin: gtin,
        costPrice: costPrice,
        recipe: recipe,
        recipeOutput: recipeOutput,
        zones: zones,
        madeToOrder: madeToOrder,
        codes: codes,
        codeQty: codeQty,
      );

  InventoryItem copyWith({
    String? name,
    String? category,
    InventoryUnit? unit,
    double? quantity,
    double? minQuantity,
    bool? active,
    String? note,
    AlcoholInfo? alcohol,
    bool? isMarked,
    String? gtin,
    double? costPrice,
    List<MenuItemComponent>? recipe,
    double? recipeOutput,
    bool? madeToOrder,
    List<String>? codes,
    Map<String, double>? codeQty,
  }) =>
      InventoryItem(
        id: id,
        codes: codes ?? this.codes,
        codeQty: codeQty ?? this.codeQty,
        recipe: recipe ?? this.recipe,
        recipeOutput: recipeOutput ?? this.recipeOutput,
        madeToOrder: madeToOrder ?? this.madeToOrder,
        zones: zones,
        costPrice: costPrice ?? this.costPrice,
        name: name ?? this.name,
        category: category ?? this.category,
        unit: unit ?? this.unit,
        quantity: quantity ?? this.quantity,
        minQuantity: minQuantity ?? this.minQuantity,
        active: active ?? this.active,
        note: note ?? this.note,
        updatedAt: updatedAt,
        alcohol: alcohol ?? this.alcohol,
        isMarked: isMarked ?? this.isMarked,
        gtin: gtin ?? this.gtin,
      );
}

/// Запись в истории движений одной позиции склада — приход, списание,
/// ручная корректировка или результат инвентаризации. История ведётся
/// отдельной коллекцией (а не переписыванием остатка "молча"), чтобы всегда
/// можно было посмотреть, откуда взялась та или иная цифра остатка.
class InventoryMovement {
  final String id;
  final String itemId;
  final String itemName;
  final InventoryUnit unit;

  /// receipt — приход, writeoff — списание/расход, correction — ручная
  /// корректировка, count — результат инвентаризации, production —
  /// приготовлена заготовка, refund — вернули на склад по возврату чека.
  final String type;

  /// Изменение остатка (может быть отрицательным).
  final double delta;

  /// Остаток сразу после этого движения — чтобы в истории было видно
  /// не только "что изменилось", но и "сколько стало".
  final double resultingQty;

  final String reason;
  final String _employeeName;
  String get employeeName => Pd.staffName(employeeId, _employeeName);

  /// Кто провёл движение — по id имя берётся из справочника в РФ; пусто у
  /// старых записей (там имя лежит в employeeName).
  final String employeeId;
  final DateTime createdAt;

  /// Цена этой партии, ₽ за кг/л/шт (SaaS): по ней считается прибыль. 0 — нет.
  final double unitCost;

  /// Поставщик и «годен до» («ГГГГ-ММ-ДД») прихода — для истории.
  final String supplier;
  final String expiresAt;

  /// Движение отменили; [cancelOf] — эта строка сама отменяет другую.
  /// Вместе они дают ноль и в партии, прибыль и закупки не идут.
  final bool cancelled;
  final String cancelOf;

  InventoryMovement({
    required this.id,
    required this.itemId,
    required this.itemName,
    required this.unit,
    required this.type,
    required this.delta,
    required this.resultingQty,
    this.reason = '',
    required String employeeName,
    this.employeeId = '',
    required this.createdAt,
    this.unitCost = 0,
    this.supplier = '',
    this.expiresAt = '',
    this.cancelled = false,
    this.cancelOf = '',
  }) : _employeeName = employeeName;

  /// Списание по чеку — в истории его можно скрыть.
  bool get isSale => type == 'writeoff' && reason.startsWith('Продажа');

  /// Приход, у которого можно исправить цену партии.
  bool get canFixPrice => type == 'receipt' && delta > 0 && !cancelled && cancelOf.isEmpty;

  /// Провёл человек и ещё не отменил. Продажи, заготовки, разделку и
  /// перемещения отменяют там, где их сделали.
  bool get canCancel =>
      const {'receipt', 'writeoff', 'correction', 'count'}.contains(type) &&
      !cancelled &&
      cancelOf.isEmpty &&
      !RegExp(r'^(Продажа|Возврат|Заготовка:|Отмена позиции)').hasMatch(reason);

  String get typeLabel {
    if (cancelOf.isNotEmpty) return 'Отмена';
    switch (type) {
      case 'receipt':
        return 'Приход';
      case 'writeoff':
        return 'Списание';
      case 'count':
        return 'Инвентаризация';
      case 'production':
        return 'Заготовка';
      case 'refund':
        return 'Возврат';
      case 'transfer':
        return 'Перемещение';
      case 'processing':
        // Акт разделки из кабинета (только SaaS-данные; в hookah-pos не встречается).
        return 'Разделка';
      default:
        return 'Корректировка';
    }
  }

  factory InventoryMovement.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    return InventoryMovement(
      id: doc.id,
      itemId: data['itemId'] ?? '',
      itemName: data['itemName'] ?? '',
      unit: InventoryUnitX.fromName(data['unit'] as String?),
      type: data['type'] ?? 'correction',
      delta: (data['delta'] as num?)?.toDouble() ?? 0,
      resultingQty: (data['resultingQty'] as num?)?.toDouble() ?? 0,
      reason: data['reason'] ?? '',
      employeeName: data['employeeName'] ?? '',
      employeeId: (data['employeeId'] ?? '').toString(),
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      unitCost: (data['unitCost'] as num?)?.toDouble() ?? 0,
      supplier: (data['supplier'] ?? '').toString(),
      expiresAt: (data['expiresAt'] ?? '').toString(),
      cancelled: data['cancelled'] == true,
      cancelOf: (data['cancelOf'] ?? '').toString(),
    );
  }

  Map<String, dynamic> toMap() => {
        'itemId': itemId,
        'itemName': itemName,
        'unit': unit.name,
        'type': type,
        'delta': delta,
        'resultingQty': resultingQty,
        'reason': reason,
        if (Pd.mirror) 'employeeName': employeeName,
        if (employeeId.isNotEmpty) 'employeeId': employeeId,
        'createdAt': Timestamp.fromDate(createdAt),
      };
}

/// Одна строка инвентаризации — снимок ожидаемого (системного) остатка
/// позиции на момент старта пересчёта плюс фактически введённое количество.
class InventoryCountEntry {
  final String itemId;
  final String name;
  final String category;
  final InventoryUnit unit;

  /// Остаток по системе на момент старта инвентаризации.
  final double expectedQty;

  /// Фактически посчитанное количество; null — ещё не введено.
  final double? countedQty;

  /// Остаток по системе в момент, когда позицию посчитали. Касса во время
  /// инвентаризации продолжает продавать: всё, что списалось после
  /// подсчёта, учитывается при завершении ([inventoryCountFinalQty]), и
  /// заведению не нужно закрываться на пересчёт.
  final double? systemAtCount;

  InventoryCountEntry({
    required this.itemId,
    required this.name,
    this.category = '',
    required this.unit,
    required this.expectedQty,
    this.countedQty,
    this.systemAtCount,
  });

  bool get isCounted => countedQty != null;

  /// С чем сравнивать подсчёт: система в момент подсчёта (или на старте).
  double get systemQty => systemAtCount ?? expectedQty;

  /// Недостача (−) или излишек (+): посчитано против системы в ту же минуту.
  double? get diff => countedQty == null ? null : countedQty! - systemQty;

  factory InventoryCountEntry.fromMap(Map<String, dynamic> data) => InventoryCountEntry(
        itemId: data['itemId'] ?? '',
        name: data['name'] ?? '',
        category: data['category'] ?? '',
        unit: InventoryUnitX.fromName(data['unit'] as String?),
        expectedQty: (data['expectedQty'] as num?)?.toDouble() ?? 0,
        countedQty: (data['countedQty'] as num?)?.toDouble(),
        systemAtCount: (data['systemAtCount'] as num?)?.toDouble(),
      );

  Map<String, dynamic> toMap() => {
        'itemId': itemId,
        'name': name,
        'category': category,
        'unit': unit.name,
        'expectedQty': expectedQty,
        'countedQty': countedQty,
        if (systemAtCount != null) 'systemAtCount': systemAtCount,
      };

  InventoryCountEntry copyWith({double? countedQty, double? systemAtCount, bool clear = false}) =>
      InventoryCountEntry(
        itemId: itemId,
        name: name,
        category: category,
        unit: unit,
        expectedQty: expectedQty,
        countedQty: clear ? null : (countedQty ?? this.countedQty),
        systemAtCount: clear ? null : (systemAtCount ?? this.systemAtCount),
      );
}

/// Остаток после инвентаризации без остановки продаж: посчитанное плюс всё,
/// что изменилось по системе после подсчёта (продажи, приходы).
/// Пример: посчитали 10 л при системных 12, потом продали 1 л (система 11)
/// — итог 9 л, недостача 2 л.
double inventoryCountFinalQty({required double counted, double? systemAtCount, required double currentQty}) =>
    systemAtCount == null ? counted : counted + (currentQty - systemAtCount);

/// Сессия инвентаризации (пересчёта остатков). В один момент времени
/// активна максимум одна — как и со сменой кассы, это отражает реальный
/// процесс: пересчёт склада делают за один проход, а не параллельно
/// несколькими людьми по разным спискам.
class InventoryCount {
  final String id;

  /// in_progress — идёт пересчёт, completed — завершена и остатки
  /// применены, cancelled — отменена без применения.
  final String status;
  final DateTime startedAt;
  final String _startedBy;
  String get startedBy => Pd.whoName(_startedBy);
  final DateTime? closedAt;
  final String _closedBy;
  String get closedBy => Pd.whoName(_closedBy);
  final List<InventoryCountEntry> entries;

  InventoryCount({
    required this.id,
    required this.status,
    required this.startedAt,
    required String startedBy,
    this.closedAt,
    String closedBy = '',
    this.entries = const [],
  }) : _startedBy = startedBy, _closedBy = closedBy;

  int get totalCount => entries.length;
  int get countedCount => entries.where((e) => e.isCounted).length;
  int get discrepancyCount =>
      entries.where((e) => e.isCounted && (e.diff ?? 0).abs() > 0.0001).length;

  factory InventoryCount.fromDoc(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>? ?? {};
    return InventoryCount(
      id: doc.id,
      status: data['status'] ?? 'in_progress',
      startedAt: (data['startedAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
      startedBy: data['startedBy'] ?? '',
      closedAt: (data['closedAt'] as Timestamp?)?.toDate(),
      closedBy: data['closedBy'] ?? '',
      entries: ((data['entries'] ?? []) as List)
          .map((e) => InventoryCountEntry.fromMap(Map<String, dynamic>.from(e as Map)))
          .toList(),
    );
  }

  Map<String, dynamic> toMap() => {
        'status': status,
        'startedAt': Timestamp.fromDate(startedAt),
        'startedBy': Pd.who(_startedBy),
        'closedAt': closedAt != null ? Timestamp.fromDate(closedAt!) : null,
        'closedBy': Pd.who(_closedBy),
        'entries': entries.map((e) => e.toMap()).toList(),
      };
}