import '../widgets/guest_email_tile.dart';
import '../widgets/guest_wallet_card.dart';
import 'dart:convert';
import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:http/http.dart' as http;
import '../../services/guest_receipt.dart';
import '../../services/people_directory.dart';
import '../../services/app_scope.dart';
import '../../services/app_update_service.dart';
import '../../build_info.dart';
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../services/notification_service.dart';
import '../../models/client_models.dart';
import '../../services/guest_link_service.dart';
import '../../services/pii_gateway_service.dart';
import '../../utils/phone_utils.dart';
import '../services/kolibri_auth_service.dart';
import '../services/chain_venue_switch.dart';
import '../theme/kolibri_theme.dart';
import '../services/guest_consent.dart';
import '../services/guest_watch_service.dart';
import '../../services/background_reliability.dart';
import '../widgets/guest_consent_checks.dart';
import 'kolibri_extras_screen.dart';
import '../../utils/table_label.dart';
import '../../utils/money.dart';
import '../../widgets/open_source_licenses.dart';
import '../../services/app_auth.dart';
import '../i18n/tr_text.dart';
import '../services/menu_translate.dart';
import '../widgets/menu_lang_bar.dart';
import '../i18n/guest_lang.dart';
import '../../services/birthday_service.dart';
import '../../widgets/birthday_picker.dart';
import '../../utils/parse.dart';

/// Профиль гостя: имя, телефон, бонусы, история операций.
///
/// Бесплатный вариант без SMS-подтверждения (Firebase Phone Auth требует
/// платный тариф Blaze). Поэтому: один номер — один профиль на уровне
/// приложения (нельзя сохранить номер, уже занятый другим устройством),
/// а перенос истории с одного устройства на другое делает кальянщик на
/// кассе в один клик — гость называет номер и показывает свой «ID
/// устройства» с этого экрана.
class KolibriProfileScreen extends StatefulWidget {
  final ClientProfile? profile;
  const KolibriProfileScreen({super.key, required this.profile});

  @override
  State<KolibriProfileScreen> createState() => _KolibriProfileScreenState();
}

class _KolibriProfileScreenState extends State<KolibriProfileScreen> {
  final _auth = KolibriAuthService();
  final _link = GuestLinkService();
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();

  /// Почта, которая уже в справочнике: не менялась — не отправляем.
  String _emailSaved = '';
  final _consent = GuestConsent();

  String _shortDeviceId = '…';

  /// Номер уже привязан — редактировать его гость не может.
  bool get _phoneLocked => (widget.profile?.phone ?? '').isNotEmpty;
  bool _saving = false;
  bool _deleting = false;

  /// Разрешены ли уведомления на уровне системы.
  ///
  /// Начиная с Android 13 отказ от уведомлений ничем не проявляется:
  /// приложение их «показывает», а на экране не появляется ничего. Гость
  /// при этом уверен, что приложение сломано. Поэтому спрашиваем систему
  /// и, если выключено, говорим об этом прямым текстом с кнопкой.
  bool _notificationsOn = true;

  /// Система может усыплять приложение в фоне — уведомления запаздывают.
  bool _bgRestricted = false;

  @override
  void initState() {
    super.initState();
    _name.text = widget.profile?.name ?? '';
    _phone.text = widget.profile?.phone ?? '';
    if (kSaasMode) {
      _fillEmail();
      People.instance.addListener(_fillEmail);
    }
    _consent.load(_auth.uid, widget.profile);
    _initShortId();
    _checkNotifications();
  }

  Future<void> _checkNotifications() async {
    final on = await NotificationService.instance.areEnabled();
    // Телефон усыпляет приложение в фоне (экономия батареи) — уведомления
    // о брони, заказе и подарках приходят с опозданием или не приходят.
    final restricted = GuestWatchService.supported && await BackgroundReliability.isRestricted();
    if (mounted) {
      setState(() {
        _notificationsOn = on;
        _bgRestricted = restricted;
      });
    }
  }

  /// Системный экран «Без ограничений» для батареи; потом проверяем снова.
  /// «Разрешить»: снять ограничения фона, а вернувшись — сразу открыть
  /// настройку плашки «Уведомления включены», чтобы гость её спрятал.
  Future<void> _allowBackground() async {
    final left = Completer<void>();
    final back = Completer<void>();
    final listener = AppLifecycleListener(
      onHide: () { if (!left.isCompleted) left.complete(); },
      onResume: () { if (left.isCompleted && !back.isCompleted) back.complete(); },
    );
    try {
      await BackgroundReliability.openSettings();
      // Окно настроек не открылось (уже разрешено) — не ждём возврата.
      await left.future.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (left.isCompleted) {
        await back.future.timeout(const Duration(minutes: 3), onTimeout: () {});
      }
    } finally {
      listener.dispose();
    }
    await _checkNotifications();
    if (!mounted || !kSaasMode) return;
    await GuestWatchService.openHideSettings();
  }

  /// Объясняет, что это за плашка, и открывает настройку только её канала.
  Future<void> _hideServiceBadge() async {
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: KolibriColors.surface,
        title: const Text('Скрыть плашку'),
        content: const Text(
          'Плашку «Уведомления включены» требует Android: пока она есть, приложение '
          'сообщает о брони, заказе, бонусах и подарках, даже когда закрыто.\n\n'
          'Её можно спрятать: на следующем экране выключите переключатель этой плашки. '
          'Остальные уведомления продолжат приходить (Android 13 и новее).',
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Открыть настройку')),
        ],
      ),
    );
    if (go == true) await GuestWatchService.openHideSettings();
  }

  /// Проверка уведомлений: показывает тестовое и объясняет результат.
  /// Нужна потому, что молчание уведомлений ничем не отличается от
  /// «всё работает, просто событий не было».
  Future<void> _testNotifications() async {
    final report = await NotificationService.instance.diagnose();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: KolibriColors.surface,
        title: const Text('Проверка уведомлений'),
        content: SingleChildScrollView(child: Text(report)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Понятно'),
          ),
        ],
      ),
    );
    await _checkNotifications();
  }

  /// Гость пришёл в другое заведение той же сети — снова выбор заведения,
  /// без перезапуска (ChainVenueSwitch, kolibri_main.dart).
  Future<void> _switchChainVenue() async {
    // Профиль гостя общий на всю сеть, а activeSessionId — это ссылка на
    // стол именно в ТЕКУЩЕМ заведении: после смены точки касса нового
    // заведения о нём не знает, а на старом счёт останется открытым, но
    // невидимым в приложении (перестанет находиться экраном "Мой стол"
    // после перезапуска, т.к. тот смотрит уже в новую точку). Сам счёт
    // при этом никуда не пропадает — кальянщик закроет его как обычно,
    // просто гость об этом не узнает через приложение. Предупреждаем,
    // чтобы это не было неожиданностью для гостя, который забыл отвязать
    // стол перед тем как нажать эту кнопку.
    final hasOpenTable = (widget.profile?.activeSessionId ?? '').isNotEmpty;
    if (hasOpenTable) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          scrollable: true,
          backgroundColor: KolibriColors.surface,
          title: const Text('Другое заведение сети'),
          content: const Text(
            'У вас открыт стол в этом заведении. Счёт останется открытым — '
            'закрыть его сможет сотрудник, а в приложении он снова '
            'появится, когда вы вернётесь в это заведение. Перейти всё равно?',
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Перейти')),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    ChainVenueSwitch.ask();
  }

  Future<void> _enableNotifications() async {
    final granted = await NotificationService.instance.requestPermission();
    if (!granted) {
      // Система показывает диалог только один раз: если гость уже
      // отказывал, включить можно лишь в настройках приложения.
      await openAppSettings();
    }
    await _checkNotifications();
  }

  Future<void> _initShortId() async {
    final id = await _auth.getShortDeviceId();
    if (mounted) setState(() => _shortDeviceId = id);
    // Записываем shortDeviceId в Firestore при каждом открытии профиля —
    // кассир сможет найти устройство по 6-значному коду сразу.
    if (_auth.uid.isNotEmpty) {
      await _link.markDevice(_auth.uid, id);
    }
  }

  /// Почта для чеков из справочника — в поле, пока гость его не трогал.
  void _fillEmail() {
    final e = widget.profile?.email ?? '';
    if (!mounted || e == _emailSaved) return;
    if (_email.text == _emailSaved) _email.text = e;
    _emailSaved = e;
  }

  @override
  void didUpdateWidget(covariant KolibriProfileScreen old) {
    super.didUpdateWidget(old);
    _consent.sync(widget.profile);
    if (_name.text.isEmpty && (widget.profile?.name ?? '').isNotEmpty) {
      _name.text = widget.profile!.name;
    }
    if (_phone.text.isEmpty && (widget.profile?.phone ?? '').isNotEmpty) {
      _phone.text = widget.profile!.phone;
    }
    _fillEmail();
  }

  /// История бонусов: подписка создаётся один раз на гостя, а не на
  /// каждую перерисовку экрана (сохранение имени, переключатели).
  Stream<QuerySnapshot>? _bonusStream;
  String? _bonusUid;
  Stream<QuerySnapshot> _bonusOps() {
    if (_bonusStream == null || _bonusUid != _auth.uid) {
      _bonusUid = _auth.uid;
      _bonusStream = AppScope.loyaltyCol('bonusOperations')
          .where('clientUid', isEqualTo: _auth.uid)
          .orderBy('createdAt', descending: true)
          .limit(50)
          .snapshots();
    }
    return _bonusStream!;
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    if (kSaasMode) People.instance.removeListener(_fillEmail);
    _email.dispose();
    _consent.dispose();
    super.dispose();
  }

  /// Гость удаляет свои данные сам и сразу (152-ФЗ): сначала первичная
  /// база в РФ, потом облако. Сервер удаляет и анонимный аккаунт — после
  /// этого начинаем с чистого профиля.
  Future<void> _deleteMyData() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Удалить мои данные?'),
        content: const Text('Ваше имя, номер телефона и день рождения сразу удалятся из профиля, '
            'броней и заказов, а бонусы сгорят. Отменить это нельзя.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: KolibriColors.danger),
            child: const Text('Удалить мои данные'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      // Открытый счёт проверяем до всего: сервер откажет, а данные в базе в
      // РФ к тому моменту уже были бы стёрты — профиль и база разошлись бы.
      final sid = widget.profile?.activeSessionId ?? '';
      if (sid.isNotEmpty) {
        final session = await AppScope.col('sessions').doc(sid).get();
        if (session.data()?['status'] == 'active') {
          _snack('У вас открыт счёт за столом — удалить данные можно после его закрытия');
          return;
        }
      }
      await PiiGatewayService().deleteGuestData();
      final token = await AppAuth.instance.currentUser?.getIdToken();
      final resp = await http
          .post(
            Uri.parse('$kSaasGatewayUrl/deleteGuestData'),
            headers: {'Content-Type': 'application/json', if (token != null) 'Authorization': 'Bearer $token'},
            body: jsonEncode({'tenantId': AppScope.tenantId}),
          )
          .timeout(const Duration(seconds: 30));
      final json = jsonDecode(resp.body) as Map<String, dynamic>;
      if (resp.statusCode != 200) throw PiiGatewayException((json['error'] as String?) ?? 'ошибка ${resp.statusCode}');
      await _consent.forget(_auth.uid);
      // Ключ восстановления тоже забываем — иначе приложение вернуло бы
      // удалённый аккаунт.
      await _auth.forgetDevice();
      await AppAuth.instance.signOut();
      await _auth.ensureGuest();
      _name.clear();
      _phone.clear();
      _snack('Ваши данные удалены');
    } on PiiGatewayException catch (e) {
      _snack(e.message);
    } catch (_) {
      _snack('Не удалось удалить данные: проверьте интернет и попробуйте снова');
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  /// Выход без удаления данных: сначала короткий код для входа — по нему
  /// гость вернётся к своим бонусам на этом или другом телефоне.
  Future<void> _logout() async {
    final sid = widget.profile?.activeSessionId ?? '';
    setState(() => _deleting = true);
    final code = await _auth.loginCode();
    if (!mounted) return;
    setState(() => _deleting = false);
    final go = await showModalBottomSheet<bool>(
      context: context,
      useSafeArea: true, isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Выйти из аккаунта?', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              const SizedBox(height: 8),
              Text(
                code.isNotEmpty
                    ? 'Бонусы, уровень и история визитов сохранятся. Чтобы вернуться, '
                        'откройте «Профиль» → «Войти по коду» и введите этот код:'
                    : 'Бонусы, уровень и история визитов сохранятся. Код для входа сейчас '
                        'не получить — нет связи с сервером. Попробуйте позже, иначе вернуть '
                        'бонусы поможет только персонал заведения.',
                style: TextStyle(color: KolibriColors.textMuted, height: 1.4),
              ),
              if (sid.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text('Сейчас у вас открыт счёт за столом — после выхода приложение его не покажет.',
                    style: TextStyle(color: KolibriColors.gold, height: 1.4)),
              ],
              if (code.isNotEmpty) ...[
                const SizedBox(height: 14),
                Container(
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  decoration: BoxDecoration(
                    color: KolibriColors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: KolibriColors.border),
                  ),
                  child: SelectableText(
                    code,
                    key: const Key('guest-login-code'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800, letterSpacing: 4),
                  ),
                ),
                const SizedBox(height: 10),
                OutlinedButton.icon(
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: const Text('Скопировать код'),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: code));
                    if (ctx.mounted) {
                      ScaffoldMessenger.of(ctx).showSnackBar(
                          const SnackBar(content: Text('Код скопирован — сохраните его в заметках')));
                    }
                  },
                ),
              ],
              const SizedBox(height: 8),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Выйти')),
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Остаться')),
            ],
          ),
        ),
      ),
    );
    if (go != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      await _auth.logout();
      _name.clear();
      _phone.clear();
      _snack('Вы вышли из аккаунта');
    } catch (_) {
      _snack('Не удалось выйти: проверьте интернет и попробуйте снова');
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _loginWithCode() async {
    final ctrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('Войти по коду'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          textCapitalization: TextCapitalization.characters,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700, letterSpacing: 3),
          decoration: InputDecoration(hintText: 'K7QM-4XTR', helperText: tr(context, 'Код из 8 знаков, который вы сохранили при выходе')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Войти')),
        ],
      ),
    );
    final code = ctrl.text;
    ctrl.dispose();
    if (ok != true || !mounted) return;
    setState(() => _deleting = true);
    try {
      final done = await _auth.loginWithCode(code);
      _snack(done ? 'Вы вошли в свой аккаунт' : 'Код не подошёл — проверьте буквы и цифры');
    } catch (_) {
      _snack('Не удалось войти: проверьте интернет и попробуйте снова');
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  Future<void> _setBirthday(ClientProfile p) async {
    final v = await pickBirthday(context,
        title: tr(context, 'День рождения'),
        note: tr(context, 'Указать дату можно один раз — потом её меняет персонал.'),
        save: tr(context, 'Сохранить'),
        cancel: tr(context, 'Отмена'),
        dayLabel: tr(context, 'День'),
        monthLabel: tr(context, 'Месяц'),
        monthName: GuestLang.instance.code == 'ru' ? null : (m) => '$m'.padLeft(2, '0'));
    if (v == null) return;
    try {
      await BirthdayService.instance.setBirthday(p.uid, v.$1, v.$2).timeout(const Duration(seconds: 15));
      _snack('Сохранено');
    } catch (_) {
      _snack('Не удалось сохранить. Проверьте интернет.');
    }
  }

  Future<void> _checkUpdate() async {
    final service = AppUpdateService.instance;
    if (service == null) return;
    _snack('Проверяем обновления…');
    final result = await service.checkManually();
    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    _snack(result);
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _save() async {
    final rawPhone = _phone.text.trim();
    final phone = rawPhone.isNotEmpty ? normalizePhone(rawPhone) : '';
    final email = _email.text.trim().toLowerCase();
    if (kSaasMode && email.isNotEmpty && !GuestReceipt.emailOk(email)) return _snack('Проверьте адрес почты');
    setState(() => _saving = true);

    // finally — чтобы кнопка не застряла на «Сохраняем…» при любой ошибке.
    try {
      // Номер новый (ещё не был занят этим профилем) — проверяем, не занят
      // ли он уже ДРУГИМ устройством, прежде чем сохранять.
      if (!_phoneLocked && phone.isNotEmpty) {
        final problem = phoneProblem(rawPhone);
        if (problem != null) {
          _snack(problem);
          return;
        }

        // Проверка по указателю phoneIndex: запрос по clients гостю
        // правила не разрешают.
        if (await _link.isPhoneTakenByOther(phone, _auth.uid)) {
          if (!mounted) return;
          await showDialog(
            context: context,
            builder: (_) => AlertDialog(
              scrollable: true,
              title: const Text('Номер уже зарегистрирован'),
              // Про чужой профиль ничего не рассказываем — ни имени, ни
              // баланса: иначе их увидел бы любой, кто угадал номер.
              content: const Text(
                'На этот номер уже есть профиль. Чтобы его бонусы и история '
                'появились на этом устройстве, назовите сотруднику номер и '
                '«ID устройства» ниже — он объединит профили на кассе за пару '
                'секунд.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Понятно'),
                ),
              ],
            ),
          );
          return;
        }
      }

      await _consent.commit(_auth.uid);
      await _link.registerGuestProfile(
        _auth.uid,
        name: _name.text.trim(),
        phone: (!_phoneLocked && phone.isNotEmpty) ? phone : null,
      );
      if (kSaasMode && email != _emailSaved) await saveGuestEmail(_auth.uid, email);
      _snack('Сохранено');
    } on PiiGatewayException catch (e) {
      _snack(e.message);
    } catch (e) {
      _snack('Не удалось сохранить: проверьте интернет и попробуйте снова');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.profile;
    final tier = p?.tier ?? 'Бронза';
    final tierColor = KolibriColors.tierColor(tier);
    // SaaS: карточка бонусов — цвета металла уровня (бронза, серебро, золото,
    // платина), а не цвета заведения: уровень видно с первого взгляда.
    final metal = kSaasMode
        ? KolibriColors.tierMetal(tier, index: ClientProfile.tiers.indexWhere((t) => t.name == tier))
        : null;
    final cardAccent = metal?.ink ?? tierColor;
    final cardMuted = metal?.inkMuted ?? KolibriColors.textMuted;

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 24, 20, 120),
      children: [
        Text('Профиль', style: KolibriFonts.display(34)),
        const SizedBox(height: 20),

        if (!_notificationsOn) ...[
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: KolibriColors.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: KolibriColors.warning),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.notifications_off, color: KolibriColors.warning, size: 20),
                    const SizedBox(width: 8),
                    const Text('Уведомления выключены',
                        style: TextStyle(fontWeight: FontWeight.w600)),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  'Вы не узнаете, что бронь подтвердили, заказ готов или '
                  'начислены бонусы. Включается одной кнопкой.',
                  style: TextStyle(color: KolibriColors.textMuted, fontSize: 13),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: _enableNotifications,
                    child: const Text('Включить уведомления'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
        ],

        if (_notificationsOn && _bgRestricted) ...[
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: KolibriColors.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: KolibriColors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Уведомления в фоне', style: TextStyle(fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                Text(
                  'Разрешите приложению работать в фоне — тогда сообщения о брони, заказе '
                  'и подарках будут приходить сразу, даже когда приложение закрыто.',
                  style: TextStyle(color: KolibriColors.textMuted, fontSize: 13),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton(
                    onPressed: _allowBackground,
                    child: const Text('Разрешить'),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
        ],

        // ---- Подарок «Вернуть гостя» (пишет сервер, пока не прошёл срок) ----
        if (p?.promo != null) ...[
          GuestPromoCard(promo: p!.promo!),
          const SizedBox(height: 16),
        ],

        // ---- Карта лояльности ----
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: metal?.dark ?? tierColor.withValues(alpha: 0.5)),
            gradient: LinearGradient(
              colors: metal?.gradient ?? [tierColor.withValues(alpha: 0.16), KolibriColors.surface],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(kSaasMode ? 'Ваши бонусы · уровень «$tier»' : 'Уровень «$tier»',
                  style: TextStyle(color: cardAccent, fontWeight: FontWeight.w600)),
              const SizedBox(height: 10),
              Text(bonusesLabel(p?.bonusBalance ?? 0), style: KolibriFonts.display(40, color: metal?.ink)),
              const SizedBox(height: 6),
              Text(
                'Визитов: ${p?.visits ?? 0} · потрачено '
                '${rub((p?.totalSpent ?? 0))}'
                '${ClientProfile.accrualOff ? '' : ' · кешбэк ${percentText(p?.cashbackPercent ?? 3)}%'}',
                style: TextStyle(color: cardMuted, fontSize: 13),
              ),
              // Прогресс до следующего уровня: без него гость видит только
              // текущий статус и не понимает, что до следующего осталось
              // немного — а это главный смысл уровней.
              if (kSaasMode)
                for (final t in bonusTermLines(p))
                  Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(t, style: TextStyle(color: cardAccent, fontSize: 13, fontWeight: FontWeight.w600)),
                  ),
              if (p != null && !ClientProfile.accrualOff) ...[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: p.tierProgress,
                    minHeight: 6,
                    backgroundColor: metal == null ? KolibriColors.surfaceElevated : metal.ink.withValues(alpha: 0.18),
                    valueColor: AlwaysStoppedAnimation(cardAccent),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  p.nextTier == null
                      ? 'Максимальный уровень — спасибо, что вы с нами'
                      : 'До уровня «${p.nextTier!.name}» осталось '
                          '${rub(p.toNextTier)} '
                          '(кешбэк вырастет до ${percentText(p.nextTier!.cashback)}%)',
                  style: TextStyle(color: cardMuted, fontSize: 12),
                ),
              ],
              if ((p?.discountPercent ?? 0) > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text('Дисконтная карта: −${percentText(p!.discountPercent)}%',
                      style: TextStyle(color: cardAccent, fontSize: 13)),
                ),
            ],
          ),
        ),

        // ---- Депозит и долг (SaaS) ----
        if (p != null && kSaasMode && (p.depositBalance > 0.004 || p.debtBalance > 0.004)) ...[
          const SizedBox(height: 16),
          GuestWalletCard(profile: p),
        ],

        const SizedBox(height: 24),
        TextField(
          controller: _name,
          decoration: InputDecoration(labelText: tr(context, 'Как к вам обращаться')),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _phone,
          keyboardType: TextInputType.phone,
          readOnly: _phoneLocked,
          decoration: InputDecoration(
            labelText: tr(context, 'Телефон'),
            helperText: tr(context, _phoneLocked
                ? 'Сменить номер можно только через администратора'
                : 'Укажите номер в любом формате: +7, 8 или просто 9…'),
            suffixIcon: _phoneLocked
                ? Icon(Icons.lock_outline, size: 18, color: KolibriColors.textMuted)
                : null,
          ),
          onTap: _phoneLocked
              ? () => _snack('Номер уже привязан. Попросите администратора '
                  'изменить его на кассе.')
              : null,
        ),
        const SizedBox(height: 12),
        if (kSaasMode) ...[
          TextField(
            key: const Key('profile-email'),
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            autocorrect: false,
            autofillHints: const [AutofillHints.email],
            decoration: InputDecoration(
              labelText: tr(context, 'Почта для чеков'),
              hintText: 'anna@mail.ru',
              helperText: tr(context, 'После оплаты счёта чек придёт на эту почту. Не нужен — оставьте поле пустым.'),
              helperMaxLines: 3,
            ),
          ),
          const SizedBox(height: 12),
        ],
        // Пока гость не отметил согласия, галочки стоят над кнопкой, а
        // кнопка неактивна; после — под кнопкой только ссылка на политику.
        ListenableBuilder(
          listenable: _consent,
          builder: (context, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!_consent.given) GuestConsentChecks(consent: _consent),
              FilledButton(
                onPressed: _saving || !_consent.ready ? null : _save,
                child: Text(_saving ? 'Сохраняем…' : 'Сохранить'),
              ),
              if (_consent.given) GuestConsentChecks(consent: _consent),
              // Подарки и предложения — отдельная галочка, когда профиль уже есть.
              if (_consent.given && p != null && kSaasMode)
                GuestAdsConsentTile(initial: p.adsConsent),
              // День рождения — один раз: дальше дату меняет персонал.
              if (kSaasMode && _consent.given && p != null && (BirthdayService.giftBonus > 0 || p.birthdayMonth > 0))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.cake_outlined, color: KolibriColors.gold),
                  title: Text(p.birthdayMonth == 0
                      ? 'Указать день рождения'
                      : 'День рождения: ${'${p.birthdayDay}'.padLeft(2, '0')}.${'${p.birthdayMonth}'.padLeft(2, '0')}'),
                  subtitle: BirthdayService.giftBonus > 0
                      ? Text('Подарим бонусы к празднику: ${BirthdayService.giftBonus.toStringAsFixed(0)}')
                      : null,
                  onTap: p.birthdayMonth == 0 ? () => _setBirthday(p) : null,
                ),
            ],
          ),
        ),

        const SizedBox(height: 20),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: KolibriColors.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: KolibriColors.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.info_outline, color: KolibriColors.gold, size: 20),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Бонусы копятся на этом устройстве и находятся по вашему номеру '
                      'на кассе. Сменили телефон — назовите номер и покажите ID '
                      'устройства ниже сотруднику, и мы перенесём историю визитов.',
                      style: TextStyle(color: KolibriColors.textMuted, fontSize: 13),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // Короткий ID устройства — 6 символов, легко продиктовать
              InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () async {
                  await Clipboard.setData(ClipboardData(text: _shortDeviceId));
                  _snack('ID устройства скопирован');
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: KolibriColors.inset,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.badge_outlined, size: 16, color: KolibriColors.textMuted),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text('ID устройства:', style: TextStyle(fontSize: 13, color: KolibriColors.textMuted)),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(_shortDeviceId,
                                style: TextStyle(fontSize: 23, height: 1.25, fontWeight: FontWeight.w700, color: KolibriColors.textPrimary, letterSpacing: 3)),
                          ),
                        ]),
                      ),
                      Icon(Icons.copy, size: 14, color: KolibriColors.textMuted),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 24),
        OutlinedButton.icon(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => Scaffold(
                appBar: AppBar(title: const Text('Ещё')),
                body: KolibriExtrasScreen(profile: widget.profile),
              ),
            ),
          ),
          icon: const Icon(Icons.more_horiz),
          label: const Text('Чаевые, сертификат, очередь, пригласить друга'),
        ),

        const SizedBox(height: 28),
        _visitsSection(),

        const SizedBox(height: 28),
        const Text('История бонусов',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        StreamBuilder<QuerySnapshot>(
          // orderBy обязателен: limit(50) без сортировки отдаёт первые
          // пятьдесят документов в порядке id, то есть случайные. У
          // постоянного гостя свежие начисления в такую выборку просто не
          // попадали, и «история» показывала произвольный срез за все годы.
          // Сортировка на клиенте это не чинила — она сортировала уже не те
          // записи. Составной индекс добавлен в firestore.indexes.json.
          stream: _bonusOps(),
          builder: (context, snap) {
            if (snap.hasError) {
              return Text('Не удалось загрузить историю',
                  style: TextStyle(color: KolibriColors.textMuted));
            }
            if (!snap.hasData) return const LinearProgressIndicator();

            final docs = snap.data!.docs;
            if (docs.isEmpty) {
              return Text('Операций пока нет',
                  style: TextStyle(color: KolibriColors.textMuted));
            }
            return Column(
              children: docs.map((d) {
                final data = d.data() as Map<String, dynamic>;
                final op = BonusOpView.fromMap(data);
                final ts = data['createdAt'];
                final date = ts is Timestamp ? ts.toDate() : DateTime.now();
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    op.plus ? Icons.add_circle_outline : Icons.remove_circle_outline,
                    color: op.plus ? KolibriColors.success : KolibriColors.warning,
                  ),
                  title: Text(op.title),
                  subtitle: Text(
                    '${date.day.toString().padLeft(2, '0')}.'
                    '${date.month.toString().padLeft(2, '0')}.${date.year}',
                    style: const TextStyle(fontSize: 12),
                  ),
                  trailing: Text('${op.plus ? '+' : '−'}${bonusesLabel(op.bonuses)}'),
                );
              }).toList(),
            );
          },
        ),

        const SizedBox(height: 24),
        Center(
          child: TextButton.icon(
            onPressed: _testNotifications,
            icon: const Icon(Icons.notifications_active_outlined, size: 18),
            label: const Text('Проверить уведомления'),
          ),
        ),

        // Служебная плашка фоновой службы: Android требует её, пока приложение
        // слушает бронь и заказы в фоне. Её канал можно выключить — служба
        // работает дальше, остальные уведомления приходят как прежде.
        if (GuestWatchService.supported && _notificationsOn)
          Center(
            child: TextButton.icon(
              onPressed: _hideServiceBadge,
              icon: const Icon(Icons.visibility_off_outlined, size: 18),
              label: const Text('Скрыть плашку «Уведомления включены»'),
            ),
          ),

        // Только в гостевой сборке для сети заведений (см. AppScope.chainId) —
        // у одиночного заведения точка одна и меняться ей не на что.
        if (AppScope.chainId != null)
          Center(
            child: TextButton.icon(
              onPressed: _switchChainVenue,
              icon: const Icon(Icons.storefront_outlined, size: 18),
              label: const Text('Другое заведение сети'),
            ),
          ),

        // Демо приложения гостя: открыть другую демо-сеть (по коду из кассы).
        if (kSaasGuestDemo)
          Center(
            child: TextButton.icon(
              onPressed: () => ChainVenueSwitch.leaveDemo.value++,
              icon: const Icon(Icons.qr_code_2_rounded, size: 18),
              label: const Text('Другой код демо'),
            ),
          ),

        // Язык интерфейса и меню (8 языков, только SaaS).
        if (kSaasMode) ...[
          const SizedBox(height: 8),
          Center(child: MenuLangBar(translate: MenuTranslate.instance, menuNote: false)),
          const SizedBox(height: 12),
        ],

        // Выйти, не удаляя данные, и войти обратно по коду (только SaaS).
        if (kSaasMode && AppScope.isSaasMode && kSaasGatewayUrl.isNotEmpty) ...[
          Center(
            child: TextButton.icon(
              onPressed: _deleting ? null : _logout,
              icon: const Icon(Icons.logout_rounded, size: 18),
              label: const Text('Выйти из аккаунта'),
            ),
          ),
          Center(
            child: TextButton(
              onPressed: _deleting ? null : _loginWithCode,
              child: Text('Войти по коду', style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
            ),
          ),
        ],

        // Гость удаляет свои данные сам и сразу (152-ФЗ): _deleteMyData.
        if (AppScope.isSaasMode && kSaasGatewayUrl.isNotEmpty)
          Center(
            child: TextButton(
              onPressed: _deleting ? null : _deleteMyData,
              child: Text('Удалить мои данные', style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
            ),
          ),

        Center(
          child: TextButton(
            onPressed: () => showOpenSourceLicenses(context, appName: KolibriColors.appName),
            child: Text('Лицензии открытого ПО', style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
          ),
        ),

        const SizedBox(height: 8),
        // Номер сборки: приложение ставится файлом, и без него нельзя
        // понять, свежая ли версия стоит на конкретном телефоне. Нажатие —
        // проверить обновление сейчас (плашка с загрузкой появится сверху).
        GestureDetector(
          onTap: _checkUpdate,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Text(
              '${KolibriColors.appName} · приложение гостя · ${int.tryParse(kBuildNumber) != null ? buildPhrase(int.parse(kBuildNumber)) : 'сборка $kBuildNumber'}'
              '${AppUpdateService.instance != null ? '\nНажмите, чтобы проверить обновления' : ''}',
              textAlign: TextAlign.center,
              style: TextStyle(color: KolibriColors.textMuted, fontSize: 12, height: 1.4),
            ),
          ),
        ),
      ],
    );
  }

  /// История визитов — то, из чего складывается уровень лояльности.
  ///
  /// Берётся из подколлекции clients/{uid}/visits: сами чеки гостю читать
  /// нельзя (в коллекции sessions лежат счета всех столов), поэтому касса
  /// при закрытии чека пишет гостю его собственную копию визита. Она не
  /// меняется и не удаляется — история живёт столько же, сколько профиль.
  Widget _visitsSection() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('История визитов',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 12),
        StreamBuilder<List<GuestVisit>>(
          stream: _link.visitsStream(_auth.uid),
          builder: (context, snap) {
            if (snap.hasError) {
              return Text('Не удалось загрузить историю',
                  style: TextStyle(color: KolibriColors.textMuted));
            }
            if (!snap.hasData) return const LinearProgressIndicator();
            final visits = snap.data!;
            if (visits.isEmpty) {
              return Text(
                'Визитов пока нет. Отсканируйте QR-код на столе — визит '
                'зачтётся автоматически, и сумма чека пойдёт в ваш уровень.',
                style: TextStyle(color: KolibriColors.textMuted),
              );
            }
            return Column(children: visits.map(_visitTile).toList());
          },
        ),
      ],
    );
  }

  Widget _visitTile(GuestVisit v) {
    final items = v.items.map((i) => '${i.name} ×${i.qty}').join(', ');
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: KolibriColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: KolibriColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '${v.date.day.toString().padLeft(2, '0')}.'
                  '${v.date.month.toString().padLeft(2, '0')}.${v.date.year}'
                  '${v.tableName.isEmpty ? '' : ' · ${tableLabel(v.tableName)}'}',
                  style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                ),
              ),
              Text(v.refunded ? 'возврат' : rub(v.total),
                  style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 15,
                      color: v.refunded ? KolibriColors.textMuted : null)),
            ],
          ),
          if (items.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(items,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: KolibriColors.textMuted, fontSize: 12)),
          ],
          if (!v.refunded && (v.bonusEarned > 0 || v.bonusSpent > 0)) ...[
            const SizedBox(height: 6),
            Text(
              [
                if (v.bonusEarned > 0) '+${bonusesLabel(v.bonusEarned)}',
                if (v.bonusSpent > 0) 'списано ${rub(v.bonusSpent)} бонусами',
              ].join(' · '),
              style: TextStyle(color: KolibriColors.success, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}
