import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import '../data/server_clock.dart';
import '../models/journal_day.dart';
import 'app_scope.dart';

/// Журналы и чек-листы смены (SaaS). Записи — по номеру сотрудника, имена
/// подставляет справочник; без связи отметка уходит в очередь.
class JournalService {
  JournalService._();
  static final JournalService instance = JournalService._();

  /// Время — серверное: сбитые часы планшета не должны портить журнал.
  static DateTime now() => (ServerClock.now() ?? DateTime.now()).toLocal();

  DocumentReference<Map<String, dynamic>> get _setup => AppScope.col('settings').doc('journals');
  DocumentReference<Map<String, dynamic>> _day(String key) => AppScope.col('journalDays').doc(key);

  Stream<JournalSetup> setup() => _setup.snapshots().map((d) => JournalSetup.fromMap(d.data()));
  Future<void> saveSetup(JournalSetup s) => _setup.set(s.toMap());
  Stream<JournalDay> day(String key) => _day(key).snapshots().map((d) => JournalDay(d.data() ?? const {}));

  Future<void> _put(String key, String group, String id, Map<String, dynamic>? mark, String by) => _day(key).set({
        'day': key,
        group: {
          id: mark == null
              ? FieldValue.delete()
              : {...mark, 'at': now().millisecondsSinceEpoch, if (by.isNotEmpty) 'by': by},
        },
      }, SetOptions(merge: true));

  Future<void> health(String key, String employeeId, bool? ok, {required String by}) =>
      _put(key, 'health', employeeId, ok == null ? null : {'ok': ok}, by);

  /// Название пишем в саму отметку: оборудование уберут из настроек, а в
  /// бланке за месяц оно останется.
  Future<void> temp(String key, JournalUnit u, double t, {double? humidity, required String by}) =>
      _put(key, 'temps', u.id, {'t': t, 'h': humidity, 'n': u.name, 'k': u.kind.name}, by);
  Future<void> fryer(String key, JournalUnit u, String? state, {required String by}) =>
      _put(key, 'fryer', u.id, state == null ? null : {'s': state, 'n': u.name}, by);
  Future<void> task(String key, String list, String taskId, bool done, {required String by}) =>
      _put(key, list, taskId, done ? const {} : null, by);
  Future<void> dish(String key, String name, {required DateTime made, required bool ok, String note = '', required String by}) =>
      _put(key, 'dishes', 'd${now().microsecondsSinceEpoch}',
          {'name': name, 'made': made.millisecondsSinceEpoch, 'ok': ok, if (note.isNotEmpty) 'note': note}, by);
  Future<void> removeDish(String key, String id) => _put(key, 'dishes', id, null, '');
}
