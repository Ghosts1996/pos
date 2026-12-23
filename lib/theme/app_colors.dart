import 'package:flutter/material.dart';

/// Строгие токены дизайн-системы «Графит и медь».
///
/// Тёплый графит вместо холодного синего: касса работает вечером в
/// приглушённом свете зала, и холодный экран там «светит» на весь стол.
/// Медь — единственный акцент действия, латунь — деньги и бонусы. Цвета
/// подобраны по контрасту WCAG: текст на поверхностях ≥ 6:1, приглушённый
/// ≥ 4.5:1, текст на медной кнопке ≈ 4:1 (крупный полужирный).
///
/// Это единственное место, где должны жить hex-значения цветов.
/// Экраны и виджеты обращаются только к AppColors — палитра меняется
/// одним переключателем: тёмная «Графит и медь» или светлая «Фарфор и
/// графит» (см. [AppPalette], тема выбирается в ThemeController).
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

  /// «Графит и медь» — для вечернего зала с приглушённым светом.
  static const dark = AppPalette(
    brightness: Brightness.dark,
    background: Color(0xFF15120F),
    surface: Color(0xFF1E1A16),
    surfaceElevated: Color(0xFF26211C),
    border: Color(0xFF36302A),
    primary: Color(0xFFB35C30),
    primaryPressed: Color(0xFF974B26),
    brass: Color(0xFFCFA567),
    selection: Color(0xFF36251A),
    selectionStrong: Color(0xFF4B2E1E),
    textPrimary: Color(0xFFF2EADF),
    textMuted: Color(0xFFA39A8E),
    warning: Color(0xFFD9A84E),
    danger: Color(0xFFD4553F),
    success: Color(0xFF4E9A6A),
    disabled: Color(0xFF2E2924),
    disabledText: Color(0xFF6E665C),
    // Приглушённые тона одной светлоты: шалфей, сирень, васильковый —
    // «занят» остаётся синим, как привыкли сотрудники.
    tableFree: Color(0xFF7FB894),
    tableReserved: Color(0xFFAA9BCB),
    tableOccupied: Color(0xFF7FA2D1),
    accent: Color(0xFFB35C30),
    copper: Color(0xFFB35C30),
    fieldEdge: Color(0xFF36302A),
    chipSelected: Color(0xFF4B2E1E),
    onChipSelected: Color(0xFFF2EADF),
    controlOn: Color(0xFFB35C30),
    snack: Color(0xFF26211C),
    onSnack: Color(0xFFF2EADF),
    divider: Color(0xFF36302A),
    dialog: Color(0xFF26211C),
    hallFloor: Color(0xFF1E1A16),
  );

  /// «Фарфор и графит» — для дневного света и светлых залов (24.12.2026).
  ///
  /// Роли разведены, чтобы состояние зала читалось с одного взгляда:
  ///  * фон — тёплый фарфор, карточки — чистый белый с тонкой рамкой;
  ///  * действие — графит (кнопки, выбранный фильтр): цвет не занят и не
  ///    спорит с состояниями столов;
  ///  * деньги, «готово», «свободно» — изумруд, бренд и ссылки — бронза;
  ///  * красный, янтарь, синий и сирень — только состояния.
  ///
  /// Контраст (WCAG): текст ≥ 14:1, приглушённый ≥ 6.5:1, цветные подписи
  /// ≥ 4.5:1 на любой поверхности, неактивный ≥ 3.4:1; рамка карточки видна
  /// и на ярком свету (≥ 1.5:1). Держит test/app_palette_test.dart.
  static const light = AppPalette(
    brightness: Brightness.light,
    background: Color(0xFFEFEBE4),
    surface: Color(0xFFFFFFFF),
    surfaceElevated: Color(0xFFF8F5F0),
    border: Color(0xFFD8D0C4),
    primary: Color(0xFF282420),
    primaryPressed: Color(0xFF0E0C0A),
    brass: Color(0xFF80602A),
    selection: Color(0xFFF6EFE1),
    selectionStrong: Color(0xFFEADFCA),
    textPrimary: Color(0xFF1E1B18),
    textMuted: Color(0xFF574F47),
    warning: Color(0xFFA05000),
    danger: Color(0xFFA8321F),
    success: Color(0xFF1A6547),
    disabled: Color(0xFFE4DED4),
    disabledText: Color(0xFF7F766B),
    tableFree: Color(0xFF1A6547),
    tableReserved: Color(0xFF6650A0),
    tableOccupied: Color(0xFF2B5C9F),
    accent: Color(0xFF80571F),
    copper: Color(0xFF9A4B25),
    fieldEdge: Color(0xFFB3A898),
    chipSelected: Color(0xFF282420),
    onChipSelected: Color(0xFFFFF8F0),
    controlOn: Color(0xFF1A6547),
    snack: Color(0xFF282420),
    onSnack: Color(0xFFFFF8F0),
    divider: Color(0xFFE8E2D8),
    dialog: Color(0xFFFFFFFF),
    hallFloor: Color(0xFFFBFAF7),
    toneFree: TableTone(Color(0xFFE3F2EA), Color(0xFF4E9675)),
    toneReserved: TableTone(Color(0xFFEDE9F8), Color(0xFF8671C2)),
    toneOccupied: TableTone(Color(0xFFE1EAF8), Color(0xFF4D7DBE)),
    toneEnding: TableTone(Color(0xFFFDEED0), Color(0xFFC27A10)),
    toneOverdue: TableTone(Color(0xFFFBE3DD), Color(0xFFBF3F2A)),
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

  /// Текст на кнопке и других насыщенных заливках (графит, медь, изумруд,
  /// красный) — в обеих темах светлый.
  static const Color onAccent = Color(0xFFFFF8F0);

  // ---- Semantic (не входят в строгий бриф, но нужны для POS-логики) -----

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
    return null;
  }
}
