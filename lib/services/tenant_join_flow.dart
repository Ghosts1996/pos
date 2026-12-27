import 'package:flutter/foundation.dart' show kIsWeb;


import 'app_bootstrap.dart';
import 'app_scope.dart';
import 'demo_gate.dart';
import 'hall_watch_service.dart';
import 'push_service.dart';
import 'saas_device_join_service.dart';
import 'session_alerts_service.dart';
import 'staff_session_store.dart';
import 'plan_capabilities.dart';
import 'subscription_gate.dart';
import 'tenant_config_service.dart';
import 'web/web_twins.dart';
import '../utils/startup_log.dart';
import '../data/app_db.dart';
import 'app_auth.dart';

/// Записать устройство в заведение, забрать конфигурацию (брендинг,
/// длительность сеанса и т. п.), войти в него и перезапустить фоновые
/// службы — общий путь экрана присоединения (по коду и «Демо») и сброса
/// демо (DemoResetScreen).
Future<void> joinAndEnterTenant({
  required String tenantId,
  required String inviteCode,
  required String uid,
  required String deviceName,
  Future<String?> Function(List<WebTwin> others)? askReplace,
}) async {
  final service = SaasDeviceJoinService();
  StartupLog.step('присоединение: запись устройства');
  await service.joinAsDevice(tenantId: tenantId, inviteCode: inviteCode, uid: uid, deviceName: deviceName);
  await _identifyDevice(service, tenantId);
  if (kIsWeb && askReplace != null) await _askReplaced(tenantId, askReplace);
  await enterJoinedTenant(tenantId: tenantId, uid: uid);
}

/// Значок кассы на айфоне удалили или поменяли телефон — браузер этого не
/// скажет, и айфон занял бы второе место в тарифе. Спрашиваем сотрудника.
Future<void> _askReplaced(String tenantId, Future<String?> Function(List<WebTwin> others) ask) async {
  final List<WebTwin> others;
  try {
    others = await WebTwin.load(tenantId);
  } catch (_) {
    return; // не узнали — касса подключена как новая, прежнюю удалят в кабинете
  }
  if (others.isEmpty) return;
  final id = await ask(others);
  if (id != null) await WebTwin.replace(tenantId, id);
}

/// Касса переустановлена на том же устройстве — сервер сливает прежнюю
/// установку с новой (одно устройство в кабинете, то же место по тарифу).
/// Удалённое владельцем устройство переустановкой не возвращается.
Future<void> _identifyDevice(SaasDeviceJoinService service, String tenantId) async {
  StartupLog.step('присоединение: это же устройство');
  final status = await service.identifyDevice(tenantId);
  if (status == 'removed' || status == 'disabled') {
    throw StateError('Это устройство удалил владелец заведения. Попросите его восстановить устройство в кабинете: '
        '«Устройства» → «Удалённые устройства» → «Восстановить».');
  }
}

/// Касса точки сети переходит в кассу другой точки той же сети: сервер
/// подключает к ней планшет, дальше — как после присоединения. Сотрудники
/// и PIN-коды у точки свои.
Future<void> switchChainPoint(String tenantId) async {
  final uid = AppAuth.instance.currentUser?.uid;
  if (uid == null) throw StateError('Нет входа — перезапустите приложение');
  if (tenantId == AppScope.tenantId) return;
  final service = SaasDeviceJoinService();
  await service.joinChainPoint(tenantId);
  await _identifyDevice(service, tenantId);
  await enterJoinedTenant(tenantId: tenantId, uid: uid);
}

/// Устройство уже участник заведения [tenantId]: забрать конфигурацию,
/// войти в него и перезапустить фоновые службы.
Future<void> enterJoinedTenant({required String tenantId, required String uid}) async {
  // Точка сети: подписку и документ сети правила отдают участнику сети —
  // записываемся в неё до того, как читать конфигурацию.
  StartupLog.step('вход в заведение: документ заведения');
  try {
    final tenant = await AppDb.instance.collection('tenants').doc(tenantId).get();
    final chainId = tenant.data()?['chainId'];
    if (chainId is String && chainId.isNotEmpty) {
      StartupLog.step('вход в заведение: участник сети');
      await SaasDeviceJoinService.ensureChainMembership(chainId: chainId, tenantId: tenantId, uid: uid);
    }
  } catch (_) {
    // Не вышло — refresh ниже скажет, что именно не так.
  }
  StartupLog.step('вход в заведение: конфигурация');
  final config = await TenantConfigService().refresh(uid, preferredTenantId: tenantId);
  if (config == null) {
    throw StateError('Заведение присоединилось, но конфигурация не загрузилась — попробуйте ещё раз');
  }
  // Сотрудники у каждого заведения свои: вход прежнего здесь не действует,
  // вызовы прежнего сюда не приходят.
  if (AppScope.tenantId != tenantId) {
    await StaffSessionStore.instance.forget();
    if (AppScope.tenantId != null) await PushService.instance.leaveStaff();
  }
  AppScope.enterTenant(tenantId,
      branding: config.branding, slug: config.tenant.slug, chainId: config.tenant.chainId, demo: config.tenant.demo, demoPins: config.tenant.demoPins, demoCode: config.tenant.demoCode);
  StartupLog.step('вход в заведение: слежение за подпиской');
  SubscriptionGate.watch(tenantId, config);
  PlanCapabilitiesService.watch(tenantId);
  DeviceLimitGate.watch(tenantId, uid);
  DemoGate.watch(config);
  final chainId = config.tenant.chainId;
  if (chainId != null) {
    await SaasDeviceJoinService.ensureChainMembership(chainId: chainId, tenantId: tenantId, uid: uid);
  }
  // Планшет мог работать в другом заведении (например, в удалённом демо):
  // фоновые службы следят за прежним — перезапускаем под новое.
  await HallWatchService.instance.stop();
  await SessionAlertsService.instance.stop();
  startBackgroundServices();
  StartupLog.step('вход в заведение: фоновые службы запущены');
}

/// Новое демо-заведение в исходном виде вместо прежнего (прошло 3 дня или
/// гость нажал «Демо»). Запомненный вход сотрудника прежнего демо забываем
/// — в новом другие сотрудники.
Future<void> startFreshDemo(String uid) async {
  await StaffSessionStore.instance.forget();
  final demo = await SaasDeviceJoinService().createDemoTenant();
  await joinAndEnterTenant(tenantId: demo.tenantId, inviteCode: demo.inviteCode, uid: uid, deviceName: 'Демо');
}
