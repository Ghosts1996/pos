import 'dart:async';
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../models/tenant_models.dart';
import '../../services/app_scope.dart';
import '../../services/gateway_api.dart';
import '../../services/subscription_gate.dart';
import '../../theme/app_colors.dart';
import '../../theme/app_theme.dart';

/// Жёсткая блокировка — показывается ВМЕСТО любого экрана приложения,
/// пока SubscriptionGate.blocked == true (см. main.dart, MaterialApp.builder).
/// Касса недоступна, пока подписку не продлят: экран исчезнет сам, как
/// только оплата отразится в Firestore (SubscriptionGate слушает изменения).
/// При просрочке — отсчёт до удаления данных и кнопка оплаты на сайте.
class SaasSubscriptionBlockedScreen extends StatefulWidget {
  const SaasSubscriptionBlockedScreen({super.key});

  /// Кабинет на вкладке «Оплата»: без входа сначала откроется вход.
  static const billingUrl = 'https://zalpos.ru/#/billing';

  /// Открыть оплату в браузере; не вышло — подсказка, где оплатить.
  static Future<void> openBilling(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final ok = await launchUrl(Uri.parse(billingUrl), mode: LaunchMode.externalApplication).catchError((_) => false);
    if (!ok) {
      messenger?.showSnackBar(const SnackBar(
        content: Text('Не удалось открыть браузер. Оплатить можно на zalpos.ru → «Оплата».'),
      ));
    }
  }

  @override
  State<SaasSubscriptionBlockedScreen> createState() => _SaasSubscriptionBlockedScreenState();
}

class _SaasSubscriptionBlockedScreenState extends State<SaasSubscriptionBlockedScreen> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  bool _extending = false;
  String? _extendError;

  Future<void> _extend() async {
    setState(() {
      _extending = true;
      _extendError = null;
    });
    try {
      await SubscriptionGate.takeExtraDay();
      // Касса откроется сама, как только придёт обновлённая подписка.
      await Future<void>.delayed(const Duration(seconds: 10));
    } catch (e) {
      _extendError = e is GatewayException ? e.message : 'Не получилось — проверьте интернет и нажмите ещё раз';
    }
    if (mounted) setState(() => _extending = false);
  }

  @override
  Widget build(BuildContext context) {
    final appName = AppScope.branding?.appName ?? 'ZalPOS';
    final deadline = SubscriptionGate.dataPurgeAt;
    // Закрыта «арендой без связи»: не «не оплатили», а «нет связи».
    final lease = SubscriptionGate.leaseReason.value;

    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Center(
                    child: Container(
                      width: 72,
                      height: 72,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.wash(AppColors.danger, 0.14),
                        border: Border.all(color: AppColors.danger.withValues(alpha: 0.45)),
                      ),
                      child: Icon(lease != null ? Icons.wifi_off_rounded : Icons.credit_card_off_outlined,
                          color: AppColors.danger, size: 34),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Text(appName.toUpperCase(),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.brass, fontSize: 12, fontWeight: FontWeight.w600, letterSpacing: 2)),
                  const SizedBox(height: 10),
                  Text(
                    lease != null ? 'Нужна связь с сервером' : 'Вы не оплатили подписку',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: AppFonts.serif,
                      color: AppColors.textPrimary,
                      fontSize: 34,
                      fontWeight: FontWeight.w600,
                      height: 1.1,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    lease ??
                        'Оплатите подписку, и касса снова заработает. После оплаты экран исчезнет сам, перезапускать ничего не нужно.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 15, height: 1.45),
                  ),
                  const SizedBox(height: 22),
                  if (lease == null) ...[
                    if (deadline != null) _PurgeCountdown(deadline: deadline) else const _BlockedNote(),
                  ],
                  const SizedBox(height: 22),
                  SizedBox(
                    height: 56,
                    child: FilledButton.icon(
                      onPressed: () => SaasSubscriptionBlockedScreen.openBilling(context),
                      icon: const Icon(Icons.open_in_new, size: 20),
                      label: const Text('Оплатить подписку', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Откроется личный кабинет на zalpos.ru, раздел «Оплата». Оплачивает владелец заведения.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.4),
                  ),
                  if (SubscriptionGate.canTakeExtraDay || _extending) ...[
                    const SizedBox(height: 18),
                    ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 56),
                      child: OutlinedButton.icon(
                        key: const Key('extra-day'),
                        onPressed: _extending ? null : _extend,
                        icon: _extending
                            ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                            : const Icon(Icons.more_time_rounded, size: 20),
                        label: Text(_extending ? 'Открываем кассу…' : 'Продлить на 24 часа',
                            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      'Чтобы доработать смену и закрыться. Один раз — следующее продление после оплаты.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.4),
                    ),
                  ],
                  if (_extendError != null) ...[
                    const SizedBox(height: 10),
                    Text(_extendError!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: AppColors.danger, fontSize: 14, height: 1.35)),
                  ],
                  const SizedBox(height: 6),
                  TextButton(
                    // Экран и так исчезнет сам после оплаты; кнопка — отклик
                    // для того, кто только что заплатил и ждёт.
                    onPressed: () => setState(() {}),
                    style: TextButton.styleFrom(foregroundColor: AppColors.textMuted),
                    child: const Text('Я уже оплатил — проверить'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// «Данные удалятся через 9 дней 23:41:07» и шкала из [gracePeriodDays]
/// делений: каждое прошедшее сутки гасят одно деление.
class _PurgeCountdown extends StatelessWidget {
  final DateTime deadline;
  const _PurgeCountdown({required this.deadline});

  @override
  Widget build(BuildContext context) {
    final c = purgeCountdown(deadline, DateTime.now());
    final over = c.days == 0 && c.rest == Duration.zero;
    final lit = over ? 0 : (c.days + (c.rest > Duration.zero ? 1 : 0)).clamp(0, gracePeriodDays);
    String two(int n) => n.toString().padLeft(2, '0');
    final clock = '${two(c.rest.inHours)}:${two(c.rest.inMinutes % 60)}:${two(c.rest.inSeconds % 60)}';

    return Container(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: AppColors.danger.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            over ? 'Срок хранения данных истёк' : 'Данные заведения удалятся через',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textMuted, fontSize: 14, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 6),
          if (!over)
            // Крупный шрифт телефона: строка уменьшается, а не режется.
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text('${c.days}',
                    style: TextStyle(
                      color: AppColors.danger,
                      fontSize: 64,
                      fontWeight: FontWeight.w700,
                      height: 1,
                    )),
                const SizedBox(width: 8),
                Text(_pluralDays(c.days),
                    style: TextStyle(color: AppColors.textPrimary, fontSize: 22, fontWeight: FontWeight.w600)),
                const SizedBox(width: 12),
                Text(clock,
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 22,
                      fontWeight: FontWeight.w500,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    )),
              ],
            ))
          else
            Text(
              'Данные удалятся при ближайшей проверке. Если оплатить сейчас, они сохранятся.',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textPrimary, fontSize: 15, fontWeight: FontWeight.w600, height: 1.4),
            ),
          const SizedBox(height: 14),
          Row(
            children: [
              for (var i = 0; i < gracePeriodDays; i++) ...[
                if (i > 0) const SizedBox(width: 4),
                Expanded(
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 400),
                    height: 6,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(3),
                      color: i < lit ? AppColors.danger : AppColors.border,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          Text(
            'Меню, зал, чеки, сотрудники и бонусы гостей хранятся $gracePeriodDays дней после окончания подписки. '
            'Потом удаляются безвозвратно.',
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.textMuted, fontSize: 12.5, height: 1.4),
          ),
        ],
      ),
    );
  }
}

/// Подписка приостановлена или отменена без отсчёта (не просрочка).
class _BlockedNote extends StatelessWidget {
  const _BlockedNote();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: AppColors.border),
      ),
      child: Text(
        'Доступ к кассе приостановлен. Чтобы вернуть его, оплатите подписку в личном кабинете.',
        textAlign: TextAlign.center,
        style: TextStyle(color: AppColors.textPrimary, fontSize: 15, height: 1.4),
      ),
    );
  }
}

String _pluralDays(int n) {
  final last = n % 10;
  final teen = n % 100 >= 11 && n % 100 <= 14;
  if (!teen && last == 1) return 'день';
  if (!teen && last >= 2 && last <= 4) return 'дня';
  return 'дней';
}
