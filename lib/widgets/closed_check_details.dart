import 'package:cloud_firestore/cloud_firestore.dart' show Timestamp;
import 'dart:async';

import 'package:flutter/material.dart';

import '../models/client_models.dart';
import '../models/session_model.dart';
import '../services/app_scope.dart';
import '../services/guest_link_service.dart';
import '../services/people_directory.dart';
import '../services/tips_service.dart';
import '../theme/app_colors.dart';
import '../utils/courses.dart';
import '../utils/money.dart';
import '../utils/parse.dart';
import '../utils/phone_utils.dart';
import 'delivery_order_card.dart' show orderChannelLabel;

/// «2 ч 10 мин», «45 мин».
String checkDurationText(Duration d) {
  final m = d.inMinutes;
  if (m < 1) return 'меньше минуты';
  if (m < 60) return '$m мин';
  final h = m ~/ 60, r = m % 60;
  return r == 0 ? '$h ч' : '$h ч $r мин';
}

/// «1 бонус», «3 бонуса», «145 бонусов».
String bonusCountText(double v) {
  final n = v.round();
  final a = n % 10, b = n % 100;
  final word = a == 1 && b != 11
      ? 'бонус'
      : a >= 2 && a <= 4 && (b < 10 || b >= 20)
          ? 'бонуса'
          : 'бонусов';
  return '$n $word';
}

/// «1 гость», «3 гостя», «11 гостей».
String guestsText(int n) {
  final a = n % 10, b = n % 100;
  if (a == 1 && b != 11) return '$n гость';
  if (a >= 2 && a <= 4 && (b < 10 || b >= 20)) return '$n гостя';
  return '$n гостей';
}

/// Гость с бонусной картой: кто он и что с его бонусами за этот чек.
class CheckGuest {
  final String name, phone;
  final int visits;
  final double balance, earned, spent;
  const CheckGuest(
      {this.name = '', this.phone = '', this.visits = 0, this.balance = 0, this.earned = 0, this.spent = 0});

  static Future<CheckGuest?> load(String uid, String sessionId) async {
    if (uid.isEmpty) return null;
    final results = await Future.wait<Object?>([
      GuestLinkService().profileOnce(uid),
      People.instance.ensure([PdRef('guest', uid)]),
      AppScope.loyaltyCol('bonusOperations')
          .where('sessionId', isEqualTo: sessionId)
          .get()
          .then<Object?>((s) => [for (final d in s.docs) BonusOpView.fromMap(d.data())])
          .catchError((Object _) => null),
    ]).timeout(const Duration(seconds: 12));
    final p = results[0] as ClientProfile?;
    final ops = (results[2] as List<BonusOpView>?) ?? const <BonusOpView>[];
    double sum(bool plus) => ops.where((o) => o.plus == plus).fold(0.0, (a, o) => a + o.bonuses);
    return CheckGuest(
      name: p?.name ?? Pd.guestName(uid),
      phone: p?.phone ?? Pd.guestPhone(uid),
      visits: p?.visits ?? 0,
      balance: p?.bonusBalance ?? 0,
      earned: sum(true),
      spent: sum(false),
    );
  }
}

/// Подробности закрытого чека для «Истории чеков» (только SaaS): кто и
/// когда обслуживал, сколько гостей и сколько сидели, позиции с добавками,
/// пожеланиями и тем, кто добавил, скидка, предоплата, каждый способ
/// оплаты, чаевые и состояние кассового чека.
class ClosedCheckDetails extends StatefulWidget {
  final SessionModel session;
  final ScrollController? controller;

  /// Кнопка «Смотреть момент» (запись камеры) — рядом со временем.
  final Widget? camera;

  /// Кнопки внизу: возврат, переоткрыть или отметка «возврат оформлен».
  final List<Widget> actions;

  /// Чаевые к чеку; null — подписка на базу (в тестах — готовый список).
  final List<TipModel>? tips;

  /// Гость с бонусной картой; null — узнаём сами (в тестах — готовый).
  final CheckGuest? guest;

  const ClosedCheckDetails({
    super.key,
    required this.session,
    this.controller,
    this.camera,
    this.actions = const [],
    this.tips,
    this.guest,
  });

  @override
  State<ClosedCheckDetails> createState() => _ClosedCheckDetailsState();
}

class _ClosedCheckDetailsState extends State<ClosedCheckDetails> {
  StreamSubscription<List<TipModel>>? _sub;
  List<TipModel> _tips = const [];
  CheckGuest? _guest;

  @override
  void initState() {
    super.initState();
    _guest = widget.guest;
    if (_guest == null && widget.session.loyaltyClientUid.isNotEmpty) {
      CheckGuest.load(widget.session.loyaltyClientUid, widget.session.id).then((g) {
        if (mounted) setState(() => _guest = g);
      }).catchError((Object _) {}); // нет связи — останется «с бонусной картой»
    }
    if (widget.tips != null) {
      _tips = widget.tips!;
    } else {
      _sub = TipsService.instance.sessionTipsStream(widget.session.id).listen((all) {
        if (mounted) setState(() => _tips = all.where((t) => t.status == 'paid').toList());
      }, onError: (_) {});
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  static String _two(int n) => n.toString().padLeft(2, '0');
  static String _dt(DateTime d) => '${_two(d.day)}.${_two(d.month)} ${_two(d.hour)}:${_two(d.minute)}';
  static String _hm(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';

  @override
  Widget build(BuildContext context) {
    final s = widget.session;
    final muted = TextStyle(color: AppColors.textMuted, fontSize: 13);
    final title = s.isTakeaway ? '${s.orderLabel} · ${s.orderType == 'delivery' ? 'Доставка' : 'С собой'}' : s.tableName;
    final discount = s.orderTotal - s.totalWithDiscount;
    final tipsTotal = s.tipsCash + s.tipsCard;
    final tipDocs = _tips.fold<double>(0, (a, t) => a + t.amount);

    final badges = <Widget>[
      if (s.isCancelled) _badge('${s.cancelLabel[0].toUpperCase()}${s.cancelLabel.substring(1)}', AppColors.danger),
      if (s.training) _badge('Учебный', AppColors.warning),
      if (s.closedWithoutPayment) _badge('Без оплаты', AppColors.warning),
      if (s.refunded) _badge(s.reopenedTo.isNotEmpty ? 'Переоткрыт и исправлен' : s.refundOf.isNotEmpty ? 'Возврат части чека' : 'Возврат', AppColors.danger),
      if (!s.refunded && s.partRefunds.isNotEmpty) _badge('Часть блюд вернули', AppColors.warning),
      if (s.reopenedFrom.isNotEmpty) _badge('Исправленный чек', AppColors.brass),
      if (!s.training && !s.closedWithoutPayment && !s.isCancelled)
        s.fiscalReceiptPrinted
            ? _badge('Кассовый чек пробит', AppColors.success)
            : _badge('Кассовый чек не пробит', AppColors.textMuted),
      if (s.source == 'app') _badge(s.channel.isNotEmpty ? orderChannelLabel(s.channel) : 'Из приложения гостя', AppColors.brass),
      if (s.source == 'kiosk') _badge('Киоск', AppColors.brass),
      if (s.aggregatorName.isNotEmpty) _badge(s.aggregatorName, AppColors.brass),
    ];

    final pays = <(String, double)>[
      ('Наличными', s.paymentCash),
      ('Картой', s.paymentCard),
      (s.terminalBank.isNotEmpty ? 'Терминал · ${s.terminalBank}' : 'Терминал', s.paymentTerminal),
      (s.aggregatorName.isEmpty ? 'Через агрегатор' : 'Через ${s.aggregatorName}', s.paymentAggregator),
      ('С депозита гостя', s.paymentDeposit),
      ('В долг', s.paymentDebt),
      ('За счёт заведения', s.paymentComp),
    ].where((p) => p.$2.abs() >= 0.005).toList();

    final info = <(String, String)>[
      ('Официант', s.employeeName.isEmpty ? '—' : s.employeeName),
      ('Открыт', _dt(s.startTime)),
      if (s.closedAt != null) (s.isCancelled ? 'Отменён' : 'Закрыт', _dt(s.closedAt!)),
      if (s.closedAt != null && !s.isCancelled) ('За столом', checkDurationText(s.closedAt!.difference(s.startTime))),
      if (!s.isTakeaway && s.guests > 0) ('Гостей', guestsText(s.guests)),
      if (s.guestTag.trim().isNotEmpty) ('Подпись', s.guestTag.trim()),
      if (s.loyaltyClientUid.isNotEmpty && _guest == null) ('Гость', 'с бонусной картой'),
      if (s.precheckAt != null) ('Предчек', _hm(s.precheckAt!)),
      if (s.refundedAt != null) (s.reopenedTo.isNotEmpty ? 'Переоткрыт' : 'Возврат', _dt(s.refundedAt!)),
      for (final r in s.partRefunds)
        ('Вернули часть', '${rub((r['sum'] as num?)?.toDouble() ?? 0)}${r['at'] is Timestamp ? ', ${_dt((r['at'] as Timestamp).toDate())}' : ''}'),
      if (s.cancelReason.trim().isNotEmpty) ('Причина отмены', s.cancelReason.trim()),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 19)),
              const SizedBox(height: 2),
              Text(
                '${_dt(s.startTime)} — ${s.closedAt != null ? _hm(s.closedAt!) : ''}'
                '${s.employeeName.isNotEmpty ? ' · ${s.employeeName}' : ''}',
                style: muted,
              ),
            ]),
          ),
          if (widget.camera != null) widget.camera!,
        ]),
        const SizedBox(height: 10),
        Expanded(
          child: ListView(
            controller: widget.controller,
            children: [
              if (badges.isNotEmpty) Wrap(spacing: 6, runSpacing: 6, children: badges),
              const SizedBox(height: 12),
              _section('Позиции · ${s.orderItems.length}', [
                for (final i in s.orderItems) _itemRow(i),
              ]),
              const SizedBox(height: 12),
              _section('Сумма', [
                _row('Позиции', rub(s.orderTotal)),
                if (discount >= 0.005)
                  _row('Скидка ${percentText(s.discountPercent)} %', '− ${rub(discount)}'),
                _row('К оплате', rub(s.totalWithDiscount), bold: true),
                if (s.advancePaid >= 0.005) _row('Аванс по брони', rub(s.advancePaid)),
                if (s.guestPaidTotal >= 0.005) _row('Гость оплатил онлайн', rub(s.guestPaidTotal)),
              ]),
              const SizedBox(height: 12),
              _section('Оплата', [
                if (pays.isEmpty) Text(s.closedWithoutPayment ? 'Закрыт без оплаты' : 'Оплат нет', style: muted),
                for (final p in pays) _row(p.$1, rub(p.$2)),
                if (s.paymentAggregator >= 0.005 && s.aggregatorCommission > 0)
                  _row('Комиссия агрегатора ${percentText(s.aggregatorCommission)} %',
                      '− ${rub(s.paymentAggregator - s.aggregatorPayout)}',
                      muted: true),
              ]),
              if (tipsTotal >= 0.005 || _tips.isNotEmpty) ...[
                const SizedBox(height: 12),
                _section('Чаевые · ${rub(tipsTotal >= 0.005 ? tipsTotal : tipDocs)}', [
                  if (s.tipsCash >= 0.005) _row('Наличными', rub(s.tipsCash)),
                  if (s.tipsCard >= 0.005) _row('Картой и с терминала', rub(s.tipsCard)),
                  for (final t in _tips) _row(t.recipientLabel, rub(t.amount), muted: true),
                ]),
              ],
              if (_guest != null) ...[
                const SizedBox(height: 12),
                _guestCard(_guest!),
              ],
              if (info.isNotEmpty) ...[
                const SizedBox(height: 12),
                _section('Подробности', [for (final r in info) _row(r.$1, r.$2)]),
              ],
              const SizedBox(height: 8),
            ],
          ),
        ),
        if (widget.actions.isNotEmpty) ...[
          const SizedBox(height: 8),
          ...widget.actions,
        ],
      ],
    );
  }

  Widget _badge(String text, Color c) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: AppColors.wash(c, 0.12),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: c.withValues(alpha: 0.45)),
        ),
        child: Text(text, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: c)),
      );

  Widget _section(String title, List<Widget> children) => Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        decoration: BoxDecoration(
          color: AppColors.surfaceElevated,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(title.toUpperCase(),
              style: TextStyle(fontSize: 11.5, letterSpacing: 1.1, fontWeight: FontWeight.w700, color: AppColors.textMuted)),
          const SizedBox(height: 6),
          ...children,
        ]),
      );

  Widget _row(String left, String right, {bool bold = false, bool muted = false}) {
    final st = TextStyle(
      fontSize: bold ? 16 : 14,
      fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
      color: muted ? AppColors.textMuted : null,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(child: Text(left, style: st)),
        const SizedBox(width: 12),
        Text(right, style: st.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
      ]),
    );
  }

  Widget _guestCard(CheckGuest g) => _section('Гость с бонусной картой', [
        Padding(
          padding: const EdgeInsets.only(top: 2, bottom: 4),
          child: Text(g.name.trim().isEmpty ? 'Имя не указано' : g.name.trim(),
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        ),
        if (g.phone.trim().isNotEmpty) _row('Телефон', formatPhone(g.phone)),
        if (g.earned >= 0.5) _row('Начислено за этот чек', '+${bonusCountText(g.earned)}'),
        if (g.spent >= 0.5) _row('Списано за этот чек', '−${bonusCountText(g.spent)}'),
        _row('Сейчас на карте', bonusCountText(g.balance)),
        if (g.visits > 0) _row('Визитов', '${g.visits}'),
      ]);

  Widget _itemRow(OrderItem i) {
    final who = i.by.keys.map((id) => Pd.staffName(id)).where((n) => n.trim().isNotEmpty).toSet().join(', ');
    final extra = <String>[
      if (i.mods.isNotEmpty) i.mods.join(', '),
      if (i.note.trim().isNotEmpty) '«${i.note.trim()}»',
      if (i.course >= 2) courseLabel(i.course),
      if (who.isNotEmpty) 'добавил: $who',
    ];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(i.name, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            Text('${i.qty} × ${rub(i.price)}', style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
            if (extra.isNotEmpty)
              Text(extra.join(' · '), style: TextStyle(fontSize: 12.5, color: AppColors.textMuted)),
          ]),
        ),
        const SizedBox(width: 12),
        Text(rub(i.total),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, fontFeatures: [FontFeature.tabularFigures()])),
      ]),
    );
  }
}
