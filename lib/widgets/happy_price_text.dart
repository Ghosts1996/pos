import 'package:flutter/material.dart';

import '../models/menu_models.dart';
import '../theme/app_colors.dart';
import '../utils/happy_price.dart';
import '../utils/money.dart';

/// Цена в меню: в «Счастливые часы» прежняя зачёркнута, рядом — новая.
/// Меняется сама, когда акция началась или кончилась.
class HappyPriceText extends StatelessWidget {
  final MenuItem item;
  final TextStyle style;
  final Color? accent;
  final String suffix;

  /// Действует ли акция здесь: гостю — только за столом.
  final bool on;

  /// Прежняя цена над новой — для узкой плитки.
  final bool stacked;
  const HappyPriceText(this.item, {super.key, required this.style, this.accent, this.suffix = '', this.on = true, this.stacked = false});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: HappyPrices.changes,
        builder: (context, _, __) {
          final now = on ? HappyPrices.priceOf(item) : item.price;
          if (now == item.price) return Text('${rub(item.price)}$suffix', style: style, maxLines: 1);
          final fresh = TextStyle(color: accent ?? AppColors.success, fontWeight: FontWeight.w700);
          if (stacked) {
            return Semantics(
              label: '${rub(now)} вместо ${rub(item.price)}',
              excludeSemantics: true,
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(rub(item.price), style: style.copyWith(fontSize: (style.fontSize ?? 14) - 1.5, decoration: TextDecoration.lineThrough, height: 1.1)),
                Text('${rub(now)}$suffix', style: style.merge(fresh).copyWith(fontSize: (style.fontSize ?? 14) + 1, height: 1.2)),
              ]),
            );
          }
          return Text.rich(
            TextSpan(children: [
              TextSpan(text: rub(item.price), style: const TextStyle(decoration: TextDecoration.lineThrough)),
              TextSpan(text: '  ${rub(now)}$suffix', style: fresh),
            ]),
            style: style,
            maxLines: 1,
            semanticsLabel: '${rub(now)} вместо ${rub(item.price)}',
          );
        },
      );
}

/// Полоска над меню кассы, пока идёт акция.
class HappyBanner extends StatelessWidget {
  const HappyBanner({super.key});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
        valueListenable: HappyPrices.changes,
        builder: (context, _, __) {
          final on = HappyPrices.active();
          if (on.isEmpty) return const SizedBox.shrink();
          return Container(
            key: const Key('happy-banner'),
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(color: AppColors.wash(AppColors.success, .12), borderRadius: BorderRadius.circular(16)),
            child: Row(children: [
              Icon(Icons.schedule, size: 18, color: AppColors.success),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  [for (final h in on) '${h.title} до ${h.until}: −${percentLabel(h.discountPercent)}'].join(' · '),
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: AppColors.textPrimary),
                ),
              ),
            ]),
          );
        },
      );
}

String percentLabel(double p) => '${p == p.roundToDouble() ? p.toStringAsFixed(0) : '$p'.replaceAll('.', ',')} %';
