import 'dart:typed_data';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:flutter/foundation.dart' show kIsWeb;
import '../build_info.dart';
import '../utils/adaptive.dart';
import '../widgets/win_alerts.dart';

/// Локальные уведомления на POS-планшете.
///
/// Почему локальные, а не push: push через FCM требует сервера (Cloud
/// Functions), а он доступен только на платном тарифе Firebase. Локальные
/// уведомления планируются прямо на устройстве, работают без интернета и
/// ничего не стоят — для зала это даже надёжнее.
///
/// Три сценария:
///  • новая бронь или вызов гостя — уведомление сразу;
///  • через 35 минут после открытия стола — «пора менять угли»;
///  • за 10 минут до конца сеанса — «предложить продление».
class NotificationService {
  NotificationService._();
  static final NotificationService instance = NotificationService._();

  final _plugin = FlutterLocalNotificationsPlugin();
  bool _ready = false;

  /// Кто разбирает нажатия по уведомлению и его кнопкам.
  ///
  /// Передаются actionId (пусто — нажали по самому уведомлению) и payload,
  /// который клали при планировании. Приложение подставляет сюда свой
  /// обработчик, чтобы сервис не знал ничего о бронях и столах.
  void Function(String actionId, String payload)? onAction;

  /// Каналы разнесены, чтобы кальянщик мог отключить, например, только
  /// напоминания об углях, не потеряв уведомления о бронях.
  static AndroidNotificationChannel get _channelInstant => AndroidNotificationChannel(
        'kolibri_instant',
        guestApp ? 'Бронь, заказ и бонусы' : 'Брони и вызовы гостей',
        description: guestApp ? 'Ответ по брони, заказ готов, бонусы и подарки' : 'Новые брони из приложения и вызовы кальянщика',
        importance: Importance.high,
      );

  static AndroidNotificationChannel get _channelTimers => AndroidNotificationChannel(
        'kolibri_timers',
        guestApp ? 'Напоминания о брони' : 'Таймеры столов',
        description: guestApp ? 'За час и за 20 минут до брони' : 'Угли через 35 минут и окончание сеанса',
        importance: Importance.high,
      );

  /// Приложение гостя: в настройках телефона — только его уведомления, без
  /// кухни и столов кассы. Ставит точка входа приложения и его фоновой службы.
  static bool guestApp = false;

  /// Новый заказ на кухню: звучит громкостью будильника и повторяется,
  /// пока повар не нажмёт «Принял» (см. [showAlarm]).
  static final _channelKitchenAlarm = AndroidNotificationChannel(
    'zalpos_kitchen_alarm',
    'Новые заказы на кухню',
    description: 'Громкий повторяющийся сигнал, пока заказ не приняли',
    importance: Importance.max,
    enableVibration: true,
    vibrationPattern: Int64List.fromList([0, 900, 400, 900, 400, 900]),
    audioAttributesUsage: AudioAttributesUsage.alarm,
  );

  /// «Готово» с кухни и вызовы гостей: длинная вибрация, которую слышно
  /// в кармане и которую повторяют смарт-часы и фитнес-браслеты.
  static final _channelUrgent = AndroidNotificationChannel(
    urgentChannelId,
    'Готово с кухни и вызовы гостей',
    description: 'Блюдо готово к выносу, гость зовёт официанта',
    importance: Importance.max,
    enableVibration: true,
    vibrationPattern: urgentVibration,
  );

  /// Вибрацию и важность канала Android запоминает при первом создании, и
  /// дальше их меняет только владелец телефона. У части телефонов канал
  /// «zalpos_urgent» остался без вибрации — уведомление приходило тихо, и
  /// часы показывали его без вибрации. В ZalPOS — новый канал (создаётся
  /// заново с вибрацией), старый удаляется.
  static const urgentChannelId = kSaasMode ? 'zalpos_alerts' : 'zalpos_urgent';
  static const _oldUrgentChannels = ['zalpos_urgent'];

  /// Три длинных — отличается от обычного уведомления на ощупь.
  static final urgentVibration = Int64List.fromList([0, 700, 250, 700, 250, 700]);

  /// Последняя ошибка инициализации — её показывает [diagnose].
  String? _initError;

  /// Какая иконка в итоге используется. Если своей нет в сборке, плагин
  /// падает при инициализации, и тогда берём иконку приложения.
  String _icon = '@drawable/ic_notification';

  /// Уведомлений у системы нет — касса показывает свои карточки со звуком.
  static bool get _inApp => isWindowsApp || (kSaasMode && kIsWeb);

  Future<void> init() async {
    if (_ready) return;
    // У flutter_local_notifications нет Windows — касса показывает
    // уведомления сама, карточкой со звуком (WinAlerts).
    if (kIsWeb || isWindowsApp) {
      _ready = true;
      return;
    }

    // Порядок важен: сначала то, без чего уведомлений нет вовсе (каналы,
    // разрешение), потом часовые пояса со своим перехватом — их сбой
    // отключит только отложенные напоминания.
    try {
      var ok = await _plugin.initialize(
        InitializationSettings(
          // Монохромная иконка: системная панель рисует только силуэт, и
          // цветной ic_launcher превращался в серый квадрат.
          android: AndroidInitializationSettings(_icon),
        ),
        onDidReceiveNotificationResponse: (r) => onAction?.call(
          r.actionId ?? '',
          r.payload ?? '',
        ),
      );
      if (ok == false) throw Exception('плагин не инициализировался');
    } catch (e) {
      // Своей иконки в сборке нет — уведомления важнее красоты.
      _icon = '@mipmap/ic_launcher';
      _initError = 'иконка $e';
      try {
        await _plugin.initialize(
          InitializationSettings(
            android: AndroidInitializationSettings(_icon),
          ),
        );
        // Запасной вариант сработал — сбрасываем ошибку, чтобы «Проверка
        // уведомлений» не пугала зря.
        _initError = null;
      } catch (e2) {
        _initError = '$e2';
      }
    }

    final android =
        _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    try {
      await android?.createNotificationChannel(_channelInstant);
      await android?.createNotificationChannel(_channelTimers);
      if (!guestApp) {
        await android?.createNotificationChannel(_channelKitchenAlarm);
        await android?.createNotificationChannel(_channelUrgent);
      }
      if (kSaasMode) {
        for (final id in [..._oldUrgentChannels, if (guestApp) ...[_channelKitchenAlarm.id, urgentChannelId]]) {
          try {
            await android?.deleteNotificationChannel(id);
          } catch (_) {}
        }
      }
      await android?.requestNotificationsPermission();
    } catch (e) {
      _initError = '$e';
    }

    // Точные будильники — чтобы напоминание об углях не уехало на десять
    // минут из-за экономии батареи. Просим, только если их нет: на части
    // прошивок запрос бросает исключение, и оно не должно обрывать init.
    try {
      final exact = await android?.canScheduleExactNotifications() ?? true;
      if (!exact) await android?.requestExactAlarmsPermission();
    } catch (e) {
      _initError = '$e';
    }

    _ready = true;

    // Часовые пояса — только для отложенных уведомлений.
    try {
      tzdata.initializeTimeZones();
      tz.setLocalLocation(tz.getLocation(await _deviceTimeZone()));
    } catch (_) {
      // Отложенные напоминания не встанут, мгновенные работают.
    }
  }

  /// Определяем зону по смещению устройства: полноценная база IANA тут
  /// избыточна, а для России хватает соответствия по UTC-офсету.
  Future<String> _deviceTimeZone() async {
    final offset = DateTime.now().timeZoneOffset.inHours;
    const byOffset = {
      2: 'Europe/Kaliningrad',
      3: 'Europe/Moscow',
      4: 'Europe/Samara',
      5: 'Asia/Yekaterinburg',
      6: 'Asia/Omsk',
      7: 'Asia/Krasnoyarsk',
      8: 'Asia/Irkutsk',
      9: 'Asia/Yakutsk',
      10: 'Asia/Vladivostok',
      11: 'Asia/Magadan',
      12: 'Asia/Kamchatka',
    };
    return byOffset[offset] ?? 'UTC';
  }

  // ---------- МГНОВЕННЫЕ ----------

  Future<void> show({
    required int id,
    required String title,
    required String body,
    bool timer = false,
  }) async {
    await init();
    if (_inApp) return WinAlerts.show(id, title, body);
    if (kIsWeb) return;
    await _plugin.show(
      id,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          timer ? _channelTimers.id : _channelInstant.id,
          timer ? _channelTimers.name : _channelInstant.name,
          importance: Importance.high,
          priority: Priority.high,
          icon: _icon,
          styleInformation: BigTextStyleInformation(body),
          // То же событие под тем же номером второй раз (приложение и его
          // фоновая служба заметили его одновременно) — без второго звука.
          onlyAlertOnce: true,
        ),
      ),
    );
  }

  /// Срочное: «готово с кухни», вызов гостя. Длинная вибрация — её
  /// повторяют смарт-часы, привязанные к телефону.
  Future<void> showUrgent({required int id, required String title, required String body}) async {
    await init();
    if (_inApp) return WinAlerts.show(id, title, body, urgent: true);
    if (kIsWeb) return;
    await _plugin.show(id, title, body, _urgentDetails(id, body));
  }

  /// Срочное в назначенное время — «блюдо остывает на раздаче».
  Future<void> scheduleUrgentAt({required int id, required DateTime when, required String title, required String body}) async {
    await init();
    if (_inApp) return WinAlerts.schedule(id, when, title, body, urgent: true);
    if (kIsWeb) return;
    if (when.isBefore(DateTime.now().add(const Duration(seconds: 30)))) return;
    await _schedule(id: id, when: when, title: title, body: body, details: _urgentDetails(id, body));
  }

  /// Каждое срочное уведомление — в своей группе: иначе с четвёртого Android
  /// складывает их в общую пачку, и дальше они приходят без звука и
  /// вибрации, а часы Huawei, Honor и Xiaomi показывают только пачку.
  /// Через 30 минут уведомление снимается само — шторка не копит старое.
  NotificationDetails _urgentDetails(int id, String body) => NotificationDetails(
        android: AndroidNotificationDetails(
          _channelUrgent.id,
          _channelUrgent.name,
          importance: Importance.max,
          priority: Priority.max,
          icon: _icon,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.public,
          enableVibration: true,
          vibrationPattern: urgentVibration,
          groupKey: 'zalpos_urgent_$id',
          groupAlertBehavior: GroupAlertBehavior.all,
          timeoutAfter: 30 * 60 * 1000,
          ticker: body,
          styleInformation: BigTextStyleInformation(body),
        ),
      );

  /// Сигнал кухни: громкость будильника, звук повторяется, пока
  /// уведомление не снимут ([cancel]) — на экране кухни это кнопка
  /// «Принял». Флаг 4 — Notification.FLAG_INSISTENT.
  Future<void> showAlarm({required int id, required String title, required String body}) async {
    await init();
    if (_inApp) return WinAlerts.show(id, title, body, urgent: true);
    if (kIsWeb) return;
    await _plugin.show(
      id,
      title,
      body,
      NotificationDetails(
        android: AndroidNotificationDetails(
          _channelKitchenAlarm.id,
          _channelKitchenAlarm.name,
          importance: Importance.max,
          priority: Priority.max,
          icon: _icon,
          category: AndroidNotificationCategory.alarm,
          audioAttributesUsage: AudioAttributesUsage.alarm,
          additionalFlags: Int32List.fromList(const [4]),
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  // ---------- ОТЛОЖЕННЫЕ ----------

  /// Запланировать уведомление на конкретное время.
  /// Если время уже прошло — молча пропускаем, а не показываем сразу:
  /// напоминание об углях через час после открытия стола бессмысленно.
  Future<void> scheduleAt({
    required int id,
    required DateTime when,
    required String title,
    required String body,
  }) async {
    await init();
    if (when.isBefore(DateTime.now().add(const Duration(seconds: 30)))) return;

    await _schedule(
      id: id,
      when: when,
      title: title,
      body: body,
      details: NotificationDetails(
        android: AndroidNotificationDetails(
          _channelTimers.id,
          _channelTimers.name,
          importance: Importance.high,
          priority: Priority.high,
          icon: _icon,
          styleInformation: BigTextStyleInformation(body),
        ),
      ),
    );
  }

  /// Ставит отложенное уведомление. Без разрешения на точные будильники
  /// (Android 13+) плагин бросает исключение — тогда планируем неточно:
  /// придёт чуть позже, но придёт.
  Future<void> _schedule({
    required int id,
    required DateTime when,
    required String title,
    required String body,
    required NotificationDetails details,
    String? payload,
  }) async {
    if (_inApp) return WinAlerts.schedule(id, when, title, body);
    if (kIsWeb) return;
    Future<void> put(AndroidScheduleMode mode) => _plugin.zonedSchedule(
          id,
          title,
          body,
          tz.TZDateTime.from(when, tz.local),
          details,
          payload: payload,
          androidScheduleMode: mode,
          // Обязательный параметр плагина: указанное время трактуется как
          // абсолютное в локальной зоне устройства.
          uiLocalNotificationDateInterpretation:
              UILocalNotificationDateInterpretation.absoluteTime,
        );

    try {
      await put(AndroidScheduleMode.exactAllowWhileIdle);
    } catch (_) {
      try {
        await put(AndroidScheduleMode.inexactAllowWhileIdle);
      } catch (e) {
        _initError = '$e';
      }
    }
  }

  /// Запланированное уведомление с кнопками ответа.
  ///
  /// Кнопки помечены как открывающие приложение: ответ гостя нужно
  /// записать в базу, а фоновый обработчик уведомления живёт в отдельном
  /// изоляте, где нет ни соединения с Firestore, ни входа гостя. Поэтому
  /// нажатие поднимает приложение, а оно уже делает запись — это заодно
  /// честнее выглядит: гость видит, что ответ принят.
  Future<void> scheduleWithActions({
    required int id,
    required DateTime when,
    required String title,
    required String body,
    required String payload,
    required List<({String id, String label})> actions,
  }) async {
    await init();
    if (when.isBefore(DateTime.now().add(const Duration(seconds: 30)))) return;

    await _schedule(
      id: id,
      when: when,
      title: title,
      body: body,
      payload: payload,
      details: NotificationDetails(
        android: AndroidNotificationDetails(
          _channelInstant.id,
          _channelInstant.name,
          importance: Importance.high,
          priority: Priority.high,
          icon: _icon,
          styleInformation: BigTextStyleInformation(body),
          actions: [
            for (final a in actions)
              AndroidNotificationAction(a.id, a.label, showsUserInterface: true),
          ],
        ),
      ),
    );
  }

  Future<void> cancel(int id) async {
    await init();
    if (_inApp) return WinAlerts.cancel(id);
    if (kIsWeb) return;
    await _plugin.cancel(id);
  }

  Future<void> cancelAll() async {
    await init();
    if (_inApp) return WinAlerts.cancelAll();
    if (kIsWeb) return;
    await _plugin.cancelAll();
  }

  // ---------- РАЗРЕШЕНИЕ ----------

  /// Включены ли уведомления для приложения на уровне системы.
  ///
  /// Начиная с Android 13 разрешение спрашивают отдельно, и отказ ничем не
  /// проявляется: приложение продолжает «показывать» уведомления, а на
  /// экране не появляется ничего. Отличить это от «уведомления не
  /// работают» изнутри приложения нельзя — поэтому спрашиваем систему
  /// напрямую и говорим гостю прямым текстом.
  Future<bool> areEnabled() async {
    await init();
    final android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return true;
    return await android.areNotificationsEnabled() ?? true;
  }

  /// Повторно запросить разрешение. Если гость уже отказывал, система
  /// диалог не покажет — тогда остаётся открыть настройки приложения.
  Future<bool> requestPermission() async {
    await init();
    final android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    final granted = await android?.requestNotificationsPermission();
    return granted ?? await areEnabled();
  }

  /// Удаляет канал из настроек телефона: важность задаётся при создании, и
  /// каналы прошлых версий иначе копились бы в списке.
  Future<void> deleteChannel(String channelId) async {
    await init();
    final android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await android?.deleteNotificationChannel(channelId);
  }

  // ---------- ПРОВЕРКА ----------

  /// Что мешает срочным уведомлениям вибрировать (и повторяться на часах):
  /// null — всё в порядке или проверить нельзя (не Android).
  Future<String?> urgentChannelIssue() async {
    await init();
    if (kIsWeb || isWindowsApp) return null;
    final android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    if (android == null) return null;
    try {
      if (await android.areNotificationsEnabled() == false) {
        return 'Уведомления для ZalPOS выключены в настройках телефона — включите их.';
      }
      final channels = await android.getNotificationChannels() ?? const [];
      final ch = channels.where((c) => c.id == urgentChannelId).firstOrNull;
      if (ch == null) return null;
      return urgentIssueText(importance: ch.importance, vibration: ch.enableVibration, sound: ch.playSound);
    } catch (_) {
      return null;
    }
  }

  /// Текст проблемы по настройкам канала «Готово с кухни и вызовы гостей».
  static String? urgentIssueText({required Importance importance, required bool vibration, required bool sound}) {
    if (importance.value < Importance.high.value) {
      return 'Уведомления «Готово с кухни и вызовы гостей» приходят тихо: в настройках телефона '
          'для них выбран беззвучный режим. Включите для них звук и всплывающие уведомления.';
    }
    if (!vibration) {
      return 'У уведомлений «Готово с кухни и вызовы гостей» выключена вибрация — поэтому телефон и часы '
          'не вибрируют. Включите вибрацию для них в настройках телефона.';
    }
    return null;
  }

  /// Пробует показать тестовое уведомление и рассказывает, что вышло.
  ///
  /// Уведомления — та часть приложения, которая ломается совершенно
  /// беззвучно: разрешение не выдано, канал отключён, прошивка вырезала
  /// фоновую работу — во всех случаях приложение «показывает»
  /// уведомление, а на экране не появляется ничего и нигде нет ошибки.
  /// Отсюда и берутся разборы вида «уведомления не приходят» без единой
  /// зацепки. Эта проверка превращает такую тишину в понятный текст.
  Future<String> diagnose() async {
    final lines = <String>[];
    try {
      await init();
    } catch (e) {
      return 'Не удалось подготовить уведомления: $e';
    }

    if (_initError != null) {
      lines.add('При подготовке была ошибка: $_initError');
    }

    final android = _plugin
        .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    final enabled = await android?.areNotificationsEnabled() ?? true;
    lines.add(enabled
        ? 'Разрешение: выдано'
        : 'Разрешение: НЕ выдано — включите уведомления для приложения '
            'в настройках телефона');

    try {
      final exact = await android?.canScheduleExactNotifications() ?? true;
      lines.add(exact
          ? 'Точные напоминания: разрешены'
          : 'Точные напоминания: запрещены — напоминание за час до брони '
              'может опоздать');
    } catch (_) {}

    try {
      await show(
        id: idFor('diagnose'),
        title: 'Проверка уведомлений',
        body: 'Если вы видите это сообщение в шторке — всё работает.',
      );
      lines.add('Тестовое уведомление отправлено.');
      if (enabled) {
        lines.add('Не видно в шторке? Значит уведомления режет прошивка: '
            'откройте настройки приложения и разрешите уведомления и '
            'автозапуск (на Xiaomi, Huawei и Honor это отдельные пункты).');
      }
    } catch (e) {
      lines.add('Показать уведомление не удалось: $e');
    }

    return lines.join('\n\n');
  }

  /// Стабильный числовой id из строки: у каждого чека свои уведомления,
  /// и при закрытии стола их нужно уметь отменить.
  static int idFor(String key) => key.hashCode & 0x7FFFFFFF;
}
