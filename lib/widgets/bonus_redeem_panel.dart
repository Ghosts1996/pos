import 'dart:async';

import '../services/app_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../models/client_models.dart';
import '../models/session_model.dart' show BonusHold;
import '../services/guest_link_service.dart';
import '../services/people_directory.dart';
import '../utils/phone_suggest.dart';
import '../utils/phone_utils.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/typed_code.dart';

/// Панель списания бонусов на экране оплаты.
///
/// Находит гостя по открытому чеку (clients.activeSessionId) или по телефону
/// и позволяет списать бонусы в счёт оплаты. Списанная сумма возвращается
/// наружу через [onApplied] — экран оплаты уменьшает на неё сумму к оплате
/// и проводит её как отдельный «бонусный» платёж.
///
/// Ограничение по умолчанию: бонусами закрывается не более 50% чека —
/// иначе программа лояльности начинает съедать выручку.
class BonusRedeemPanel extends StatefulWidget {
  final String sessionId;
  final double billTotal;
  final void Function(double applied, ClientProfile profile) onApplied;

  /// Уже списано в счёт этого чека (касса перезапускалась посреди оплаты).
  final BonusHold? hold;

  /// Максимальная доля чека, которую можно закрыть бонусами (0..1).
  final double maxShare;

  const BonusRedeemPanel({
    super.key,
    required this.sessionId,
    required this.billTotal,
    required this.onApplied,
    this.maxShare = 0.5,
    this.hold,
  });

  @override
  State<BonusRedeemPanel> createState() => _BonusRedeemPanelState();
}

class _BonusRedeemPanelState extends State<BonusRedeemPanel> {
  final _link = GuestLinkService();
  final _phone = TextEditingController();
  final _amount = TextEditingController();

  ClientProfile? _profile;
  late double _applied = widget.hold?.amount ?? 0;

  /// Подсказки при вводе номера (SaaS): гости из справочника, чей номер
  /// содержит набранные цифры, — кончается на них первыми.
  List<PdGuest> _suggest = const [];
  Timer? _debounce;
  int _seq = 0;
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _findBySession();
  }

  @override
  void didUpdateWidget(BonusRedeemPanel old) {
    super.didUpdateWidget(old);
    final now = widget.hold?.amount ?? 0;
    if (now == (old.hold?.amount ?? 0)) return;
    _applied = now;
    if (_profile?.uid != widget.hold?.uid && widget.hold != null) unawaited(_findBySession());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _phone.dispose();
    _amount.dispose();
    super.dispose();
  }

  double get _limit {
    final byShare = widget.billTotal * widget.maxShare;
    final balance = _profile?.bonusBalance ?? 0;
    return (byShare < balance ? byShare : balance).floorToDouble();
  }

  Future<void> _findBySession() async {
    if (widget.hold case final h?) {
      final p = await _link.profileOnce(h.uid).catchError((Object _) => null);
      if (p != null && mounted) setState(() => _profile = p);
      return;
    }
    // loyaltyCol, а не col — у сети заведений activeSessionId лежит в общем
    // на все точки профиле (chains/{chainId}/clients), см. bindToSession в
    // GuestLinkService.
    try {
      final snap = await AppScope.loyaltyCol('clients')
          .where('activeSessionId', isEqualTo: widget.sessionId)
          .limit(1)
          .get();
      if (snap.docs.isNotEmpty && mounted) {
        setState(() => _profile = ClientProfile.fromDoc(snap.docs.first));
      }
    } catch (_) {
      // Не нашли автоматически — кассир найдёт гостя по телефону.
    }
  }

  void _onPhoneChanged(String text) {
    if (!AppScope.isSaasMode) return;
    _debounce?.cancel();
    final q = text.trim();
    final digits = suggestDigits(q);
    final letters = q.replaceAll(RegExp(r'[\d\s()+\-]'), '');
    if (digits.length < 3 && letters.length < 2) {
      if (_suggest.isNotEmpty) setState(() => _suggest = const []);
      return;
    }
    final seq = ++_seq;
    _debounce = Timer(const Duration(milliseconds: 250), () async {
      List<PdGuest> found;
      try {
        found = await People.instance.searchGuests(q);
      } catch (_) {
        found = const [];
      }
      if (!mounted || seq != _seq) return;
      setState(() => _suggest = rankByPhone(found, q, (g) => g.phone).take(6).toList());
    });
  }

  /// Гость выбран из подсказок: профиль — по его uid (точнее, чем по номеру).
  Future<void> _pickGuest(PdGuest g) async {
    _seq++;
    setState(() {
      _busy = true;
      _error = null;
      _suggest = const [];
    });
    try {
      ClientProfile? found;
      final doc = await AppScope.loyaltyCol('clients').doc(g.uid).getSure();
      if (doc.exists) found = ClientProfile.fromDoc(doc);
      found ??= g.phone.isEmpty ? null : await _link.findByPhone(g.phone);
      if (!mounted) return;
      setState(() {
        _profile = found;
        if (found == null) _error = 'Профиль гостя не найден — попробуйте «Найти»';
      });
    } catch (e) {
      if (mounted) setState(() => _error = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _suggestTile(PdGuest g) {
    final q = _phone.text.trim();
    final shown = g.phone.isEmpty ? '' : formatPhone(g.phone);
    final range = matchedDigits(g.phone, suggestDigits(q));
    final spans = <TextSpan>[];
    var digitIndex = 0;
    for (final ch in shown.split('')) {
      final isDigit = RegExp(r'\d').hasMatch(ch);
      final hit = isDigit && range != null && digitIndex >= range.$1 && digitIndex < range.$2;
      if (isDigit) digitIndex++;
      spans.add(TextSpan(
        text: ch,
        style: hit ? TextStyle(color: AppColors.accent, fontWeight: FontWeight.w800) : null,
      ));
    }
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: _busy ? null : () => _pickGuest(g),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        child: Row(children: [
          CircleAvatar(
            radius: 15,
            backgroundColor: AppColors.accent.withValues(alpha: 0.14),
            child: Text(
              (g.name.trim().isEmpty ? 'Г' : g.name.trim().characters.first).toUpperCase(),
              style: TextStyle(color: AppColors.accent, fontSize: 13, fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
              Text(g.name.trim().isEmpty ? 'Гость без имени' : g.name.trim(),
                  maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: AppColors.textPrimary, fontSize: 13.5, fontWeight: FontWeight.w600)),
              if (shown.isNotEmpty)
                Text.rich(TextSpan(children: spans),
                    maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 13, fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          ),
          Icon(Icons.chevron_right, size: 18, color: AppColors.textMuted),
        ]),
      ),
    );
  }

  Future<void> _findByPhone() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final found = await _link.findByPhone(_phone.text.trim());
      if (!mounted) return;
      setState(() {
        _profile = found;
        if (found == null) _error = 'Гость с таким телефоном не найден';
      });
    } catch (e) {
      if (mounted) setState(() => _error = humanError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Гость сменил номер, но остался на том же устройстве/аккаунте
  /// приложения — переносим его бонусы и историю на новый номер:
  /// достаточно поменять поле phone на том же профиле (uid), бонусы
  /// и totalSpent уже привязаны к uid, а не к номеру.
  Future<void> _changePhone() async {
    if (_profile == null) return;
    final ctrl = TextEditingController();
    final newPhone = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Новый номер гостя'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(labelText: 'Новый телефон'),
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

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // Номер уже закреплён за другим профилем — перезаписать его тут
      // значило бы увести указатель «номер → гость» у того гостя.
      if (await _link.isPhoneTakenByOther(newPhone, _profile!.uid)) {
        if (mounted) {
          setState(() {
            _busy = false;
            _error = 'Этот номер уже у другого гостя — объедините профили в разделе «Гости»';
          });
        }
        return;
      }
      await _link.updateProfile(_profile!.uid, {'phone': newPhone});
      final refreshed = await _link.findByPhone(newPhone);
      if (mounted) {
        setState(() {
          _profile = refreshed ?? _profile;
          _busy = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = humanError(e);
        });
      }
    }
  }

  Future<void> _redeem(double amount) async {
    if (_profile == null || amount <= 0) return;
    setState(() => _busy = true);
    try {
      final applied = await _link.redeemBonuses(
        clientUid: _profile!.uid,
        sessionId: widget.sessionId,
        requested: amount,
      );
      if (!mounted) return;
      setState(() {
        _applied = applied;
        _busy = false;
      });
      widget.onApplied(applied, _profile!);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = humanError(e);
        });
      }
    }
  }

  /// Списать сумму, которую кассир вписал сам (1 бонус = 1 ₽), — в пределах
  /// лимита: баланс гостя и доля чека.
  void _redeemTyped() {
    final v = int.tryParse(_amount.text.trim()) ?? 0;
    if (v <= 0) {
      setState(() => _error = 'Впишите, сколько бонусов списать');
      return;
    }
    if (v > _limit) {
      setState(() => _error = 'Можно списать не больше ${rub(_limit)}');
      return;
    }
    setState(() => _error = null);
    _redeem(v.toDouble());
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.card_giftcard, color: AppColors.brass, size: 20),
              const SizedBox(width: 8),
              Text('Бонусы гостя',
                  style: TextStyle(color: AppColors.textPrimary, fontWeight: FontWeight.w600)),
              const Spacer(),
              if (_applied > 0)
                Text('Списано ${rub(_applied)}',
                    style: TextStyle(color: AppColors.success)),
            ],
          ),
          const SizedBox(height: 12),
          if (_profile == null) ...[
            Row(
              crossAxisAlignment: AppScope.isSaasMode ? CrossAxisAlignment.start : CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: TextField(
                    controller: _phone,
                    keyboardType: TextInputType.phone,
                    style: TextStyle(color: AppColors.textPrimary),
                    onChanged: _onPhoneChanged,
                    onSubmitted: (_) {
                      if (!_busy) _findByPhone();
                    },
                    decoration: InputDecoration(
                      labelText: 'Телефон гостя',
                      helperText: AppScope.isSaasMode ? 'или последние 4 цифры' : null,
                      helperMaxLines: 2,
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: Size(0, AppScope.isSaasMode ? 66 : 44)),
                  onPressed: _busy ? null : _findByPhone,
                  child: const Text('Найти'),
                ),
              ],
            ),
            if (_suggest.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                decoration: BoxDecoration(
                  color: AppColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                ),
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(mainAxisSize: MainAxisSize.min, children: [for (final g in _suggest) _suggestTile(g)]),
              ),
            ],
          ] else ...[
            // Кнопке задана явная небольшая ширина, а текст режем
            // многоточием — иначе длинное имя гостя выдавило бы кнопку.
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${_profile!.name.isEmpty ? 'Гость' : _profile!.name} · '
                        'уровень «${_profile!.tier}»',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            color: AppColors.textPrimary, fontSize: 13),
                      ),
                      Text(
                        'Баланс ${rub(_profile!.bonusBalance)}'
                        '${_profile!.phone.isEmpty ? '' : ' · ${_profile!.phone}'}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                TextButton(
                  style: TextButton.styleFrom(minimumSize: const Size(0, 36)),
                  onPressed: _busy ? null : _changePhone,
                  child: const Text('Сменить', style: TextStyle(fontSize: 12)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (_applied == 0) ...[
              Text(
                'Можно списать до ${rub(_limit)} '
                '(не более ${(widget.maxShare * 100).round()}% чека)',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                children: [
                  if (_limit >= 100)
                    OutlinedButton(onPressed: _busy ? null : () => _redeem(100), child: const Text('100 ₽')),
                  if (_limit >= 500)
                    OutlinedButton(onPressed: _busy ? null : () => _redeem(500), child: const Text('500 ₽')),
                  FilledButton(
                    onPressed: _busy || _limit <= 0 ? null : () => _redeem(_limit),
                    child: Text('Списать ${rub(_limit)}'),
                  ),
                ],
              ),
              // Своя сумма — только в ZalPOS (SaaS): общую кассу hookah-pos не меняем.
              if (AppScope.isSaasMode && _limit > 0) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _amount,
                        keyboardType: TextInputType.number,
                        inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(7)],
                        style: TextStyle(color: AppColors.textPrimary),
                        decoration: const InputDecoration(
                          labelText: 'Сколько бонусов списать',
                          helperText: '1 бонус = 1 ₽',
                          isDense: true,
                        ),
                        onSubmitted: (_) {
                          if (!_busy) _redeemTyped();
                        },
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
                      onPressed: _busy ? null : _redeemTyped,
                      child: const Text('Списать'),
                    ),
                  ],
                ),
              ],
            ],
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: Text(_error!, style: TextStyle(color: AppColors.danger, fontSize: 13)),
            ),
        ],
      ),
    );
  }
}
