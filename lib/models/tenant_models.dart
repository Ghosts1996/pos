/// Модели данных SaaS-платформы (мультитенантная надстройка).
///
/// Эти модели работают ПРОТИВ НОВОГО, отдельного Firebase-проекта платформы
/// (см. `saas/`), а не против текущего одно-арендного проекта, который
/// продолжает обслуживать действующее заведение без изменений. Экраны и
/// сервисы, специфичные для одного заведения (lib/services/firestore_
/// service.dart и т.д.), пока НЕ используют эти модели — переключение
/// работающего приложения на них является отдельным этапом (см. README
/// раздела saas/).
library tenant_models;

import 'package:cloud_firestore/cloud_firestore.dart';

/// Статус заведения-арендатора.
enum TenantStatus { trial, active, pastDue, suspended, cancelled, deleted }

extension TenantStatusX on TenantStatus {
  String get id {
    switch (this) {
      case TenantStatus.trial:
        return 'trial';
      case TenantStatus.active:
        return 'active';
      case TenantStatus.pastDue:
        return 'past_due';
      case TenantStatus.suspended:
        return 'suspended';
      case TenantStatus.cancelled:
        return 'cancelled';
      case TenantStatus.deleted:
        return 'deleted';
    }
  }

  static TenantStatus fromId(String? id) {
    switch (id) {
      case 'active':
        return TenantStatus.active;
      case 'past_due':
        return TenantStatus.pastDue;
      case 'suspended':
        return TenantStatus.suspended;
      case 'cancelled':
        return TenantStatus.cancelled;
      case 'deleted':
        return TenantStatus.deleted;
      case 'trial':
      default:
        return TenantStatus.trial;
    }
  }

  /// Может ли заведение работать: открывать столы, принимать заказы.
  /// Просрочка платежа (`pastDue`) блокирует кассу сразу — вместо интерфейса
  /// экран оплаты (lib/services/subscription_gate.dart). Данные при этом
  /// хранятся ещё [gracePeriodDays] дней и удаляются сервером
  /// (enforceGracePeriod), частичного «льготного» доступа нет.
  bool get allowsOperations => this == TenantStatus.trial || this == TenantStatus.active;

  /// Владелец должен видеть статус, платить и выгружать данные даже у
  /// заблокированного заведения — запрещено только удалённому.
  bool get allowsOwnerAccess => this != TenantStatus.deleted;
}

/// Роль участника заведения. Полный список ролей на будущее
/// (hookah_master/cashier/hostess/warehouse/analyst) сюда не включён — они
/// не меняют границы доступа на уровне Firestore-правил (все они внутри
/// 'employee'), а являются лишь более точной подписью в интерфейсе;
/// добавляются отдельно, когда понадобится реальное разграничение прав
/// между ними.
enum TenantRole { owner, admin, manager, employee }

extension TenantRoleX on TenantRole {
  String get id {
    switch (this) {
      case TenantRole.owner:
        return 'owner';
      case TenantRole.admin:
        return 'admin';
      case TenantRole.manager:
        return 'manager';
      case TenantRole.employee:
        return 'employee';
    }
  }

  /// Место в иерархии — больше означает больше прав. Используется, чтобы
  /// не плодить `if (role == 'admin' || role == 'owner' || ...)` по всему
  /// приложению, а сравнивать один раз: `role.atLeast(TenantRole.manager)`.
  int get rank {
    switch (this) {
      case TenantRole.owner:
        return 3;
      case TenantRole.admin:
        return 2;
      case TenantRole.manager:
        return 1;
      case TenantRole.employee:
        return 0;
    }
  }

  bool atLeast(TenantRole other) => rank >= other.rank;

  static TenantRole? fromId(String? id) {
    switch (id) {
      case 'owner':
        return TenantRole.owner;
      case 'admin':
        return TenantRole.admin;
      case 'manager':
        return TenantRole.manager;
      case 'employee':
        return TenantRole.employee;
      default:
        return null;
    }
  }
}

/// PIN-коды сотрудников демо-заведения — их подсказывают экраны входа и
/// блокировки. У двух точек демо-сети они разные (createDemoTenant в
/// saas-gateway): видно, что сотрудники у каждой точки свои.
class DemoPins {
  final String admin;
  final String hookah;
  final String waiter;
  final String bar;

  const DemoPins({this.admin = '111111', this.hookah = '1111', this.waiter = '2222', this.bar = '3333'});

  static const standard = DemoPins();

  factory DemoPins.fromMap(Object? raw) {
    if (raw is! Map) return standard;
    String pick(String key, String fallback) {
      final v = raw[key];
      return v is String && RegExp(r'^\d{4,6}$').hasMatch(v) ? v : fallback;
    }

    return DemoPins(
      admin: pick('admin', standard.admin),
      hookah: pick('hookah', standard.hookah),
      waiter: pick('waiter', standard.waiter),
      bar: pick('bar', standard.bar),
    );
  }

  Map<String, String> toMap() => {'admin': admin, 'hookah': hookah, 'waiter': waiter, 'bar': bar};

  String get adminHint => 'Демо: администратор — $admin';
  String get staffHint => 'Демо: кальянщик — $hookah, официант — $waiter, бармен — $bar';
}

class Tenant {
  final String id;
  final String name;
  final String slug;
  final TenantStatus status;
  final String planId;
  final String ownerUserId;
  // Сеть; null у одиночного заведения. Если задана — биллинг и лояльность
  // живут в chains/{chainId}.
  final String? chainId;

  /// Одноразовое демо-заведение (createDemoTenant): вход по известным PIN,
  /// через 3 дня стирается само, а касса открывает новое (DemoGate).
  final bool demo;

  /// Когда демо сбросится в исходный вид; у старых демо поля нет — тогда
  /// считается от [createdAt] (DemoGate.expiryOf).
  final DateTime? demoExpiresAt;

  /// PIN-коды сотрудников демо (см. [DemoPins]).
  final DemoPins demoPins;

  /// Код демо-сети для демо-приложения гостя (касса показывает его на
  /// экране входа); пусто у обычного заведения.
  final String demoCode;
  final DateTime? createdAt;
  final DateTime? updatedAt;

  const Tenant({
    required this.id,
    required this.name,
    required this.slug,
    required this.status,
    required this.planId,
    required this.ownerUserId,
    this.chainId,
    this.demo = false,
    this.demoExpiresAt,
    this.demoPins = DemoPins.standard,
    this.demoCode = '',
    this.createdAt,
    this.updatedAt,
  });

  factory Tenant.fromDoc(DocumentSnapshot doc) {
    final d = doc.data() as Map<String, dynamic>? ?? {};
    final created = d['createdAt'];
    final updated = d['updatedAt'];
    final demoExpires = d['demoExpiresAt'];
    final chainId = d['chainId'] as String?;
    return Tenant(
      id: doc.id,
      name: d['name'] as String? ?? '',
      slug: d['slug'] as String? ?? '',
      status: TenantStatusX.fromId(d['status'] as String?),
      planId: d['planId'] as String? ?? 'start',
      ownerUserId: d['ownerUserId'] as String? ?? '',
      chainId: (chainId != null && chainId.isNotEmpty) ? chainId : null,
      demo: d['demo'] == true,
      demoExpiresAt: demoExpires is Timestamp ? demoExpires.toDate() : null,
      demoPins: DemoPins.fromMap(d['demoPins']),
      demoCode: d['demoCode'] is String ? d['demoCode'] as String : '',
      createdAt: created is Timestamp ? created.toDate() : null,
      updatedAt: updated is Timestamp ? updated.toDate() : null,
    );
  }
}

/// Сеть заведений (chains/{chainId}) — минимум, нужный кассе/приложению:
/// её собственный статус жизненного цикла (тот же смысл, что и у
/// [TenantStatus] заведения), которым может быть заблокирована ЛЮБАЯ точка
/// сети сразу, независимо от статуса отдельного tenants/{id} (см.
/// [TenantConfig.operationsAllowed]).
class ChainInfo {
  final String id;
  final String name;
  final TenantStatus status;

  const ChainInfo({required this.id, required this.name, required this.status});

  factory ChainInfo.fromDoc(DocumentSnapshot doc) {
    final d = doc.data() as Map<String, dynamic>? ?? {};
    return ChainInfo(
      id: doc.id,
      name: d['name'] as String? ?? '',
      status: TenantStatusX.fromId(d['status'] as String?),
    );
  }
}

class TenantMember {
  final String tenantId;
  final String userId;
  final TenantRole role;
  final String status; // 'active' | 'removed'

  const TenantMember({
    required this.tenantId,
    required this.userId,
    required this.role,
    required this.status,
  });

  bool get isActive => status == 'active';

  factory TenantMember.fromDoc(DocumentSnapshot doc) {
    final d = doc.data() as Map<String, dynamic>? ?? {};
    return TenantMember(
      tenantId: d['tenantId'] as String? ?? '',
      userId: d['userId'] as String? ?? '',
      role: TenantRoleX.fromId(d['role'] as String?) ?? TenantRole.employee,
      status: d['status'] as String? ?? 'active',
    );
  }
}

/// Настройки сеанса кальяна заведения (длительность и прочее).
class SessionSettings {
  final int defaultHookahDurationMinutes;
  final int minimumHookahDurationMinutes;
  final int maximumHookahDurationMinutes;
  final List<int> quickExtensions;

  const SessionSettings({
    this.defaultHookahDurationMinutes = 90,
    this.minimumHookahDurationMinutes = 30,
    this.maximumHookahDurationMinutes = 360,
    this.quickExtensions = const [15, 30, 60],
  });

  factory SessionSettings.fromMap(Map<String, dynamic>? d) {
    if (d == null) return const SessionSettings();
    return SessionSettings(
      defaultHookahDurationMinutes: (d['defaultHookahDurationMinutes'] as num?)?.toInt() ?? 90,
      minimumHookahDurationMinutes: (d['minimumHookahDurationMinutes'] as num?)?.toInt() ?? 30,
      maximumHookahDurationMinutes: (d['maximumHookahDurationMinutes'] as num?)?.toInt() ?? 360,
      quickExtensions: (d['quickExtensions'] as List?)?.map((e) => (e as num).toInt()).toList() ??
          const [15, 30, 60],
    );
  }

  /// Зажимает произвольную длительность в границы, заданные заведением —
  /// используется в UI ручного изменения таймера, чтобы нельзя было
  /// выставить, например, 5 минут или 8 часов, если заведение это не
  /// разрешило.
  int clampMinutes(int minutes) {
    if (minutes < minimumHookahDurationMinutes) return minimumHookahDurationMinutes;
    if (minutes > maximumHookahDurationMinutes) return maximumHookahDurationMinutes;
    return minutes;
  }
}

/// Название приложения из базы. Прежнее название платформы («Hookah POS»)
/// форма «Брендинг» сохраняла по умолчанию, когда владелец ничего не
/// вводил, — это не имя заведения, показываем текущее название платформы.
String _appNameOf(String? saved) {
  if (saved == null) return 'ZalPOS';
  const legacy = {'Hookah POS', 'Hoocah POS', 'HookahPOS'};
  if (legacy.contains(saved.trim())) return 'ZalPOS';
  if (saved.trim() == 'Hookah POS (демо)') return 'ZalPOS (демо)';
  return saved;
}

/// Брендинг заведения — то немногое, что реально нужно на первом
/// этапе runtime-брендинга (цвета/название), полный набор (favicon/splash и
/// т.п.) расширяется по мере реализации экрана предпросмотра.
class BrandingConfig {
  final String appName;
  final String shortName;
  final String primaryColor;
  final String secondaryColor;
  final String accentColor;
  final String backgroundColor;
  final String textColor;
  final String buttonColor;
  final bool darkMode;
  final String logoUrl;

  // Значения по умолчанию — палитра «Графит и медь», с которой создаются
  // новые заведения (saas-gateway, createTenant): владелец меняет её в
  // разделе «Брендинг». Строковые литералы, а не импорт AppColors, — эта
  // модель намеренно не зависит от слоя темы/UI, см. заголовок файла.
  const BrandingConfig({
    this.appName = 'ZalPOS',
    this.shortName = 'ZalPOS',
    this.primaryColor = '#B35C30',
    this.secondaryColor = '#CFA567',
    this.accentColor = '#B35C30',
    this.backgroundColor = '#15120F',
    this.textColor = '#F2EADF',
    this.buttonColor = '#B35C30',
    this.darkMode = true,
    this.logoUrl = '',
  });

  /// Документа брендинга нет (или он не прочитался): цвета пустые, и
  /// приложение гостя берёт нейтральную палитру — без цветов ZalPOS, ведь
  /// гость видит только бренд заведения (KolibriColors.applyBranding).
  static const empty = BrandingConfig(
    primaryColor: '', secondaryColor: '', accentColor: '',
    backgroundColor: '', textColor: '', buttonColor: '',
  );

  /// Брендинг из базы. Поля, которых владелец не задал, остаются пустыми
  /// (не подставляются медь и латунь платформы): приложение гостя выводит
  /// недостающие цвета из основного цвета заведения.
  factory BrandingConfig.fromMap(Map<String, dynamic>? d) {
    if (d == null) return empty;
    String color(String key) {
      final v = d[key];
      return v is String ? v.trim() : '';
    }
    final primary = color('primaryColor');
    return BrandingConfig(
      appName: _appNameOf(d['appName'] as String?),
      shortName: d['shortName'] as String? ?? 'ZalPOS',
      primaryColor: primary,
      secondaryColor: color('secondaryColor'),
      accentColor: color('accentColor').isEmpty ? primary : color('accentColor'),
      backgroundColor: color('backgroundColor'),
      textColor: color('textColor'),
      buttonColor: color('buttonColor').isEmpty ? primary : color('buttonColor'),
      darkMode: d['darkMode'] as bool? ?? true,
      logoUrl: d['logoUrl'] as String? ?? '',
    );
  }

  Map<String, dynamic> toMap() => {
        'appName': appName,
        'shortName': shortName,
        'primaryColor': primaryColor,
        'secondaryColor': secondaryColor,
        'accentColor': accentColor,
        'backgroundColor': backgroundColor,
        'textColor': textColor,
        'buttonColor': buttonColor,
        'darkMode': darkMode,
        'logoUrl': logoUrl,
      };
}

/// Лимиты и включённые модули тарифа.
class PlanLimits {
  final String planId;
  final int maxEmployees;
  final int maxDevices;
  final int maxTables;
  final int maxStorageMb;
  final bool aiEnabled;
  final bool customBranding;
  final bool customDomain;

  const PlanLimits({
    required this.planId,
    required this.maxEmployees,
    required this.maxDevices,
    required this.maxTables,
    required this.maxStorageMb,
    required this.aiEnabled,
    required this.customBranding,
    required this.customDomain,
  });

  factory PlanLimits.fromMap(String planId, Map<String, dynamic> d) {
    return PlanLimits(
      planId: planId,
      maxEmployees: (d['maxEmployees'] as num?)?.toInt() ?? 1,
      maxDevices: (d['maxDevices'] as num?)?.toInt() ?? 1,
      maxTables: (d['maxTables'] as num?)?.toInt() ?? 10,
      maxStorageMb: (d['maxStorageMb'] as num?)?.toInt() ?? 500,
      aiEnabled: d['aiEnabled'] as bool? ?? false,
      customBranding: d['customBranding'] as bool? ?? false,
      customDomain: d['customDomain'] as bool? ?? false,
    );
  }

  /// Использование vs. лимит — общий предикат для всех счётчиков (
  /// "владелец не должен просто упереться в стену без объяснения").
  bool isWithinLimit(int current, int limit) => limit <= 0 || current < limit;
}

/// Флаги функциональности с приоритетом platform → plan → tenant:
/// значение, заданное на более специфичном уровне, перекрывает более общее;
/// если не задано ни на одном уровне — используется [defaultValue].
class FeatureFlags {
  final Map<String, bool> platform;
  final Map<String, bool> plan;
  final Map<String, bool> tenant;

  const FeatureFlags({
    this.platform = const {},
    this.plan = const {},
    this.tenant = const {},
  });

  /// Возможности тарифа из `plans/{planId}.features` (только булевы).
  factory FeatureFlags.fromPlan(Map<String, dynamic>? planDoc) {
    final f = planDoc?['features'];
    return FeatureFlags(plan: {
      if (f is Map)
        for (final e in f.entries)
          if (e.value is bool) '${e.key}': e.value as bool,
    });
  }

  Map<String, bool> toCacheMap() => plan;

  bool isEnabled(String key, {bool defaultValue = false}) {
    if (tenant.containsKey(key)) return tenant[key]!;
    if (plan.containsKey(key)) return plan[key]!;
    if (platform.containsKey(key)) return platform[key]!;
    return defaultValue;
  }
}

/// Сколько дней с начала просрочки (`SubscriptionInfo.pastDueSince`) даётся
/// на продление, прежде чем операционные данные заведения реально стираются
/// (см. `saas/functions/index.js`, `GRACE_PERIOD_DAYS`/`enforceGracePeriod`
/// /`purgeTenantData`) — то же самое число, задокументировано в обоих
/// местах отдельно, поскольку это два разных рантайма (Dart и Node),
/// синхронизировать значение можно только вручную при изменении.
const int gracePeriodDays = 14;

/// Подписка заведения.
class SubscriptionInfo {
  final String tenantId;
  final String planId;
  final String status; // trial | active | past_due | suspended | cancelled
  final DateTime? trialEndsAt;
  final DateTime? currentPeriodEnd;
  final DateTime? pastDueSince;
  final bool cancelAtPeriodEnd;

  /// «Продлить на 24 часа»: когда нажали (второй раз — только после оплаты)
  /// и до какого момента касса работает.
  final DateTime? extraDayAt;
  final DateTime? extraDayUntil;

  const SubscriptionInfo({
    required this.tenantId,
    required this.planId,
    required this.status,
    this.trialEndsAt,
    this.currentPeriodEnd,
    this.pastDueSince,
    this.cancelAtPeriodEnd = false,
    this.extraDayAt,
    this.extraDayUntil,
  });

  /// Идут дополнительные сутки: срок подписки — это они и есть. Оплатили или
  /// продлили иначе — срок другой, и строки на кассе нет.
  bool onExtraDay(DateTime now) {
    final until = extraDayUntil;
    if (until == null || !until.isAfter(now)) return false;
    final end = status == 'trial' ? trialEndsAt : status == 'active' ? currentPeriodEnd : null;
    return end != null && end.isAtSameMomentAs(until);
  }

  /// Закрыто из-за срока, и сутки ещё не брали.
  bool get canTakeExtraDay => status == 'past_due' && extraDayAt == null;

  factory SubscriptionInfo.fromMap(Map<String, dynamic>? d, String tenantId) {
    if (d == null) {
      return SubscriptionInfo(tenantId: tenantId, planId: 'start', status: 'trial');
    }
    final trialEnds = d['trialEndsAt'];
    final periodEnd = d['currentPeriodEnd'];
    final pastDue = d['pastDueSince'];
    final extraAt = d['extraDayAt'], extraUntil = d['extraDayUntil'];
    return SubscriptionInfo(
      tenantId: tenantId,
      planId: d['planId'] as String? ?? 'start',
      status: d['status'] as String? ?? 'trial',
      trialEndsAt: trialEnds is Timestamp ? trialEnds.toDate() : null,
      currentPeriodEnd: periodEnd is Timestamp ? periodEnd.toDate() : null,
      pastDueSince: pastDue is Timestamp ? pastDue.toDate() : null,
      cancelAtPeriodEnd: d['cancelAtPeriodEnd'] as bool? ?? false,
      extraDayAt: extraAt is Timestamp ? extraAt.toDate() : null,
      extraDayUntil: extraUntil is Timestamp ? extraUntil.toDate() : null,
    );
  }

  bool isTrialExpiringWithin(Duration window, {DateTime? now}) {
    final end = trialEndsAt;
    if (end == null) return false;
    final n = now ?? DateTime.now();
    return end.isAfter(n) && end.difference(n) <= window;
  }

  /// Когда данные заведения удалятся: [gracePeriodDays] дней после начала
  /// просрочки. null — подписка не просрочена.
  DateTime? get dataPurgeAt {
    final since = pastDueSince;
    if (status != 'past_due' || since == null) return null;
    return since.add(const Duration(days: gracePeriodDays));
  }

  /// Сколько дней осталось до реального удаления данных заведения — null,
  /// если подписка не в просрочке (нечего отсчитывать). 0 означает "сегодня
  /// последний день": `enforceGracePeriod` стирает данные при следующем
  /// суточном прогоне после того, как пройдут все [gracePeriodDays] дней.
  int? daysUntilDataPurge({DateTime? now}) {
    final deadline = dataPurgeAt;
    if (deadline == null) return null;
    final n = now ?? DateTime.now();
    final remainingHours = deadline.difference(n).inHours;
    final remainingDays = (remainingHours / 24).ceil();
    return remainingDays < 0 ? 0 : remainingDays;
  }
}

/// Единая конфигурация, которую загружает [TenantConfigService] и которой
/// пользуются все три приложения — POS, гостевые приложения, веб.
class TenantConfig {
  final Tenant tenant;
  final TenantMember member;
  final BrandingConfig branding;
  final SessionSettings session;
  final FeatureFlags features;
  final SubscriptionInfo subscription;
  // null у одиночного заведения (tenant.chainId == null) — заполняется,
  // только когда заведение состоит в сети (см. [ChainInfo]).
  final ChainInfo? chain;

  const TenantConfig({
    required this.tenant,
    required this.member,
    required this.branding,
    required this.session,
    required this.features,
    required this.subscription,
    this.chain,
  });

  /// Обычная операционная работа доступна, если и заведение не
  /// заблокировано, и — для точки сети — сама сеть не заблокирована
  /// (владелец не платит за сеть => блокируются ВСЕ её точки разом, не
  /// только одна), и подписка не просрочена/не отменена — но НЕ
  /// требует активной сети: см. офлайн-грейс-период в [TenantConfigService].
  bool get operationsAllowed =>
      tenant.status.allowsOperations &&
      (chain == null || chain!.status.allowsOperations) &&
      subscription.status != 'cancelled';
}
