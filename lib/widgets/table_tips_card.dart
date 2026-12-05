import 'dart:async';

import 'package:flutter/material.dart';

import '../build_info.dart';
import '../services/tips_service.dart';
import '../theme/app_colors.dart';
import '../utils/money.dart';

/// Чаевые к открытому чеку: следит за ними и отдаёт список строителю.
///
/// Гость оставляет чаевые из приложения или веб-версии, пока сидит за
/// столом. Раньше касса показывала их только на экране оплаты — теперь
/// они видны прямо в счёте стола (только SaaS; в hookah-pos — пусто).
class SessionTipsWatch extends StatefulWidget {
  final String sessionId;
  final Widget Function(BuildContext context, List<TipModel> tips) builder;
  const SessionTipsWatch({super.key, required this.sessionId, required this.builder});

  @override
  State<SessionTipsWatch> createState() => _SessionTipsWatchState();
}

class _SessionTipsWatchState extends State<SessionTipsWatch> {
  StreamSubscription<List<TipModel>>? _sub;
  List<TipModel> _tips = const [];

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void didUpdateWidget(SessionTipsWatch old) {
    super.didUpdateWidget(old);
    if (old.sessionId != widget.sessionId) {
      _tips = const [];
      _watch();
    }
  }

  void _watch() {
    _sub?.cancel();
    _sub = null;
    if (!kSaasMode || widget.sessionId.isEmpty) return;
    _sub = TipsService.instance.sessionTipsStream(widget.sessionId).listen((all) {
      if (!mounted) return;
      setState(() => _tips = all.where((t) => t.status == 'pending').toList());
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _tips);
}

/// Сколько чаевых касса возьмёт вместе со счётом (без переводов по ссылке).
double tipsOnBill(Iterable<TipModel> tips) =>
    tips.where((t) => t.onBill).fold(0.0, (a, t) => a + t.amount);

/// Карточка «Чаевые от гостя» под заказом стола.
class TableTipsCard extends StatelessWidget {
  final List<TipModel> tips;
  const TableTipsCard({super.key, required this.tips});

  @override
  Widget build(BuildContext context) {
    if (tips.isEmpty) return const SizedBox.shrink();
    final onBill = tipsOnBill(tips);
    return Container(
      key: const Key('table-tips-card'),
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.brass.withValues(alpha: 0.55)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(children: [
            Icon(Icons.volunteer_activism_outlined, size: 20, color: AppColors.brass),
            const SizedBox(width: 8),
            const Expanded(
              child: Text('Чаевые от гостя', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
            ),
            if (onBill > 0)
              Text('+ ${rub(onBill)}',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.brass)),
          ]),
          const SizedBox(height: 6),
          for (final t in tips)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(t.recipientLabel, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                    Text(
                      t.isLink ? 'переводит сам по ссылке — касса не берёт' : 'добавить к счёту',
                      style: TextStyle(fontSize: 12.5, color: AppColors.textMuted),
                    ),
                    if (t.comment.trim().isNotEmpty)
                      Text('«${t.comment.trim()}»',
                          style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, fontStyle: FontStyle.italic)),
                  ]),
                ),
                const SizedBox(width: 10),
                Text(rub(t.amount), style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
              ]),
            ),
          if (onBill > 0) ...[
            const SizedBox(height: 4),
            Text(
              'Возьмите вместе со счётом: экран оплаты уже добавил их к сумме. '
              'В выручку и кассовый чек чаевые не входят.',
              style: TextStyle(fontSize: 12.5, color: AppColors.textMuted, height: 1.35),
            ),
          ],
        ],
      ),
    );
  }
}
