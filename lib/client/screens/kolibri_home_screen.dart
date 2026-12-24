import '../widgets/guest_wallet_card.dart';
import 'package:flutter/material.dart' hide Text;
import '../../build_info.dart';
import '../../utils/constants.dart';
import '../../services/venue_service.dart';
import '../../models/venue_models.dart';
import '../widgets/booking_soon_card.dart';
import '../../models/client_models.dart';
import '../../models/reservation_model.dart';
import '../../models/session_model.dart';
import '../../services/guest_link_service.dart';
import '../../services/plan_capabilities.dart';
import '../../services/reservation_service.dart';
import '../services/kolibri_auth_service.dart';
import '../theme/kolibri_theme.dart';
import '../widgets/kolibri_ai_chat.dart';
import 'kolibri_qr_scan_screen.dart';
import 'kolibri_stories_screen.dart';
import '../../utils/table_label.dart';
import '../../utils/money.dart';
import '../i18n/tr_text.dart';
import '../../utils/parse.dart';

/// Главный экран гостя: бонусы, текущий визит, ближайшая бронь и быстрые
/// действия. Все блоки живые — данные те же, что видит кассир на POS.
class KolibriHomeScreen extends StatelessWidget {
  final ClientProfile? profile;
  final void Function(int tabIndex) onOpenTab;

  const KolibriHomeScreen({super.key, required this.profile, required this.onOpenTab});

  @override
  Widget build(BuildContext context) {
    final auth = KolibriAuthService();
    final link = GuestLinkService();
    final reservations = ReservationService();
    final name = (profile?.name ?? '').isEmpty ? 'Гость' : profile!.name;

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 100),
      children: [
        // Скоро бронь и гость ещё не ответил — спрашиваем прямо здесь.
        BookingSoonCard(clientUid: auth.uid),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(KolibriColors.appName.toUpperCase(), style: KolibriFonts.overline()),
                  const SizedBox(height: 8),
                  Text.rich(
                    TextSpan(children: [
                      TextSpan(text: '${_greeting()},\n'),
                      TextSpan(
                          text: name,
                          style: KolibriFonts.display(38, color: KolibriColors.gold, style: FontStyle.italic)),
                    ]),
                    style: KolibriFonts.display(38),
                  ),
                ],
              ),
            ),
            ValueListenableBuilder<VenueProfile>(
              valueListenable: VenueService.instance.notifier,
              builder: (context, venue, _) => Icon(
                  venue.terms.isHookah ? Icons.local_fire_department : Icons.restaurant,
                  color: KolibriColors.gold,
                  size: 32),
            ),
          ],
        ),
        const SizedBox(height: 20),

        // ---- Бонусы и уровень ----
        _bonusCard(context),
        // Депозит и долг (SaaS) — под бонусами, если есть что показать.
        if (kSaasMode && profile != null && (profile!.depositBalance > 0.004 || profile!.debtBalance > 0.004)) ...[
          const SizedBox(height: 12),
          GuestWalletCard(profile: profile!),
        ],

        const SizedBox(height: 16),

        // ---- Текущий визит ----
        if ((profile?.activeSessionId ?? '').isNotEmpty)
          StreamBuilder<SessionModel?>(
            stream: link.sessionStream(profile!.activeSessionId),
            builder: (context, snap) {
              final s = snap.data;
              if (s == null || s.status != 'active') return const SizedBox.shrink();
              final left = s.remaining.inMinutes;
              // Таймер сеанса — только кальянной и только если время
              // ограничено; иначе просто сумма счёта (со скидкой).
              final terms = VenueService.instance.terms;
              final timed = terms.isHookah && !AppConstants.isUnlimitedRemaining(s.remaining);
              final bill = 'счёт ${rub(s.totalWithDiscount)}';
              return Card(
                child: InkWell(
                  borderRadius: BorderRadius.circular(18),
                  onTap: () => onOpenTab(3),
                  child: Padding(
                    padding: const EdgeInsets.all(18),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(terms.isHookah ? Icons.local_fire_department : Icons.table_restaurant,
                                color: KolibriColors.accent, size: 20),
                            const SizedBox(width: 8),
                            Text('Вы за столом: ${tableLabel(s.tableName)}',
                                style: const TextStyle(
                                    fontSize: 16, fontWeight: FontWeight.w600)),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Text(
                          !timed
                              ? 'Ваш $bill'
                              : left > 0
                                  ? 'До конца сеанса $left мин · $bill'
                                  : 'Время сеанса вышло · $bill',
                          style: TextStyle(
                            color: !timed || left > 15 ? KolibriColors.textMuted : KolibriColors.warning,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),

        // ---- Ближайшая бронь ----
        StreamBuilder<List<ReservationModel>>(
          stream: reservations.clientStream(auth.uid),
          builder: (context, snap) {
            final list = (snap.data ?? const <ReservationModel>[])
                .where((r) => r.status.blocksTable && r.endTime.isAfter(DateTime.now()))
                .toList()
              ..sort((a, b) => a.startTime.compareTo(b.startTime));
            if (list.isEmpty) return const SizedBox.shrink();
            final r = list.first;
            return Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Row(
                    children: [
                      Icon(Icons.event_available, color: KolibriColors.primary),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${_fmtDate(r.startTime)} в ${_fmtTime(r.startTime)}',
                              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                            ),
                            Text(
                              '${r.guestsCount} чел · '
                              '${r.tableName.isEmpty ? 'стол подберём' : r.tableName} · '
                              '${r.status.label}',
                              style: TextStyle(
                                  color: KolibriColors.textMuted, fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        onPressed: () => onOpenTab(2),
                        child: const Text('Изменить'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),

        // Лента заведения: новые миксы, ивенты, акции. Пустая лента
        // схлопывается в ноль и не оставляет дыру на экране.
        const SizedBox(height: 24),
        KolibriStoriesScreen(onOpenTab: onOpenTab),

        const SizedBox(height: 24),
        const KolibriSectionLabel('Быстрые действия'),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _action(
                icon: Icons.event_seat,
                title: 'Забронировать',
                subtitle: 'Стол на вечер',
                onTap: () => onOpenTab(2),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _action(
                icon: Icons.restaurant_menu,
                title: 'Меню',
                subtitle: 'Что есть сегодня',
                onTap: () => onOpenTab(1),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        // ИИ-помощника нет в тарифе заведения — остаётся только «Я за столом».
        ValueListenableBuilder<PlanCapabilities>(
          valueListenable: PlanCapabilitiesService.current,
          builder: (context, caps, _) => Row(
            children: [
              if (caps.ai) ...[
                // ИИ-помощник — один для любого заведения: меню и состав,
                // популярное, столы и брони, бонусы. Про кальян сам не
                // заговаривает — только отвечает на вопрос гостя (15-ФЗ).
                Expanded(
                  child: _action(
                    icon: Icons.auto_awesome,
                    title: 'ИИ-помощник',
                    subtitle: 'Меню, столы, советы',
                    color: KolibriColors.gold,
                    onTap: () => KolibriAiChat.show(context, guestUid: auth.uid),
                  ),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: _action(
                  icon: Icons.qr_code_scanner,
                  title: 'Я за столом',
                  subtitle: 'Сканировать QR стола',
                  color: KolibriColors.accent,
                  onTap: () async {
                    // QR со стола сразу привязывает гостя к открытому чеку —
                    // быстрее, чем искать стол в списке.
                    final sessionId = await Navigator.of(context).push<String>(
                      MaterialPageRoute(builder: (_) => const KolibriQrScanScreen()),
                    );
                    if (sessionId != null) onOpenTab(3);
                  },
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _bonusCard(BuildContext context) {
    if (kSaasMode && ClientProfile.hideBonuses(profile)) return const SizedBox.shrink();
    final bonus = profile?.bonusBalance ?? 0;
    final tier = profile?.tier ?? 'Бронза';
    final cashback = profile?.cashbackPercent ?? 3;
    final tierColor = KolibriColors.tierColor(tier);
    // SaaS: карточка — цвета металла уровня (бронза, серебро, золото, платина).
    final metal = kSaasMode
        ? KolibriColors.tierMetal(tier, index: ClientProfile.tiers.indexWhere((t) => t.name == tier))
        : null;
    final cardAccent = metal?.ink ?? tierColor;

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        gradient: LinearGradient(
          colors: metal?.gradient ?? [Color.lerp(KolibriColors.surface, tierColor, 0.10)!, KolibriColors.surface],
          begin: Alignment.topLeft,
          end: metal == null ? Alignment.center : Alignment.bottomRight,
        ),
        border: Border.all(color: metal?.dark ?? tierColor.withValues(alpha: 0.38)),
      ),
      child: Row(
        children: [
          // Expanded, а не Spacer: на узком телефоне с крупным шрифтом
          // строка уровня переносится, а не вылезает за карточку.
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('БОНУСНЫЙ СЧЁТ', style: KolibriFonts.overline(color: cardAccent)),
                const SizedBox(height: 10),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  // SaaS: число бонусов, а не рубли — гость видит, сколько накопил.
                  child: Text(kSaasMode ? bonusesLabel(bonus) : rub(bonus), style: KolibriFonts.display(kSaasMode ? 40 : 48, color: cardAccent)),
                ),
                const SizedBox(height: 4),
                Text(ClientProfile.accrualOff ? 'Уровень «$tier»' : 'Уровень «$tier» · кешбэк ${percentText(cashback)}%',
                    style: TextStyle(color: metal?.inkMuted ?? KolibriColors.textMuted, fontSize: 12)),
                if (kSaasMode)
                  Text('1 бонус = 1 ₽ при оплате',
                      style: TextStyle(color: metal?.inkMuted ?? KolibriColors.textMuted, fontSize: 12)),
                if (kSaasMode)
                  for (final t in bonusTermLines(profile))
                    Text(t, style: TextStyle(color: cardAccent, fontSize: 12, fontWeight: FontWeight.w600)),
              ],
            ),
          ),
          const SizedBox(width: 12),
          Icon(Icons.card_giftcard_outlined, color: cardAccent.withValues(alpha: 0.7), size: 30),
        ],
      ),
    );
  }

  Widget _action({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    Color? color,
  }) =>
      InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: KolibriColors.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: KolibriColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: color ?? KolibriColors.primary),
              const SizedBox(height: 12),
              Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(subtitle,
                  style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
            ],
          ),
        ),
      );

  String _greeting() {
    final h = DateTime.now().hour;
    if (h < 6) return 'Доброй ночи';
    if (h < 12) return 'Доброе утро';
    if (h < 18) return 'Добрый день';
    return 'Добрый вечер';
  }

  String _fmtDate(DateTime d) =>
      '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

  String _fmtTime(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}
