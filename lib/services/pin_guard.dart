import 'dart:async';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../build_info.dart';
import '../data/server_clock.dart';
import 'audit_log_service.dart';

/// Защита от подбора PIN на кассе (только SaaS). PIN сотрудника — 4 цифры,
/// проверка идёт по хешу в памяти устройства, поэтому подбор надо
/// останавливать на самой кассе:
///
///   • первые [freeTries] неверных PIN подряд — без ограничений (опечатки);
///   • дальше пауза: 30 с, 1 мин, 2 мин… удваивается с каждым неверным,
///     но не дольше 1 минуты ([lockFor]; владелец 13.12.2026: «слишком долго»);
///   • счётчик живёт в памяти устройства — перезапуск кассы не сбрасывает;
///   • на 5-м неверном подряд и на каждой следующей паузе — запись
///     «Подбор PIN-кода» в журнал действий (auditLog `pin_bruteforce`): её
///     видит владелец в «Журнале действий», а антифрод сервера
///     (saas-gateway/antifraud.js) шлёт сигнал в бот.
///   • верный PIN — счётчик обнуляется.
///
/// Время — по серверу ([ServerClock]), иначе по устройству; перевод часов
/// назад паузу не удлиняет больше минуты, а вперёд — снимает её (на это
/// нужен доступ к настройкам планшета — его видно в журнале действий).
class PinGuard {
  PinGuard._();
  static final PinGuard instance = PinGuard._();

  static const int freeTries = 5;
  static const Duration firstLock = Duration(seconds: 30);
  static const Duration maxLock = Duration(minutes: 1);
  static const _kFails = 'pin_guard_fails';
  static const _kUntil = 'pin_guard_until';
  static const _kBuild = 'pin_guard_build';

  int _fails = 0;
  DateTime? _until;
  bool _loaded = false;

  /// Пауза после [fails] неверных PIN подряд.
  static Duration lockFor(int fails) {
    if (fails < freeTries) return Duration.zero;
    final step = math.min(fails - freeTries, 10);
    final ms = firstLock.inMilliseconds * (1 << step);
    return Duration(milliseconds: math.min(ms, maxLock.inMilliseconds));
  }

  DateTime _now() => ServerClock.now() ?? DateTime.now();

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final p = await SharedPreferences.getInstance();
      _fails = p.getInt(_kFails) ?? 0;
      final u = p.getInt(_kUntil);
      _until = u == null ? null : DateTime.fromMillisecondsSinceEpoch(u);
      // Касса обновилась — счётчик неверных PIN с прошлой версии не
      // переносим: неверные попытки могли быть из-за ошибки прошлой версии
      // (13.12.2026: PIN из кабинета не принимался), а пауза держала бы
      // сотрудников после исправления. Новую версию раздаёт только сервер.
      final b = p.getString(_kBuild);
      if (b != kBuildNumber) {
        if (_fails > 0 || _until != null) {
          _fails = 0;
          _until = null;
          await p.remove(_kFails);
          await p.remove(_kUntil);
        }
        await p.setString(_kBuild, kBuildNumber);
      }
    } catch (_) {}
  }

  Future<void> _save() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt(_kFails, _fails);
      if (_until == null) {
        await p.remove(_kUntil);
      } else {
        await p.setInt(_kUntil, _until!.millisecondsSinceEpoch);
      }
    } catch (_) {}
  }

  /// Сколько ещё ждать до следующей попытки (ноль — можно вводить).
  Future<Duration> remaining() async {
    if (!kSaasMode) return Duration.zero;
    await _load();
    final until = _until;
    if (until == null) return Duration.zero;
    final left = until.difference(_now());
    if (left <= Duration.zero) return Duration.zero;
    return left > maxLock ? maxLock : left;
  }

  /// Неверный PIN. [where] — где вводили: вход, блокировка, подтверждение.
  /// Возвращает паузу, которая теперь действует (ноль — пока без паузы).
  Future<Duration> failed(String where) async {
    if (!kSaasMode) return Duration.zero;
    await _load();
    _fails++;
    final lock = lockFor(_fails);
    _until = lock > Duration.zero ? _now().add(lock) : null;
    await _save();
    if (_fails >= freeTries) {
      unawaited(AuditLogService.instance.log(
        action: 'pin_bruteforce',
        employeeName: '',
        details: {'where': where, 'fails': _fails, 'lockSeconds': lock.inSeconds},
      ));
    }
    return lock;
  }

  /// Верный PIN — всё сначала.
  Future<void> succeeded() async {
    if (!kSaasMode) return;
    await _load();
    if (_fails == 0 && _until == null) return;
    _fails = 0;
    _until = null;
    await _save();
  }

  /// «Подождите 1 мин 30 с» — для сообщения кассиру.
  static String waitText(Duration d) {
    final s = d.inSeconds + (d.inMilliseconds % 1000 > 0 ? 1 : 0);
    if (s < 60) return '$s с';
    final m = s ~/ 60;
    final r = s % 60;
    return r == 0 ? '$m мин' : '$m мин $r с';
  }

  /// Текст ошибки после неверного PIN.
  static String failText(Duration lock) => lock > Duration.zero
      ? 'Неверный PIN-код. Слишком много попыток — подождите ${waitText(lock)}'
      : 'Неверный PIN-код';

  /// Сброс для тестов.
  void resetForTest() {
    _fails = 0;
    _until = null;
    _loaded = false;
  }
}
