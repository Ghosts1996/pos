import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import '../utils/camera_links.dart';
import '../widgets/camera_record_button.dart';
import 'app_lock.dart';
import 'app_scope.dart';
import 'demo_gate.dart';

/// Ссылка «🎥 Момент» из бота заведения (только SaaS-касса).
///
/// Бот присылает кнопку на страницу нашего сервера в РФ, страница открывает
/// кассу ссылкой `zalpos://moment?t=<заведение>&a=<событие журнала>`. Касса
/// берёт событие из своего журнала, время — `occurredAt` (нажатие на кассе),
/// камеру — из своего списка (meta/cameras) и открывает окно камеры на этом
/// моменте. В ссылке нет ни имён, ни видео, ни времени: только номера.
/// Смотреть может только администратор, вошедший по PIN; касса закрыта или
/// заблокирована — момент откроется сразу после входа.
class MomentLinks {
  MomentLinks._();
  static final MomentLinks instance = MomentLinks._();

  final _links = AppLinks();
  StreamSubscription<Uri>? _sub;
  ({String tenantId, String auditId})? _pending;

  /// Тесты: вместо окна камеры.
  static void Function(VenueCamera camera, DateTime at)? debugShow;

  /// Разбор ссылки; чужая или битая — null.
  static ({String tenantId, String auditId})? parse(Uri? uri) {
    if (uri == null || uri.scheme != 'zalpos' || uri.host != 'moment') return null;
    final t = uri.queryParameters['t'] ?? '';
    final a = uri.queryParameters['a'] ?? '';
    if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(t) || !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(a)) return null;
    return (tenantId: t, auditId: a);
  }

  Future<void> start() async {
    if (_sub != null) return;
    AppLock.instance.locked.addListener(_retry);
    try {
      final first = parse(await _links.getInitialLink());
      if (first != null) _pending = first;
    } catch (_) {}
    _sub = _links.uriLinkStream.listen((uri) {
      final m = parse(uri);
      if (m == null) return;
      _pending = m;
      unawaited(_open());
    }, onError: (_) {});
    // Касса только запустилась: вход по PIN ещё впереди — ждём его.
    if (_pending != null) _waitForSignIn();
  }

  Timer? _wait;
  void _waitForSignIn() {
    _wait?.cancel();
    var tries = 0;
    _wait = Timer.periodic(const Duration(seconds: 2), (t) {
      if (_pending == null || ++tries > 300) {
        t.cancel();
        return;
      }
      if (_ready) {
        t.cancel();
        unawaited(_open());
      }
    });
  }

  void _retry() {
    if (_pending != null && _ready) unawaited(_open());
  }

  bool get _ready {
    final e = AppLock.instance.employee;
    return e != null && AppLock.instance.locked.value == null && AppScope.tenantId != null;
  }

  /// Открыть ожидающий момент (вызывается и тестами).
  Future<void> openPending() => _open();

  /// Тесты: положить ссылку, как будто её прислала система.
  void debugReceive(Uri uri) => _pending = parse(uri);

  Future<void> _open() async {
    final m = _pending;
    if (m == null) return;
    if (!_ready) {
      _waitForSignIn();
      return;
    }
    _pending = null;
    final overlay = appNavigatorKey.currentState?.overlay;
    final ctx = overlay?.context;
    if (ctx == null) return;
    void say(String text) => ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(content: Text(text)));
    if (AppLock.instance.employee?.role != 'admin') {
      say('Момент с камеры открывает только администратор — войдите под своим PIN');
      return;
    }
    if (m.tenantId != AppScope.tenantId) {
      say('Эта ссылка — для другого заведения. Откройте её на кассе того заведения.');
      return;
    }
    try {
      final doc = await AppScope.col('auditLog').doc(m.auditId).get().timeout(const Duration(seconds: 15));
      final d = doc.data();
      if (d == null) {
        say('Событие не найдено в журнале кассы');
        return;
      }
      final ts = d['occurredAt'] ?? d['createdAt'];
      final at = ts is Timestamp ? ts.toDate() : (ts is DateTime ? ts : null);
      if (at == null) {
        say('У события нет времени — откройте его в журнале действий');
        return;
      }
      final camsDoc = await AppScope.col('meta').doc('cameras').get().timeout(const Duration(seconds: 15));
      final cams = VenueCamera.fromDoc(camsDoc.data());
      if (cams.isEmpty) {
        say('В кассе нет камер — добавьте их: Админ → «Камеры»');
        return;
      }
      if (!ctx.mounted) return;
      final cam = await CameraRecordButton.pickForWatch(ctx, cams);
      if (cam == null || !ctx.mounted) return;
      final dbg = debugShow;
      if (dbg != null) {
        dbg(cam, at);
        return;
      }
      CameraRecordButton.watch(ctx, cam, at);
    } catch (_) {
      say('Не получилось открыть момент — нет связи. Откройте событие в журнале действий.');
    }
  }
}
