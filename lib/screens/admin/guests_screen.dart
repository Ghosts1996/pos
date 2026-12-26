import 'dart:async';

import 'package:flutter/material.dart';
import '../../services/app_lock.dart';
import '../../services/audit_log_service.dart';
import '../../services/birthday_service.dart';
import '../../services/firestore_service.dart';
import '../../widgets/birthday_picker.dart';
import '../../models/client_models.dart';
import '../../services/guest_link_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../utils/money.dart';
import '../../utils/phone_utils.dart';
import '../../utils/adaptive.dart';
import '../../build_info.dart';
import '../../widgets/wallet_widgets.dart';
import '../../utils/parse.dart';
import '../../theme/app_theme.dart';
import '../../utils/table_label.dart';
import '../../widgets/app_backdrop.dart';
import '../../widgets/data_wait.dart';
import '../../widgets/empty_state_card.dart';
import '../../widgets/guest_coin.dart';
import '../../widgets/link_app_dialog.dart';
import '../../widgets/list_search_field.dart';

/// Справочник гостей приложения для администратора: уровень
/// лояльности, кешбэк, число визитов, сумма трат и бонусный баланс —
/// плюс смена номера телефона, если гость его поменял (не только с экрана
/// оплаты, но в любой момент, без открытого чека).
class GuestsScreen extends StatefulWidget {
  const GuestsScreen({super.key});

  @override
  State<GuestsScreen> createState() => _GuestsScreenState();
}

class _GuestsScreenState extends State<GuestsScreen> {
  final _link = GuestLinkService();
  // Одна подписка на экран — поиск делает setState на каждую букву.
  late final Stream<List<ClientProfile>> _clients = _link.allClientsStream();
  String _query = '';
  _Order _sort = _Order.spent;

  Future<void> _deleteGuest(ClientProfile profile) async {
    final name = profile.name.isEmpty ? 'Гость' : profile.name;
    // Депозит — деньги гостя, долг — деньги заведения: с ними профиль не удалить.
    if (kSaasMode && (profile.depositBalance > 0.004 || profile.debtBalance > 0.004)) {
      final open = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          title: const Text('Сначала рассчитайтесь'),
          content: Text([
            if (profile.depositBalance > 0.004) 'У гостя на депозите ${rub(profile.depositBalance)} — верните деньги.',
            if (profile.debtBalance > 0.004) 'Гость должен ${rub(profile.debtBalance)} — примите оплату или спишите долг.',
          ].join('\n\n')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Закрыть')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Депозит и долг')),
          ],
        ),
      );
      if (open == true && mounted) {
        await Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => GuestWalletScreen(uid: profile.uid, guestName: profile.name)));
      }
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Удалить «$name»?'),
        content: Text(
          'Профиль, номер телефона и история визитов гостя будут удалены '
          'безвозвратно.${profile.bonusBalance > 0 ? '\n\nНа счету ещё '
              '${rub(profile.bonusBalance)} бонусов — они '
              'сгорят вместе с профилем.' : ''}'
          '${profile.activeSessionId.isNotEmpty ? '\n\nВНИМАНИЕ: гость сейчас '
              'сидит за столом — удаление профиля не закроет его чек, но '
              'отвяжет гостя от него в приложении.' : ''}\n\n'
          'Брони, чеки и отзывы гостя останутся в отчётах заведения.',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Удалить'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _link.deleteClient(profile.uid);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Гость «$name» удалён')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('Не удалось удалить: ${humanError(e, lower: true)}')));
      }
    }
  }

  Future<void> _editBirthday(ClientProfile g) async {
    final v = await pickBirthday(context,
        day: g.birthdayDay,
        month: g.birthdayMonth,
        clearable: g.birthdayMonth > 0,
        note: BirthdayService.giftBonus > 0
            ? ''
            : 'Подарок ко дню рождения выключен — включить: Админ → «Программа лояльности».');
    if (v == null) return;
    String text;
    try {
      await FirestoreService.settled(v.$2 == 0
          ? BirthdayService.instance.clearBirthday(g.uid)
          : BirthdayService.instance.setBirthday(g.uid, v.$1, v.$2));
      text = v.$2 == 0 ? 'Дата убрана' : 'День рождения записан';
    } catch (e) {
      text = 'Не удалось сохранить: ${humanError(e, lower: true)}';
    }
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// Начислить или списать бонусы вручную (SaaS): за жалобу, акцию,
  /// ошибку кассира. Причина попадает в историю бонусов гостя.
  /// След в журнале действий: кто дал или списал бонусы, привязал приложение.
  void _trace(String action, ClientProfile g, double amount, Map<String, dynamic> details) {
    if (!kSaasMode) return;
    unawaited(AuditLogService.instance.log(
      action: action,
      employeeName: AppLock.instance.employee?.name ?? '',
      amount: amount,
      details: {...details, 'guest': g.uid},
    ));
  }

  Future<void> _adjustBonuses(ClientProfile profile) async {
    final res = await showDialog<_BonusAdjust>(
      context: context,
      builder: (ctx) => _BonusAdjustDialog(profile: profile),
    );
    if (res == null || !mounted) return;
    void say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    try {
      final applied = await _link.adjustBonuses(
        clientUid: profile.uid,
        delta: res.add ? res.amount : -res.amount,
        note: res.note,
      );
      if (!mounted) return;
      if (applied == 0) return say('Бонусы не изменились: на счёте гостя 0');
      _trace('bonus_adjusted', profile, applied.abs(), {'add': applied > 0, if (res.note.isNotEmpty) 'reason': res.note});
      say(applied > 0
          ? 'Начислено ${applied.round()} бонусов'
          : 'Списано ${(-applied).round()} бонусов${-applied < res.amount ? ' (больше на счёте не было)' : ''}');
    } catch (e) {
      if (mounted) say('Не удалось изменить бонусы: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _changePhone(ClientProfile profile) async {
    final ctrl = TextEditingController(text: profile.phone);
    final newPhone = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text('Новый номер'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(labelText: 'Телефон'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    if (newPhone == null || newPhone.isEmpty || !mounted) return;
    void say(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    final problem = phoneProblem(newPhone);
    if (problem != null) return say(problem);
    final normalized = normalizePhone(newPhone);
    if (normalized == normalizePhone(profile.phone)) return;
    try {
      if (await _link.isPhoneTakenByOther(normalized, profile.uid)) {
        if (mounted) {
          say('Этот номер уже у другого гостя. Если это тот же человек с нового телефона — '
              'откройте его карточку и нажмите «Привязать приложение».');
        }
        return;
      }
      // Номер меняет персонал: справочник в РФ и профиль — от имени кассы.
      // registerGuestProfile — только для самого гостя (сервер сверяет uid).
      await _link.updateProfile(profile.uid, {'phone': normalized});
      if (mounted) say('Номер обновлён: +$normalized');
    } catch (e) {
      if (mounted) say('Не удалось сменить номер: ${humanError(e, lower: true)}');
    }
  }

  Future<void> _linkApp(ClientProfile g) async {
    if (!await showLinkApp(context, g, service: _link)) return;
    _trace('guest_app_linked', g, g.bonusBalance, const {});
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Приложение привязано — бонусы и история уже в нём')));
  }

  /// Карточка гостя и всё, что с ним можно сделать.
  Future<void> _open(ClientProfile g) async {
    final act = await showModalBottomSheet<_Act>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => _GuestCard(guest: g),
    );
    if (act == null || !mounted) return;
    switch (act) {
      case _Act.app:
        await _linkApp(g);
      case _Act.bonus:
        await _adjustBonuses(g);
      case _Act.wallet:
        await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => GuestWalletScreen(uid: g.uid, guestName: g.name)));
      case _Act.birthday:
        await _editBirthday(g);
      case _Act.phone:
        await _changePhone(g);
      case _Act.delete:
        await _deleteGuest(g);
    }
  }

  bool _found(ClientProfile g) {
    if (_query.isEmpty) return true;
    final digits = _query.replaceAll(RegExp(r'\D'), '');
    // «8 921…» и «+7 (921)…» — тот же номер; буквы — по имени.
    if (digits.length >= 3 && !RegExp('[a-zа-яё]', caseSensitive: false).hasMatch(_query)) {
      final d = digits.length > 3 && (digits[0] == '8' || digits[0] == '7') ? digits.substring(1) : digits;
      return g.phone.contains(d) || g.phone.contains(digits);
    }
    return searchMatches(_query, [g.name, g.phone]);
  }

  @override
  Widget build(BuildContext context) {
    return AppBackdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(title: const Text('Гости'), backgroundColor: Colors.transparent),
        body: CenteredBody(
          maxWidth: 760,
          child: StreamBuilder<List<ClientProfile>>(
            stream: _clients,
            builder: (context, snap) {
              if (!snap.hasData) return DataWait(snap.error);
              final all = snap.data!;
              if (all.isEmpty) {
                return const Align(
                  alignment: Alignment.topCenter,
                  child: EmptyStateCard(
                    icon: Icons.people_outline_rounded,
                    title: 'Гостей пока нет',
                    text: 'Гость появится здесь сам, когда откроет ваше приложение или наведёт камеру на код на столе.',
                  ),
                );
              }
              final guests = all.where(_found).toList();
              _sort.apply(guests);
              return CustomScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                slivers: [
                  SliverToBoxAdapter(child: ListSearchField(hint: 'Имя или телефон', onChanged: (v) => setState(() => _query = v.trim()))),
                  SliverToBoxAdapter(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
                      child: Row(children: [
                        for (final o in _Order.values)
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: ChoiceChip(label: Text(o.label), selected: _sort == o, onSelected: (_) => setState(() => _sort = o)),
                          ),
                      ]),
                    ),
                  ),
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 14, 20, 8),
                      child: Text(
                        _query.isEmpty ? _guests(all.length) : (guests.isEmpty ? 'Никого не нашли' : 'Нашли ${guests.length}'),
                        style: TextStyle(fontSize: 13.5, color: AppColors.textMuted),
                      ),
                    ),
                  ),
                  SliverList.builder(
                    itemCount: guests.length,
                    itemBuilder: (_, i) => _GuestRow(guest: guests[i], first: i == 0, last: i == guests.length - 1, onTap: () => _open(guests[i])),
                  ),
                  SliverToBoxAdapter(child: SizedBox(height: 28 + MediaQuery.paddingOf(context).bottom)),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  static String _guests(int n) => '$n ${pluralRu(n, 'гость', 'гостя', 'гостей')}';
}

enum _Act { app, bonus, wallet, birthday, phone, delete }

enum _Order {
  spent('Больше тратят'),
  recent('Были недавно'),
  often('Чаще ходят'),
  bonus('Больше бонусов');

  final String label;
  const _Order(this.label);

  /// Список уже приходит по тратам — остальное сортируем поверх.
  void apply(List<ClientProfile> l) => switch (this) {
        spent => null,
        recent => l.sort((a, b) => (b.lastVisitAt ?? DateTime(0)).compareTo(a.lastVisitAt ?? DateTime(0))),
        often => l.sort((a, b) => b.visits.compareTo(a.visits)),
        bonus => l.sort((a, b) => b.bonusBalance.compareTo(a.bonusBalance)),
      };
}

const _months = ['января', 'февраля', 'марта', 'апреля', 'мая', 'июня', 'июля', 'августа', 'сентября', 'октября', 'ноября', 'декабря'];

String _day(DateTime d) {
  final now = DateTime.now(), days = DateTime(now.year, now.month, now.day).difference(DateTime(d.year, d.month, d.day)).inDays;
  if (days == 0) return 'сегодня';
  if (days == 1) return 'вчера';
  return '${d.day} ${_months[d.month - 1]}${d.year == now.year ? '' : ' ${d.year}'}';
}

class _GuestRow extends StatelessWidget {
  const _GuestRow({required this.guest, required this.first, required this.last, required this.onTap});
  final ClientProfile guest;
  final bool first, last;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final g = guest;
    final seated = g.activeSessionId.isNotEmpty, debt = kSaasMode && g.debtBalance > 0.004;
    final note = debt
        ? 'долг ${rub(g.debtBalance)}'
        : seated
            ? 'сейчас в зале'
            : g.visits == 0
                ? 'визитов ещё не было'
                : g.lastVisitAt == null
                    ? ''
                    : 'визит ${_day(g.lastVisitAt!)}';
    final noteTone = debt ? AppColors.danger : (seated ? AppColors.accent : AppColors.textMuted);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: Material(
        key: Key('guest-${g.uid}'),
        color: AppColors.surface,
        borderRadius: BorderRadius.vertical(top: Radius.circular(first ? 22 : 0), bottom: Radius.circular(last ? 22 : 0)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.only(left: 14),
            child: Row(children: [
              GuestCoin(guest: g),
              const SizedBox(width: 14),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.fromLTRB(0, 13, 16, 13),
                  decoration: BoxDecoration(border: last ? null : Border(bottom: BorderSide(color: AppColors.palette.divider))),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(g.name.isEmpty ? 'Гость без имени' : g.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 16.5, height: 1.2, fontWeight: FontWeight.w600, color: g.name.isEmpty ? AppColors.textMuted : AppColors.textPrimary)),
                        const SizedBox(height: 3),
                        _phone(g, 13.5),
                        if (note.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(note,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 13, height: 1.3, fontWeight: debt || seated ? FontWeight.w600 : FontWeight.w400, color: noteTone)),
                        ],
                      ]),
                    ),
                    const SizedBox(width: 12),
                    Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                      Text(_num(g.bonusBalance),
                          style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w700, letterSpacing: -.3, color: AppColors.textPrimary, fontFeatures: AppFonts.tabular)),
                      Text(pluralRu(g.bonusBalance.round(), 'бонус', 'бонуса', 'бонусов'), style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
                    ]),
                  ]),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Номер всегда целиком в одну строку: крупный шрифт его ужимает, а не режет.
Widget _phone(ClientProfile g, double size) => FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Text(g.phone.isEmpty ? 'телефон не указан' : formatPhone(g.phone),
          maxLines: 1, style: TextStyle(fontSize: size, height: 1.3, color: AppColors.textMuted, fontFeatures: AppFonts.tabular)),
    );

String _num(double v) => rub(v.roundToDouble()).replaceAll('₽', '').trim();

/// Карточка гостя снизу: кто это, его цифры и что с ним можно сделать.
class _GuestCard extends StatelessWidget {
  const _GuestCard({required this.guest});
  final ClientProfile guest;

  @override
  Widget build(BuildContext context) {
    final g = guest;
    Widget cell(String value, String label, int flex) => Expanded(
          flex: flex,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(value,
                    maxLines: 1,
                    style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700, letterSpacing: -.5, color: AppColors.textPrimary, fontFeatures: AppFonts.tabular))),
            Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
          ]),
        );
    return SafeArea(
      top: false,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            GuestCoin(guest: g, size: 66),
            const SizedBox(width: 16),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(g.name.isEmpty ? 'Гость без имени' : g.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 23, height: 1.15, fontWeight: FontWeight.w700, letterSpacing: -.6, color: AppColors.textPrimary)),
                const SizedBox(height: 4),
                _phone(g, 15),
              ]),
            ),
            if (g.phone.isNotEmpty) RoundAction(icon: Icons.call_outlined, tip: 'Позвонить', onTap: () => callGuest(context, g.phone)),
          ]),
          const SizedBox(height: 20),
          Row(children: [
            cell(_num(g.bonusBalance), pluralRu(g.bonusBalance.round(), 'бонус', 'бонуса', 'бонусов'), 4),
            const SizedBox(width: 12),
            cell('${g.visits}', pluralRu(g.visits, 'визит', 'визита', 'визитов'), 3),
            const SizedBox(width: 12),
            cell(rub(g.totalSpent.roundToDouble()), 'потрачено', 5),
          ]),
          const SizedBox(height: 12),
          Text(
            [
              'Уровень «${g.tier}», возвращаем ${percentText(g.cashbackPercent)}%',
              if (g.activeSessionId.isNotEmpty) 'сейчас в зале' else if (g.lastVisitAt != null && g.visits > 0) 'последний визит ${_day(g.lastVisitAt!)}',
            ].join(', '),
            style: TextStyle(fontSize: 14, height: 1.35, color: AppColors.textMuted),
          ),
          const SizedBox(height: 18),
          _rows(context, [
            (_Act.app, Icons.phone_iphone_rounded, 'Привязать приложение', ''),
            if (kSaasMode) (_Act.bonus, Icons.stars_outlined, 'Начислить или списать бонусы', ''),
            if (kSaasMode)
              (_Act.wallet, Icons.account_balance_wallet_outlined, 'Депозит и долг',
                  g.debtBalance > 0.004 ? 'долг ${rub(g.debtBalance)}' : (g.depositBalance > 0.004 ? rub(g.depositBalance) : '')),
            if (kSaasMode)
              (_Act.birthday, Icons.cake_outlined, 'День рождения', g.birthdayMonth == 0 ? 'не указан' : '${g.birthdayDay} ${_months[g.birthdayMonth - 1]}'),
            (_Act.phone, Icons.edit_outlined, 'Сменить номер', ''),
          ]),
          const SizedBox(height: 10),
          _rows(context, [(_Act.delete, Icons.delete_outline_rounded, 'Удалить гостя', '')]),
        ]),
      ),
    );
  }

  Widget _rows(BuildContext context, List<(_Act, IconData, String, String)> rows) => Material(
        color: AppColors.isLight ? AppColors.background : AppColors.palette.divider.withValues(alpha: .35),
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: Column(children: [
          for (final (act, icon, title, value) in rows)
            InkWell(
              key: Key('guest-act-${act.name}'),
              onTap: () => Navigator.pop(context, act),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 54),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Row(children: [
                    Icon(icon, size: 22, color: act == _Act.delete ? AppColors.danger : AppColors.accent),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Text(title,
                          style: TextStyle(fontSize: 16, height: 1.2, fontWeight: FontWeight.w500, color: act == _Act.delete ? AppColors.danger : AppColors.textPrimary)),
                    ),
                    if (value.isNotEmpty) ...[
                      const SizedBox(width: 10),
                      Text(value,
                          style: TextStyle(fontSize: 14.5, color: value.startsWith('долг') ? AppColors.danger : AppColors.textMuted, fontFeatures: AppFonts.tabular)),
                    ],
                  ]),
                ),
              ),
            ),
        ]),
      );
}

class _BonusAdjust {
  final bool add;
  final double amount;
  final String note;
  const _BonusAdjust(this.add, this.amount, this.note);
}

/// Окно «Бонусы гостя»: начислить / списать, сколько и за что.
class _BonusAdjustDialog extends StatefulWidget {
  final ClientProfile profile;
  const _BonusAdjustDialog({required this.profile});

  @override
  State<_BonusAdjustDialog> createState() => _BonusAdjustDialogState();
}

class _BonusAdjustDialogState extends State<_BonusAdjustDialog> {
  bool _add = true;
  final _amount = TextEditingController();
  final _note = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _amount.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    final n = parseNumber(_amount.text.trim().replaceAll(',', '.').replaceAll(' ', ''));
    if (n == null || n <= 0 || n != n.roundToDouble()) {
      setState(() => _error = 'Укажите целое число бонусов больше нуля');
      return;
    }
    if (n > 100000) {
      setState(() => _error = 'Не больше 100 000 за раз');
      return;
    }
    if (!_add && n > widget.profile.bonusBalance) {
      setState(() => _error = 'На счёте гостя ${widget.profile.bonusBalance.round()} бонусов');
      return;
    }
    Navigator.pop(context, _BonusAdjust(_add, n, _note.text));
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    return AlertDialog(
      scrollable: true,
      title: Text('Бонусы гостя'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${p.name.isEmpty ? 'Гость' : p.name}: сейчас ${p.bonusBalance.round()} ${pluralRu(p.bonusBalance.round(), 'бонус', 'бонуса', 'бонусов')}',
              style: TextStyle(color: AppColors.textMuted)),
          const SizedBox(height: 14),
          SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: true, label: Text('Начислить'), icon: Icon(Icons.add)),
              ButtonSegment(value: false, label: Text('Списать'), icon: Icon(Icons.remove)),
            ],
            selected: {_add},
            onSelectionChanged: (v) => setState(() {
              _add = v.first;
              _error = null;
            }),
          ),
          const SizedBox(height: 14),
          TextField(
            key: const Key('bonus-amount'),
            controller: _amount,
            autofocus: true,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: 'Сколько бонусов', errorText: _error),
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('bonus-note'),
            controller: _note,
            maxLength: 120,
            decoration: const InputDecoration(
              labelText: 'За что (видно гостю в истории)',
              hintText: 'Например: извинение за ожидание',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
        FilledButton(onPressed: _submit, child: Text(_add ? 'Начислить' : 'Списать')),
      ],
    );
  }
}
