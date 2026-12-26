import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Color;
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../build_info.dart';
import '../../services/app_auth.dart';
import '../../services/app_scope.dart';
import '../../services/background_boot.dart';
import '../../services/notification_service.dart';
import 'kolibri_notifications.dart';
import '../../services/resume_hook.dart';

/// Держит приложение гостя на связи в фоне — как HallWatchService у кассы.
///
/// Уведомления гостя (бронь подтвердили, заказ готов, курьер в пути,
/// начислены бонусы, подарок от заведения) показывает само приложение,
/// слушая свои документы на сервере в РФ: push-сервисов Google и Apple у
/// платформы нет (152-ФЗ). Смахнутое приложение Android выгружает, поэтому
/// держим foreground-службу: пока она работает, слушает её изолят, — в том
/// числе с выключенным экраном, после смахивания и после перезагрузки.
///
/// Android требует от службы плашку в шторке, поэтому служба работает только
/// пока гостю есть чего ждать ([guestIsWaiting]): сел за стол, ждёт бронь или
/// заказ. Дождался — служба останавливается, и плашка исчезает сама. В профиле
/// её можно не пускать вовсе. Только Android и только SaaS-сборка.
class GuestWatchService {
  GuestWatchService._();
  static final GuestWatchService instance = GuestWatchService._();

  static const tenantKey = 'kolibri_watch_tenant_v1';
  static const chainKey = 'kolibri_watch_chain_v1';
  static const titleKey = 'kolibri_watch_title_v1';
  static const offKey = 'kolibri_watch_off_v1';
  static const _channelKey = 'kolibri_watch_channel_v1';

  /// Гость ушёл из-за стола — бонусы за визит начислят в следующие минуты.
  static const grace = Duration(minutes: 5);
  Timer? _leave;
  VoidCallback? _unfollow;

  static Future<bool> allowed() async => !((await SharedPreferences.getInstance()).getBool(offKey) ?? false);

  /// Переключатель в профиле гостя.
  Future<void> setAllowed(bool on) async {
    await (await SharedPreferences.getInstance()).setBool(offKey, !on);
    on ? _decide?.call() : await stop();
  }

  VoidCallback? _decide;

  /// Держит службу ровно столько, сколько гостю есть чего ждать.
  void follow({required String tenantId, String? chainId, String Function()? venueName}) {
    if (!supported) return;
    _unfollow?.call();
    final waiting = KolibriNotifications.instance.waiting;
    bool? was;
    void decide() {
      final now = waiting.value;
      if (now == null) return;
      _leave?.cancel();
      _leave = null;
      if (now) {
        unawaited(() async {
          if (!await allowed()) return stop();
          await start(tenantId: tenantId, chainId: chainId, venueName: venueName?.call() ?? '');
        }());
      } else if (was ?? false) {
        _leave = Timer(grace, () => unawaited(stop()));
      } else {
        unawaited(stop());
      }
      was = now;
    }

    _decide = decide;
    unawaited(_moveChannel());
    waiting.addListener(decide);
    _unfollow = () => waiting.removeListener(decide);
    decide();
  }

  /// Гость вышел из профиля.
  Future<void> unfollow() async {
    _unfollow?.call();
    _unfollow = _decide = null;
    _leave?.cancel();
    _leave = null;
    await stop();
  }

  bool _started = false;
  late final ResumeHook _resume = ResumeHook(revive);

  static bool get supported => kSaasMode && !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// Запускает службу для заведения [tenantId] (у сети — и [chainId]).
  /// Сменилось заведение — служба переключается на него. true — работает.
  Future<bool> start({required String tenantId, String? chainId, String venueName = ''}) async {
    if (!supported || tenantId.isEmpty) return false;
    _resume.attach();
    var changed = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      changed = prefs.getString(tenantKey) != tenantId || (prefs.getString(chainKey) ?? '') != (chainId ?? '');
      await prefs.setString(tenantKey, tenantId);
      if (chainId == null || chainId.isEmpty) {
        await prefs.remove(chainKey);
      } else {
        await prefs.setString(chainKey, chainId);
      }
      if (venueName.isNotEmpty) await prefs.setString(titleKey, venueName);
    } catch (_) {
      return false;
    }
    if (_started) {
      if (changed) _send('tenant');
      return true;
    }
    _started = true;
    // Канал тихий: без звука и вибрации, внизу шторки. Громкость канала
    // Android запоминает навсегда, и у части телефонов прежний канал остался
    // громким — поэтому новый, а прежние удаляем. Служба, поднятая прошлой
    // версией, держит старый канал: сначала останавливаем её.
    await _moveChannel();
    if (await _tryStart(venueName)) return true;
    _started = false;
    return false;
  }

  Future<void> _moveChannel() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString(_channelKey) == channelId) return;
      if (await FlutterForegroundTask.isRunningService) await FlutterForegroundTask.stopService();
      for (final id in const ['guest_watch_silent', 'guest_watch_min', 'guest_watch_quiet', 'guest_watch_low']) {
        await NotificationService.instance.deleteChannel(id);
      }
      await prefs.setString(_channelKey, channelId);
    } catch (_) {
      // Не вышло — попробуем при следующем запуске, служба важнее.
    }
  }

  /// Приложение снова на экране: если система остановила службу (лимит
  /// Android 15 на фоновую работу, нехватка памяти) — запускаем заново
  /// для того же заведения.
  Future<void> revive() async {
    if (!supported || !_started) return;
    try {
      if (await FlutterForegroundTask.isRunningService) return;
      final prefs = await SharedPreferences.getInstance();
      final tenantId = prefs.getString(tenantKey) ?? '';
      if (tenantId.isEmpty) return;
      _started = false;
      await start(tenantId: tenantId, chainId: prefs.getString(chainKey), venueName: prefs.getString(titleKey) ?? '');
    } catch (_) {}
  }

  /// Гость вышел или удалил свои данные — служба больше не нужна.
  Future<void> stop() async {
    _started = false;
    if (!supported) return;
    try {
      await FlutterForegroundTask.stopService();
    } catch (_) {}
  }

  void _send(String message) {
    try {
      FlutterForegroundTask.sendDataToTask(message);
    } catch (_) {}
  }

  Future<bool> _tryStart(String venueName) async {
    try {
      FlutterForegroundTask.init(
        androidNotificationOptions: AndroidNotificationOptions(
          channelId: channelId,
          channelName: 'Ждём ответ заведения',
          channelDescription: 'Тихая запись, пока вы ждёте бронь или заказ либо сидите за столом. Потом исчезает сама.',
          channelImportance: NotificationChannelImportance.LOW,
          priority: NotificationPriority.MIN,
          visibility: NotificationVisibility.VISIBILITY_SECRET,
          enableVibration: false,
          playSound: false,
          showWhen: false,
          showBadge: false,
          onlyAlertOnce: true,
        ),
        iosNotificationOptions: const IOSNotificationOptions(
          showNotification: false,
          playSound: false,
        ),
        foregroundTaskOptions: ForegroundTaskOptions(
          // Своя периодическая работа не нужна: служба держит процесс, а
          // документы гостя слушает её изолят.
          eventAction: ForegroundTaskEventAction.nothing(),
          autoRunOnBoot: true,
          autoRunOnMyPackageReplaced: true,
          // Без вейклоков: они держат процессор включённым и съедают батарею.
          allowWakeLock: false,
          allowWifiLock: false,
        ),
      );
      final title = venueName.isEmpty ? 'Уведомления заведения' : venueName;
      if (await FlutterForegroundTask.isRunningService) {
        await FlutterForegroundTask.updateService(
          notificationTitle: title,
          notificationText: _text,
          notificationIcon: _icon,
        );
        _send('tenant');
        return true;
      }
      await FlutterForegroundTask.startService(
        notificationTitle: title,
        notificationText: _text,
        notificationIcon: _icon,
        callback: guestWatchCallback,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  static const _text = 'Сообщим о брони и заказе';
  static const channelId = 'guest_waiting';

  /// Белый силуэт (drawable/ic_notification, meta-data
  /// com.zalpos.notification_icon — добавляет сборка APK).
  static const _icon = NotificationIcon(
    metaDataName: 'com.zalpos.notification_icon',
    backgroundColor: Color(0xFFB35C30),
  );
}

/// Точка входа службы. Функция верхнего уровня с этой пометкой — иначе её
/// вырежет компилятор релизной сборки.
@pragma('vm:entry-point')
void guestWatchCallback() {
  FlutterForegroundTask.setTaskHandler(_GuestWatchHandler());
}

/// Здесь слушаются документы гостя, когда приложение закрыто: изолят
/// службы живёт отдельно от приложения, поэтому всё поднимаем заново.
class _GuestWatchHandler extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) => _enter();

  Future<void> _enter() async {
    try {
      // Свежие записи приложения (вход, заведение) — с диска: у изолята своя
      // копия, и после смены входа или заведения она устарела.
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      if (prefs.getBool(GuestWatchService.offKey) ?? false) {
        await FlutterForegroundTask.stopService();
        return;
      }
      // Вход — только сохранённый: создавать гостю новый вход в фоне нельзя,
      // иначе бонусы остались бы на прежнем.
      if (!await bootBackgroundIsolate()) return;
      final tenantId = prefs.getString(GuestWatchService.tenantKey) ?? '';
      if (tenantId.isEmpty) return;
      final chainId = prefs.getString(GuestWatchService.chainKey);
      AppScope.enterTenant(tenantId, chainId: (chainId ?? '').isEmpty ? null : chainId);
      final uid = AppAuth.instance.currentUser?.uid ?? '';
      if (uid.isEmpty) return;
      NotificationService.guestApp = kSaasMode;
      await NotificationService.instance.init();
      KolibriNotifications.instance.waiting.removeListener(_done);
      KolibriNotifications.instance.waiting.addListener(_done);
      await KolibriNotifications.instance.start(uid);
    } catch (_) {
      // Не вышло — уведомлений в фоне не будет, но приложение цело.
    }
  }

  bool? _was;
  Timer? _leave;

  /// Приложение закрыто, а ждать больше нечего — служба уходит сама.
  void _done() {
    final now = KolibriNotifications.instance.waiting.value;
    if (now == null) return;
    _leave?.cancel();
    _leave = now
        ? null
        : Timer(_was ?? false ? GuestWatchService.grace : const Duration(seconds: 20), () => unawaited(FlutterForegroundTask.stopService()));
    _was = now;
  }

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  void onReceiveData(Object data) {
    if (data != 'tenant') return;
    // Гость сменил заведение сети или вошёл заново — слушаем нового.
    unawaited(KolibriNotifications.instance.stop().then((_) => _enter()));
  }

  /// [isTimeout] — Android 15+ остановил службу по лимиту времени (6 часов
  /// в сутки в фоне). Закрываемся штатно — иначе система «роняет»
  /// приложение; при следующем открытии службу поднимет
  /// [GuestWatchService.revive].
  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) async {
    _leave?.cancel();
    KolibriNotifications.instance.waiting.removeListener(_done);
    await KolibriNotifications.instance.stop();
  }
}
