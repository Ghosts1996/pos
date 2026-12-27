import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/material.dart';
import 'services/win/touch_keyboard.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:mobile_scanner/mobile_scanner.dart' show MobileScannerPlatform;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'build_info.dart';
import 'firebase_options.dart';
import 'models/employee.dart';
import 'models/tenant_models.dart';
import 'services/hall_lock.dart';
import 'services/receipt_toggles.dart';
import 'services/ui_scale.dart';
import 'services/window_mode.dart';
import 'services/ai/tooken_client.dart';
import 'services/app_bootstrap.dart';
import 'services/app_lock.dart';
import 'services/app_scope.dart';
import 'services/app_update_service.dart';
import 'services/auth_service.dart';
import 'services/demo_gate.dart';
import 'services/saas_device_join_service.dart';
import 'services/plan_capabilities.dart';
import 'services/gateway_cache_service.dart';
import 'services/subscription_gate.dart';
import 'services/tenant_config_service.dart';
import 'screens/image_preload_screen.dart';
import 'screens/pin_lock_screen.dart';
import 'screens/saas/demo_reset_screen.dart';
import 'screens/saas/saas_device_pairing_screen.dart';
import 'screens/saas/saas_subscription_blocked_screen.dart';
import 'screens/saas/device_limit_screen.dart';
import 'screens/setup_required_screen.dart';
import 'theme/app_colors.dart';
import 'theme/app_theme.dart';
import 'theme/theme_controller.dart';
import 'utils/adaptive.dart';
import 'utils/release_error_widget.dart';
import 'utils/startup_log.dart';
import 'widgets/extra_day_frame.dart';
import 'widgets/system_bars_frame.dart';
import 'widgets/app_update_banner.dart';
import 'widgets/missing_data_frame.dart';
import 'widgets/people_refresh.dart';
import 'widgets/win_alerts.dart';
import 'widgets/web_kassa_frame.dart';
import 'services/web/web_host.dart';
import 'data/app_db.dart';
import 'data/missing_data.dart';
import 'services/app_auth.dart';
import 'screens/saas_no_connection_screen.dart';
import 'services/cam_relay.dart';
import 'services/cam_archive/cam_archive.dart';
import 'services/device_name.dart';
import 'services/moment_links.dart';

// Данные проекта Supabase (Project Settings → API в Supabase Dashboard).
// Используется ТОЛЬКО для хранения фото меню (Storage) — anon key публичный
// по своей природе (как web API key у Firebase), доступ к бакету
// регулируется policy в Supabase, а не секретностью этого ключа.
const _supabaseUrl = 'https://acmdrgwemtbbroedilnk.supabase.co';
const _supabaseAnonKey =
    'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImFjbWRyZ3dlbXRiYnJvZWRpbG5rIiwicm9sZSI6ImFub24iLCJpYXQiOjE3ODczNTIyODEsImV4cCI6MjEwMjkyODI4MX0.fHrTveYc2bj_WPy4OCOkwzipVFoEL7mQxmbAKYGEy3o';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  installReleaseErrorWidget();
  StartupLog.installErrorHooks();
  // Свернули кассу — при возвращении PIN (AppLock). До runApp: «Назад» под
  // блокировкой должен достаться ему раньше, чем навигатору.
  AppLock.instance.start();
  // Тема этого устройства (тёмная, светлая или как в системе) — до первого
  // кадра, чтобы экран не мигал другой палитрой.
  await ThemeController.instance.load();
  if (kIsWeb && !await WebHost.takeOver()) {
    runApp(const WebSecondTabApp());
    return;
  }
  WebHost.start();
  // Распознавание кодов камерой — своя копия библиотеки, а не с чужого сайта.
  if (kIsWeb) MobileScannerPlatform.instance.setBarcodeLibraryScriptUrl('zxing.js');

  String? startupError;
  var ready = false;
  // true — SaaS-сборка (kSaasMode), вход прошёл, но это устройство ещё не
  // состоит ни в одном заведении: показываем экран присоединения по коду
  // приглашения вместо обычного запуска. В обычной (не-SaaS) сборке этот
  // флаг всегда false — экран регистрации устройства остаётся тем же, что
  // и был (StaffDeviceSetupScreen внутри LoginScreen), см. ниже.
  var needsPairing = false;
  // Прежнее заведение — демо, которое за 3 дня удалилось на сервере:
  // экран присоединения сразу откроет новое демо (см. DemoGate).
  var lostDemo = false;

  // Если firebase_options.dart ещё не заполнен реальными ключами
  // (flutterfire configure не запускался), не пытаемся инициализировать
  // Firebase — сразу покажем понятный экран с инструкцией, а не упадём.
  if (DefaultFirebaseOptions.isConfigured) {
    try {
      // Windows — единственная платформа, где ключи Firebase не запечены в
      // сборку через --dart-define, а приходят рантайм-запросом к
      // saas-gateway (см. docstring resolveWindowsOptions в
      // firebase_options.dart) — вызывается ДО initializeApp, иначе
      // currentPlatform ниже бросит StateError.
      // SaaS: Firebase (Google, США) не запускается — данные и вход только
      // на своём сервере в РФ, трансграничной передачи нет.
      if (DefaultFirebaseOptions.useFirebase) {
        await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
      }
      await AppDb.init();
      // Вход: свой вход платформы (сервер в РФ) или Firebase — решает сервер.
      await AppAuth.instance.init();
      StartupLog.step('Firebase инициализирован');

      // Офлайн-режим кассы: при обрыве интернета зал продолжает работать
      // на локальном кэше, изменения уезжают в облако при восстановлении
      // связи. Ставится до первого обращения к Firestore.
      //
      // Windows — без cacheSizeBytes: кодек плагина cloud_firestore для
      // Windows (FirestoreCodec, FIRESTORE_SETTINGS) читает размер кэша
      // только как 64-битное число, а -1 (CACHE_SIZE_UNLIMITED) и любое
      // значение меньше 2^31 Dart передаёт 32-битным. Настройки уходят в
      // нативный код вместе с каждой ссылкой на документ — и касса
      // закрывалась без сообщения сразу после «Подключаем ваше заведение…»
      // (std::bad_variant_access). Без размера плагин берёт свои 100 МБ.
      if (!AppDb.isLocal) FirebaseFirestore.instance.settings = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows
          ? const Settings(persistenceEnabled: true)
          : const Settings(
              persistenceEnabled: true,
              cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
            );

      if (kSaasMode) {
        // SaaS: вход и выбор заведения — отдельной функцией: при сбое связи
        // экран «Нет связи с сервером» повторяет именно этот шаг.
        final b = await _saasBoot();
        ready = b.ready;
        needsPairing = b.needsPairing;
        lostDemo = b.lostDemo;
      } else {
        // Вход в Firebase Auth и инициализация Supabase не зависят друг от
        // друга — запускаем параллельно, чтобы старт приложения ждал только
        // большее из двух, а не их сумму.
        await Future.wait([
          AuthService().ensureSignedIn(),
          Supabase.initialize(url: _supabaseUrl, publishableKey: _supabaseAnonKey),
        ]);
        StartupLog.step('вход выполнен');
        // Обычная (одно-арендная) сборка — поведение не изменилось ни на
        // йоту по сравнению с версией до появления SaaS-режима.
        ready = true;
        startBackgroundServices();
      }
    } catch (e) {
      startupError = e.toString();
      StartupLog.step('ошибка запуска: $e');
      if (kIsWeb) debugPrint('касса, ошибка запуска: $e');
    }
  }

  // Обновления изнутри — только у сборок из «Собрать APK» (см. AppUpdateService).
  AppUpdateService.start(app: 'pos');
  // Windows: на весь экран без рамки (выбор кассира запоминается).
  unawaited(WindowMode.init());
  // Windows: размер кнопок и текста, выбранный на этом устройстве.
  await UiScale.load();
  // Карту зала закрепили «замком» на этом устройстве — так и открываем.
  if (kSaasMode) await HallLock.load();
  // Тумблеры чека на экране оплаты — как их оставили.
  if (kSaasMode) await ReceiptToggles.load();

  // «🎥 Момент» из бота заведения: касса открывает окно камеры на событии.
  if (kSaasMode && !kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
    unawaited(MomentLinks.instance.start());
  }
  if (kIsWeb) unawaited(DeviceName.remember());
  // Камера через кассу заведения: эта касса передаёт поток другим кассам.
  if (kSaasMode && !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.windows)) {
    CamRelay.instance.start();
    unawaited(DeviceName.remember());
    // На Android запись ведёт служба кассы, на Windows — сама касса.
    if (defaultTargetPlatform == TargetPlatform.windows) unawaited(CamArchive.instance.start());
  }
  // Сенсорный моноблок без клавиатуры: поле ввода открывает экранную клавиатуру Windows.
  unawaited(WinTouchKeyboard.start());

  runApp(HookahPosApp(
    ready: ready,
    needsPairing: needsPairing,
    lostDemo: lostDemo,
    startupError: startupError,
  ));
}

/// SaaS: вход платформы и выбор заведения. Вызывается при запуске и
/// повторно с экрана «Нет связи с сервером» (SaasNoConnectionScreen).
Future<({bool ready, bool needsPairing, bool lostDemo})> _saasBoot() async {
  var ready = false;
  var needsPairing = false;
  var lostDemo = false;
  await AuthService().ensureSignedIn();
  StartupLog.step('вход выполнен');
  // ИИ кассы — через сервер платформы, как у гостя: заведению не нужен
  // VPN (провайдеры вроде Gemini не пускают планшеты из России), а
  // сервер сам заменит модель, которую провайдер убрал.
  if (kSaasGatewayUrl.isNotEmpty) TookenClient.instance.useGatewayProxy(kSaasGatewayUrl);
  // SaaS: доступ — членство в заведении, а не общий секрет. После
  // перезапуска оно уже есть, при первом запуске надо присоединиться.
  final tenantConfigService = TenantConfigService();
  await tenantConfigService.loadFromCache();
  var cachedDemo = tenantConfigService.current?.tenant.demo == true;
  final uid = AppAuth.instance.currentUser?.uid;
  TenantConfig? config;
  if (uid != null) {
    try {
      StartupLog.step('чтение заведения');
      config = await tenantConfigService.refresh(uid);
    } catch (_) {
      // Сети нет — доверяем локальному кэшу (офлайн-грейс-период,
      // см. TenantConfigService.isStale), а не блокируем POS.
      config = tenantConfigService.current;
    }
  }
  // Касса заведения поставлена поверх другой (обычно поверх демо с
  // сайта) — сначала присоединяемся к заведению этой сборки.
  if (config != null && await PresetJoinMarker.pending(config.tenant)) {
    config = null;
    cachedDemo = false;
  }
  StartupLog.step(config == null ? 'заведение не выбрано — экран присоединения' : 'заведение ${config.tenant.id}');
  if (config != null) {
    AppScope.enterTenant(config.tenant.id,
        branding: config.branding, slug: config.tenant.slug, chainId: config.tenant.chainId, demo: config.tenant.demo, demoPins: config.tenant.demoPins, demoCode: config.tenant.demoCode);
    // Предзагрузка статических данных (меню, сотрудники, профиль) через
    // saas-gateway вместо прямых Firestore-подписок — уменьшает чтения.
    unawaited(GatewayCacheService.instance.init(config.tenant.id));
    // Живой сторож жёсткой блокировки — держит смену
    // tenants/subscriptions под наблюдением всё время работы
    // приложения, а не только на старте (см. subscription_gate.dart:
    // без этого просрочка, наступившая посреди смены, ничего бы не
    // меняла до следующего перезапуска планшета).
    SubscriptionGate.watch(config.tenant.id, config);
    // Что входит в тариф: приложение гостя, ИИ, лимит сотрудников.
    PlanCapabilitiesService.watch(config.tenant.id);
    // Лимит устройств с кассой по тарифу.
    if (uid != null) DeviceLimitGate.watch(config.tenant.id, uid);
    // Демо живёт 3 дня, потом сбрасывается в исходный вид.
    DemoGate.watch(config);
    final chainId = config.tenant.chainId;
    if (chainId != null && uid != null) {
      unawaited(SaasDeviceJoinService.ensureChainMembership(
          chainId: chainId, tenantId: config.tenant.id, uid: uid));
    }
    ready = true;
    startBackgroundServices();
  } else {
    needsPairing = true;
    lostDemo = cachedDemo;
  }
  return (ready: ready, needsPairing: needsPairing, lostDemo: lostDemo);
}

/// Повтор запуска SaaS-кассы после сбоя связи: удалось — приложение
/// открывается заново уже с заведением (или экраном присоединения).
Future<void> _retrySaasBoot() async {
  final b = await _saasBoot();
  runApp(HookahPosApp(ready: b.ready, needsPairing: b.needsPairing, lostDemo: b.lostDemo));
}

class HookahPosApp extends StatelessWidget {
  final bool ready;
  final bool needsPairing;
  final bool lostDemo;
  final String? startupError;

  const HookahPosApp({
    super.key,
    required this.ready,
    this.needsPairing = false,
    this.lostDemo = false,
    this.startupError,
  });

  @override
  Widget build(BuildContext context) {
    // Смена темы (тёмная/светлая) — новый ThemeData, навигатор остаётся.
    return ValueListenableBuilder<int>(
      valueListenable: ThemeController.instance.revision,
      builder: (context, _, __) => _app(),
    );
  }

  static Widget _screens(Widget child) => kSaasMode ? ExtraDayFrame(child: MissingDataFrame(child: child)) : child;

  Widget _app() {
    return MaterialApp(
      title: 'ZalPOS',
      navigatorKey: appNavigatorKey,
      navigatorObservers: [if (kSaasMode) MissingData.observer],
      debugShowCheckedModeBanner: false,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('ru', 'RU'), Locale('en', 'US')],
      locale: const Locale('ru', 'RU'),
      // Тема — выбор этого устройства (ThemeController): по умолчанию тёмная
      // «Графит и медь» для вечернего зала, по желанию светлая «Слоновая
      // кость и медь» или как в системе. Палитру уже поставил контроллер,
      // поэтому обе темы здесь — одна и та же, текущая.
      //
      // Касса у всех заведений в фирменном стиле ZalPOS: это рабочий
      // инструмент персонала, гости её не видят. Брендинг заведения (цвета,
      // логотип, название) — только для приложения гостя и веб-меню.
      theme: AppTheme.current,
      darkTheme: AppTheme.current,
      themeMode: AppColors.isLight ? ThemeMode.light : ThemeMode.dark,
      // Перед экраном входа — прогрев дискового кэша фото меню (см.
      // ImagePreloadScreen), чтобы дальше открытие меню не грузило фото по
      // сети и не подвисало на слабых POS-планшетах.
      home: needsPairing
          ? SaasDevicePairingScreen(lostDemo: lostDemo)
          : ready
              ? const ImagePreloadScreen()
              : kSaasMode
                  ? SaasNoConnectionScreen(errorDetails: startupError, onRetry: _retrySaasBoot)
                  : SetupRequiredScreen(errorDetails: startupError),
      // Жёсткая блокировка при просроченной подписке (SubscriptionGate,
      // одно-арендная сборка её никогда не поднимает — blocked остаётся
      // false навсегда) — builder оборачивает ЛЮБОЙ текущий экран, а не
      // только "домашний": перекрывает происходящее посреди смены, а не
      // только при запуске.
      //
      // Поверх — плашка «Вышла новая версия» (AppUpdateBanner): видна на
      // любом экране, обновление качается и ставится прямо из кассы.
      //
      // Снаружи всего — AdaptiveAppFrame: предел системного шрифта и
      // вертикальная ориентация на телефоне (планшет — любая).
      //
      // Кассу свернули (AppLock) — поверх ввод PIN того, кто в ней работал.
      //
      // Демо прожило 3 дня (DemoGate) — поверх всего экран сброса: он
      // открывает новое демо в исходном виде.
      // Оба экрана накрывают кассу, а не заменяют её: навигатор остаётся
      // на месте — под блокировкой недонабранный чек не теряется, а сброс
      // открывает вход в новое демо с чистого стека.
      builder: (context, child) => SystemBarsFrame(
        color: AppColors.background,
        child: PeopleRefresh(
        child: AdaptiveAppFrame(
        child: WebKassaFrame(child: WinKeyboardFrame(child: UiScaleFrame(child: _windowsAlerts(AppUpdateBanner(
          child: ValueListenableBuilder<bool>(
            valueListenable: DemoGate.expired,
            builder: (context, demoExpired, _) => ValueListenableBuilder<Employee?>(
              valueListenable: AppLock.instance.locked,
              builder: (context, lockedBy, _) {
                final covered = demoExpired || lockedBy != null;
                // Scaffold экранов блокировки и сброса непрозрачен для
                // касаний, а касса под ними ещё и выключена для фокуса и
                // диктора (TalkBack): иначе её кнопки нажимались бы из-под
                // блокировки. Обёртки не меняют дерево — состояние кассы
                // сохраняется.
                return Stack(children: [
                  ExcludeFocus(
                    excluding: covered,
                    child: ExcludeSemantics(
                      excluding: covered,
                      child: ValueListenableBuilder<bool>(
                        valueListenable: SubscriptionGate.blocked,
                        builder: (context, isBlocked, _) => isBlocked
                            ? const SaasSubscriptionBlockedScreen()
                            : ValueListenableBuilder<DeviceLimitState?>(
                                valueListenable: DeviceLimitGate.over,
                                builder: (context, over, _) =>
                                    over != null ? const DeviceLimitHost() : _screens(child ?? const SizedBox.shrink()),
                              ),
                      ),
                    ),
                  ),
                  if (lockedBy != null)
                    Positioned.fill(
                      child: ExcludeSemantics(
                        excluding: demoExpired,
                        child: PinLockScreen(key: ValueKey(lockedBy.id), employee: lockedBy),
                      ),
                    ),
                  if (demoExpired) const Positioned.fill(child: DemoResetScreen()),
                ]);
              },
            ),
          ),
        ),
      ))))),
      ),
      ),
    );
  }
}

/// Уведомления Windows-кассы — поверх любого её экрана.
Widget _windowsAlerts(Widget child) => isWindowsApp || (kSaasMode && kIsWeb) ? WinAlertsHost(child: child) : child;
