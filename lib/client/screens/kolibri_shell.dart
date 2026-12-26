import 'dart:async';
import 'package:flutter/material.dart' hide Text;
import '../../models/client_models.dart';
import '../../services/guest_link_service.dart';
import '../../services/plan_capabilities.dart';
import '../../services/venue_service.dart';
import '../../models/venue_models.dart';
import '../services/kolibri_auth_service.dart';
import '../services/kolibri_deep_links.dart';
import '../services/kolibri_image_cache.dart';
import '../services/kolibri_notifications.dart';
import '../services/guest_watch_service.dart';
import '../../services/app_scope.dart';
import '../theme/kolibri_theme.dart';
import '../widgets/check_picker_sheet.dart';
import '../widgets/kolibri_ai_chat.dart';
import 'kolibri_booking_screen.dart';
import 'kolibri_home_screen.dart';
import 'kolibri_menu_screen.dart';
import 'kolibri_profile_screen.dart';
import 'kolibri_visit_screen.dart';
import '../../utils/adaptive.dart';
import '../../utils/human_error.dart';
import '../i18n/tr_text.dart';
import '../i18n/guest_lang.dart';
import '../services/menu_translate.dart';

/// Корневой каркас приложения гостя: 5 вкладок + плавающая кнопка
/// ИИ-консьержа снизу справа, доступная с любого экрана.
class KolibriShell extends StatefulWidget {
  const KolibriShell({super.key, this.initialIndex = 0});

  /// Вкладка при открытии (после смены заведения сети из бронирования —
  /// сразу «Бронь»).
  final int initialIndex;

  @override
  State<KolibriShell> createState() => _KolibriShellState();
}

class _KolibriShellState extends State<KolibriShell> {
  final _auth = KolibriAuthService();
  final _link = GuestLinkService();
  late int _index = widget.initialIndex;

  /// Стрим профиля кэшируется и пересоздаётся только при смене аккаунта:
  /// StreamBuilder сравнивает стримы по ссылке, и новый стрим на каждом
  /// build() переподписывался бы при любом переключении вкладки.
  String _uid = '';
  Stream<ClientProfile?>? _profileStream;
  StreamSubscription? _authSub;

  @override
  void initState() {
    super.initState();
    // Фоном скачиваем все фото меню сразу при запуске: дальше меню
    // открывается мгновенно и работает даже без сети.
    KolibriImageCache.instance.warmUp();
    // Перевод текстов заведения (афиша, правила) — не только с экрана меню.
    MenuTranslate.instance.probe(AppScope.tenantId ?? '');

    _syncAccount();
    // Вход по номеру телефона меняет uid (анонимный аккаунт связывается с
    // телефонным либо заменяется существующим). Без этой подписки оболочка
    // продолжала бы слушать профиль старого аккаунта, а уведомления
    // приходили бы не тому гостю.
    _authSub = _auth.authStateChanges().listen((user) {
      if (mounted) setState(_syncAccount);
      // Сессия пропала на ходу (аккаунт недоступен на сервере) — вернуть
      // прежний аккаунт по ключу восстановления или завести новый.
      if (user == null) unawaited(_auth.ensureGuest().then((_) {}, onError: (_) {}));
    });

    // QR со стола, отсканированный обычной камерой телефона, открывает
    // приложение и сразу привязывает стол.
    final links = KolibriDeepLinks.instance
      ..onTableBound = (_) {
        if (!mounted) return;
        setState(() => _index = 3);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Готово! Ваш счёт открыт')),
        );
      }
      ..onFailed = (message) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
      }
      ..onNeedsPhone = () {
        if (!mounted) return;
        setState(() => _index = 4);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Укажите номер телефона в профиле, чтобы сесть за стол')),
        );
      }
      // За столом несколько счетов — спрашиваем, какой из них гостя.
      ..onChooseCheck = (tableId, tableName, checks, tableKey) async {
        if (!mounted) return;
        final picked = await CheckPickerSheet.show(
          context,
          tableName: tableName,
          checks: checks,
        );
        if (picked == null || !mounted) return;
        try {
          await _link.bindToSession(_auth.uid, tableId, picked.id, tableKey: tableKey);
        } catch (e) {
          // «Чек занят» и обрыв сети — одинаково: сказать гостю, что не так.
          if (!mounted) return;
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(humanError(e))));
          return;
        }
        if (!mounted) return;
        setState(() => _index = 3);
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Готово! Ваш счёт открыт')),
        );
      };
    links.start();
  }

  /// Переключает оболочку на текущий аккаунт: стрим профиля и адресата
  /// локальных уведомлений.
  void _syncAccount() {
    final uid = _auth.uid;
    if (uid == _uid && _profileStream != null) return;
    _uid = uid;
    _profileStream = uid.isEmpty ? null : _link.profileStream(uid);

    // Уведомления гостя без сервера: статус брони, готовность заказа,
    // бонусы и напоминание за час до брони (Cloud Functions нет).
    unawaited(KolibriNotifications.instance.start(uid));
    // И при закрытом приложении: фоновая служба слушает то же самое в своём
    // изоляте (Android). Одинаковые уведомления от приложения и службы
    // приходят под одним номером — гость видит одно. Ждать нечего —
    // службы и её плашки в шторке нет.
    if (uid.isEmpty) {
      unawaited(GuestWatchService.instance.unfollow());
    } else {
      GuestWatchService.instance.follow(
        tenantId: AppScope.tenantId ?? '',
        chainId: AppScope.chainId,
        venueName: () => VenueService.instance.cached.name,
      );
    }
  }

  @override
  void dispose() {
    unawaited(_authSub?.cancel());
    KolibriDeepLinks.instance.stop();
    unawaited(KolibriNotifications.instance.stop());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Профиль заведения (тип: кальянная/ресторан…) приходит асинхронно —
    // вкладки и главная перерисуются, когда он придёт.
    return ValueListenableBuilder<VenueProfile>(
      valueListenable: VenueService.instance.notifier,
      builder: (context, venue, _) => _shell(venue.terms.isHookah),
    );
  }

  Widget _shell(bool hookah) {
    return StreamBuilder<ClientProfile?>(
      stream: _profileStream,
      builder: (context, snap) {
        final profile = snap.data;
        final atTable = (profile?.activeSessionId ?? '').isNotEmpty;

        final pages = [
          KolibriHomeScreen(profile: profile, onOpenTab: (i) => setState(() => _index = i)),
          const KolibriMenuScreen(),
          const KolibriBookingScreen(),
          KolibriVisitScreen(profile: profile),
          KolibriProfileScreen(profile: profile),
        ];

        return Scaffold(
          // На планшете вкладки — колонкой по центру: карточки и меню,
          // растянутые на 1280 dp, читались хуже, чем на телефоне.
          body: SafeArea(bottom: false, child: CenteredBody(maxWidth: 760, child: pages[_index])),
          // ИИ-помощника нет в тарифе заведения — кнопку не показываем.
          floatingActionButton: ValueListenableBuilder<PlanCapabilities>(
            valueListenable: PlanCapabilitiesService.current,
            builder: (context, caps, _) => caps.ai
                ? FloatingActionButton.small(
                    backgroundColor: KolibriColors.primary,
                    onPressed: () => KolibriAiChat.show(context, guestUid: _auth.uid),
                    tooltip: tr(context, 'ИИ-помощник'),
                    child: Icon(Icons.auto_awesome, color: KolibriColors.onPrimary, size: 18),
                  )
                : const SizedBox.shrink(),
          ),
          // Штатное место кнопки — снизу справа, над панелью вкладок.
          // Было endTop: без AppBar эта позиция ставит кнопку центром ровно
          // на верхнюю границу экрана, поэтому она наезжала на заголовок
          // («Добрый вечер, …») и выглядела обрезанной. Внизу справа у всех
          // экранов оставлен пустой отступ (100–140 px), так что кнопка ничего
          // не перекрывает.
          floatingActionButtonLocation: FloatingActionButtonLocation.endFloat,
          bottomNavigationBar: NavigationBar(
            selectedIndex: _index,
            onDestinationSelected: (i) => setState(() => _index = i),
            destinations: [
              NavigationDestination(
                icon: const Icon(Icons.home_outlined),
                selectedIcon: const Icon(Icons.home),
                label: tr(context, 'Главная'),
              ),
              NavigationDestination(
                icon: const Icon(Icons.restaurant_menu_outlined),
                selectedIcon: const Icon(Icons.restaurant_menu),
                label: tr(context, 'Меню'),
              ),
              NavigationDestination(
                icon: const Icon(Icons.event_available_outlined),
                selectedIcon: const Icon(Icons.event_available),
                label: tr(context, 'Бронь'),
              ),
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: atTable,
                  backgroundColor: KolibriColors.accent,
                  child: Icon(hookah ? Icons.local_fire_department_outlined : Icons.table_restaurant_outlined),
                ),
                selectedIcon: Icon(hookah ? Icons.local_fire_department : Icons.table_restaurant),
                label: tr(context, 'Мой стол'),
              ),
              NavigationDestination(
                icon: const Icon(Icons.person_outline),
                selectedIcon: const Icon(Icons.person),
                label: tr(context, 'Профиль'),
              ),
            ],
          ),
        );
      },
    );
  }
}
