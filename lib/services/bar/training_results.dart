import 'package:cloud_firestore/cloud_firestore.dart';

import '../app_scope.dart';

/// Итог экзамена сотрудника: `tenants/{t}/trainingResults/{сотрудник}_{курс}`.
/// Курсы: `bar` — «Библия бармена», `mix` — обучение мастера миксов.
class TrainingResult {
  final String employeeId;
  final String track;
  final int best;
  final int last;
  final int total;
  final int attempts;
  final DateTime? passedAt;
  const TrainingResult({
    required this.employeeId,
    required this.track,
    required this.best,
    required this.last,
    required this.total,
    required this.attempts,
    this.passedAt,
  });

  bool get passed => passedAt != null;

  static TrainingResult? fromMap(Map<String, dynamic>? m) {
    if (m == null) return null;
    int n(Object? v) => v is num ? v.toInt() : 0;
    final p = m['passedAt'];
    return TrainingResult(
      employeeId: '${m['employeeId'] ?? ''}',
      track: '${m['track'] ?? ''}',
      best: n(m['best']),
      last: n(m['last']),
      total: n(m['total']),
      attempts: n(m['attempts']),
      passedAt: p is Timestamp ? p.toDate() : null,
    );
  }
}

class TrainingResults {
  TrainingResults._();

  static DocumentReference<Map<String, dynamic>> _doc(String employeeId, String track) =>
      AppScope.col('trainingResults').doc('${employeeId}_$track');

  static Stream<TrainingResult?> watch(String employeeId, String track) =>
      _doc(employeeId, track).snapshots().map((s) => TrainingResult.fromMap(s.data()));

  /// Записывает попытку. Лучший результат и дата сдачи не уменьшаются.
  static Future<void> record({
    required String employeeId,
    required String name,
    required String track,
    required int score,
    required int total,
    required bool passed,
  }) async {
    final ref = _doc(employeeId, track);
    final prev = TrainingResult.fromMap((await ref.get()).data());
    await ref.set({
      'employeeId': employeeId,
      'name': name,
      'track': track,
      'best': prev == null || score > prev.best ? score : prev.best,
      'last': score,
      'total': total,
      'attempts': (prev?.attempts ?? 0) + 1,
      if (passed && prev?.passed != true) 'passedAt': FieldValue.serverTimestamp(),
      'at': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }
}
