import 'package:flutter/material.dart';
import '../../utils/hourly.dart';
import 'hourly_settings_screen.dart';
import '../../build_info.dart';
import '../../models/venue_models.dart';
import '../../services/gateway_api.dart';
import '../../services/venue_service.dart';
import '../../services/wallet_service.dart';
import '../../theme/app_colors.dart';
import '../../utils/adaptive.dart';
import '../../utils/ru_requisites.dart';
import '../../widgets/load_failed_view.dart';
import '../../utils/parse.dart';

/// Профиль заведения: часы, адрес, правила, FAQ и «счастливые часы».
///
/// Всё, что здесь записано, видит гость в приложении и используют
/// ИИ-агенты как базу знаний — консьерж перестаёт выдумывать режим работы.
class VenueProfileScreen extends StatefulWidget {
  const VenueProfileScreen({super.key});

  @override
  State<VenueProfileScreen> createState() => _VenueProfileScreenState();
}

class _VenueProfileScreenState extends State<VenueProfileScreen> {
  final _service = VenueService.instance;

  VenueProfile _profile = const VenueProfile();
  final _name = TextEditingController();
  final _address = TextEditingController();
  final _phone = TextEditingController();
  final _about = TextEditingController();
  final _rules = TextEditingController();
  final _lat = TextEditingController();
  final _refInviter = TextEditingController();
  final _refInvitee = TextEditingController();
  bool _referralEnabled = true;
  bool _kegs = false;
  bool _journals = true;
  bool _tobaccoShelf = true;
  bool _barShelf = true;
  bool _serveMarks = true;
  bool _mailReceipts = true;
  // Депозиты и долги гостей (settings/wallet) — отдельные выключатели.
  bool _deposits = false;
  bool _debts = false;
  bool _walletLoaded = false;
  // Почасовая оплата (settings/hourly).
  bool _hourly = false;
  bool _hourlyLoaded = false;
  final _lon = TextEditingController();
  final _sellerName = TextEditingController();
  final _sellerInn = TextEditingController();
  final _sellerOgrn = TextEditingController();
  final _sellerAddress = TextEditingController();
  final _hours = <int, TextEditingController>{};

  bool _loading = true;
  Object? _loadError;
  bool _cloudFunctions = false;
  String _venueType = VenueTerms.hookah;
  bool _hookah = true;
  bool _tipsEnabled = true;
  bool _tipsTeamEnabled = true;
  bool _guestSbpPay = false;
  bool _deliveryEnabled = false;

  /// Итог сверки реквизитов с ЕГРЮЛ/ЕГРИП ФНС (через шлюз в РФ).
  bool _sellerChecking = false;
  String? _sellerCheckText;
  bool _sellerCheckBad = false;
  String _sellerCheckName = '';

  static const _days = ['Пн', 'Вт', 'Ср', 'Чт', 'Пт', 'Сб', 'Вс'];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final VenueProfile p;
    try {
      p = await _service.load();
    } catch (e) {
      // SaaS: нет связи и копии профиля на устройстве — не крутим загрузку
      // вечно и не открываем пустой профиль (иначе «Сохранить» затёрло бы
      // настоящий).
      if (!kSaasMode) rethrow;
      if (mounted) setState(() => _loadError = e);
      return;
    }
    if (kSaasMode) {
      final w = await WalletSettings.loadFeatures();
      _deposits = w.deposits;
      _debts = w.debts;
      _walletLoaded = true;
      _hourly = (await HourlySettings.load()).enabled;
      _hourlyLoaded = true;
    }
    _profile = p;
    _name.text = p.name;
    _address.text = p.address;
    _phone.text = p.phone;
    _about.text = p.about;
    _rules.text = p.rules;
    _lat.text = p.lat == 0 ? '' : p.lat.toString();
    _lon.text = p.lon == 0 ? '' : p.lon.toString();
    _cloudFunctions = p.cloudFunctionsEnabled;
    _venueType = p.venueType;
    _hookah = p.terms.isHookah;
    _tipsEnabled = p.tipsEnabled;
    _tipsTeamEnabled = p.tipsTeamEnabled;
    _referralEnabled = p.referralEnabled;
    _kegs = p.showKegs;
    _journals = p.showJournals;
    _tobaccoShelf = p.tobaccoShelfEnabled ?? true;
    _barShelf = p.showBarShelf;
    _serveMarks = p.showServeMarks;
    _mailReceipts = p.mailReceipts;
    _refInviter.text = p.referralInviterBonus.toStringAsFixed(0);
    _refInvitee.text = p.referralInviteeBonus.toStringAsFixed(0);
    _guestSbpPay = p.guestSbpPay;
    _deliveryEnabled = p.deliveryEnabled;
    _sellerName.text = p.sellerName;
    _sellerInn.text = p.sellerInn;
    _sellerOgrn.text = p.sellerOgrn;
    _sellerAddress.text = p.sellerAddress;
    for (var i = 1; i <= 7; i++) {
      _hours[i] = TextEditingController(text: p.workingHours[i] ?? '');
    }
    if (mounted) setState(() => _loading = false);
  }

  /// Бонус из поля: целое 0…100 000, пусто или ошибка — прежнее значение.
  static double _bonusField(TextEditingController c, double fallback) {
    final n = int.tryParse(c.text.replaceAll(RegExp(r'\s'), ''));
    return (n == null || n < 0 || n > 100000) ? fallback : n.toDouble();
  }

  String get _innDigits => _sellerInn.text.replaceAll(RegExp(r'\D'), '');
  String get _ogrnDigits => _sellerOgrn.text.replaceAll(RegExp(r'\D'), '');

  /// Сверка с ЕГРЮЛ/ЕГРИП: такой ИНН есть, ОГРН совпадает, деятельность
  /// не прекращена. Возвращает false, только если реестр точно против;
  /// ФНС не ответила — не мешаем (контрольные цифры уже проверены).
  Future<bool> _checkSeller() async {
    setState(() {
      _sellerChecking = true;
      _sellerCheckText = null;
    });
    var ok = true;
    try {
      final r = await GatewayApi.post('checkSeller', {'inn': _innDigits, 'ogrn': _ogrnDigits});
      final status = r['status'];
      ok = status != 'problem';
      _sellerCheckBad = !ok;
      _sellerCheckName = status == 'ok' ? (r['name'] ?? '').toString() : '';
      _sellerCheckText = '${status == 'ok' ? '✓ ' : status == 'problem' ? '✗ ' : ''}${r['message'] ?? ''}';
    } catch (e) {
      _sellerCheckBad = false;
      _sellerCheckName = '';
      _sellerCheckText = 'Не удалось сверить с ФНС: $e. Контрольные цифры верные.';
    }
    if (mounted) setState(() => _sellerChecking = false);
    return ok;
  }

  Future<void> _save() async {
    // Реквизиты видит гость — выдуманные не сохраняем. Пустые — можно:
    // тогда доставка и онлайн-оплата у гостей просто выключены.
    final hasRequisites = _innDigits.isNotEmpty || _ogrnDigits.isNotEmpty;
    if (hasRequisites && !requisitesValid(_innDigits, _ogrnDigits)) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Проверьте ИНН и ОГРН в «Реквизитах продавца» — с ошибкой их сохранить нельзя')));
      return;
    }
    final requisitesChanged = _innDigits != _profile.sellerInn || _ogrnDigits != _profile.sellerOgrn;
    if (kSaasMode && hasRequisites && requisitesChanged && !await _checkSeller()) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(_sellerCheckText ?? 'Реквизиты не нашлись в реестре ФНС')));
      }
      return;
    }
    if (!mounted) return;
    final updated = _profile.copyWith(
      name: _name.text.trim(),
      address: _address.text.trim(),
      phone: _phone.text.trim(),
      about: _about.text.trim(),
      rules: _rules.text.trim(),
      lat: parseNumber(_lat.text.trim().replaceAll(',', '.')) ?? 0,
      lon: parseNumber(_lon.text.trim().replaceAll(',', '.')) ?? 0,
      cloudFunctionsEnabled: _cloudFunctions,
      venueType: _venueType,
      hookahEnabled: _hookah,
      tipsEnabled: _tipsEnabled,
      tipsTeamEnabled: _tipsTeamEnabled,
      referralEnabled: _referralEnabled,
      kegsEnabled: kSaasMode ? _kegs : null,
      journalsEnabled: kSaasMode ? _journals : null,
      tobaccoShelfEnabled: kSaasMode ? _tobaccoShelf : null,
      barShelfEnabled: kSaasMode ? _barShelf : null,
      serveMarksEnabled: kSaasMode ? _serveMarks : null,
      receiptByEmail: kSaasMode ? _mailReceipts : null,
      referralInviterBonus: _bonusField(_refInviter, _profile.referralInviterBonus),
      referralInviteeBonus: _bonusField(_refInvitee, _profile.referralInviteeBonus),
      guestSbpPay: _guestSbpPay,
      deliveryEnabled: _deliveryEnabled,
      sellerName: _sellerName.text.trim(),
      sellerInn: _sellerInn.text.replaceAll(RegExp(r'\D'), ''),
      sellerOgrn: _sellerOgrn.text.replaceAll(RegExp(r'\D'), ''),
      sellerAddress: _sellerAddress.text.trim(),
      workingHours: {
        for (var i = 1; i <= 7; i++)
          if (_hours[i]!.text.trim().isNotEmpty) i: _hours[i]!.text.trim(),
      },
    );
    try {
      await _service.save(updated);
      if (kSaasMode && _walletLoaded && (_deposits != WalletSettings.depositsOn || _debts != WalletSettings.debtsOn)) {
        await WalletSettings.setFeatures(deposits: _deposits, debts: _debts);
      }
      if (kSaasMode && _hourlyLoaded && _hourly != HourlySettings.enabled) {
        await HourlySettings.save(enabled: _hourly);
      }
    } catch (_) {
      // Ошибку сохранения показываем: иначе кажется, что всё сохранилось.
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Не удалось сохранить — проверьте интернет')));
      }
      return;
    }
    _profile = updated;
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Профиль сохранён')));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loadError != null) {
      return LoadFailedScaffold(
        title: 'Профиль заведения',
        error: _loadError!,
        onRetry: () {
          setState(() => _loadError = null);
          _load();
        },
      );
    }
    if (_loading) return const Scaffold(body: Center(child: CircularProgressIndicator()));

    return Scaffold(
      appBar: AppBar(
        title: const Text('Профиль заведения'),
        actions: [IconButton(onPressed: _save, tooltip: 'Сохранить', icon: const Icon(Icons.save))],
      ),
      body: CenteredBody(
        maxWidth: Breakpoints.form,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            TextField(controller: _name, decoration: const InputDecoration(labelText: 'Название')),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              isExpanded: true,
              initialValue: _venueType,
              decoration: InputDecoration(
                labelText: 'Тип заведения',
                helperText: 'От него зависят слова в приложении гостя: кто обслуживает стол — '
                    '${kSaasMode && !_hookah ? 'официант или бармен' : 'официант, бармен или кальянщик'}.',
                helperMaxLines: 3,
              ),
              items: [
                for (final t in VenueTerms.types)
                  DropdownMenuItem(value: t, child: Text(VenueTerms.typeLabel(t))),
              ],
              // Сменили тип — кальяны по умолчанию для него; поправить
              // можно переключателем ниже (ресторан с кальянами и т. п.).
              onChanged: (v) => setState(() {
                _venueType = v ?? VenueTerms.hookah;
                _hookah = _venueType == VenueTerms.hookah;
              }),
            ),
            const SizedBox(height: 8),
            const Text('Функции', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _hookah,
              onChanged: (v) => setState(() => _hookah = v),
              title: Text(kSaasMode ? 'Лаунж-зона: вызов мастера и таймеры' : 'Заведение с кальянами'),
              subtitle: Text(_hookah
                  ? 'У гостя за столом есть кнопки «Позвать кальянщика», «Поменять угли» и '
                      '«Перезабивка», на кассе — перезабивка и напоминания про угли.'
                  : kSaasMode
                      ? 'У гостя за столом «Позвать официанта» и «Счёт». Включите, если в заведении есть '
                          'лаунж-зона с мастером.'
                      : 'Кальянных кнопок у гостя нет: только «Позвать официанта» и «Счёт». '
                          'Включите, если подаёте кальяны.'),
            ),
            // Разделы меню персонала, нужные не каждому заведению: выключены —
            // их нет в меню кассы, чтобы не мешали.
            if (kSaasMode && _hookah)
              SwitchListTile(
                key: const Key('tobacco-shelf-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _tobaccoShelf,
                onChanged: (v) => setState(() => _tobaccoShelf = v),
                title: const Text('Полка миксов'),
                subtitle: Text(
                  'Раздел в меню персонала: банки на полке по фото и подбор миксов из того, что есть. '
                  'Выключите — раздела не будет в меню кассы.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode)
              SwitchListTile(
                key: const Key('serve-marks'),
                contentPadding: EdgeInsets.zero,
                value: _serveMarks,
                onChanged: (v) => setState(() => _serveMarks = v),
                title: const Text('Отметка «Подано» в счёте'),
                subtitle: Text(
                  'Кружок слева у каждого блюда: отдали гостю — нажали, строка позеленела. '
                  'Видно, что ещё не принесли, без экрана кухни.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode)
              SwitchListTile(
                key: const Key('mail-receipts'),
                contentPadding: EdgeInsets.zero,
                value: _mailReceipts,
                onChanged: (v) => setState(() => _mailReceipts = v),
                title: const Text('Чек гостю на почту'),
                subtitle: Text(
                  _profile.receiptMailReady
                      ? 'Гость вписал почту в приложении или назвал кассиру, и после оплаты чек приходит письмом с почты вашего заведения.'
                      : 'Сначала подключите почту заведения: на сайте zalpos.ru → кабинет → «Настройки» → «Почта для чеков». Чеки уходят с неё.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode)
              SwitchListTile(
                key: const Key('bar-shelf-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _barShelf,
                onChanged: (v) => setState(() => _barShelf = v),
                title: const Text('Барная полка'),
                subtitle: Text(
                  'Раздел в меню персонала: бутылки на полке по фото, коктейли из того, что есть, '
                  'вино к блюду и «Библия бармена». Без бара — выключите.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode)
              SwitchListTile(
                key: const Key('kegs-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _kegs,
                onChanged: (v) => setState(() => _kegs = v),
                title: const Text('Разливное пиво (кеги на кране)'),
                subtitle: Text(
                  'Раздел «Кеги на кране» в меню персонала: подключение кеги по коду «Честного знака» '
                  'и остаток. Нет разливного — оставьте выключенным.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode)
              SwitchListTile(
                key: const Key('journals-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _journals,
                onChanged: (v) => setState(() => _journals = v),
                title: const Text('Журналы и чек-листы смены'),
                subtitle: Text(
                  'Осмотр сотрудников, температура холодильников, фритюр, проба блюд, открытие и закрытие смены. '
                  'Бланки за месяц — в кабинете, «Команда».',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode) ...[
              SwitchListTile(
                key: const Key('deposits-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _deposits,
                onChanged: (v) => setState(() => _deposits = v),
                title: const Text('Депозиты гостей'),
                subtitle: Text(
                  'Гость вносит деньги заранее и платит ими счёт. Остаток видит в приложении. '
                  'Подробные настройки — «Депозиты и долги».',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
              SwitchListTile(
                key: const Key('hourly-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _hourly,
                onChanged: (v) => setState(() => _hourly = v),
                title: const Text('Почасовая оплата'),
                subtitle: Text(
                  'Кабинки и услуги по часам (караоке, бильярд): своя цена часа, следующий час касса добавляет '
                  'в счёт сама. За обычные столы плата за время не берётся. Выключите — часы не начисляются.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
              if (_hourly)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: OutlinedButton.icon(
                    key: const Key('hourly-open'),
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                    onPressed: () async {
                      // Включили только что — сначала сохраняем, чтобы касса знала.
                      if (_hourly != HourlySettings.enabled) {
                        try {
                          await HourlySettings.save(enabled: true);
                        } catch (_) {}
                      }
                      if (!context.mounted) return;
                      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const HourlySettingsScreen()));
                    },
                    icon: const Icon(Icons.schedule),
                    label: const Text('Кабинки и цена часа'),
                  ),
                ),
              SwitchListTile(
                key: const Key('debts-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _debts,
                onChanged: (v) => setState(() => _debts = v),
                title: const Text('Счёт в долг'),
                subtitle: Text(
                  'Администратор или управляющий закрывает счёт в долг по PIN, в пределах лимита гостя. '
                  'Выключите — кнопки «В долг» на кассе не будет.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            ],
            const SizedBox(height: 12),
            TextField(controller: _address, decoration: const InputDecoration(labelText: 'Адрес')),
            const SizedBox(height: 12),
            TextField(
              controller: _phone,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(labelText: 'Телефон'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _about,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'О заведении',
                helperText: 'Пара предложений для приложения гостя и для ИИ',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _rules,
              maxLines: 5,
              decoration: const InputDecoration(
                labelText: 'Правила заведения',
                hintText: 'Вход с 18 лет\n'
                    'Депозит на компанию от 6 человек\n'
                    'Со своим алкоголем нельзя',
                helperText: 'Каждое правило с новой строки. Гость видит их в '
                    'приложении на вкладке «Мой стол» — изменения появляются '
                    'сразу, как сохраните.',
                helperMaxLines: 3,
              ),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _lat,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                    decoration: const InputDecoration(labelText: 'Широта (lat)', hintText: '55.7558'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: _lon,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                    decoration: const InputDecoration(labelText: 'Долгота (lon)', hintText: '37.6173'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              'Координаты заведения — по ним ИИ-помощник гостя смотрит погоду и '
              'учитывает её в советах. Найдите точку на Яндекс.Картах или Google '
              'Maps: координаты показаны при долгом нажатии на точку.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),

            const Divider(height: 32),
            const Text('Чаевые', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _tipsEnabled,
              onChanged: (v) => setState(() => _tipsEnabled = v),
              title: const Text('Гости оставляют чаевые в приложении'),
              subtitle: Text(
                'Гость выбирает, кому из смены оставить чаевые, и добавляет их к '
                'счёту — касса возьмёт их вместе с оплатой. В выручку и чек они не '
                'входят, а в «Зарплате» видны у каждого сотрудника. Список смены — '
                'те, кто нажал «Начать смену».',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            ),
            if (_tipsEnabled)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _tipsTeamEnabled,
                onChanged: (v) => setState(() => _tipsTeamEnabled = v),
                title: const Text('Вариант «Всей смене»'),
                subtitle: Text(
                  'Сумма делится поровну между всеми, кто был на смене, — включая '
                  'кухню и бар.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            if (kSaasMode) ...[
              const Divider(height: 32),
              const Text('Пригласить друга', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              SwitchListTile(
                key: const Key('referral-enabled'),
                contentPadding: EdgeInsets.zero,
                value: _referralEnabled,
                onChanged: (v) => setState(() => _referralEnabled = v),
                title: const Text('Гости приглашают друзей за бонусы'),
                subtitle: Text(
                  'У гостя в приложении — свой код. Друг вводит его до первого визита; '
                  'после первого оплаченного счёта бонусы получают оба. Выключите — '
                  'карточка «Пригласить друга» пропадёт у гостей, новые коды не примутся.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
              if (_referralEnabled)
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const Key('referral-invitee'),
                        controller: _refInvitee,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'Другу, бонусов'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        key: const Key('referral-inviter'),
                        controller: _refInviter,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: 'Пригласившему, бонусов'),
                      ),
                    ),
                  ],
                ),
              const Divider(height: 32),
            ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _deliveryEnabled,
              onChanged: (v) => setState(() => _deliveryEnabled = v),
              title: const Text('Заказы с собой и доставка'),
              subtitle: Text(
                'Кнопка в шапке зала: заказ без стола, статусы «Принят → Готовится → У курьера → Доставлен». '
                'Включение и выключение сразу видно на всех кассах.',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: _guestSbpPay,
              onChanged: (v) => setState(() => _guestSbpPay = v),
              title: const Text('Гость оплачивает онлайн из приложения'),
              subtitle: Text(
                'Счёт за столом и заказ доставки или с собой: гость платит из своего банка, '
                'персоналу приходит «Оплачено онлайн», касса подставляет сумму при закрытии. '
                'Банк подключается в Настройки → Интеграции → «Онлайн-оплата гостей»: '
                'Т-Банк, Сбербанк, Альфа-Банк, ВТБ, МТС Банк, Райффайзенбанк, Робокасса или другой банк. '
                'Кнопка оплаты появится у гостей, только когда банк '
                'подтвердит реквизиты («Сохранить и проверить подключение») и ниже заполнены реквизиты продавца.'
                '${_guestSbpPay && VenueService.instance.cached.onlinePay.isEmpty ? '\n⚠ Банк ещё не подключён или не проверен — гости не увидят кнопку оплаты.' : ''}',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12),
              ),
            ),
            const SizedBox(height: 12),
            const Text('Реквизиты продавца', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(
              'Их видит гость перед заказом и оплатой из приложения — так требует закон «О защите прав '
              'потребителей». Без них заказ доставки и онлайн-оплата у гостей недоступны.',
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _sellerName,
              decoration: const InputDecoration(labelText: 'Продавец', hintText: 'ООО «Лето» или ИП Иванов Иван Иванович'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _sellerInn,
              keyboardType: TextInputType.number,
              maxLength: 12,
              onChanged: (_) => setState(() => _sellerCheckText = null),
              decoration: InputDecoration(
                labelText: 'ИНН',
                helperText: '10 цифр у организации, 12 у ИП',
                errorText: _innDigits.length >= 10 ? innProblem(_innDigits) : null,
                errorMaxLines: 2,
                counterText: '',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _sellerOgrn,
              keyboardType: TextInputType.number,
              maxLength: 15,
              onChanged: (_) => setState(() => _sellerCheckText = null),
              decoration: InputDecoration(
                labelText: 'ОГРН или ОГРНИП',
                helperText: '13 цифр у организации, 15 у ИП',
                errorText: _ogrnDigits.length >= 13 ? ogrnProblem(_ogrnDigits, inn: _innDigits) : null,
                errorMaxLines: 2,
                counterText: '',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _sellerAddress,
              decoration: const InputDecoration(labelText: 'Адрес продавца', hintText: 'Юридический адрес или адрес регистрации ИП'),
            ),
            if (kSaasMode) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: _sellerChecking || !requisitesValid(_innDigits, _ogrnDigits) ? null : _checkSeller,
                  icon: _sellerChecking
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.verified_outlined, size: 18),
                  label: const Text('Проверить в реестре ФНС'),
                ),
              ),
              if (_sellerCheckText != null) ...[
                const SizedBox(height: 8),
                Text(_sellerCheckText!,
                    style: TextStyle(
                        color: _sellerCheckBad ? AppColors.danger : AppColors.textMuted, fontSize: 13, height: 1.4)),
                if (_sellerCheckName.isNotEmpty && _sellerCheckName != _sellerName.text.trim())
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: () => setState(() => _sellerName.text = _sellerCheckName),
                      child: Text('Подставить «$_sellerCheckName» в «Продавец»'),
                    ),
                  ),
              ],
            ],

            // Только сборка одного заведения на своём Firebase: на
            // платформе Cloud Functions нет, владельцу этот выбор не нужен.
            if (!kSaasMode) ...[
              const Divider(height: 32),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: _cloudFunctions,
                onChanged: (v) => setState(() => _cloudFunctions = v),
                title: const Text('Cloud Functions подключены (тариф Blaze)'),
                subtitle: Text(
                  'Выключено — приложение работает полностью само: POS ведёт '
                  'фоновые задания (снимает брони без гостя, поздравляет '
                  'именинников), а гость получает локальные уведомления вместо '
                  'push. Включайте ТОЛЬКО после «firebase deploy --only '
                  'functions», иначе гость получит по два одинаковых '
                  'уведомления, а очередь push будет копиться впустую.',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                ),
              ),
            ],

            const Divider(height: 32),
            const Text('Часы работы', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text('Формат 14:00-02:00, пусто — выходной',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
            const SizedBox(height: 12),
            for (var i = 1; i <= 7; i++)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Row(
                  children: [
                    SizedBox(width: 40, child: Text(_days[i - 1])),
                    Expanded(
                      child: TextField(
                        controller: _hours[i],
                        decoration: const InputDecoration(isDense: true, hintText: '14:00-02:00'),
                      ),
                    ),
                  ],
                ),
              ),

            const Divider(height: 32),
            Row(
              children: [
                const Expanded(
                  child: Text('Частые вопросы',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(minimumSize: const Size(0, 40)),
                  onPressed: _addFaq,
                  icon: const Icon(Icons.add),
                  label: const Text('Вопрос'),
                ),
              ],
            ),
            if (_profile.faq.isEmpty)
              Text('Пока пусто — ИИ-консьерж будет отвечать только по меню',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 13))
            else
              ..._profile.faq.map((f) => ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(f.question),
                    subtitle: Text(f.answer, style: const TextStyle(fontSize: 13)),
                    trailing: IconButton(
                      icon: Icon(Icons.delete_outline, color: AppColors.danger),
                      onPressed: () async {
                        final faq = List<VenueFaq>.from(_profile.faq)..remove(f);
                        _profile = _profile.copyWith(faq: faq);
                        await _service.save(_profile);
                        if (mounted) setState(() {});
                      },
                    ),
                  )),

            if (!kSaasMode) ...[
            const Divider(height: 32),
            Row(
              children: [
                const Expanded(
                  child: Text('Счастливые часы',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(minimumSize: const Size(0, 40)),
                  onPressed: _addHappyHour,
                  icon: const Icon(Icons.add),
                  label: const Text('Акция'),
                ),
              ],
            ),
            Text('Скидка действует автоматически при открытии чека в это время',
                style: TextStyle(color: AppColors.textMuted, fontSize: 12)),
            const SizedBox(height: 8),
            StreamBuilder<List<HappyHour>>(
              stream: _service.happyHoursStream(),
              builder: (context, snap) {
                final list = snap.data ?? const <HappyHour>[];
                if (list.isEmpty) {
                  return Text('Акций нет',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 13));
                }
                return Column(
                  children: list
                      .map((h) => ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: Icon(Icons.local_offer,
                                color: h.active ? AppColors.success : AppColors.disabled),
                            title: Text('${h.title} · −${percentText(h.discountPercent)}%'),
                            subtitle: Text(
                              '${h.window} · ${h.weekdays.map((d) => _days[d - 1]).join(', ')}',
                              style: const TextStyle(fontSize: 12),
                            ),
                            trailing: IconButton(
                              icon: Icon(Icons.delete_outline, color: AppColors.danger),
                              onPressed: () => _service.deleteHappyHour(h.id),
                            ),
                          ))
                      .toList(),
                );
              },
            ),
            ],
            const SizedBox(height: 32),
          ],
        ),
      ),
    );
  }

  Future<void> _addFaq() async {
    final q = TextEditingController();
    final a = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Вопрос и ответ'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(controller: q, decoration: const InputDecoration(labelText: 'Вопрос')),
            const SizedBox(height: 12),
            TextField(
              controller: a,
              maxLines: 2,
              decoration: const InputDecoration(labelText: 'Ответ'),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Добавить')),
        ],
      ),
    );
    if (ok != true || q.text.trim().isEmpty) return;

    final faq = List<VenueFaq>.from(_profile.faq)
      ..add(VenueFaq(q.text.trim(), a.text.trim()));
    _profile = _profile.copyWith(faq: faq);
    await _service.save(_profile);
    if (mounted) setState(() {});
  }

  Future<void> _addHappyHour() async {
    final title = TextEditingController(text: 'Счастливые часы');
    final percent = TextEditingController(text: '20');
    String? percentError;
    var from = const TimeOfDay(hour: 14, minute: 0);
    var to = const TimeOfDay(hour: 18, minute: 0);
    final weekdays = <int>{1, 2, 3, 4};

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('Новая акция'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(controller: title, decoration: const InputDecoration(labelText: 'Название')),
                const SizedBox(height: 12),
                TextField(
                  controller: percent,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: 'Скидка, %', errorText: percentError),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextButton(
                        onPressed: () async {
                          final t = await showTimePicker(context: ctx, initialTime: from);
                          if (t != null) setLocal(() => from = t);
                        },
                        child: Text('с ${from.format(ctx)}'),
                      ),
                    ),
                    Expanded(
                      child: TextButton(
                        onPressed: () async {
                          final t = await showTimePicker(context: ctx, initialTime: to);
                          if (t != null) setLocal(() => to = t);
                        },
                        child: Text('до ${to.format(ctx)}'),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 6,
                  children: [
                    for (var i = 1; i <= 7; i++)
                      FilterChip(
                        label: Text(_days[i - 1]),
                        selected: weekdays.contains(i),
                        onSelected: (v) =>
                            setLocal(() => v ? weekdays.add(i) : weekdays.remove(i)),
                      ),
                  ],
                ),
              ],
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            FilledButton(
                onPressed: () {
                  setLocal(() => percentError = parsePercent(percent.text) == null ? 'Число больше 0 и до 100' : null);
                  if (percentError == null) Navigator.pop(ctx, true);
                },
                child: const Text('Создать')),
          ],
        ),
      ),
    );
    if (ok != true) return;

    await _service.saveHappyHour(HappyHour(
      id: '',
      title: title.text.trim(),
      weekdays: weekdays.toList()..sort(),
      fromMinutes: from.hour * 60 + from.minute,
      toMinutes: to.hour * 60 + to.minute,
      discountPercent: parsePercent(percent.text) ?? 0,
    ));
  }
}
