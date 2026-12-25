import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'app_colors.dart';
import 'boxed_input_border.dart';

/// Шрифты (assets/fonts, OFL): Onest — интерфейс и суммы,
/// Cormorant Garamond — крупные заголовки (экран входа, PIN, названия
/// разделов). Суммы и номера столов — только гротеском: у антиквы «1»
/// похожа на римскую «I», а кассир читает цифры на бегу.
class AppFonts {
  AppFonts._();
  static const String sans = 'Onest';
  static const String serif = 'CormorantGaramond';

  /// Крупный заголовок антиквой.
  static TextStyle display(double size, {Color? color, FontStyle? style}) => TextStyle(
        fontFamily: serif,
        fontSize: size,
        fontWeight: FontWeight.w600,
        fontStyle: style,
        height: 1.08,
        letterSpacing: -0.2,
        color: color ?? AppColors.textPrimary,
        fontFeatures: const [FontFeature.liningFigures()],
      );

  /// Подпись капителью над блоком («ИТОГО», «ЗАЛ»).
  static TextStyle get overline => TextStyle(
    fontFamily: sans,
    fontSize: 11,
    fontWeight: FontWeight.w600,
    letterSpacing: 1.8,
    color: AppColors.textMuted,
  );

  /// Цифры одной ширины — суммы в чеке не «пляшут» при пересчёте.
  static const List<FontFeature> tabular = [FontFeature.tabularFigures()];
}

/// Радиусы скруглений — единая шкала на всё приложение.
class AppRadius {
  AppRadius._();
  static const double sm = 12;
  static const double md = 18; // карточки, поля ввода
  static const double lg = 26; // панель чека, листы
  static const double pill = 999;
}

/// Тени — почти без них: глубину дают тон поверхности и тонкая линия.
class AppShadows {
  AppShadows._();

  // В светлой теме тени мягче и тёплые: чёрная тень на фарфоре «грязнит».
  static List<BoxShadow> get primaryButton => [
        BoxShadow(
          color: AppColors.isLight ? const Color(0x2B282420) : const Color(0x40000000),
          blurRadius: 10,
          offset: const Offset(0, 3),
        ),
      ];

  static List<BoxShadow> get card => [
        BoxShadow(
          color: AppColors.isLight ? const Color(0x17282420) : const Color(0x66000000),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ];
}

/// Отступы и высоты тач-таргетов — эргономика для 12-часовой смены.
class AppSpacing {
  AppSpacing._();
  static const double screenPadding = 20;
  static const double gridGap = 14;

  /// Минимальная высота любого интерактивного элемента (кнопка, плитка).
  static const double minTouchTarget = 56;
  static const double primaryButtonHeight = 64;
}

class AppTheme {
  AppTheme._();

  /// Шампань — золото на графите (галочка выбранного чипа, кнопка в
  /// сообщении внизу экрана) в светлой теме.
  static const Color _champagne = Color(0xFFE6C88F);

  /// Блик на кнопке: латунь и шоколад выглядят объёмными, цвет самой
  /// кнопки (красная «Удалить», зелёная «Готово») остаётся своим.
  static Widget _sheen(BuildContext context, Set<WidgetState> states, Widget? child) => states.contains(WidgetState.disabled)
      ? child ?? const SizedBox.shrink()
      : DecoratedBox(
          decoration: const ShapeDecoration(
            shape: StadiumBorder(),
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x3DFFFFFF), Color(0x00FFFFFF), Color(0x1A000000)],
              stops: [0, 0.55, 1],
            ),
          ),
          child: child,
        );

  /// Тема по текущей палитре (AppColors.palette): тёмная или светлая.
  static ThemeData get current {
    final light = AppColors.isLight;
    final base = ThemeData(
      useMaterial3: true,
      brightness: AppColors.palette.brightness,
      scaffoldBackgroundColor: AppColors.background,
      colorScheme: ColorScheme.dark(
        surface: AppColors.surface,
        primary: AppColors.primary,
        // Без этого ColorScheme.dark берёт контейнером саму медь, и
        // карточки/шапки на primaryContainer заливались оранжевым.
        primaryContainer: AppColors.selectionStrong,
        onPrimaryContainer: AppColors.textPrimary,
        tertiaryContainer: AppColors.surfaceElevated,
        onTertiaryContainer: AppColors.brass,
        secondary: AppColors.selection,
        // Без этих трёх ColorScheme.dark подставляет чёрный текст на
        // «вторичном» фоне: выбранный ChoiceChip (вкладки X-отчёта, фильтры)
        // и FilledButton.tonal («Подтвердить» в бронях) выглядели тусклыми,
        // будто недоступными.
        onSecondary: AppColors.textPrimary,
        secondaryContainer: AppColors.selectionStrong,
        onSecondaryContainer: AppColors.textPrimary,
        error: AppColors.danger,
        onSurface: AppColors.textPrimary,
        onPrimary: AppColors.onPrimary,
        tertiary: AppColors.brass,
        outline: AppColors.border,
        outlineVariant: AppColors.border,
        surfaceContainerHighest: AppColors.surfaceElevated,
        // Календарь и часы (выбор даты и времени) рисуются на этом тоне.
        surfaceContainerHigh: light ? AppColors.palette.dialog : AppColors.surfaceElevated,
        surfaceContainer: AppColors.surface,
        surfaceContainerLow: AppColors.surface,
        surfaceContainerLowest: AppColors.background,
        onSurfaceVariant: AppColors.textMuted,
        onError: AppColors.on(AppColors.danger),
        inverseSurface: AppColors.textPrimary,
        onInverseSurface: AppColors.background,
        // Без него кнопка в сообщении внизу экрана бралась из тёмной схемы.
        inversePrimary: light ? _champagne : AppColors.brass,
        shadow: Colors.black,
      ).copyWith(brightness: AppColors.palette.brightness),
      fontFamily: AppFonts.sans,
    );

    return base.copyWith(
      textTheme: base.textTheme.apply(
        bodyColor: AppColors.textPrimary,
        displayColor: AppColors.textPrimary,
      ).copyWith(
        // Крупные заголовки — антиквой (экран входа, PIN, пустые состояния).
        displayLarge: AppFonts.display(52),
        displayMedium: AppFonts.display(44),
        displaySmall: AppFonts.display(36),
        headlineLarge: AppFonts.display(32),
        headlineMedium: AppFonts.display(28),
        // Суммы в чеке, цена блюда — крупно, гротеском, цифры одной ширины.
        headlineSmall: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textPrimary,
          fontWeight: FontWeight.w700,
          fontSize: 22,
          letterSpacing: -0.3,
          fontFeatures: AppFonts.tabular,
        ),
        titleLarge: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textPrimary,
          fontWeight: FontWeight.w600,
          fontSize: 20,
          letterSpacing: -0.2,
        ),
        titleMedium: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textPrimary,
          fontWeight: FontWeight.w600,
          fontSize: 16,
        ),
        bodyMedium: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textPrimary,
          fontSize: 14,
        ),
        // Модификаторы, вес, таймстемпы.
        bodySmall: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textMuted,
          fontSize: 12,
        ),
        labelLarge: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textMuted,
          fontSize: 13,
          fontWeight: FontWeight.w500,
        ),
      ),

      appBarTheme: AppBarTheme(
        backgroundColor: AppColors.background,
        surfaceTintColor: Colors.transparent,
        foregroundColor: AppColors.textPrimary,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        // Значки строки состояния — тёмные на светлой шапке, светлые на тёмной.
        systemOverlayStyle: light ? SystemUiOverlayStyle.dark : SystemUiOverlayStyle.light,
        titleTextStyle: TextStyle(
          fontFamily: AppFonts.sans,
          color: AppColors.textPrimary,
          fontSize: 19,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.2,
        ),
      ),

      // «Назад» — круглая кнопка, как все кнопки шапки.
      actionIconTheme: ActionIconThemeData(
        backButtonIconBuilder: (_) => const _RoundIcon(Icons.arrow_back_ios_new_rounded, size: 18),
        closeButtonIconBuilder: (_) => const _RoundIcon(Icons.close_rounded, size: 21),
        drawerButtonIconBuilder: (_) => const _RoundIcon(Icons.menu_rounded, size: 22),
      ),

      cardTheme: CardThemeData(
        color: AppColors.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: AppColors.border.withValues(alpha: light ? 1 : 0.55)),
        ),
      ),

      dividerTheme: DividerThemeData(
        color: AppColors.palette.divider,
        thickness: 1,
        space: 1,
      ),

      // Primary action: "Оплатить", "Отправить на кухню".
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.primary,
          disabledBackgroundColor: AppColors.disabled,
          disabledForegroundColor: AppColors.disabledText,
          foregroundColor: AppColors.onPrimary,
          minimumSize: const Size.fromHeight(AppSpacing.primaryButtonHeight),
          shape: const StadiumBorder(),
          textStyle: const TextStyle(
            fontFamily: AppFonts.sans,
            fontSize: 17,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.1,
          ),
          elevation: 0,
        ).copyWith(
          backgroundBuilder: _sheen,
          // Явное pressed-состояние — на 12–15% темнее primary,
          // чтобы палец получал моментальный визуальный отклик.
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.pressed)) {
              return AppColors.primaryPressed.withValues(alpha: 0.6);
            }
            if (states.contains(WidgetState.hovered)) {
              return (light ? Colors.black : Colors.white).withValues(alpha: 0.04);
            }
            return null;
          }),
        ),
      ),

      // Вторичные / отмена действий поверх surface.
      //
      // Минимальная ширина — обычная (64), а не бесконечная, как было
      // (Size.fromHeight): кнопка с бесконечной минимальной шириной внутри
      // Row не может разложиться и в релизной сборке просто не рисуется
      // (так пропадали кнопки быстрых сумм на экране оплаты), в Wrap
      // занимает целую строку, а в диалоге растягивается во всю ширину.
      // Где вторичная кнопка должна быть во всю ширину, её растягивает
      // родитель (Column со stretch или SizedBox(width: double.infinity)).
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: AppColors.textPrimary,
          backgroundColor: AppColors.secondary,
          disabledBackgroundColor: AppColors.disabled,
          disabledForegroundColor: AppColors.disabledText,
          side: BorderSide.none,
          minimumSize: const Size(64, 50),
          shape: const StadiumBorder(),
          textStyle: const TextStyle(fontFamily: AppFonts.sans, fontSize: 15.5, fontWeight: FontWeight.w600),
        ),
      ),

      // FilledButton — то же основное действие, что ElevatedButton, но
      // обычной высоты (диалоги, формы).
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          backgroundColor: AppColors.primary,
          foregroundColor: AppColors.onPrimary,
          disabledBackgroundColor: AppColors.disabled,
          disabledForegroundColor: AppColors.disabledText,
          minimumSize: const Size(64, 50),
          shape: const StadiumBorder(),
          textStyle: const TextStyle(fontFamily: AppFonts.sans, fontSize: 15.5, fontWeight: FontWeight.w700, letterSpacing: -0.1),
        ).copyWith(backgroundBuilder: _sheen),
      ),

      // Та же причина, что у outlinedButtonTheme: «Отмена» в диалогах
      // растягивалась во всю ширину и выталкивала основную кнопку вниз.
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: AppColors.textMuted,
          minimumSize: const Size(64, AppSpacing.minTouchTarget),
          shape: const StadiumBorder(),
        ),
      ),

      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: AppColors.surface,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        hintStyle: TextStyle(color: AppColors.textMuted),
        border: BoxedInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: AppColors.palette.fieldEdge),
        ),
        enabledBorder: BoxedInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: AppColors.palette.fieldEdge),
        ),
        focusedBorder: BoxedInputBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          borderSide: BorderSide(color: AppColors.accent, width: 1.6),
        ),
        // Подпись поля в фокусе и значки — бронзой, а не чёрным графитом.
        floatingLabelStyle: WidgetStateTextStyle.resolveWith((s) => TextStyle(
            color: s.contains(WidgetState.error)
                ? AppColors.danger
                : s.contains(WidgetState.focused)
                    ? AppColors.accent
                    : AppColors.textMuted)),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: AppColors.accent,
        selectionHandleColor: AppColors.accent,
        selectionColor: AppColors.accent.withValues(alpha: light ? 0.28 : 0.4),
      ),

      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: AppColors.primary,
        foregroundColor: AppColors.onPrimary,
        elevation: 0,
        focusElevation: 0,
        hoverElevation: 0,
        highlightElevation: 0,
        shape: const StadiumBorder(),
        extendedTextStyle: const TextStyle(fontFamily: AppFonts.sans, fontSize: 15.5, fontWeight: FontWeight.w700, letterSpacing: -0.1),
      ),

      chipTheme: ChipThemeData(
        showCheckmark: false,
        backgroundColor: AppColors.surface,
        selectedColor: AppColors.palette.chipSelected,
        // Выбранный чип в светлой теме — графитовый: рамка в цвет заливки.
        side: WidgetStateBorderSide.resolveWith((s) => BorderSide(
            color: s.contains(WidgetState.selected)
                ? AppColors.palette.chipSelected
                : AppColors.border.withValues(alpha: light ? 1 : 0.55))),
        labelStyle: TextStyle(
          fontFamily: AppFonts.sans,
          color: WidgetStateColor.resolveWith((s) => s.contains(WidgetState.disabled)
              ? AppColors.disabledText
              : s.contains(WidgetState.selected)
                  ? AppColors.palette.onChipSelected
                  : AppColors.textPrimary),
          fontSize: 14,
          fontWeight: FontWeight.w600,
        ),
        checkmarkColor: light ? _champagne : AppColors.palette.onChipSelected,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.pill)),
      ),

      tabBarTheme: TabBarThemeData(
        labelColor: AppColors.textPrimary,
        unselectedLabelColor: AppColors.textMuted,
        indicatorColor: AppColors.accent,
        dividerColor: AppColors.border,
        indicatorSize: TabBarIndicatorSize.label,
        labelStyle: const TextStyle(fontFamily: AppFonts.sans, fontWeight: FontWeight.w600, fontSize: 14),
        unselectedLabelStyle: const TextStyle(fontFamily: AppFonts.sans, fontWeight: FontWeight.w500, fontSize: 14),
      ),

      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? AppColors.palette.onControl : AppColors.textMuted),
        trackColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? AppColors.palette.controlOn : AppColors.surfaceElevated),
        trackOutlineColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? AppColors.palette.controlOn : (light ? AppColors.disabledText : AppColors.border)),
      ),

      checkboxTheme: CheckboxThemeData(
        fillColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? AppColors.palette.controlOn : Colors.transparent),
        checkColor: WidgetStatePropertyAll(AppColors.palette.onControl),
        side: BorderSide(color: AppColors.textMuted, width: 1.4),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      ),

      radioTheme: RadioThemeData(
        fillColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.selected) ? AppColors.palette.controlOn : AppColors.textMuted),
      ),

      sliderTheme: light
          ? SliderThemeData(
              activeTrackColor: AppColors.palette.controlOn,
              thumbColor: AppColors.palette.controlOn,
              inactiveTrackColor: AppColors.border,
            )
          : null,

      // Переключатель из двух-трёх частей: выбранная часть — как чип.
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          backgroundColor: WidgetStateProperty.resolveWith(
              (s) => s.contains(WidgetState.selected) ? AppColors.palette.chipSelected : (light ? AppColors.surface : null)),
          foregroundColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.disabled)
              ? AppColors.disabledText
              : s.contains(WidgetState.selected)
                  ? AppColors.palette.onChipSelected
                  : AppColors.textPrimary),
          iconColor: light
              ? WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? _champagne : null)
              : null,
          side: WidgetStatePropertyAll(BorderSide(color: AppColors.border)),
        ),
      ),

      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: AppColors.brass,
        linearTrackColor: AppColors.border,
        circularTrackColor: Colors.transparent,
      ),

      listTileTheme: ListTileThemeData(
        iconColor: AppColors.textMuted,
        // Общий цвет текста перекрашивал и подписи под названием — в светлой
        // теме строка читалась сплошным чёрным. Цвета — в стилях ниже.
        textColor: light ? null : AppColors.textPrimary,
        titleTextStyle: TextStyle(fontFamily: AppFonts.sans, fontSize: 15, fontWeight: FontWeight.w500, color: AppColors.textPrimary),
        subtitleTextStyle: TextStyle(fontFamily: AppFonts.sans, fontSize: 12.5, color: AppColors.textMuted),
      ),

      popupMenuTheme: PopupMenuThemeData(
        color: AppColors.palette.dialog,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
          side: BorderSide(color: AppColors.border),
        ),
      ),

      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: AppColors.surfaceElevated,
        surfaceTintColor: Colors.transparent,
        showDragHandle: false,
        shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(30))),
      ),

      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: AppColors.textPrimary,
          borderRadius: BorderRadius.circular(10),
        ),
        textStyle: TextStyle(fontFamily: AppFonts.sans, color: AppColors.background, fontSize: 12),
      ),

      // Сообщение внизу экрана. В светлой теме — графит с белым текстом:
      // белая плашка на белых карточках терялась.
      snackBarTheme: SnackBarThemeData(
        backgroundColor: AppColors.palette.snack,
        contentTextStyle: TextStyle(fontFamily: AppFonts.sans, color: AppColors.palette.onSnack, fontSize: 14),
        actionTextColor: light ? _champagne : AppColors.brass,
        closeIconColor: AppColors.palette.onSnack,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        behavior: SnackBarBehavior.floating,
      ),

      dialogTheme: DialogThemeData(
        backgroundColor: AppColors.palette.dialog,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: TextStyle(fontFamily: AppFonts.sans, fontSize: 20, fontWeight: FontWeight.w600, letterSpacing: -0.2, color: AppColors.textPrimary),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(28),
          side: BorderSide(color: AppColors.border.withValues(alpha: light ? 1 : 0.55)),
        ),
        // Поля по бокам 20 вместо 40: на узком телефоне (320–360 dp) окну
        // с формой не хватало ширины. Планшет не меняется — ширину диалога
        // там задаёт его содержимое.
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      ),

      navigationDrawerTheme: NavigationDrawerThemeData(
        backgroundColor: AppColors.background,
        indicatorColor: AppColors.selection,
      ),
      drawerTheme: DrawerThemeData(
        backgroundColor: AppColors.background,
        surfaceTintColor: Colors.transparent,
      ),

      iconTheme: IconThemeData(color: AppColors.textPrimary),

      splashFactory: InkRipple.splashFactory,
    );
  }
}

/// Круглая подложка под значком шапки.
class _RoundIcon extends StatelessWidget {
  const _RoundIcon(this.icon, {required this.size});
  final IconData icon;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: 42,
        height: 42,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: AppColors.secondary, shape: BoxShape.circle),
        child: Icon(icon, size: size, color: AppColors.textPrimary),
      );
}
