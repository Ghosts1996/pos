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
///   • первые 4 неверных PIN подряд — без паузы; со 2-го кассир видит
///     «Блокировка через 3 попытки / 2 попытки / 1 попытку» ([warnText]);
///   • 5-й неверный — блокировка на 3 минуты, каждый следующий неверный
///     после неё — на 3 минуты дольше: 6, 9, 12… не дольше 30 минут
///     ([lockFor]; владелец 14.12.2026);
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
  static const Duration lockStep = Duration(minutes: 3);
  static const Duration maxLock = Duration(minutes: 30);
  static const _kFails = 'pin_guard_fails';
  static const _kUntil = 'pin_guard_until';
  static const _kBuild = 'pin_guard_build';

  int _fails = 0;
  DateTime? _until;
  bool _loaded = false;

  /// Пауза после [fails] неверных PIN подряд: до 5-го — нет, дальше
  /// 3 мин × (номер блокировки), не дольше [maxLock].
  static Duration lockFor(int fails) {
    if (fails < freeTries) return Duration.zero;
    final n = math.min(fails - freeTries + 1, 1000);
    final ms = lockStep.inMilliseconds * n;
    return Duration(milliseconds: math.min(ms, maxLock.inMilliseconds));
  }

  /// Сколько неверных PIN подряд сейчас (после [remaining]/[failed]).
  int get fails => _fails;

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
    return remainingNow();
  }

  /// То же без чтения памяти — для отсчёта на экране раз в секунду
  /// (после [remaining] или [failed]). Перевод часов назад паузу не
  /// удлиняет: остаток не больше самой паузы.
  Duration remainingNow() {
    if (!kSaasMode) return Duration.zero;
    final until = _until;
    if (until == null) return Duration.zero;
    final left = until.difference(_now());
    if (left <= Duration.zero) return Duration.zero;
    final cap = _fails >= freeTries ? lockFor(_fails) : maxLock;
    return left > cap ? cap : left;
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

  /// Паузу назначил сервер (веб-касса, WebPin).
  Future<void> adopt(Duration wait, int fails) async {
    await _load();
    _fails = math.max(fails, freeTries);
    _until = _now().add(wait);
    await _save();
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

  /// «2:45» — отсчёт до конца блокировки.
  static String clockText(Duration d) {
    final s = d.inSeconds + (d.inMilliseconds % 1000 > 0 ? 1 : 0);
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  /// «попытку / попытки / попыток».
  static String triesWord(int n) {
    final d10 = n % 10, d100 = n % 100;
    if (d10 == 1 && d100 != 11) return 'попытку';
    if (d10 >= 2 && d10 <= 4 && (d100 < 12 || d100 > 14)) return 'попытки';
    return 'попыток';
  }

  /// Подсказка под «Неверный PIN-код» после [fails] неверных подряд:
  /// 1-й — ничего, 2–4-й — «Блокировка через 3 попытки… 1 попытку»,
  /// после блокировки — на сколько будет следующая.
  static String? warnText(int fails) {
    if (fails <= 1) return null;
    if (fails < freeTries) {
      final left = freeTries - fails;
      return 'Блокировка через $left ${triesWord(left)}';
    }
    return 'Следующий неверный PIN — блокировка на ${waitText(lockFor(fails + 1))}';
  }

  /// Заголовок, пока касса закрыта после [fails] неверных.
  static String lockedTitle(int fails) => 'Ввод PIN заблокирован на ${waitText(lockFor(fails))}';

  /// Строка под заголовком блокировки.
  static String lockedHint(Duration left) => 'Попробуйте снова через ${clockText(left)}';

  /// Текст ошибки после неверного PIN (одной строкой — для окон).
  static String failText(Duration lock) => lock > Duration.zero
      ? 'Неверный PIN-код. Ввод заблокирован на ${waitText(lock)}'
      : 'Неверный PIN-код';

  /// Сброс для тестов.
  void resetForTest() {
    _fails = 0;
    _until = null;
    _loaded = false;
  }
}
