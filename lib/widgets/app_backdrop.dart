import 'package:flutter/material.dart';

import '../theme/app_colors.dart';
import 'soft_shadow.dart';

/// Фон главных экранов: мягкий тёплый отсвет сверху, как свет лампы над
/// столом. Экран внутри — с прозрачным фоном.
class AppBackdrop extends StatelessWidget {
  const AppBackdrop({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(painter: _Glow(AppColors.palette.glow, AppColors.background), child: child);
}

/// Свет рисуем в маленьких координатах и растягиваем: видеочипы, которые
/// считают короткими числами, на 256-й точке от центра обрывали большой
/// круглый градиент ровным краем.
class _Glow extends CustomPainter {
  const _Glow(this.glow, this.background);
  final Color glow, background;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    canvas.drawRect(Offset.zero & size, Paint()..color = background);
    final r = size.shortestSide * 1.05, k = r / 50;
    canvas
      ..save()
      ..clipRect(Offset.zero & size)
      ..translate(size.width / 2, size.height * .19)
      ..scale(k);
    final circle = Rect.fromCircle(center: Offset.zero, radius: 50);
    canvas
      ..drawRect(circle, Paint()..shader = RadialGradient(colors: [glow, background]).createShader(circle))
      ..restore();
  }

  @override
  bool shouldRepaint(_Glow old) => old.glow != glow || old.background != background;
}

/// Приподнятая панель: лёгкий перелив сверху вниз, тонкий блик по краю и
/// тень. Нижняя карточка стола, итог счёта, оплата.
class RaisedPanel extends StatelessWidget {
  const RaisedPanel({super.key, required this.child, this.radius = 30, this.padding = const EdgeInsets.all(18), this.margin});
  final Widget child;
  final double radius;
  final EdgeInsetsGeometry padding;
  final EdgeInsetsGeometry? margin;

  static BoxDecoration decoration(double radius) => SoftBoxDecoration(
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
