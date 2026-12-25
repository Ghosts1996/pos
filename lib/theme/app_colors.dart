import 'package:flutter/material.dart';

/// Строгие токены дизайн-системы «Графит и латунь».
///
/// Тёплый графит вместо холодного синего: касса работает вечером в
/// приглушённом свете зала, и холодный экран там «светит» на весь стол.
/// Латунь — действие, деньги и занятые столы. Цвета подобраны по контрасту
/// WCAG: текст на поверхностях ≥ 7:1, приглушённый ≥ 4.5:1.
///
/// Это единственное место, где должны жить hex-значения цветов.
/// Экраны и виджеты обращаются только к AppColors — палитра меняется
/// одним переключателем: тёмная «Графит и латунь» или светлая «Слоновая
/// кость и шоколад» (см. [AppPalette], тема выбирается в ThemeController).
/// Та же палитра — по умолчанию у приложения гостя (BrandingConfig),
/// в веб-версии гостя (saas/guest-web) и в кабинете владельца.
/// Плитка стола в одном состоянии: заливка и рамка.
class TableTone {
  final Color fill, edge;
  const TableTone(this.fill, this.edge);
}

/// Набор цветов одной темы. Названия и смысл — как у [AppColors].
class AppPalette {
  final Brightness brightness;
  final Color background, surface, surfaceElevated, border;
  final Color primary, primaryPressed, brass, selection, selectionStrong;
  final Color textPrimary, textMuted;
  final Color warning, danger, success, disabled, disabledText;
  final Color tableFree, tableReserved, tableOccupied;

  /// Цветные мелочи: ссылки, значки-акценты, рамка поля в фокусе, черта под
  /// вкладкой. В тёмной теме — та же медь, что и кнопки; в светлой кнопки
  /// графитовые, а мелочи — бронзовые.
  final Color accent;

  /// Выбранный чип (фильтр зала, период отчёта, зона) и надпись на нём.
  final Color chipSelected, onChipSelected;

  /// Медь — второй тёплый цвет рядом с латунью, когда их надо различить:
  /// долг и депозит, слои на схеме забивки.
  final Color copper;

  /// Рамка поля ввода — чуть заметнее рамки карточки.
  final Color fieldEdge;

  /// Включённый переключатель, галочка, кружок выбора.
  final Color controlOn;

  /// Надпись на основной кнопке и бегунок включённого переключателя: на
  /// латуни (тёмная тема) — тёмные, на шоколаде — светлые.
  final Color onPrimary, onControl;

  /// Отсвет вверху экрана (см. AppBackdrop) и заливка второстепенной кнопки.
  final Color glow, secondary;

  /// Всплывающее сообщение внизу экрана и текст на нём.
  final Color snack, onSnack;

  /// Тонкая черта внутри карточки — легче рамки самой карточки.
  final Color divider;

  /// Окна и выпадающие меню.
  final Color dialog;

  /// Пол на схеме зала.
  final Color hallFloor;

  /// Плитки столов по состояниям. null (тёмная тема) — плитка цвета
  /// поверхности с отсветом состояния (см. TableStateColors). В светлой теме
  /// тона подобраны вручную: прозрачный цвет поверх белого давал грязные,
  /// почти одинаковые плитки, и свободный стол терялся на фоне зала.
  final TableTone? toneFree, toneReserved, toneOccupied, toneEnding, toneOverdue;

  const AppPalette({
    required this.brightness,
    required this.background,
    required this.surface,
    required this.surfaceElevated,
    required this.border,
    required this.primary,
    required this.primaryPressed,
    required this.brass,
    required this.selection,
    required this.selectionStrong,
    required this.textPrimary,
    required this.textMuted,
    required this.warning,
    required this.danger,
    required this.success,
    required this.disabled,
    required this.disabledText,
    required this.tableFree,
    required this.tableReserved,
    required this.tableOccupied,
    required this.accent,
    required this.copper,
    required this.fieldEdge,
    required this.chipSelected,
    required this.onChipSelected,
    required this.controlOn,
    required this.onPrimary,
    required this.onControl,
    required this.glow,
    required this.secondary,
    required this.snack,
    required this.onSnack,
    required this.divider,
    required this.dialog,
    required this.hallFloor,
    this.toneFree,
    this.toneReserved,
    this.toneOccupied,
    this.toneEnding,
    this.toneOverdue,
  });

  /// «Графит и латунь» — для вечернего зала с приглушённым светом
  /// (25.12.2026, макет владельца). Тёплый графит и шоколад, действие —
  /// латунь с тёмной надписью, выбранное — слоновая кость.
  static const dark = AppPalette(
    brightness: Brightness.dark,
    background: Color(0xFF17110D),
    surface: Color(0xFF2A211A),
    surfaceElevated: Color(0xFF33291F),
    border: Color(0xFF44382C),
    primary: Color(0xFFDDB672),
    primaryPressed: Color(0xFFBE9450),
    onPrimary: Color(0xFF20160C),
    brass: Color(0xFFE2BD7C),
    selection: Color(0xFF3A2D1F),
    selectionStrong: Color(0xFF4E3C28),
    textPrimary: Color(0xFFF6EEE1),
    textMuted: Color(0xFFBDAE9B),
    warning: Color(0xFFF2A24E),
    danger: Color(0xFFEC6A4C),
    success: Color(0xFF7CC096),
    disabled: Color(0xFF352B23),
    disabledText: Color(0xFF8B7D6D),
    // Занятый стол — латунью, свободный — спокойный шалфей: зал не
    // пестрит, внимание забирают «скоро конец» и вызов гостя.
    tableFree: Color(0xFF93C4A3),
    tableReserved: Color(0xFFBCADE0),
    tableOccupied: Color(0xFFE2BD7C),
    accent: Color(0xFFE2BD7C),
    copper: Color(0xFFDC8A55),
    fieldEdge: Color(0xFF54463A),
    chipSelected: Color(0xFFF6EDDD),
    onChipSelected: Color(0xFF20170F),
    controlOn: Color(0xFFDDB672),
    onControl: Color(0xFF20160C),
    snack: Color(0xFF3B2F25),
    onSnack: Color(0xFFF6EEE1),
    divider: Color(0xFF3B3026),
    dialog: Color(0xFF2F251D),
    hallFloor: Color(0xFF1E1813),
    glow: Color(0xFF30261E),
    secondary: Color(0xFF3D3227),
  );

  /// «Слоновая кость и шоколад» — для дневного света и светлых залов.
  ///
  /// Роли разведены, чтобы состояние зала читалось с одного взгляда:
  ///  * фон — слоновая кость, карточки — белые;
  ///  * действие — тёмный шоколад (кнопки, выбранный фильтр): цвет не занят
  ///    и не спорит с состояниями столов;
  ///  * деньги, занятый стол, бренд и ссылки — латунь, «готово» и
  ///    «свободно» — изумруд;
  ///  * красный, янтарь и сирень — только состояния.
  ///
  /// Контраст (WCAG): текст ≥ 14:1, приглушённый ≥ 6.5:1, цветные подписи
  /// ≥ 4.5:1 на любой поверхности, неактивный ≥ 3.4:1; рамка карточки видна
  /// и на ярком свету (≥ 1.5:1). Держит test/app_palette_test.dart.
  static const light = AppPalette(
    brightness: Brightness.light,
    background: Color(0xFFF1E9DC),
    surface: Color(0xFFFFFFFF),
    surfaceElevated: Color(0xFFFAF6EE),
    border: Color(0xFFDDD0BC),
    primary: Color(0xFF2A1F16),
    primaryPressed: Color(0xFF120C07),
    onPrimary: Color(0xFFFBF3E4),
    brass: Color(0xFF7E5A1E),
    selection: Color(0xFFF8EFDD),
    selectionStrong: Color(0xFFECDDC0),
    textPrimary: Color(0xFF231A12),
    textMuted: Color(0xFF594D40),
    warning: Color(0xFFA04E00),
    danger: Color(0xFFAC2F17),
    success: Color(0xFF1A6547),
    disabled: Color(0xFFE6DCCB),
    disabledText: Color(0xFF7D7162),
    tableFree: Color(0xFF1A6547),
    tableReserved: Color(0xFF6650A0),
    tableOccupied: Color(0xFF7E5A1E),
    accent: Color(0xFF7E5A1E),
    copper: Color(0xFF9A4B25),
    fieldEdge: Color(0xFFB9A88E),
    chipSelected: Color(0xFF2A1F16),
    onChipSelected: Color(0xFFFBF3E4),
    controlOn: Color(0xFF8A6426),
    onControl: Color(0xFFFFFFFF),
    snack: Color(0xFF2A1F16),
    onSnack: Color(0xFFFBF3E4),
    divider: Color(0xFFEBE2D3),
    dialog: Color(0xFFFFFDF9),
    hallFloor: Color(0xFFFBF6ED),
    glow: Color(0xFFFFFDF8),
    secondary: Color(0xFFE9DECD),
    toneFree: TableTone(Color(0xFFE5F1E9), Color(0xFF4E9675)),
    toneReserved: TableTone(Color(0xFFEDE9F8), Color(0xFF8671C2)),
    toneOccupied: TableTone(Color(0xFFF8ECD3), Color(0xFFA9783A)),
    toneEnding: TableTone(Color(0xFFFDE8D2), Color(0xFFC9630F)),
    toneOverdue: TableTone(Color(0xFFFBE1DA), Color(0xFFC03A1C)),
  );
}

class AppColors {
  AppColors._();

  /// Текущая палитра. Меняет её только ThemeController — и сразу
  /// перестраивает всё приложение.
  static AppPalette palette = AppPalette.dark;
  static AppPalette get _p => palette;

  /// Светлая тема включена — для мест, где цвет выбирается не из палитры
  /// (тени, полупрозрачные подложки поверх фото).
  static bool get isLight => _p.brightness == Brightness.light;

  // ---- Base surfaces ----------------------------------------------------

  /// Глобальный фон приложения (Scaffold).
  static Color get background => _p.background;

  /// Поверхности: карточки, панели, сетка блюд, плитки столов.
  static Color get surface => _p.surface;

  /// Чуть приподнятая поверхность (второй уровень) — шапки, подвал чека,
  /// модальные листы.
  static Color get surfaceElevated => _p.surfaceElevated;

  /// Разделители, тонкие бордеры карточек и полей ввода.
  static Color get border => _p.border;

  // ---- Accents ------------------------------------------------------------

  /// Основной акцент действия: "Оплатить", "Отправить на кухню", FAB.
  static Color get primary => _p.primary;

  /// Цветные мелочи: ссылки, значки-акценты, фокус поля, черта вкладки (в
  /// тёмной теме — та же медь, что [primary]). Заливка кнопки — [primary].
  static Color get accent => _p.accent;

  /// Медь — когда рядом с латунью нужен второй тёплый цвет (долг, слой).
  static Color get copper => _p.copper;

  /// Hover/pressed-состояние primary (на ~15% темнее для контраста нажатия).
  static Color get primaryPressed => _p.primaryPressed;

  /// Латунь — деньги и бонусы: итог чека в акценте, баланс гостя, уровни.
  static Color get brass => _p.brass;

  /// Состояние выбора/активности: выбранный стол, выделенная позиция чека.
  static Color get selection => _p.selection;

  /// Тональная кнопка и выбранный сегмент — заметнее [selection], чтобы
  /// выбранное состояние не путалось с невыбранным на фоне surface.
  static Color get selectionStrong => _p.selectionStrong;

  // ---- Text -----------------------------------------------------------

  /// Основной текст: названия блюд, суммы, итог чека. В тёмной теме —
  /// тёплая слоновая кость, а не чисто белый: меньше слепит в тёмном зале.
  static Color get textPrimary => _p.textPrimary;

  /// Второстепенный текст: модификаторы, вес, время, статус стола.
  static Color get textMuted => _p.textMuted;

  /// Надпись и значок на [primary]: кнопка, круглая «＋», выбранный пункт.
  static Color get onPrimary => _p.onPrimary;

  /// Второстепенная кнопка («Меню», «Отменить») — тёплая заливка без рамки.
  static Color get secondary => _p.secondary;

  /// Текст на цветных заливках (изумруд, красный, графит) — в обеих темах
  /// светлый. На [primary] — [onPrimary].
  static const Color onAccent = Color(0xFFFFF8F0);

  // ---- Semantic (не входят в строгий бриф, но нужны для POS-логики) -----

  /// Надпись на заливке цвета [c]: на светлой (латунь, шалфей) — тёмная, на
  /// тёмной — светлая.
  static Color on(Color c) => c.computeLuminance() > 0.24 ? const Color(0xFF20160C) : onAccent;

  /// Предупреждение — стол приближается к порогу времени (см. AppConstants).
  static Color get warning => _p.warning;

  /// Ошибка / отмена / "стоп-лист".
  static Color get danger => _p.danger;

  /// Успех — оплачено, чек закрыт. Приглушённый шалфей, не «светофор».
  static Color get success => _p.success;

  /// Цвет для disabled-состояния элементов управления.
  static Color get disabled => _p.disabled;
  static Color get disabledText => _p.disabledText;

  // ---- Мягкие подложки ------------------------------------------------

  /// Подложка под предупреждением, меткой или значком цвета [c].
  ///
  /// В тёмной теме — прозрачный отсвет силой [alpha], как и был. В светлой
  /// прозрачный цвет поверх фарфора давал грязный серо-бурый тон, поэтому
  /// там — готовый чистый: янтарь, розовый, мята, шампань (те же, что у
  /// столов в зале), и надпись этого же цвета на нём читается.
  static Color wash(Color c, double alpha) =>
      isLight ? (_cleanTint(c) ?? Color.alphaBlend(c.withValues(alpha: alpha), surface)) : c.withValues(alpha: alpha);

  /// То же, но непрозрачно и в тёмной теме — для карточек, под которыми
  /// может оказаться что угодно.
  static Color tint(Color c, double alpha) =>
      (isLight ? _cleanTint(c) : null) ?? Color.alphaBlend(c.withValues(alpha: alpha), surface);

  static Color? _cleanTint(Color c) {
    if (c == warning) return _p.toneEnding?.fill;
    if (c == danger) return _p.toneOverdue?.fill;
    if (c == success || c == _p.tableFree) return _p.toneFree?.fill;
    if (c == _p.tableOccupied) return _p.toneOccupied?.fill;
    if (c == _p.tableReserved) return _p.toneReserved?.fill;
    if (c == brass || c == accent) return selection;
    // Нейтральные метки — тёплые, а не серые.
    if (c == textMuted) return secondary;
    return null;
  }
}
