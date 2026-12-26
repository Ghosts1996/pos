import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import '../../widgets/editor_parts.dart';
import '../../utils/table_label.dart';
import '../../services/birthday_service.dart';
import '../../services/firestore_service.dart';
import '../../build_info.dart';
import '../../utils/promo_policy.dart';
import '../../models/client_models.dart';
import '../../services/app_scope.dart';
import '../../services/venue_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/human_error.dart';
import '../../utils/adaptive.dart';
import '../../utils/parse.dart';
import '../../widgets/load_failed_view.dart';

/// Настройка порогов и процента кешбека программы лояльности гостя —
/// те же 5 уровней (Бронза/Серебро/Золото/Платина/Алмаз), что показаны
/// гостю в профиле (см. ClientProfile.tiers) и по которым касса начисляет
/// бонусы при закрытии чека (см. GuestLinkService.accrueBonuses).
///
/// Названия уровней зафиксированы: на них завязана раскраска в других
/// местах (KolibriColors.tierColor, GuestsScreen._tierColor — оба
/// переключаются по названию уровня). Редактируются только порог по сумме
/// визитов и сам процент кешбека.
class LoyaltySettingsScreen extends StatefulWidget {
  const LoyaltySettingsScreen({super.key});

  @override
  State<LoyaltySettingsScreen> createState() => _LoyaltySettingsScreenState();
}

class _LoyaltySettingsScreenState extends State<LoyaltySettingsScreen> {
  final _doc = AppScope.col('settings').doc('loyalty');
  bool _excludeTobacco = PromoPolicy.excludeTobacco;

  Future<void> _setExcludeTobacco(bool v) async {
    // SaaS: бонусы на весь чек вместе с кальянами — решение заведения. Перед
    // включением — предупреждение о законе и подтверждение; время решения
    // записывается в настройки (excludeTobaccoOffAt).
    if (kSaasMode && !v && !await _confirmTobaccoBonuses()) return;
    setState(() => _excludeTobacco = v);
    try {
      await PromoPolicy.save(v);
      if (kSaasMode) {
        await _doc.set({
          if (!v) 'excludeTobaccoOffAt': FieldValue.serverTimestamp(),
          if (v) 'excludeTobaccoOnAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _excludeTobacco = !v);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Не удалось сохранить: ${humanError(e, lower: true)}')));
    }
  }
  Future<bool> _confirmTobaccoBonuses() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Бонусы и скидки на кальяны'),
        content: const SingleChildScrollView(
          child: Text(
            'Бонусы будут начисляться со всего чека, включая кальяны, а скидки по картам и акциям '
            'и оплата бонусами — действовать и на них.\n\n'
            'Закон запрещает стимулировать продажу табака, никотинсодержащей продукции и кальянов, '
            'в том числе скидками и бонусами (ст. 16 Федерального закона № 15-ФЗ). За нарушение — '
            'штраф по ст. 14.3.1 КоАП РФ.\n\n'
            'Включая настройку, заведение подтверждает, что приняло это решение самостоятельно и '
            'отвечает за соблюдение закона. Выключить можно в любой момент.',
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Понимаю, включить')),
        ],
      ),
    );
    return ok == true;
  }

  bool _accrualOff = false;
  int _burnDays = 0; // 0 — бонусы не сгорают
  double _birthday = 0; // 0 — подарка нет
  int _birthdayDays = 0; // 0 — подарок не сгорает

  void _read(Map<String, dynamic>? d) {
    BirthdayService.apply(d);
    ClientProfile.accrualOff = _accrualOff = d?['accrualOff'] == true;
    _burnDays = (d?['bonusDays'] as num?)?.toInt() ?? 0;
    _birthday = BirthdayService.giftBonus;
    _birthdayDays = BirthdayService.giftDays;
  }

  /// Записать настройку сразу; не вышло — вернуть, как было.
  Future<void> _put(Map<String, Object?> patch, VoidCallback change) async {
    final was = (_accrualOff, _burnDays, _birthday, _birthdayDays);
    setState(change);
    try {
      await FirestoreService.settled(_doc.set(patch, SetOptions(merge: true)));
      ClientProfile.accrualOff = _accrualOff;
      BirthdayService.giftBonus = _birthday;
      BirthdayService.giftDays = _birthdayDays;
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _accrualOff = was.$1;
        _burnDays = was.$2;
        _birthday = was.$3;
        _birthdayDays = was.$4;
      });
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Не удалось сохранить: ${humanError(e, lower: true)}')));
    }
  }

  Future<int?> _askNumber(String title, String label, {required int value, required int min, required int max}) =>
      showDialog<int>(
          context: context, builder: (_) => _NumberDialog(title: title, label: label, value: value, min: min, max: max));

  Future<void> _setBurn(bool on) async {
    if (!on) return _put({'bonusDays': 0, 'bonusDaysAt': FieldValue.serverTimestamp()}, () => _burnDays = 0);
    final v = await _askNumber('Когда сгорают бонусы', 'Дней без визита', value: _burnDays == 0 ? 180 : _burnDays, min: 14, max: 1095);
    if (v == null) return;
    // Срок идёт со дня включения: у давних гостей бонусы разом не сгорят.
    await _put({'bonusDays': v, 'bonusDaysAt': FieldValue.serverTimestamp()}, () => _burnDays = v);
  }

  Future<void> _setBirthday(bool on) async {
    if (!on) return _put({'birthdayBonus': 0}, () => _birthday = 0);
    final v = await _askNumber('Подарок ко дню рождения', 'Сколько бонусов дарить',
        value: _birthday > 0 ? _birthday.round() : 300, min: 1, max: BirthdayService.maxBonus.round());
    if (v != null) await _put({'birthdayBonus': v}, () => _birthday = v.toDouble());
  }

  Future<void> _setGiftBurn(bool on) async {
    if (!on) return _put({'birthdayDays': 0}, () => _birthdayDays = 0);
    final v = await _askNumber('Срок подарка', 'Через сколько дней сгорает',
        value: _birthdayDays == 0 ? 30 : _birthdayDays, min: 7, max: 365);
    if (v != null) await _put({'birthdayDays': v}, () => _birthdayDays = v);
  }

  static String _days(int n) => '$n ${pluralRu(n, 'день', 'дня', 'дней')}';

  Widget _toggle(String key, String title, String subtitle, bool value, ValueChanged<bool> onChanged) => SwitchListTile(
        key: ValueKey(key),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        value: value,
        onChanged: onChanged,
        title: Text(title),
        subtitle: Text(subtitle, style: TextStyle(fontSize: 13, color: AppColors.textMuted)),
      );

  Widget _row(Widget row) => Padding(padding: const EdgeInsets.symmetric(horizontal: 16), child: row);

  List<Widget> _bonusSections() => [
        EditorSection(title: 'Бонусы за визит', padding: const EdgeInsets.symmetric(vertical: 6), children: [
          _toggle(
              'loy-accrual',
              'Начислять бонусы',
              _accrualOff
                  ? 'Выключено: новые бонусы не начисляются. Накопленные гости могут потратить.'
                  : 'После оплаты гость получает процент своего уровня — уровни ниже.',
              !_accrualOff,
              (v) => _put({'accrualOff': !v}, () => _accrualOff = !v)),
          _toggle(
              'loy-burn',
              'Бонусы сгорают',
              _burnDays > 0
                  ? 'Если гость не приходил ${_days(_burnDays)}. За неделю он увидит предупреждение в приложении.'
                  : 'Выключено: бонусы хранятся без срока.',
              _burnDays > 0,
              _setBurn),
          if (_burnDays > 0)
            _row(EditorRow(label: 'Срок без визита', value: _days(_burnDays), last: true, onTap: () => _setBurn(true))),
        ]),
        EditorSection(title: 'День рождения', padding: const EdgeInsets.symmetric(vertical: 6), children: [
          _toggle(
              'loy-birthday',
              'Дарить бонусы',
              _birthday > 0
                  ? 'За ${BirthdayService.daysBefore} дня до праздника — раз в год, гостю, который уже был у вас. Придёт уведомление '
                      'в приложении, а в сам день — поздравление.'
                  : 'Выключено. Гость получит бонусы и поздравление в приложении.',
              _birthday > 0,
              _setBirthday),
          if (_birthday > 0) ...[
            _row(EditorRow(label: 'Подарок', value: bonusesLabel(_birthday), onTap: () => _setBirthday(true))),
            _toggle(
                'loy-gift-burn',
                'Подарок сгорает',
                _birthdayDays > 0 ? 'Непотраченное сгорит через ${_days(_birthdayDays)}.' : 'Выключено: подарок без срока.',
                _birthdayDays > 0,
                _setGiftBurn),
            if (_birthdayDays > 0)
              _row(EditorRow(label: 'Срок подарка', value: _days(_birthdayDays), onTap: () => _setGiftBurn(true))),
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: EditorHint('Дату гость один раз вписывает в профиле приложения. Со слов гостя — вы: Админ → «Гости», меню гостя → «День рождения».'),
            ),
          ],
        ]),
      ];

  bool _loading = true;

  /// Настройки не пришли: форму не показываем — «Сохранить» записало бы
  /// поверх настоящих значения по умолчанию.
  Object? _loadError;
  bool _saving = false;
  String? _error;

  late final List<({String name, TextEditingController from, TextEditingController cashback})>
      _rows;

  @override
  void initState() {
    super.initState();
    // Стартуем с того, что уже загружено в памяти (см. loadLoyaltyTierSettings
    // в app_bootstrap.dart) — на экране сразу видно то же самое, что кассир
    // видит в профиле гостя, а не дефолт, который сейчас может быть уже
    // переопределён. _load() ниже всё равно перечитает документ явно —
    // это просто мгновенная стартовая картинка, не финальная.
    _rows = ClientProfile.tiers
        .map((t) => (
              name: t.name,
              from: TextEditingController(text: _numStr(t.from)),
              cashback: TextEditingController(text: _numStr(t.cashback)),
            ))
        .toList();
    _load();
  }

  @override
  void dispose() {
    for (final r in _rows) {
      r.from.dispose();
      r.cashback.dispose();
    }
    super.dispose();
  }

  static String _numStr(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  Future<void> _load() async {
    try {
      final snap = await _doc.get();
      PromoPolicy.apply(snap.data());
      if (mounted) {
        setState(() {
          _excludeTobacco = PromoPolicy.excludeTobacco;
          _read(snap.data());
        });
      }
      final raw = snap.data()?['tiers'];
      if (raw is List) {
        for (final item in raw) {
          if (item is! Map) continue;
          final name = item['name'] as String?;
          final rowIndex = _rows.indexWhere((r) => r.name == name);
          if (rowIndex == -1) continue;
          final row = _rows[rowIndex];
          row.from.text = _numStr((item['from'] as num?)?.toDouble() ?? 0);
          row.cashback.text = _numStr((item['cashback'] as num?)?.toDouble() ?? 0);
        }
      }
    } catch (e) {
      _loadError = e;
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    setState(() => _error = null);
    final parsed = <({String name, double from, double cashback})>[];
    for (final r in _rows) {
      final from = parseNumber(r.from.text.replaceAll(',', '.').trim());
      if (from == null || from < 0) {
        setState(() => _error = 'Порог уровня «${r.name}» должен быть числом от 0');
        return;
      }
      final cashback = parseNumber(r.cashback.text.replaceAll(',', '.').trim());
      if (cashback == null || cashback < 0 || cashback > 100) {
        setState(() => _error = 'Кешбэк уровня «${r.name}» должен быть от 0 до 100%');
        return;
      }
      parsed.add((name: r.name, from: from, cashback: cashback));
    }
    // Пороги растут от уровня к уровню — иначе прогресс-бар в профиле
    // гостя и подсказка "сколько осталось до следующего уровня" считались
    // бы неправильно (см. ClientProfile.tierProgress/toNextTier).
    for (var i = 1; i < parsed.length; i++) {
      if (parsed[i].from <= parsed[i - 1].from) {
        setState(() => _error =
            'Порог уровня «${parsed[i].name}» должен быть больше порога «${parsed[i - 1].name}»');
        return;
      }
    }

    setState(() => _saving = true);
    try {
      final tiersMap = parsed
          .map((t) => {'name': t.name, 'from': t.from, 'cashback': t.cashback})
          .toList();
      await _doc.set({'tiers': tiersMap}, SetOptions(merge: true));
      // Применяем сразу — без этого касса начислила бы бонус по старым
      // цифрам вплоть до перезапуска приложения.
      ClientProfile.applyTiers(tiersMap);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('Сохранено')));
      }
    } catch (e) {
      if (mounted) setState(() => _error = 'Не удалось сохранить: ${humanError(e, lower: true)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final failed = _loadError;
    if (failed != null) {
      return LoadFailedScaffold(
        title: 'Программа лояльности',
        error: failed,
        onRetry: () {
          setState(() {
            _loadError = null;
            _loading = true;
          });
          _load();
        },
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Программа лояльности')),
      body: CenteredBody(
        maxWidth: Breakpoints.form,
        child: _loading
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  Text(
                    'Уровень гостя считается по сумме ВСЕХ его закрытых чеков за всё '
                    'время. Процент кешбэка начисляется бонусами при оплате — '
                    '1 бонус = 1 ₽.',
                    style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                  ),
                  const SizedBox(height: 8),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: _excludeTobacco,
                    onChanged: _setExcludeTobacco,
                    title: Text(kSaasMode ? 'Без скидок и бонусов на позиции 18+' : 'Без скидок и бонусов на кальяны'),
                    subtitle: Text(
                      _excludeTobacco
                          ? '${!kSaasMode || VenueService.instance.terms.isHookah ? 'Кальяны и табак' : 'Никотинсодержащие позиции'} не получают скидку по картам и акциям, на них не '
                              'начисляются и ими не оплачиваются бонусы — так требует закон о '
                              'запрете стимулирования продажи табака (ст. 16 № 15-ФЗ).'
                          : kSaasMode
                              ? 'Выключено: бонусы начисляются со всего чека, скидки и оплата бонусами '
                                  'действуют и на кальяны. Решение и ответственность за соблюдение '
                                  'ст. 16 № 15-ФЗ — на заведении.'
                              : 'Выключено: скидки и бонусы действуют и на кальяны. Допустимо, только '
                                  'если в них нет табака и никотина — ответственность на заведении.',
                      style: TextStyle(fontSize: 12, color: _excludeTobacco ? AppColors.textMuted : AppColors.warning),
                    ),
                  ),
                  if (kSaasMode) ...[const SizedBox(height: 12), ..._bonusSections()],
                  const SizedBox(height: 16),
                  for (final r in _rows) ...[
                    Text(r.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: r.from,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            decoration: const InputDecoration(labelText: 'От, ₽'),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: TextField(
                            controller: r.cashback,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            decoration: const InputDecoration(labelText: 'Кешбэк, %'),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                  ],
                  if (_error != null) ...[
                    Text(_error!, style: TextStyle(color: AppColors.danger)),
                    const SizedBox(height: 12),
                  ],
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('Сохранить'),
                  ),
                ],
              ),
      ),
    );
  }
}

class _NumberDialog extends StatefulWidget {
  final String title, label;
  final int value, min, max;
  const _NumberDialog(
      {required this.title, required this.label, required this.value, required this.min, required this.max});

  @override
  State<_NumberDialog> createState() => _NumberDialogState();
}

class _NumberDialogState extends State<_NumberDialog> {
  late final _ctrl = TextEditingController(text: '${widget.value}');
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _ok() {
    final v = int.tryParse(_ctrl.text.replaceAll(RegExp(r'\s'), ''));
    if (v == null || v < widget.min || v > widget.max) {
      setState(() => _error = 'Число от ${widget.min} до ${widget.max}');
      return;
    }
    Navigator.pop(context, v);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: Text(widget.title),
        content: TextField(
          controller: _ctrl,
          autofocus: true,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(
              labelText: widget.label, helperText: 'От ${widget.min} до ${widget.max}', errorText: _error),
          onSubmitted: (_) => _ok(),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(onPressed: _ok, child: const Text('Сохранить')),
        ],
      );
}
