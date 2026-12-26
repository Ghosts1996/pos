import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../client/theme/kolibri_theme.dart' show TierMetal;
import '../models/client_models.dart';
import '../theme/app_theme.dart';

/// Гость — монетой своего уровня: бронза, серебро, золото, платина, алмаз.
/// Рифлёный гурт, кант и первая буква имени чеканом.
class GuestCoin extends StatelessWidget {
  const GuestCoin({super.key, required this.guest, this.size = 46});
  final ClientProfile guest;
  final double size;

  static TierMetal metalOf(ClientProfile g) {
    final n = ClientProfile.tiers.lastIndexWhere((t) => g.totalSpent >= t.from);
    return TierMetal.byRank[n.clamp(0, TierMetal.byRank.length - 1)];
  }

  @override
  Widget build(BuildContext context) {
    final m = metalOf(guest);
    final letter = guest.name.trim().isEmpty ? '' : guest.name.trim().characters.first.toUpperCase();
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _Coin(m),
        child: Center(
          child: letter.isEmpty
              ? Icon(Icons.person_rounded, size: size * .46, color: m.ink.withValues(alpha: .72))
              : MediaQuery.withNoTextScaling(
                  child: Text(letter,
                      style: AppFonts.display(size * .52, color: m.ink).copyWith(
                          fontWeight: FontWeight.w700,
                          height: 1,
                          shadows: [Shadow(color: m.light.withValues(alpha: .9), offset: const Offset(0, 1))])),
                ),
        ),
      ),
    );
  }
}

class _Coin extends CustomPainter {
  const _Coin(this.m);
  final TierMetal m;

  @override
  void paint(Canvas canvas, Size size) {
    final c = size.center(Offset.zero), r = size.width / 2, box = Rect.fromCircle(center: c, radius: r);
    canvas.drawCircle(c + Offset(0, r * .07), r * .97, Paint()..color = const Color(0x40000000)..maskFilter = MaskFilter.blur(BlurStyle.normal, r * .1));
    canvas.drawCircle(c, r * .97, Paint()..shader = LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [m.base, m.dark]).createShader(box));
    final tick = Paint()
      ..color = m.ink.withValues(alpha: .2)
      ..strokeWidth = r * .035;
    for (var i = 0; i < 48; i++) {
      final a = i * math.pi / 24, d = Offset(math.cos(a), math.sin(a));
      canvas.drawLine(c + d * r * .89, c + d * r * .96, tick);
    }
    canvas.drawCircle(c, r * .84, Paint()..color = m.ink.withValues(alpha: .24));
    canvas.drawCircle(
        c + Offset(0, r * .02),
        r * .81,
        Paint()
          ..shader = LinearGradient(begin: const Alignment(-.7, -1), end: const Alignment(.7, 1), colors: m.gradient, stops: const [0, .55, 1])
              .createShader(Rect.fromCircle(center: c, radius: r * .81)));
  }

  @override
  bool shouldRepaint(_Coin old) => old.m != m;
}
