import 'package:flutter/material.dart';

import '../theme/app_colors.dart';

/// Фон главных экранов: мягкий тёплый отсвет сверху, как свет лампы над
/// столом. Экран внутри — с прозрачным фоном.
class AppBackdrop extends StatelessWidget {
  const AppBackdrop({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          color: AppColors.background,
          gradient: RadialGradient(
            center: const Alignment(0, -0.62),
            radius: 1.05,
            colors: [AppColors.palette.glow, AppColors.background],
          ),
        ),
        child: child,
      );
}

/// Приподнятая панель: лёгкий перелив сверху вниз, тонкий блик по краю и
/// тень. Нижняя карточка стола, итог счёта, оплата.
class RaisedPanel extends StatelessWidget {
  const RaisedPanel({super.key, required this.child, this.radius = 30, this.padding = const EdgeInsets.all(18), this.margin});
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;

  static BoxDecoration decoration(double radius) => BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: AppColors.isLight
              ? const [Color(0xFFFFFFFF), Color(0xFFFCFAF6)]
              : const [Color(0xFF33271C), Color(0xFF1D150F)],
        ),
        border: Border.all(color: AppColors.isLight ? const Color(0x1A5A4226) : const Color(0x24FFECCE)),
        boxShadow: [
          BoxShadow(
            color: AppColors.isLight ? const Color(0x245E4628) : const Color(0x6B0A0502),
            blurRadius: 26,
            offset: const Offset(0, 10),
          ),
        ],
      );

  @override
  Widget build(BuildContext context) => Container(
        margin: margin,
        padding: padding,
        decoration: decoration(radius),
        child: Material(type: MaterialType.transparency, child: child),
      );
}

/// Круглая кнопка шапки со счётчиком.
class RoundAction extends StatelessWidget {
  const RoundAction({super.key, required this.icon, required this.tip, required this.onTap, this.count = 0});
  final IconData icon;
  final String tip;
  final VoidCallback? onTap;
  final int count;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: tip,
        onPressed: onTap,
        padding: const EdgeInsets.all(3),
        icon: Badge(
          isLabelVisible: count > 0,
          label: Text('$count'),
          backgroundColor: AppColors.danger,
          textColor: AppColors.on(AppColors.danger),
          child: Container(
            width: 42,
            height: 42,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: AppColors.secondary, shape: BoxShape.circle),
            child: Icon(icon, size: 21, color: AppColors.textPrimary),
          ),
        ),
      );
}
