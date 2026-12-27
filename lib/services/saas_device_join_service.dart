import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import '../models/tenant_models.dart';
import '../data/app_db.dart';
import 'app_auth.dart';
import 'device_fingerprint.dart';
import 'web/web_host.dart';

/// Присоединение планшета кассы к заведению по коду приглашения (вместо
/// общего staffSecret сборки одного заведения).
///
/// Работает до того, как известен tenantId, поэтому пишет в Firestore по
/// явному пути, а не через [AppScope]. Поиск заведения по коду и демо —
/// через saas-gateway; сам joinAsDevice пишет напрямую, код проверяют
/// правила tenants/{tenantId}/devices.
class SaasDeviceJoinService {
  final http.Client _http;

  SaasDeviceJoinService({http.Client? client}) : _http = client ?? http.Client();

  /// Находит tenantId заведения по человекочитаемому коду (тому, что
  /// владелец видит в личном кабинете и диктует по телефону/пишет в чат).
  /// Бросает исключение, если заведение не найдено или заблокировано —
  /// сообщение исключения уже на русском и годится для показа в UI.
  ///
  /// chainId — заведение может состоять в сети (см. её docstring в
  /// saas/firestore.rules); без него вызывающий код не смог бы отличить
  /// точку сети от одиночного заведения и передал бы AppScope.enterTenant
  /// без chainId — тогда общая лояльность сети (chains/{chainId}/clients и
  /// соседние коллекции) тихо подменилась бы на пустые tenant-скоуп
  /// документы этой конкретной точки.
  ///
  /// [prefer] — заведение, которое устройство уже знает: если у кода
  /// несколько заведений, сервер отдаст его (не переедем в чужое).
  Future<({String tenantId, String? chainId, bool blocked})> resolveTenantIdBySlug(String slug, {String? prefer}) async {
    final json = await _callGateway(
        'resolveTenantBySlug', {'slug': slug.trim(), if (prefer != null && prefer.isNotEmpty) 'prefer': prefer},
        requireAuth: false);
    final tenantId = json['tenantId'] as String?;
    if (tenantId == null || tenantId.isEmpty) {
      throw StateError('Сервис не вернул tenantId для этого заведения');
    }
    return (tenantId: tenantId, chainId: json['chainId'] as String?, blocked: json['blocked'] == true);
  }

  /// Находит сеть заведений по её человекочитаемому коду и отдаёт список
  /// живых точек — нужен гостевой сборке Kolibri для сети (см.
  /// kSaasPresetChainSlug), чтобы построить экран выбора заведения ДО того,
  /// как известен tenantId конкретной точки. Бросает исключение, если сеть
  /// не найдена или удалена — сообщение уже на русском и годится для UI.
  Future<ChainDirectory> resolveChainBySlug(String slug) async {
    final json = await _callGateway('resolveChainBySlug', {'slug': slug.trim()}, requireAuth: false);
    final chainId = json['chainId'] as String?;
    if (chainId == null || chainId.isEmpty) {
      throw StateError('Сервис не вернул chainId для этой сети');
    }
    final rawLocations = (json['locations'] as List?) ?? const [];
    final locations = rawLocations
        .map((e) => Map<String, dynamic>.from(e as Map))
        .map((e) => ChainLocation(
              tenantId: e['tenantId'] as String? ?? '',
              name: e['name'] as String? ?? '',
              slug: e['slug'] as String? ?? '',
              status: e['status'] as String? ?? 'active',
            ))
        .where((l) => l.tenantId.isNotEmpty)
        .toList();
    return ChainDirectory(
      chainId: chainId,
      name: json['name'] as String? ?? '',
      locations: locations,
    );
  }

  /// Создаёт одноразовое демо-заведение (без email/пароля, само стирается
  /// через несколько часов) и сразу возвращает всё нужное для
  /// присоединения — см. docstring [handleCreateDemoTenant] на сервере.
  Future<({String tenantId, String inviteCode, String chainSlug})> createDemoTenant() async {
    final json = await _callGateway('createDemoTenant', {}, requireAuth: false);
    final tenantId = json['tenantId'] as String?;
    final inviteCode = json['inviteCode'] as String?;
    if (tenantId == null || tenantId.isEmpty || inviteCode == null || inviteCode.isEmpty) {
      throw StateError('Сервис не вернул данные демо-заведения');
    }
    return (tenantId: tenantId, inviteCode: inviteCode, chainSlug: json['chainSlug'] as String? ?? '');
  }

  /// Точки сети [chainId] для выбора кассы при входе (только кассе,
  /// которая уже работает в одной из точек этой сети).
  Future<List<ChainPoint>> chainPoints(String chainId) async {
    final json = await _callGateway('chainPoints', {'chainId': chainId}, requireAuth: true);
    return ((json['points'] as List?) ?? const [])
        .map((e) => Map<String, dynamic>.from(e as Map))
        .map((e) => ChainPoint(
              tenantId: e['tenantId'] as String? ?? '',
              name: e['name'] as String? ?? '',
              status: e['status'] as String? ?? 'active',
            ))
        .where((p) => p.tenantId.isNotEmpty)
        .toList();
  }

  /// Подключить эту кассу к другой точке той же сети (без кода
  /// приглашения — см. handleChainPointJoin на сервере).
  Future<void> joinChainPoint(String tenantId) =>
      _callGateway('chainPointJoin', {'tenantId': tenantId}, requireAuth: true);

  /// Сообщить серверу постоянный номер этого устройства ([DeviceFingerprint]):
  /// прежняя установка кассы на этом же устройстве сливается с текущей — в
  /// кабинете остаётся одно устройство. Возвращает статус устройства после
  /// слияния ('active', 'removed', 'disabled'); null — номер не узнать или
  /// сервер недоступен (попробуем при следующем запуске).
  Future<String?> identifyDevice(String tenantId) async {
    final hardwareId = await DeviceFingerprint.get();
    if (hardwareId == null) return null;
    try {
      final json = await _callGateway('deviceIdentify', {'tenantId': tenantId, 'hardwareId': hardwareId}, requireAuth: true)
          .timeout(const Duration(seconds: 12));
      return json['status'] as String?;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>> _callGateway(
    String path,
    Map<String, dynamic> body, {
    required bool requireAuth,
  }) async {
    if (kSaasGatewayUrl.isEmpty) {
      throw StateError(
        'SAAS_GATEWAY_URL не задан в сборке — соберите с '
        '--dart-define=SAAS_GATEWAY_URL=... (см. saas-gateway/README.md).',
      );
    }
    String? idToken;
    if (requireAuth) {
      idToken = await AppAuth.instance.currentUser?.getIdToken();
      if (idToken == null || idToken.isEmpty) {
        throw StateError('Нет активной сессии — перезапустите приложение');
      }
    }
    http.Response resp;
    try {
      resp = await _http
          .post(
            Uri.parse('$kSaasGatewayUrl/$path'),
            headers: {
              'Content-Type': 'application/json',
              if (idToken != null) 'Authorization': 'Bearer $idToken',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      throw StateError('Проверьте интернет и попробуйте снова: $e');
    }
    Map<String, dynamic> json;
    try {
      json = jsonDecode(resp.body) as Map<String, dynamic>;
    } catch (_) {
      json = const {};
    }
    if (resp.statusCode == 410) {
      throw VenueGone((json['error'] as String?) ?? 'Заведение удалено');
    }
    if (resp.statusCode == 404) {
      throw GatewayNotFound((json['error'] as String?) ?? 'Не найдено');
    }
    if (resp.statusCode != 200) {
      throw StateError((json['error'] as String?) ?? 'Сервис ответил ошибкой (${resp.statusCode})');
    }
    return json;
  }

  /// Регистрирует устройство в заведении [tenantId] по коду приглашения.
  /// Двухшаговая запись строго в этом порядке — правила Firestore разрешают
  /// создать tenantMembers с ролью employee только ПОСЛЕ того, как документ
  /// в devices/{uid} уже существует (см. комментарий в saas/firestore.rules
  /// у правила tenantMembers.create): так код приглашения проверяется один
  /// раз, а не хранится ещё и в самом членстве.
  Future<void> joinAsDevice({
    required String tenantId,
    required String inviteCode,
    required String uid,
    String deviceName = '',
  }) async {
    final db = AppDb.instance;

    // Удалённое владельцем устройство кодом приглашения обратно не входит:
    // вернуть его может только владелец в кабинете. Без этой проверки
    // касса показала бы непонятное «нет доступа».
    final own = await db.collection('tenants/$tenantId/devices').doc(uid).get().then((d) => d.data()).catchError((Object _) => null);
    final ownStatus = own?['status'];
    if (ownStatus == 'removed' || ownStatus == 'disabled') {
      throw StateError('Это устройство удалил владелец заведения. Попросите его восстановить устройство в кабинете: '
          '«Устройства» → «Удалённые устройства» → «Восстановить».');
    }

    await db.collection('tenants/$tenantId/devices').doc(uid).set({
      'inviteCode': inviteCode.trim(),
      'deviceName': deviceName,
      'deviceType': 'pos',
      // Касса собирается и под Windows — владелец видит платформу в кабинете.
      'platform': kIsWeb ? 'web' : defaultTargetPlatform.name,
      if (WebHost.device.isNotEmpty) 'model': WebHost.device,
      'userId': uid,
      'createdAt': FieldValue.serverTimestamp(),
      'lastSeenAt': FieldValue.serverTimestamp(),
      'status': 'active',
    });

    await db.collection('tenantMembers').doc('${tenantId}_$uid').set({
      'tenantId': tenantId,
      'userId': uid,
      'role': 'employee',
      'status': 'active',
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Зеркало членства в сети (chainMembers) для планшета точки сети: по
  /// нему правила пускают к общей лояльности сети — гостям, бонусам,
  /// визитам. Присоединение идёт без сервера, и раньше планшет, подключённый
  /// к точке уже созданной сети, получал permission-denied на всех гостях.
  /// Вызывается на каждом старте: так чинятся и планшеты, присоединённые до
  /// исправления. Запись уже есть (в том числе отключённая владельцем) —
  /// ничего не делаем. Ошибки не пробрасывает: попробуем при следующем
  /// запуске.
  static Future<void> ensureChainMembership({
    required String chainId,
    required String tenantId,
    required String uid,
  }) async {
    if (chainId.isEmpty || tenantId.isEmpty || uid.isEmpty) return;
    final ref = AppDb.instance.collection('chainMembers').doc('${chainId}_$uid');
    try {
      if ((await ref.get()).exists) return;
    } on FirebaseException catch (e) {
      // Несуществующий документ правила не отдают — это и есть «записи нет».
      if (e.code != 'permission-denied') return;
    } catch (_) {
      return;
    }
    try {
      await ref.set({
        'chainId': chainId,
        'userId': uid,
        'tenantId': tenantId,
        'role': 'employee',
        'status': 'active',
        'createdAt': FieldValue.serverTimestamp(),
      });
    } catch (_) {}
  }
}

/// Сервер ответил «не найдено» (сети или заведения с таким кодом нет —
/// например, демо уже сбросилось).
class GatewayNotFound implements Exception {
  final String message;
  const GatewayNotFound(this.message);

  @override
  String toString() => message;
}

/// Заведение с этим кодом было, но удалено (не оплатили подписку и прошёл
/// срок хранения, или владелец удалил сам). Наследник [GatewayNotFound] —
/// там, где ждали «не найдено», всё работает как раньше.
class VenueGone extends GatewayNotFound {
  const VenueGone(super.message);
}

/// Заведение есть, но заблокировано за неоплату подписки.
class VenueBlocked implements Exception {
  const VenueBlocked();

  @override
  String toString() => 'Заведение заблокировано: подписка не оплачена';
}

/// Точка сети в выборе кассы при входе.
class ChainPoint {
  final String tenantId;
  final String name;
  final String status;

  const ChainPoint({required this.tenantId, required this.name, this.status = 'active'});
}

/// Одна точка сети — то, что нужно показать гостю в списке выбора
/// заведения (см. [SaasDeviceJoinService.resolveChainBySlug]).
class ChainLocation {
  final String tenantId;
  final String name;
  final String slug;
  final String status;

  const ChainLocation({
    required this.tenantId,
    required this.name,
    required this.slug,
    required this.status,
  });
}

/// Сеть заведений с её живыми точками — результат
/// [SaasDeviceJoinService.resolveChainBySlug].
class ChainDirectory {
  final String chainId;
  final String name;
  final List<ChainLocation> locations;

  const ChainDirectory({required this.chainId, required this.name, required this.locations});
}

/// Личная сборка заведения (kSaasPresetSlug) один раз присоединяется к
/// своему заведению. Отметка нужна, когда её ставят поверх другой кассы на
/// том же телефоне — чаще всего поверх демо с сайта: данные приложения
/// сохраняются, и без отметки касса открыла бы прежнее демо вместо
/// заведения, для которого собрана. Точку сети не трогаем: касса могла
/// перейти в другую точку («Другая точка сети»), а обновление приходит
/// сборкой любой точки той же сети.
class PresetJoinMarker {
  PresetJoinMarker._();

  static const _key = 'saas_preset_joined_slug_v1';

  /// Нужно ли ещё присоединиться к заведению этой сборки, если сейчас
  /// касса в заведении [current].
  static Future<bool> pending(Tenant current) async {
    if (kSaasPresetSlug.isEmpty) return false;
    if (current.demo) return current.slug != kSaasPresetSlug;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(_key) == kSaasPresetSlug) return false;
    if (current.slug == kSaasPresetSlug || current.chainId != null) {
      await prefs.setString(_key, kSaasPresetSlug);
      return false;
    }
    return true;
  }

  static Future<void> markJoined() async {
    if (kSaasPresetSlug.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, kSaasPresetSlug);
  }
}
