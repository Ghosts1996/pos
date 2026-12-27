import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import '../../services/web/web_host.dart';
import '../../services/auth_service.dart';
import 'package:flutter/material.dart';

import '../../build_info.dart';
import '../../services/saas_device_join_service.dart';
import '../../services/tenant_join_flow.dart';
import '../../theme/app_colors.dart';
import '../../widgets/device_name_field.dart';
import '../../widgets/pin_pad.dart';
import '../../theme/app_theme.dart';
import '../image_preload_screen.dart';
import '../../utils/human_error.dart';
import '../../utils/startup_log.dart';
import '../../services/app_auth.dart';
import '../../utils/typed_code.dart';
import '../../widgets/web_replace_sheet.dart';

/// Присоединение планшета к заведению SaaS-платформы — SaaS-аналог
/// [StaffDeviceSetupScreen] из одно-арендной версии. Отличие: вместо
/// одного секрета на всю платформу — код заведения (slug) + код
/// приглашения устройства, свой у каждого заведения (см. saas/README.md,
/// раздел про tenants/{tenantId}/settings/deviceInvite).
///
/// Сюда же касса возвращается, когда планшет отвязали от заведения
/// ([lostVenueName] объясняет, что случилось) или демо-заведение удалилось
/// по истечении 3 дней — тогда ([lostDemo]) сразу открывается новое демо в
/// исходном виде.
class SaasDevicePairingScreen extends StatefulWidget {
  const SaasDevicePairingScreen({super.key, this.lostVenueName, this.lostDemo = false});

  /// Заведение, к которому планшет был привязан до этого.
  final String? lostVenueName;

  /// Прежнее заведение — демо, которое удалилось само: сразу открываем
  /// новое.
  final bool lostDemo;

  @override
  State<SaasDevicePairingScreen> createState() => _SaasDevicePairingScreenState();
}

class _SaasDevicePairingScreenState extends State<SaasDevicePairingScreen> {
  final _service = SaasDeviceJoinService();
  final _slug = TextEditingController();
  final _code = TextEditingController();
  final _label = TextEditingController();

  bool _busy = false;
  String? _error;

  /// Заведение удалено (`gone`) или заблокировано за неоплату (`blocked`) —
  /// вместо технической ошибки понятная плашка с тем, что делать.
  String? _venueProblem;

  /// true, пока идёт (или ещё не провалилась) автопривязка по значениям,
  /// запечённым в эту сборку (см. kSaasPresetSlug/kSaasPresetInviteCode) —
  /// в это время экран показывает просто загрузку, а не форму ручного
  /// ввода, чтобы владелец, скачавший СВОЙ APK из личного кабинета, вообще
  /// не видел эти поля в обычном случае.
  bool _autoJoining = false;

  /// Сборка заведения: коды уже внутри, спрашиваем только название
  /// устройства — по нему владелец отличит устройства в кабинете.
  bool _presetNaming = false;
  String? _nameError;

  static bool get _presetBuild => kSaasPresetSlug.isNotEmpty && kSaasPresetInviteCode.isNotEmpty;

  /// Пересоздаём демо (а не подключаем заведение сборки).
  bool get _resettingDemo => widget.lostDemo && !_presetBuild;

  @override
  void initState() {
    super.initState();
    _slug.text = WebHost.venue; // ссылка заведения для айфона
    if (_presetBuild) {
      // Сборка заведения — к нему, даже если до неё на телефоне было демо.
      // Коды уже в сборке, спрашиваем только название устройства.
      _presetNaming = true;
      _slug.text = kSaasPresetSlug;
      _code.text = kSaasPresetInviteCode;
      // Название задано заранее (массовая установка, проверка сборки) —
      // переменная окружения ZALPOS_DEVICE_NAME; тогда не спрашиваем.
      final preset = kIsWeb ? '' : (Platform.environment['ZALPOS_DEVICE_NAME'] ?? '').trim();
      if (preset.isNotEmpty) {
        _label.text = preset;
        _autoJoining = true;
        WidgetsBinding.instance.addPostFrameCallback((_) => _join());
      }
    } else if (widget.lostDemo) {
      // Демо прожило свои 3 дня — новое в исходном виде, без лишних
      // нажатий. Не вышло (нет сети) — обычный экран с кнопкой «Демо».
      _autoJoining = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _tryDemo());
    }
  }

  @override
  void dispose() {
    _slug.dispose();
    _code.dispose();
    _label.dispose();
    super.dispose();
  }

  Future<void> _join() async {
    final slug = typedSlug(_slug.text);
    final code = typedCode(_code.text);
    final nameError = DeviceNameField.validate(_label.text);
    setState(() => _nameError = nameError);
    if (nameError != null) return;
    if (slug.isEmpty || code.isEmpty) {
      setState(() => _error = 'Заполните код заведения и код приглашения');
      return;
    }
    if (RegExp('[а-яё]').hasMatch(slug)) {
      setState(() => _error = 'Код заведения пишется латинскими буквами, например kafe-leto. Он — в кабинете, раздел «Устройства»');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      if (_presetNaming) _autoJoining = true;
    });
    // Прежний вход могли выключить на сервере (устройство удаляли) — тогда
    // присоединение с ним получало «нет доступа». Сбрасываем и входим заново.
    await AuthService().recoverDeadSession().catchError((Object _) => false);
    if (AppAuth.instance.currentUser == null) await AuthService().ensureSignedIn().catchError((Object _) {});
    final uid = AppAuth.instance.currentUser?.uid;
    if (uid == null) {
      if (mounted) {
        setState(() {
          _busy = false;
          _autoJoining = false;
          _error = 'Не удалось войти — проверьте интернет и перезапустите приложение';
        });
      }
      return;
    }
    try {
      StartupLog.step('присоединение: поиск заведения по коду');
      final resolved = await _service.resolveTenantIdBySlug(slug);
      if (resolved.blocked) throw const VenueBlocked();
      await joinAndEnterTenant(tenantId: resolved.tenantId, inviteCode: code, uid: uid, deviceName: _label.text.trim(),
          askReplace: (others) => mounted ? askWebReplace(context, others) : Future.value());
      if (slug == kSaasPresetSlug) await PresetJoinMarker.markJoined();
      StartupLog.step('присоединение завершено — экран входа');
      _openApp();
    } catch (e) {
      StartupLog.step('присоединение не удалось: $e');
      if (!mounted) return;
      setState(() {
        _busy = false;
        // Автопривязка не удалась (например, код приглашения успели
        // обновить в кабинете после сборки APK) — показываем обычную форму
        // с уже подставленными значениями, а не держим владельца на вечной
        // загрузке без объяснений.
        _autoJoining = false;
        _presetNaming = false;
        _venueProblem = venueProblemOf(e);
        _error = _venueProblem != null ? null : 'Не удалось присоединиться: ${humanError(e, lower: true)}';
      });
    }
  }

  /// Кнопка «Демо» — не спрашивает ни код заведения, ни код приглашения:
  /// саму пару tenantId+inviteCode выдаёт createDemoTenant (создаёт
  /// одноразовое тестовое заведение с заготовленными столами/меню, см.
  /// saas-gateway/README.md), присоединение дальше идёт тем же путём, что
  /// и обычное устройство.
  Future<void> _tryDemo() async {
    final uid = AppAuth.instance.currentUser?.uid;
    if (uid == null) {
      setState(() => _error = 'Не удалось войти — перезапустите приложение');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _venueProblem = null;
    });
    try {
      await startFreshDemo(uid);
      _openApp();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _autoJoining = false;
        _error = 'Не удалось запустить демо: ${humanError(e, lower: true)}';
      });
    }
  }

  void _openApp() {
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (_) => const ImagePreloadScreen()),
    );
  }

  String get _intro {
    final where = WebHost.venue.isNotEmpty
        ? 'Код приглашения — в личном кабинете владельца, раздел «Устройства».'
        : 'Код заведения и код приглашения устройства — в личном кабинете '
            'владельца, раздел «Устройства».';
    if (_resettingDemo) {
      return 'Демо-заведение прожило 3 дня и сбросилось вместе со всеми данными. '
          'Откройте новое демо в исходном виде или присоедините устройство '
          'к своему заведению. $where';
    }
    final venue = widget.lostVenueName?.trim() ?? '';
    if (venue.isNotEmpty) {
      return 'Устройство больше не подключено к заведению «$venue» — его могли '
          'отключить в личном кабинете. Присоедините его заново. $where';
    }
    return 'Это устройство ещё не подключено ни к одному заведению платформы. $where';
  }

  Widget _problemCard() {
    final gone = _venueProblem == 'gone';
    final slug = _slug.text.trim();
    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(gone ? Icons.delete_outline_rounded : Icons.lock_outline_rounded,
                      size: 52, color: gone ? AppColors.danger : AppColors.brass),
                  const SizedBox(height: 16),
                  Text(gone ? 'Заведение удалено' : 'Заведение заблокировано',
                      key: const Key('venue-problem-title'),
                      textAlign: TextAlign.center, style: AppFonts.display(28)),
                  const SizedBox(height: 12),
                  Text(
                    gone
                        ? 'Заведения${slug.isEmpty ? '' : ' с кодом «$slug»'} больше нет: подписка не была оплачена, '
                            'и после срока хранения данные удалены. Эта касса к нему уже не подключится.'
                        : 'Подписка заведения${slug.isEmpty ? '' : ' «$slug»'} не оплачена, поэтому касса закрыта. '
                            'Данные пока сохранены.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textPrimary, fontSize: 15, height: 1.4),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    gone
                        ? 'Что делать: владелец заходит на zalpos.ru, регистрирует заведение заново и в разделе '
                            '«Устройства» скачивает новую кассу. Восстановить старые данные — напишите в поддержку ZalPOS.'
                        : 'Что делать: владелец оплачивает подписку на zalpos.ru → «Оплата». После оплаты нажмите '
                            '«Проверить снова» — касса подключится.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 14, height: 1.4),
                  ),
                  const SizedBox(height: 24),
                  SizedBox(
                    height: 50,
                    child: FilledButton(
                      onPressed: _busy ? null : _join,
                      child: _busy
                          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Text('Проверить снова'),
                    ),
                  ),
                  const SizedBox(height: 10),
                  OutlinedButton(
                    onPressed: _busy ? null : () => setState(() => _venueProblem = null),
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                    child: const Text('Ввести другой код заведения'),
                  ),
                  const SizedBox(height: 6),
                  TextButton(
                    onPressed: _busy ? null : _tryDemo,
                    style: TextButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                    child: const Text('Открыть демо'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_venueProblem != null && !_autoJoining) return _problemCard();
    if (_autoJoining) {
      return Scaffold(
        backgroundColor: AppColors.background,
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                CircularProgressIndicator(color: AppColors.brass, strokeWidth: 2),
                const SizedBox(height: 16),
                Text(
                  _resettingDemo ? 'Демо обновляется — возвращаем исходный вид…' : 'Подключаем ваше заведение…',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: AppColors.textPrimary, fontSize: 16),
                ),
                if (_resettingDemo) ...[
                  const SizedBox(height: 8),
                  Text(
                    'Демо-заведение живёт 3 дня, потом всё введённое стирается.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 13),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    if (_presetNaming) {
      return Scaffold(
        backgroundColor: AppColors.background,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const BrandMark(),
                    const SizedBox(height: 26),
                    Text('Как назвать это устройство?', textAlign: TextAlign.center, style: AppFonts.display(28)),
                    const SizedBox(height: 12),
                    Text(
                      'Каждое устройство с кассой считается отдельно. По названию владелец в кабинете поймёт, '
                      'какое из них какое и что можно удалить.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: AppColors.textMuted, fontSize: 14),
                    ),
                    const SizedBox(height: 24),
                    DeviceNameField(
                      controller: _label,
                      errorText: _nameError,
                      autofocus: true,
                      onSubmitted: (_) => _busy ? null : _join(),
                    ),
                    const SizedBox(height: 24),
                    SizedBox(
                      height: 50,
                      child: FilledButton(onPressed: _busy ? null : _join, child: const Text('Подключить')),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const BrandMark(),
                  const SizedBox(height: 26),
                  Text(
                    'Подключить кассу к заведению',
                    textAlign: TextAlign.center,
                    style: AppFonts.display(30),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _intro,
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 14),
                  ),
                  const SizedBox(height: 24),
                  if (WebHost.venue.isEmpty) ...[
                  TextField(
                    controller: _slug,
                    autofocus: true,
                    style: TextStyle(color: AppColors.textPrimary),
                    decoration: const InputDecoration(
                      labelText: 'Код заведения',
                      hintText: 'kafe-leto',
                    ),
                    onSubmitted: (_) => _busy ? null : _join(),
                  ),
                  const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: _code,
                    style: TextStyle(color: AppColors.textPrimary),
                    decoration: const InputDecoration(
                      labelText: 'Код приглашения устройства',
                    ),
                    onSubmitted: (_) => _busy ? null : _join(),
                  ),
                  const SizedBox(height: 12),
                  DeviceNameField(
                    controller: _label,
                    errorText: _nameError,
                    onSubmitted: (_) => _busy ? null : _join(),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 16),
                    Text(_error!, style: TextStyle(color: AppColors.danger, fontSize: 13)),
                  ],
                  const SizedBox(height: 24),
                  SizedBox(
                    height: 50,
                    child: FilledButton(
                      onPressed: _busy ? null : _join,
                      child: _busy
                          ? const SizedBox(
                              width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Text('Присоединить'),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(children: [
                    Expanded(child: Divider(color: AppColors.border)),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Text('или', style: TextStyle(color: AppColors.textMuted, fontSize: 13)),
                    ),
                    Expanded(child: Divider(color: AppColors.border)),
                  ]),
                  const SizedBox(height: 16),
                  SizedBox(
                    height: 50,
                    child: OutlinedButton(
                      onPressed: _busy ? null : _tryDemo,
                      child: const Text('Попробовать демо'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Демо-сеть из двух заведений: залы со столами, меню с фото, брони, гости '
                    'и отчёты, у каждой точки свои сотрудники — без регистрации, сбрасывается через 3 дня.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12),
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

/// Удалено / заблокировано — по ошибке присоединения (`gone`, `blocked`),
/// иначе null (обычная ошибка: показываем текст как раньше).
String? venueProblemOf(Object e) {
  if (e is VenueGone) return 'gone';
  if (e is VenueBlocked) return 'blocked';
  final t = e.toString();
  if (t.contains('subscription-blocked') || t.contains('подписка заведения не оплачена')) return 'blocked';
  return null;
}
