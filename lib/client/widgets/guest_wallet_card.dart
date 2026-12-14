import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart' hide Text;

import '../../build_info.dart';
import '../../models/client_models.dart';
import '../../services/app_scope.dart';
import '../../services/wallet_service.dart';
import '../theme/kolibri_theme.dart';
import '../i18n/tr_text.dart';

/// Депозит и долг гостя в приложении (только SaaS): карточка в цветах
/// заведения — «Депозит» и «Долг» крупно антиквой; нажатие — история.
/// Долг виден, только если заведение включило «Показывать гостю долг».
class GuestWalletCard extends StatefulWidget {
  final ClientProfile profile;
  const GuestWalletCard({super.key, required this.profile});

  @override
  State<GuestWalletCard> createState() => _GuestWalletCardState();
}

class _GuestWalletCardState extends State<GuestWalletCard> {
  bool _showDebt = true;
  StreamSubscription<dynamic>? _sub;

  @override
  void initState() {
    super.initState();
    if (!kSaasMode) return;
    try {
      _sub = AppScope.col('settings').doc('wallet').snapshots().listen((d) {
        if (!mounted) return;
        setState(() => _showDebt = d.data()?['debtShowGuest'] != false);
      }, onError: (Object _) {});
    } catch (_) {}
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    final dep = p.depositBalance;
    final debt = _showDebt ? p.debtBalance : 0.0;
    if (!kSaasMode || (dep <= 0.004 && debt <= 0.004)) return const SizedBox.shrink();
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _openHistory(context, p.uid, showDebt: _showDebt),
        child: Ink(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: KolibriColors.border),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color.lerp(KolibriColors.surface, KolibriColors.primary, 0.12)!, KolibriColors.surface],
            ),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Text('ВАШ СЧЁТ В ЗАВЕДЕНИИ', style: KolibriFonts.overline(color: KolibriColors.primary)),
              ),
              Text('История', style: TextStyle(fontSize: 13, color: KolibriColors.textMuted)),
              Icon(Icons.chevron_right_rounded, size: 18, color: KolibriColors.textMuted),
            ]),
            const SizedBox(height: 12),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (dep > 0.004)
                Expanded(child: _metric('Депозит', dep, 'можно оплатить счёт', KolibriColors.textPrimary)),
              if (dep > 0.004 && debt > 0.004)
                Container(width: 1, height: 58, margin: const EdgeInsets.symmetric(horizontal: 16), color: KolibriColors.border),
              if (debt > 0.004)
                Expanded(
                  child: _metric(
                    'Долг',
                    debt,
                    p.debtSince == null ? 'погасите при следующем визите' : 'с ${_dm(p.debtSince!)} · погасите на кассе',
                    KolibriColors.textPrimary,
                  ),
                ),
            ]),
          ]),
        ),
      ),
    );
  }

  Widget _metric(String label, double amount, String note, Color color) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(fontSize: 13, color: KolibriColors.textMuted)),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(walletRub(amount), style: KolibriFonts.display(30, color: color).copyWith(height: 1.1)),
          ),
          const SizedBox(height: 2),
          Text(note, maxLines: 2, style: TextStyle(fontSize: 12, color: KolibriColors.textMuted, height: 1.25)),
        ],
      );
}

String _dm(DateTime d) => '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

void _openHistory(BuildContext context, String uid, {required bool showDebt}) {
  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: KolibriColors.surface,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
    builder: (ctx) => ConstrainedBox(
      constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.85),
      child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: AppScope.loyaltyCol('walletOps').where('clientUid', isEqualTo: uid).limit(100).snapshots(),
        builder: (ctx, snap) {
          final ops = (snap.data?.docs ?? const []).map(WalletOp.fromDoc).where((o) => showDebt || !o.isDebt).toList()
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
          return ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(color: KolibriColors.border, borderRadius: BorderRadius.circular(2)),
                ),
              ),
              Text('Депозит и долг', style: KolibriFonts.display(28, color: KolibriColors.textPrimary)),
              const SizedBox(height: 4),
              Text('Внести депозит или погасить долг можно на кассе заведения.',
                  style: TextStyle(fontSize: 13.5, color: KolibriColors.textMuted)),
              const SizedBox(height: 14),
              if (!snap.hasData)
                const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
              else if (ops.isEmpty)
                Text('Операций пока нет', style: TextStyle(color: KolibriColors.textMuted))
              else
                for (var i = 0; i < ops.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: KolibriColors.border),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Row(children: [
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(ops[i].title, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
                          const SizedBox(height: 2),
                          Text(
                            [
                              '${_dm(ops[i].createdAt)} · ${ops[i].createdAt.hour.toString().padLeft(2, '0')}:${ops[i].createdAt.minute.toString().padLeft(2, '0')}',
                              if (ops[i].tableName.isNotEmpty) ops[i].tableName,
                            ].join(' · '),
                            style: TextStyle(fontSize: 12.5, color: KolibriColors.textMuted),
                          ),
                        ]),
                      ),
                      Text('${ops[i].adds ? '+' : '−'}${walletRub(ops[i].amount)}',
                          style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                              color: ops[i].adds && ops[i].isDeposit ? KolibriColors.primary : KolibriColors.textPrimary)),
                    ]),
                  ),
                ],
            ],
          );
        },
      ),
    ),
  );
}
