import 'dart:async';
import 'dart:convert';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crypto/crypto.dart';
import '../../build_info.dart';
import '../app_scope.dart';
import '../purchase_service.dart';
import 'ai_agents.dart';
import 'ai_context_service.dart';
import 'ai_settings.dart';
import '../../data/app_db.dart';

/// Фоновые задания ИИ на POS-планшете.
///
/// Работает на «дежурном» устройстве: то, которое первым захватило замок
/// в meta/aiSchedulerLock. Так три планшета в зале не сделают одну и ту же
/// работу трижды и не потратят токены втрое.
///
/// Задания:
///  • утренний разбор броней;
///  • итоги смены под закрытие;
///  • разбор суток и недели по всем данным заведения (без персональных);
///  • проверка склада, когда что-то ниже минимума;
///  • разбор новых отзывов раз в сутки.
/// Всё складывается в staffNotes — вкладка «Сводки ИИ».
class AiScheduler {
  AiScheduler._();
  static final AiScheduler instance = AiScheduler._();

  final _db = AppDb.instance;
  Timer? _timer;
  String _deviceId = '';
  bool _running = false;

  /// Запускается на POS после входа сотрудника.
  void start({required String deviceId}) {
    _deviceId = deviceId;
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(minutes: 15), (_) => _tick());
    unawaited(_tick());
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _tick() async {
    if (_running) return;
    if (!AiSettingsStore.instance.current.isReady) return;
    _running = true;
    try {
      if (!await _acquireLock()) return;
      final now = DateTime.now();

      await _runIfDue('hostess_briefing', const Duration(hours: 12),
          window: now.hour >= 12 && now.hour <= 20, () async {
        // Броней нет — разбирать нечего, токены не тратим.
        if (kSaasMode && (await AiContextService().reservationsSnapshot()).startsWith('Броней на')) return null;
        return AiService.instance.hostessBriefing();
      });

      await _runIfDue('stock_watch', const Duration(hours: 8), () async {
        // Заявку считает касса — ИИ здесь не нужен (SaaS).
        if (kSaasMode) return _purchaseNote();
        final low = await AiContextService().stockSnapshot(onlyProblems: true);
        if (low == 'Склад в норме.') return null; // нечего докупать — не тратим токены
        return AiService.instance.restockPlan(days: 7);
      });

      await _runIfDue('review_digest', const Duration(hours: 24), () async {
        final fresh = await AppScope.col('reviews')
            .where('createdAt',
                isGreaterThan: Timestamp.fromDate(now.subtract(const Duration(hours: 24))))
            .limit(1)
            .get();
        if (fresh.docs.isEmpty) return null; // новых отзывов нет — не тратим токены
        return AiService.instance.reviewDigest();
      });

      // Под закрытие заведения.
      await _runIfDue('shift_summary', const Duration(hours: 20),
          window: now.hour >= 2 && now.hour <= 6, () async {
        if (kSaasMode && !await _hadChecks(now.subtract(const Duration(hours: 18)))) return null;
        return AiService.instance.shiftSummary();
      });

      // Разбор суток — к утру владельца; недели — в понедельник.
      await _runIfDue('venue_digest', const Duration(hours: 20),
          window: now.hour >= 8 && now.hour <= 12, () => AiService.instance.venueDigest());
      await _runIfDue('week_digest', const Duration(days: 6),
          window: now.weekday == DateTime.monday && now.hour >= 9 && now.hour <= 14,
          () => AiService.instance.venueDigest(days: 7));
    } catch (_) {
      // Фоновые задания не должны ломать работу кассы.
    } finally {
      _running = false;
    }
  }

  static Future<bool> _hadChecks(DateTime since) async => (await AppScope.col('sessions')
          .where('closedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(since))
          .limit(1)
          .get())
      .docs
      .isNotEmpty;

  /// Чего не хватает — без ИИ. Повторять один и тот же список трижды в день
  /// незачем: заметка только когда он изменился.
  static Future<String?> _purchaseNote() async {
    final plan = (await PurchaseData.load()).plan(3);
    if (plan.lines.isEmpty) return null;
    final text = [
      if (plan.stopped.isNotEmpty) 'Не продать, нет продуктов: ${plan.stopped.take(15).join(', ')}.',
      'Докупить:',
      for (final l in plan.lines.take(30)) '— ${l.item.name}: ${l.amountText}',
      if (plan.lines.length > 30) 'и ещё ${plan.lines.length - 30}',
      'Весь список и отправка поставщику: Админ → «Склад» → «Что заказать».',
    ].join('\n');
    final ref = AppScope.col('aiJobs').doc('stock_watch');
    final mark = (plan.lines.map((l) => l.item.id).toList()..sort()).join(',');
    final hash = sha1.convert(utf8.encode(mark)).toString();
    if ((await ref.get()).data()?['hash'] == hash) return null;
    await ref.set({'hash': hash}, SetOptions(merge: true));
    return text;
  }

  /// Мягкий замок: держится 20 минут, продлевается «дежурным» устройством.
  Future<bool> _acquireLock() async {
    final ref = AppScope.doc('meta/aiSchedulerLock');
    try {
      return await _db.runTransaction<bool>((tx) async {
        final snap = await tx.get(ref);
        final data = snap.data();
        final owner = data?['deviceId'] as String?;
        final ts = data?['until'];
        final until = ts is Timestamp ? ts.toDate() : DateTime(2000);

        if (owner != null && owner != _deviceId && until.isAfter(DateTime.now())) {
          return false;
        }
        tx.set(ref, {
          'deviceId': _deviceId,
          'until': Timestamp.fromDate(DateTime.now().add(const Duration(minutes: 20))),
        });
        return true;
      });
    } catch (_) {
      return false;
    }
  }

  /// Выполнить задание, если с прошлого раза прошло достаточно времени.
  /// Результат кладётся в staffNotes — лента подсказок на POS.
  ///
  /// [window] — сейчас подходящее время суток. Проверяется до отметки о
  /// запуске: иначе каждый тик вне окна «съедал» интервал, и итоги смены
  /// (окно 02–06, интервал 20 ч) приходили раз в несколько дней.
  Future<void> _runIfDue(
    String jobId,
    Duration interval,
    Future<String?> Function() job, {
    bool window = true,
  }) async {
    if (!window) return;
    final ref = AppScope.col('aiJobs').doc(jobId);
    // Без связи база может не ответить вовсе — тогда задача «висела», и
    // сводки ИИ на этой кассе больше не приходили до перезапуска.
    final snap = await ref.get().timeout(const Duration(seconds: 20));
    final ts = snap.data()?['lastRunAt'];
    final last = ts is Timestamp ? ts.toDate() : DateTime(2000);
    if (DateTime.now().difference(last) < interval) return;

    // Отметку ставим до запуска — если модель ответит с ошибкой, задание
    // не будет биться в неё каждые 15 минут.
    await ref.set({'lastRunAt': Timestamp.fromDate(DateTime.now())}, SetOptions(merge: true));

    String? text;
    try {
      text = await job().timeout(const Duration(minutes: 4));
    } catch (_) {
      return; // сбой одной сводки не мешает остальным
    }
    if (text == null || text.trim().isEmpty) return;

    await AppScope.col('staffNotes').add({
      'text': text,
      'title': _titles[jobId] ?? 'ИИ-сводка',
      'priority': jobId == 'stock_watch' ? 'warning' : 'info',
      'source': 'ai:$jobId',
      'createdAt': Timestamp.fromDate(DateTime.now()),
      'read': false,
    });
  }

  /// «Собрать разбор сейчас» с экрана «Активность и журнал»: тот же
  /// разбор суток, что и по расписанию, сразу в ленту сводок.
  /// null — за сутки не было чеков.
  Future<String?> digestNow() async {
    final text = await AiService.instance.venueDigest();
    if (text == null || text.trim().isEmpty) return null;
    await AppScope.col('staffNotes').add({
      'text': text,
      'title': _titles['venue_digest'],
      'priority': 'info',
      'source': 'ai:venue_digest',
      'createdAt': Timestamp.fromDate(DateTime.now()),
      'read': false,
    });
    return text;
  }

  static const _titles = {
    'venue_digest': 'Разбор суток',
    'week_digest': 'Разбор недели',
    'hostess_briefing': 'Брони на смену',
    'stock_watch': 'Склад и закупки',
    'review_digest': 'Отзывы за сутки',
    'shift_summary': 'Итоги смены',
  };

  /// Лента ИИ-сводок и уведомлений для экранов POS.
  Stream<QuerySnapshot<Map<String, dynamic>>> notesStream({int limit = 30}) => AppScope.col('staffNotes')
      .orderBy('createdAt', descending: true)
      .limit(limit)
      .snapshots();

  Future<void> markNoteRead(String id) =>
      AppScope.col('staffNotes').doc(id).update({'read': true});
}
