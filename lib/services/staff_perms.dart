import 'dart:async';

import 'package:flutter/material.dart';

import 'pin_guard.dart';

import '../build_info.dart';
import 'app_scope.dart';
import 'audit_log_service.dart';
import 'firestore_service.dart';

/// Права сотрудника (SaaS): владелец в кабинете («Команда» → сотрудник →
/// «Права») выключает отдельные действия. Хранятся в документе сотрудника
/// `perms: {ключ: false}` — только запреты; нет поля — всё можно, как
/// раньше. У администратора всё можно всегда.
///
/// Нет права — касса не «молча нельзя», а просит PIN администратора: в зале
/// работа не встаёт, а в журнале видно, кто разрешил.
class StaffPerms {
  StaffPerms._();

  static const add = 'add';
  static const remove = 'remove';
  static const discount = 'discount';
  static const noPay = 'noPay';
  static const refund = 'refund';
  static const move = 'move';
  static const cash = 'cash';
  static const shift = 'shift';
  static const precheck = 'precheck';
  static const bookings = 'bookings';
  static const reports = 'reports';
  static const history = 'history';
  static const stock = 'stock';

  /// Ключ → подпись (порядок — как в кабинете).
  static const labels = {
    add: 'Добавлять позиции в счёт',
    remove: 'Убирать позиции из счёта',
    discount: 'Скидки и карты гостей',
    noPay: 'Закрывать без оплаты и «за счёт заведения»',
    refund: 'Возвраты и переоткрытие чеков',
    move: 'Пересаживать гостей',
    cash: 'Внесения и выплаты из кассы',
    shift: 'Закрывать смену (Z-отчёт)',
    precheck: 'Печатать предчек',
    bookings: 'Брони и лист ожидания',
    reports: 'Смотреть X-отчёт и выручку',
    history: 'Открывать историю чеков',
    stock: 'Склад и инвентаризация',
  };

  static final Map<String, Map<String, bool>> _perms = {};
  static final Map<String, String> _roles = {};
  /// Лимит вопросов ИИ-помощникам в день: нет записи — без ограничений,
  /// 0 — выключены, 7 / 15 — столько в день (кабинет → сотрудник).
  static final Map<String, int> _aiLimits = {};
  static StreamSubscription<dynamic>? _sub;

  /// Следить за правами сотрудников заведения (одна подписка на кассу).
  static void watch() {
    if (!kSaasMode) return;
    _sub?.cancel();
    try {
      _sub = AppScope.col('employees').snapshots().listen((snap) {
        _perms.clear();
        _roles.clear();
        _aiLimits.clear();
        for (final d in snap.docs) {
          final m = d.data();
          _roles[d.id] = (m['role'] ?? 'employee').toString();
          _perms[d.id] = parse(m['perms']);
          final lim = parseAiLimit(m['aiLimit']);
          if (lim != null) _aiLimits[d.id] = lim;
        }
      }, onError: (Object _) {});
    } catch (_) {}
  }

  static Map<String, bool> parse(Object? raw) {
    final out = <String, bool>{};
    if (raw is Map) {
      raw.forEach((k, v) {
        if (k is String && labels.containsKey(k) && v == false) out[k] = false;
      });
    }
    return out;
  }

  /// 0, 7 или 15 — лимит; null — без ограничений.
  static int? parseAiLimit(Object? raw) {
    final n = raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}');
    if (n == null || n < 0) return null;
    return n.clamp(0, 1000);
  }

  /// Лимит вопросов ИИ в день для сотрудника (null — без ограничений).
  /// Администратору — всегда без ограничений.
  static int? aiLimitOf(String employeeId, {String? role}) {
    if (!kSaasMode || employeeId.isEmpty) return null;
    if ((role ?? _roles[employeeId]) == 'admin') return null;
    return _aiLimits[employeeId];
  }

  /// Можно ли сотруднику [employeeId] действие [key].
  static bool can(String employeeId, String key, {String? role, Map<String, bool>? perms}) {
    if (!kSaasMode) return true;
    final r = role ?? _roles[employeeId] ?? 'employee';
    if (r == 'admin') return true;
    final p = perms ?? _perms[employeeId] ?? const {};
    return p[key] != false;
  }

  @visibleForTesting
  static void debugSet(String id, {String role = 'employee', Map<String, bool> perms = const {}, int? aiLimit}) {
    _roles[id] = role;
    _perms[id] = perms;
    if (aiLimit == null) {
      _aiLimits.remove(id);
    } else {
      _aiLimits[id] = aiLimit;
    }
  }

  /// Проверка перед действием: есть право — true; нет — окно с PIN
  /// администратора. Разрешение — в журнал кассы.
  static Future<bool> ensure(BuildContext context, {required String employeeId, required String key, String employeeName = ''}) async {
    if (can(employeeId, key)) return true;
    final approver = await showDialog<String>(
      context: context,
      builder: (_) => _AdminPinDialog(what: labels[key] ?? key),
    );
    if (approver == null) return false;
    unawaited(AuditLogService.instance.log(
      action: 'permission_override',
      employeeName: employeeName,
      details: {'perm': key, 'what': labels[key] ?? key, 'approvedBy': approver},
    ).catchError((Object _) {}));
    return true;
  }
}

class _AdminPinDialog extends StatefulWidget {
  final String what;
  const _AdminPinDialog({required this.what});
  @override
  State<_AdminPinDialog> createState() => _AdminPinDialogState();
}

class _AdminPinDialogState extends State<_AdminPinDialog> {
  final _pin = TextEditingController();
  String _error = '';
  bool _busy = false;

  @override
  void dispose() {
    _pin.dispose();
    super.dispose();
  }

  Future<void> _ok() async {
    // Подбор PIN здесь ограничен так же, как на входе (PinGuard).
    final wait = await PinGuard.instance.remaining();
    if (!mounted) return;
    if (wait > Duration.zero) {
      setState(() => _error = '${PinGuard.lockedTitle(PinGuard.instance.fails)}. ${PinGuard.lockedHint(wait)}');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    final admin = await FirestoreService().findByPin(_pin.text.trim()).catchError((_) => null);
    if (!mounted) return;
    if (admin == null || admin.role != 'admin') {
      final lock = await PinGuard.instance.failed('perm');
      if (!mounted) return;
      final warn = PinGuard.warnText(PinGuard.instance.fails);
      setState(() {
        _busy = false;
        _error = lock > Duration.zero
            ? 'Нужен PIN администратора. Ввод заблокирован на ${PinGuard.waitText(lock)}'
            : 'Нужен PIN администратора${warn == null ? '' : '. $warn'}';
      });
      return;
    }
    unawaited(PinGuard.instance.succeeded());
    Navigator.pop(context, admin.name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: const Text('Нужно разрешение'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('У вас нет права: «${widget.what}». Попросите администратора ввести PIN.'),
          const SizedBox(height: 12),
          TextField(
            key: const Key('perm-admin-pin'),
            controller: _pin,
            autofocus: true,
            obscureText: true,
            keyboardType: TextInputType.number,
            maxLength: 6,
            decoration: InputDecoration(labelText: 'PIN администратора', errorText: _error.isEmpty ? null : _error, counterText: ''),
            onSubmitted: (_) => _ok(),
          ),
        ]),
        actions: [
          TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Отмена')),
          FilledButton(onPressed: _busy ? null : _ok, child: const Text('Разрешить')),
        ],
      );
}
