import 'package:flutter/material.dart';

import '../screens/saas/saas_subscription_blocked_screen.dart';
import '../services/subscription_gate.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';

/// Тонкая строка над всеми экранами кассы, пока идут дополнительные сутки
/// («Продлить на 24 часа»): до какого времени касса работает и «Оплатить».
/// Оплатили или сутки вышли — строки нет.
class ExtraDayFrame extends StatelessWidget {
  final Widget child;
  const ExtraDayFrame({super.key, required this.child});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<DateTime?>(
        valueListenable: SubscriptionGate.extraDayUntil,
        // Дерево одно и то же со строкой и без: экран под ней не сбрасывается.
        child: child,
        builder: (context, until, child) {
          final mq = MediaQuery.of(context);
          return Column(children: [
            if (until == null) const SizedBox(width: double.infinity) else ExtraDayStrip(until: until),
            Expanded(
              child: MediaQuery(
                data: until == null ? mq : mq.removePadding(removeTop: true).removeViewPadding(removeTop: true),
                child: child!,
              ),
            ),
          ]);
        },
      );
}

class ExtraDayStrip extends StatelessWidget {
  final DateTime until;
  const ExtraDayStrip({super.key, required this.until});

  /// «до завтра, 14:05», «сегодня до 02:30».
  static String when(DateTime until, DateTime now) {
    final u = until.toLocal(), n = now.toLocal();
    final days = DateTime(u.year, u.month, u.day).difference(DateTime(n.year, n.month, n.day)).inHours;
    final time = '${u.hour.toString().padLeft(2, '0')}:${u.minute.toString().padLeft(2, '0')}';
    return days < 12 ? 'сегодня до $time' : 'до завтра, $time';
  }

  @override
  Widget build(BuildContext context) {
    void pay() => SaasSubscriptionBlockedScreen.openBilling(context);
    final style = TextStyle(fontFamily: AppFonts.sans, color: AppColors.textPrimary, fontSize: 12.5, height: 1.25);
    return Material(
      key: const Key('extra-day-strip'),
      color: Color.alphaBlend(AppColors.wash(AppColors.warning, 0.16), AppColors.background),
      child: SafeArea(
        bottom: false,
        child: InkWell(
          onTap: pay,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
            child: Row(children: [
              Expanded(
                child: Text(
                  'Подписка просрочена, оплатите её. Касса работает ${when(until, DateTime.now())}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: style,
                ),
              ),
              TextButton(
                onPressed: pay,
                style: TextButton.styleFrom(
                  foregroundColor: AppColors.accent,
                  minimumSize: const Size(48, 32),
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: style.copyWith(fontSize: 13, fontWeight: FontWeight.w700),
                ),
                child: const Text('Оплатить'),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
