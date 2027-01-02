import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../services/app_auth.dart';
import '../utils/parse.dart' show tidyNum;
import 'cache_store.dart';
import 'engine_disk.dart';
import 'missing_data.dart';
import 'server_clock.dart';

// Движок собственного сервера данных: кэш документов на устройстве, очередь
// записей (переживает выключение и работу без интернета), запросы и живые
// подписки через saas-gateway (/db/*). Значения хранятся в «сетевом» виде,
// как их отдаёт сервер: метка времени — {"__ts": мс}, служебная операция
// записи — {"__op": ..., "value": ...}; запись с serverTimestamp, ещё не
// подтверждённая сервером, — {"__pts": мс} (приложению отдаётся null, как
// в Firestore).

const _plugin = 'cloud_firestore';

FirebaseException dbError(String code, [String? message]) =>
    FirebaseException(plugin: _plugin, code: code, message: message ?? code);

bool isTs(Object? v) => v is Map && v.length == 1 && v['__ts'] is num;
bool isPendingTs(Object? v) => v is Map && v.length == 1 && v['__pts'] is num;
bool isOp(Object? v) => v is Map && v['__op'] is String;
bool isPlainMap(Object? v) => v is Map && !isTs(v) && !isPendingTs(v) && !isOp(v);

String parentOf(String path) {
  final i = path.lastIndexOf('/');
  return i < 0 ? '' : path.substring(0, i);
}

String lastSegment(String path) => path.substring(path.lastIndexOf('/') + 1);

// ------------------------------------------------------------ значения

const _deleteField = Object();

bool sameValue(Object? a, Object? b) {
  if (a is num && b is num) return a == b;
  final ta = _tsMillis(a), tb = _tsMillis(b);
  if (ta != null || tb != null) return ta == tb;
  if (a is String || b is String || a is bool || b is bool || a == null || b == null) return a == b;
  return jsonEncode(a) == jsonEncode(b);
}

num? _tsMillis(Object? v) {
  if (isTs(v)) return (v as Map)['__ts'] as num;
  if (isPendingTs(v)) return (v as Map)['__pts'] as num;
  return null;
}

int _rank(Object? v) {
  if (v == null) return 0;
  if (v is bool) return 1;
  if (v is num) return 2;
  if (_tsMillis(v) != null) return 3;
  if (v is String) return 4;
  if (v is List) return 8;
  return 9;
}

/// Порядок значений как в Firestore: null, bool, число, время, строка, массив, словарь.
int compareValues(Object? a, Object? b) {
  final ra = _rank(a), rb = _rank(b);
  if (ra != rb) return ra - rb;
  switch (ra) {
    case 0:
      return 0;
    case 1:
      return (a == b) ? 0 : (a == false ? -1 : 1);
    case 2:
      return (a as num).compareTo(b as num);
    case 3:
      return _tsMillis(a)!.compareTo(_tsMillis(b)!);
    case 4:
      return (a as String).compareTo(b as String);
    case 8:
      final x = a as List, y = b as List;
      for (var i = 0; i < x.length && i < y.length; i++) {
        final c = compareValues(x[i], y[i]);
        if (c != 0) return c;
      }
      return x.length - y.length;
    default:
      return jsonEncode(a).compareTo(jsonEncode(b));
  }
}

Object? fieldOf(Object? data, String field) {
  Object? v = data;
  for (final p in field.split('.')) {
    if (v is! Map || isTs(v) || isPendingTs(v)) return null;
    if (!v.containsKey(p)) return _missing;
    v = v[p];
  }
  return v;
}

const _missing = _Missing();

class _Missing {
  const _Missing();
}

bool isMissing(Object? v) => identical(v, _missing);

Object? _applyValue(Object? cur, Object? v, bool merge, int now) {
  if (isOp(v)) {
    final m = v as Map;
    switch (m['__op']) {
      case 'delete':
        return _deleteField;
      case 'serverTimestamp':
        return {'__pts': now};
      case 'increment':
        final n = (m['value'] as num?) ?? 0;
        return tidyNum((cur is num ? cur : 0) + n);
      case 'arrayUnion':
        final arr = cur is List ? List<Object?>.of(cur) : <Object?>[];
        for (final x in (m['value'] as List? ?? const [])) {
          if (!arr.any((y) => sameValue(x, y))) arr.add(x);
        }
        return arr;
      case 'arrayRemove':
        final items = m['value'] as List? ?? const [];
        return cur is List ? cur.where((y) => !items.any((x) => sameValue(x, y))).toList() : <Object?>[];
    }
    throw ArgumentError('Неизвестная операция ${m['__op']}');
  }
  if (merge && isPlainMap(v) && isPlainMap(cur)) {
    return _mergeInto(Map<String, Object?>.of((cur as Map).cast<String, Object?>()), v as Map, true, now);
  }
  if (isPlainMap(v)) return _mergeInto(<String, Object?>{}, v as Map, false, now);
  if (v is List) return v.map((x) => isOp(x) ? _applyValue(null, x, false, now) : x).toList();
  return v;
}

Map<String, Object?> _mergeInto(Map<String, Object?> target, Map data, bool merge, int now) {
  data.forEach((k, v) {
    final next = _applyValue(target[k], v, merge, now);
    if (identical(next, _deleteField)) {
      target.remove(k);
    } else {
      target[k as String] = next;
    }
  });
  return target;
}

Map<String, Object?> _applyUpdate(Map<String, Object?> target, Map data, int now) {
  data.forEach((key, v) {
    final parts = (key as String).split('.');
    var o = target;
    for (final p in parts.take(parts.length - 1)) {
      final cur = o[p];
      final next = isPlainMap(cur) ? Map<String, Object?>.of((cur as Map).cast<String, Object?>()) : <String, Object?>{};
      o[p] = next;
      o = next;
    }
    final last = parts.last;
    final next = _applyValue(o[last], v, false, now);
    if (identical(next, _deleteField)) {
      o.remove(last);
    } else {
      o[last] = next;
    }
  });
  return target;
}

/// Документ после записи — так же, как считает сервер (local-db computeNext).
Map<String, Object?> computeNext(Map? cur, Map data, {bool merge = false, bool update = false, int? now}) {
  final t = now ?? DateTime.now().millisecondsSinceEpoch;
  final base = cur == null ? <String, Object?>{} : Map<String, Object?>.of(cur.cast<String, Object?>());
  if (update) return _applyUpdate(base, data, t);
  if (merge) return _mergeInto(base, data, true, t);
  return _mergeInto(<String, Object?>{}, data, false, t);
}

// ------------------------------------------------------------ запросы

class QFilter {
  final String field;
  final String op;
  final Object? value;
  const QFilter(this.field, this.op, this.value);
}

class QSpec {
  final String col;
  final bool group;
  final List<QFilter> filters;
  final List<(String, bool)> orders; // поле, по убыванию
  final int? limit;
  final bool limitToLast;

  QSpec({required this.col, this.group = false, this.filters = const [], this.orders = const [], this.limit, this.limitToLast = false});

  QSpec copyWith({List<QFilter>? filters, List<(String, bool)>? orders, int? limit, bool? limitToLast}) => QSpec(
        col: col,
        group: group,
        filters: filters ?? this.filters,
        orders: orders ?? this.orders,
        limit: limit ?? this.limit,
        limitToLast: limitToLast ?? this.limitToLast,
      );

  Map<String, Object?> toWire() => {
        'col': col,
        if (group) 'group': true,
        if (filters.isNotEmpty) 'where': [for (final f in filters) [f.field, f.op, f.value]],
        if (orders.isNotEmpty) 'orderBy': [for (final o in orders) [o.$1, o.$2 ? 'desc' : 'asc']],
        if (limit != null) 'limit': limit,
        if (limitToLast) 'limitToLast': true,
      };

  late final String key = jsonEncode(toWire());

  /// Нашлось в памяти устройства не всё? Пусто — неизвестно, есть ли документы
  /// на сервере; отбор за период (отчёт, история) — в памяти лежит лишь то,
  /// что касса видела раньше.
  bool maybeIncomplete(List<String> paths) =>
      paths.isEmpty || filters.any((f) => isTs(f.value) && f.op.startsWith('>'));

  bool inCollection(String docPath) {
    final parent = parentOf(docPath);
    return group ? lastSegment(parent) == col : parent == col;
  }

  static const _ineq = {'<', '<=', '>', '>=', '!=', 'not-in'};

  List<(String, bool)> get effectiveOrders {
    if (orders.isNotEmpty) return orders;
    for (final f in filters) {
      if (_ineq.contains(f.op)) return [(f.field, false)];
    }
    return const [];
  }

  Object? _val(String path, Map data, String field) => field == '__name__' ? lastSegment(path) : fieldOf(data, field);

  bool matches(String path, Map data) {
    for (final f in filters) {
      final raw = _val(path, data, f.field);
      final has = !isMissing(raw);
      final v = has ? raw : null;
      final ok = switch (f.op) {
        '==' => has && sameValue(v, f.value),
        '!=' => has && v != null && !sameValue(v, f.value),
        '<' => has && v != null && _rank(v) == _rank(f.value) && compareValues(v, f.value) < 0,
        '<=' => has && v != null && _rank(v) == _rank(f.value) && compareValues(v, f.value) <= 0,
        '>' => has && v != null && _rank(v) == _rank(f.value) && compareValues(v, f.value) > 0,
        '>=' => has && v != null && _rank(v) == _rank(f.value) && compareValues(v, f.value) >= 0,
        'in' => f.value is List && (f.value as List).any((x) => sameValue(v, x)),
        'not-in' => has && f.value is List && !(f.value as List).any((x) => sameValue(v, x)),
        'array-contains' => v is List && v.any((x) => sameValue(x, f.value)),
        'array-contains-any' => v is List && f.value is List && v.any((x) => (f.value as List).any((y) => sameValue(x, y))),
        _ => false,
      };
      if (!ok) return false;
    }
    for (final o in effectiveOrders) {
      if (o.$1 != '__name__' && isMissing(fieldOf(data, o.$1))) return false;
    }
    return true;
  }

  int compareDocs(String pa, Map a, String pb, Map b) {
    final orders = effectiveOrders;
    for (final o in orders) {
      var x = _val(pa, a, o.$1), y = _val(pb, b, o.$1);
      if (isMissing(x)) x = null;
      if (isMissing(y)) y = null;
      final c = compareValues(x, y);
      if (c != 0) return o.$2 ? -c : c;
    }
    if (orders.isEmpty) return 0;
    final c = lastSegment(pa).compareTo(lastSegment(pb));
    return orders.last.$2 ? -c : c;
  }

  List<String> applyLimit(List<String> list) {
    final l = limit;
    if (l == null || list.length <= l) return list;
    return limitToLast ? list.sublist(list.length - l) : list.sublist(0, l);
  }
}

// ------------------------------------------------------------ записи

class PendingWrite {
  final String op; // set | update | delete | check
  final String path;
  final Map<String, Object?>? data;
  final bool merge;
  final int? ver;

  /// Изменить, только если документ ещё есть: удалили — сервер пропустит эту
  /// запись, а не всю пачку.
  final bool opt;
  const PendingWrite(this.op, this.path, {this.data, this.merge = false, this.ver, this.opt = false});

  PendingWrite withVer(int v) => PendingWrite(op, path, data: data, merge: merge, ver: v, opt: opt);

  Map<String, Object?> toWire() => {
        'op': op,
        'path': path,
        if (data != null) 'data': data,
        if (merge) 'merge': true,
        if (op == 'update') 'exists': true,
        if (opt) 'opt': true,
        if (ver != null) 'ver': ver,
      };

  static PendingWrite fromJson(Map j) => PendingWrite(j['op'] as String, j['path'] as String,
      data: (j['data'] as Map?)?.cast<String, Object?>(),
      merge: j['merge'] == true,
      ver: (j['ver'] as num?)?.toInt(),
      opt: j['opt'] == true);
}

/// Когда отложенную транзакцию больше не проводить: в документе [path] поле
/// [field] уже равно [value] (чек закрыли на другой кассе). Нужно после
/// перезапуска приложения, когда повторить саму транзакцию нечем: без этого
/// старая запись легла бы поверх чужой оплаты и списала склад второй раз.
class WriteGuard {
  final String path;
  final String field;
  final Object value;

  /// Что сказать кассиру.
  final String text;
  const WriteGuard(this.path, this.field, this.value, this.text);

  Map<String, Object?> toJson() => {'path': path, 'field': field, 'value': value, 'text': text};
  static WriteGuard? fromJson(Object? j) => j is Map && j['path'] is String && j['value'] != null
      ? WriteGuard(j['path'] as String, '${j['field']}', j['value'] as Object, '${j['text'] ?? ''}')
      : null;
}

/// Очередь неподтверждённых записей. Любое изменение увеличивает [version]:
/// по нему движок перестраивает индекс «документ → его записи» только когда
/// очередь изменилась, а не перебирает её целиком на каждый документ.
class PendingQueue extends ListBase<PendingBatch> {
  final List<PendingBatch> _l = [];
  int version = 0;

  /// Растёт при всём, кроме добавления в конец: тогда индекс можно не
  /// перестраивать, а дописать.
  int structVersion = 0;

  @override
  int get length => _l.length;
  @override
  set length(int n) {
    _l.length = n;
    version++;
    structVersion++;
  }

  @override
  PendingBatch operator [](int i) => _l[i];
  @override
  void operator []=(int i, PendingBatch v) {
    _l[i] = v;
    version++;
    structVersion++;
  }

  @override
  void add(PendingBatch element) {
    _l.add(element);
    version++;
  }

  @override
  void addAll(Iterable<PendingBatch> iterable) {
    _l.addAll(iterable);
    version++;
  }

  @override
  void insert(int index, PendingBatch element) {
    _l.insert(index, element);
    version++;
    structVersion++;
  }

  @override
  bool remove(Object? element) {
    final r = _l.remove(element);
    if (r) {
      version++;
      structVersion++;
    }
    return r;
  }

  @override
  PendingBatch removeAt(int index) {
    version++;
    structVersion++;
    return _l.removeAt(index);
  }

  @override
  void removeWhere(bool Function(PendingBatch element) test) {
    _l.removeWhere(test);
    version++;
    structVersion++;
  }

  @override
  void clear() {
    _l.clear();
    version++;
    structVersion++;
  }
}

final _batchRand = Random.secure();

/// Случайный ключ пачки записей (20 символов).
String newBatchKey() {
  const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  return List.generate(20, (_) => chars[_batchRand.nextInt(chars.length)]).join();
}

class PendingBatch {
  final int id;
  final List<PendingWrite> writes;
  final Completer<void> done = Completer<void>();

  /// Запись принята: подтвердил сервер, или связи нет и запись надёжно
  /// лежит в очереди на устройстве (уйдёт сама). Этого ждёт код кассы —
  /// без интернета экран не зависает в ожидании сервера.
  final Completer<void> accepted = Completer<void>();
  int serverFailures = 0;
  DateTime? _failingSince;

  /// Сервер упал на этой пачке: повторяем, пока сбой не продержится долго —
  /// чеки за полминуты неполадок не теряются. Дольше — запись снимается (на
  /// сервере она отложена для поддержки), чтобы одна сломанная пачка не
  /// держала все остальные.
  static const serverFailureLimit = Duration(minutes: 15);
  bool keepTrying(DateTime now) {
    serverFailures++;
    final since = _failingSince ??= now;
    return serverFailures < 5 || now.difference(since) < serverFailureLimit;
  }

  void accept() {
    if (!accepted.isCompleted) accepted.complete();
  }

  /// Отложенная транзакция: при конфликте — выполнить заново по данным
  /// сервера (живёт только в памяти, до перезапуска приложения).
  final Future<void> Function()? retry;
  /// Ключ пачки для сервера: повтор после потерянного ответа (связь моргнула,
  /// а запись уже прошла) сервер узнаёт и не применяет второй раз — иначе
  /// «+1 бонус» или «−1 со склада» удвоились бы.
  final String key;
  final WriteGuard? guard;

  /// Документы, которые транзакция прочитала вместе со своими же ещё не
  /// отправленными записями: версию для сверки сервер назовёт, когда примет их.
  final Set<String> unverified;

  /// Записи, поверх которых посчитана эта транзакция, легли на сервер иначе
  /// (вмешалось другое устройство) — считать её заново.
  bool rebase = false;

  PendingBatch(this.id, this.writes, {this.retry, String? key, this.guard, this.unverified = const {}})
      : key = key ?? newBatchKey() {
    // Ошибку записи без ожидающего (unawaited) не роняем в зону приложения.
    done.future.catchError((_) {});
    accepted.future.catchError((_) {});
    done.future.then((_) => accept(), onError: (Object e) {
      if (!accepted.isCompleted) accepted.completeError(e);
    });
  }
}

class CachedDoc {
  final Map<String, Object?>? data; // null — документа нет (известно)
  final int ver;
  final int seenAt;

  /// Данные прислал сервер. false — посчитали сами по подтверждённой записи:
  /// той же версии сервер ещё пришлёт точные.
  final bool exact;
  CachedDoc(this.data, this.ver, this.seenAt, {this.exact = true});
}

/// Вид документа с учётом своих неподтверждённых записей.
class DocView {
  final Map<String, Object?>? data;
  final bool known; // false — нет ни в кэше, ни в записях
  final bool pending;
  final String stamp;
  const DocView(this.data, this.known, this.pending, this.stamp);
  bool get exists => data != null;
}

class _Offline implements Exception {
  const _Offline();
}

/// Транзакцию не начать на сервере: связи нет (выполняется по памяти устройства).
class TxOfflineSignal implements Exception {
  const TxOfflineSignal();
}

// ------------------------------------------------------------ подписки

typedef SubListener = void Function();

class Sub {
  final String id;
  final String? docPath;
  final QSpec? spec;
  final Set<SubListener> listeners = {};
  List<String>? membership; // порядок документов по данным сервера
  /// Документы последнего показанного результата (на экране): изменение
  /// документа вне его, который запросу и не подходит, экран не будит.
  Set<String>? localPaths;
  bool synced = false;
  FirebaseException? error;
  /// Когда пришёл отказ: повторяем подписку не чаще раза в пару секунд.
  DateTime? errorAt;
  Timer? dropTimer;
  bool sentToServer = false;
  Sub(this.id, {this.docPath, this.spec});
  String get key => docPath != null ? 'd:$docPath' : 'q:${spec!.key}';
  Map<String, Object?> toAdd() => docPath != null ? {'id': id, 'doc': docPath} : {'id': id, 'query': spec!.toWire()};
}

// ------------------------------------------------------------ движок

/// Вход пользователя для запросов к серверу (в тестах — подставной).
abstract class EngineAuth {
  String get uid;
  Future<String?> token({bool force = false});
  Stream<String> get uidChanges;
}

/// Вход приложения ([AppAuth]: свой вход платформы или Firebase).
class FirebaseEngineAuth implements EngineAuth {
  const FirebaseEngineAuth();
  @override
  String get uid => AppAuth.instance.currentUser?.uid ?? '';
  @override
  Future<String?> token({bool force = false}) async => AppAuth.instance.currentUser?.getIdToken(force);
  @override
  Stream<String> get uidChanges => AppAuth.instance.uidChanges;
}

/// Вызывается на каждый ответ своего сервера (связь есть) — «аренда без
/// связи» кассы (SubscriptionGate.onServerContact, только SaaS).
void Function()? onServerContact;

class LocalEngine {
  LocalEngine({required this.baseUrl, this.storageDir, EngineDisk? disk, http.Client? client, this.auth = const FirebaseEngineAuth()})
      : _http = client ?? http.Client(),
        _store = disk ?? (storageDir == null ? null : CacheStore(storageDir));

  final String baseUrl;
  final Directory? storageDir;
  final EngineDisk? _store;
  final http.Client _http;
  final EngineAuth auth;

  final Map<String, CachedDoc> docs = {};
  final Map<String, Set<String>> _byCol = {};
  final PendingQueue pending = PendingQueue();

  /// Индекс очереди: путь документа → его записи по порядку (с номером пачки).
  int _pendingIdxVer = -1;
  int _pendingIdxStruct = -1;
  int _pendingIdxLen = 0;
  Map<String, List<(int, PendingWrite)>> _pendingIdx = const {};
  Map<String, List<(int, PendingWrite)>> get _pendingByPath {
    if (_pendingIdxVer == pending.version) return _pendingIdx;
    // Только дописали в конец (обычная запись кассы) — дописываем и индекс.
    if (_pendingIdxStruct == pending.structVersion && pending.length >= _pendingIdxLen && _pendingIdxVer >= 0) {
      for (var i = _pendingIdxLen; i < pending.length; i++) {
        final b = pending[i];
        for (final w in b.writes) {
          if (w.op == 'check') continue;
          (_pendingIdx[w.path] ??= []).add((b.id, w));
          _viewCache.remove(w.path);
        }
      }
      _pendingIdxLen = pending.length;
      _pendingIdxVer = pending.version;
      return _pendingIdx;
    }
    final m = <String, List<(int, PendingWrite)>>{};
    for (final b in pending) {
      for (final w in b.writes) {
        if (w.op == 'check') continue;
        (m[w.path] ??= []).add((b.id, w));
      }
    }
    // Готовые виды сбрасываем только у документов, чьи записи в очереди изменились.
    if (_viewCache.isNotEmpty) {
      for (final path in {..._pendingIdx.keys, ...m.keys}) {
        final a = _pendingIdx[path];
        final b = m[path];
        var same = a != null && b != null && a.length == b.length;
        for (var i = 0; same && i < a!.length; i++) {
          if (!identical(a[i].$2, b![i].$2) || a[i].$1 != b[i].$1) same = false;
        }
        if (!same) _viewCache.remove(path);
      }
    }
    _pendingIdx = m;
    _pendingIdxVer = pending.version;
    _pendingIdxStruct = pending.structVersion;
    _pendingIdxLen = pending.length;
    return m;
  }

  /// Вид документа (кэш + очередь) — считается один раз, пока не изменится
  /// сам документ или его записи в очереди: десять экранов-подписок не
  /// пересчитывают одно и то же.
  final Map<String, DocView> _viewCache = {};
  final Map<String, Sub> _subs = {};
  final Map<String, Sub> _subsById = {};
  int _nextBatch = 1;
  int _nextSub = 1;

  /// Связь с сервером данных (поток подписок открыт).
  final ValueNotifier<bool> online = ValueNotifier(false);

  /// Этот же вход открыли на другом телефоне (веб-касса): здесь касса
  /// остановлена, пока не нажмут «Работать здесь» ([resumeHere]).
  final ValueNotifier<bool> replaced = ValueNotifier(false);

  /// Сколько пачек изменений ещё не дошло до сервера (для плашки «без связи»).
  final ValueNotifier<int> unsent = ValueNotifier(0);

  /// Сервер не принял изменение, сделанное, например, без связи (смену уже
  /// закрыли с другой кассы, нет прав) — кассир должен об этом узнать.
  /// null — всё принято (или предупреждение закрыли).
  final ValueNotifier<String?> lastRejected = ValueNotifier(null);

  /// Сказать кассиру об отказе. Прошлое сообщение ещё не закрыли — оба на
  /// экране: раньше второй счёт затирал предупреждение о первом.
  void reject(String text) {
    final was = lastRejected.value;
    if (was != null && was.contains(text)) return;
    lastRejected.value = [text, ...?was?.split('\n')].take(4).join('\n');
  }

  DateTime _lastFailure = DateTime.fromMillisecondsSinceEpoch(0);

  static const maxCachedDocs = 30000;

  int get _now => DateTime.now().millisecondsSinceEpoch;

  // ---------------------------------------------------------- диск

  Future<void> load() async {
    var settled = const <Object?>[];
    try {
      for (final (path, data, ver, seenAt) in await _store?.load() ?? const <CacheEntry>[]) {
        if (path == _settledPath) {
          final keys = data?['keys'];
          if (keys is List) settled = keys;
          _settledKeys.addAll(settled.whereType<String>());
          continue;
        }
        _putDoc(path, data, ver, seenAt: seenAt, notify: false, save: false);
      }
    } catch (e) {
      debugPrint('local-db: кэш не прочитан: $e');
    }
    try {
      final text = await _store?.readText('pending.json');
      if (text != null) {
        final j = jsonDecode(text) as List;
        for (final b in j) {
          final writes = [for (final w in (b as Map)['writes'] as List) PendingWrite.fromJson(w as Map)];
          final key = b['key'];
          if (settled.contains(key)) continue; // сервер на неё уже ответил
          if (writes.isEmpty) continue;
          pending.add(PendingBatch(_nextBatch++, writes,
              key: key is String && key.isNotEmpty ? key : null, guard: WriteGuard.fromJson(b['guard'])));
        }
      }
    } catch (e) {
      debugPrint('local-db: очередь записей не прочитана: $e');
      // Файл не разобрать, но в нём могут быть чеки: не затираем его новой
      // очередью, а откладываем рядом — поддержка восстановит.
      try {
        await _store?.setAside('pending.json', 'pending-broken-$_now.json');
      } catch (_) {}
    }
  }

  Timer? _cacheSaveTimer;

  /// Документы, изменившиеся после последней записи в журнал памяти; из них
  /// подтверждённые сервером свои записи — их пишем до того, как убрать из
  /// очереди.
  final Set<String> _unsavedDocs = {};
  final Set<String> _ackedDocs = {};

  /// Ключи пачек, по которым сервер уже ответил, а файл очереди на диске ещё
  /// не переписан. Идут в журнал памяти вместе с документами: на медленном
  /// диске файл очереди отстаёт, и после выключения питания касса без связи
  /// накладывала бы старую правку поверх новой (закрытый чек — «открыт»).
  final Set<String> _settledKeys = {};
  bool _settledNew = false;
  static const _settledPath = '~settled';
  Future<void>? _saving;

  void _docChanged(String path) {
    if (_store == null) return;
    _unsavedDocs.add(path);
    _cacheSaveTimer ??= Timer(const Duration(seconds: 3), () {
      _cacheSaveTimer = null;
      unawaited(_saveCache());
    });
  }

  Future<void> _pendingWrites = Future.value();

  /// Файл очереди переписывается целиком; записи — по одной.
  Future<void> _writeQueue(String Function() content) {
    final store = _store;
    if (store == null) return Future.value();
    final next = _pendingWrites.then((_) => store.writeText('pending.json', content()));
    _pendingWrites = next.catchError((_) {});
    return next;
  }

  Future<void> _saveCache() => _saving ??= _saveDocs(_unsavedDocs, evict: true).whenComplete(() => _saving = null);

  /// Дописать изменившиеся документы в журнал памяти. Большой объём (открыли
  /// отчёт за месяц — пришли тысячи чеков) — порциями по несколько
  /// миллисекунд, чтобы экран не замирал.
  Future<void> _saveDocs(Set<String> paths, {bool evict = false, List<String> settled = const []}) async {
    final store = _store;
    if (store == null) return;
    if (evict) _evict();
    var keys = settled;
    while (paths.isNotEmpty || keys.isNotEmpty) {
      final sw = Stopwatch()..start();
      final part = <String>[];
      final lines = <String>[];
      for (final p in paths) {
        final d = docs[p];
        part.add(p);
        lines.add(CacheStore.line(p, d == null ? null : (p, d.data, d.ver, d.seenAt)));
        if (sw.elapsedMilliseconds >= 4) break;
      }
      paths.removeAll(part);
      _unsavedDocs.removeAll(part);
      if (paths.isEmpty && keys.isNotEmpty) {
        lines.add(CacheStore.line(_settledPath, (_settledPath, {'keys': keys}, 0, 0)));
        keys = const [];
      }
      try {
        await store.append(lines);
      } catch (e) {
        // Диск занят или полон: допишем вместе со следующим изменением.
        debugPrint('local-db: память не сохранена: $e');
        _unsavedDocs.addAll(part);
        return;
      }
      if (paths.isNotEmpty) await Future<void>.delayed(Duration.zero);
    }
    unawaited(store.mergeIfDue());
  }

  /// Сервер ответил на пачку (принял или отказал) — она решена навсегда.
  void _settle(PendingBatch b) {
    pending.remove(b);
    if (_store != null) {
      _settledKeys.add(b.key);
      _settledNew = true;
    }
    _savePending();
  }

  /// Очередь — на диск. Пишем по одной: на медленном диске десяток нажатий
  /// подряд — это одна запись со всеми, а не десять, и файл не отстаёт.
  void _savePending() {
    unsent.value = pending.length + (_redoing == null ? 0 : 1);
    if (_store == null) return;
    _pendingDirty = true;
    _pendingSaving ??= Future.microtask(_writePending);
  }

  bool _pendingDirty = false;
  Future<void>? _pendingSaving;

  Future<void> _writePending() async {
    while (_pendingDirty) {
      _pendingDirty = false;
      final queue = [
        for (final b in [if (_redoing case final r?) r, ...pending])
          {
            'key': b.key,
            if (b.guard != null) 'guard': b.guard!.toJson(),
            'writes': [for (final w in b.writes) w.toWire()],
          }
      ];
      // Сервер принял запись: сначала запоминаем итог, потом убираем её из
      // очереди. Иначе выключение питания между ними «открыло» бы без связи
      // уже закрытый чек.
      final settled = _settledNew ? _settledKeys.toList() : const <String>[];
      _settledNew = false;
      try {
        if (_ackedDocs.isNotEmpty || settled.isNotEmpty) await _saveDocs(_ackedDocs, settled: settled);
        await _writeQueue(() => jsonEncode(queue));
        // В файле очереди их больше нет — помним ещё два десятка последних:
        // после выключения питания диск может вернуть прежний файл.
        if (settled.length > 20) _settledKeys.removeAll(settled.take(settled.length - 20));
      } catch (e) {
        debugPrint('local-db: очередь записей не сохранена: $e');
      }
    }
    _pendingSaving = null; // сразу за проверкой: новая запись не проскочит мимо
  }

  @visibleForTesting
  int get debugSubs => _subs.length;

  @visibleForTesting
  void debugTouch(Iterable<String> paths) => paths.forEach(_docChanged);

  /// Сохранить всё сразу (приложение уходит в фон или закрывается).
  Future<void> flushToDisk() async {
    _cacheSaveTimer?.cancel();
    _cacheSaveTimer = null;
    await _saving;
    await _saveCache();
    await _pendingSaving;
  }

  void _evict() {
    if (docs.length <= maxCachedDocs) return;
    final keep = <String>{
      for (final b in pending) for (final w in b.writes) w.path,
      for (final s in _subs.values) ...?s.membership,
      for (final s in _subs.values) if (s.docPath != null) s.docPath!,
    };
    final list = docs.entries.where((e) => !keep.contains(e.key)).toList()..sort((a, b) => a.value.seenAt - b.value.seenAt);
    final drop = docs.length - (maxCachedDocs * 0.8).round();
    for (final e in list.take(max(0, drop))) {
      _dropDoc(e.key, notify: false);
    }
  }

  // ---------------------------------------------------------- кэш

  void _putDoc(String path, Map<String, Object?>? data, int ver, {int? seenAt, bool notify = true, bool force = false, bool save = true}) {
    final cur = docs[path];
    if (cur != null && !force && cur.ver > ver) return;
    // При каждом подключении сервер присылает и то, что не менялось, —
    // той же версии на диск не пишем.
    final same = cur != null && !force && cur.exact && cur.ver == ver;
    docs[path] = CachedDoc(data, ver, seenAt ?? _now ~/ 1000, exact: !force);
    _viewCache.remove(path);
    (_byCol[parentOf(path)] ??= <String>{}).add(path);
    if (notify) _changed(path);
    if (save && !same) _docChanged(path);
  }

  void _dropDoc(String path, {bool notify = true}) {
    if (docs.remove(path) == null) return;
    _viewCache.remove(path);
    _byCol[parentOf(path)]?.remove(path);
    if (notify) _changed(path);
    _docChanged(path);
  }

  bool _hasPending(String path) => _pendingByPath.containsKey(path);

  DocView view(String path) {
    final byPath = _pendingByPath; // перестроит индекс и сбросит устаревшие виды
    final hit = _viewCache[path];
    if (hit != null) return hit;
    final v = _computeView(path, byPath);
    if (_viewCache.length > 50000) _viewCache.clear();
    _viewCache[path] = v;
    return v;
  }

  DocView _computeView(String path, Map<String, List<(int, PendingWrite)>> byPath) {
    final base = docs[path];
    var known = base != null;
    Map<String, Object?>? data = base?.data;
    var stamp = '${base?.ver ?? -1}';
    var hasPending = false;
    for (final (batchId, w) in byPath[path] ?? const <(int, PendingWrite)>[]) {
      hasPending = true;
      stamp = '$stamp+$batchId';
      switch (w.op) {
        case 'delete':
          data = null;
          known = true;
        case 'set':
          data = computeNext(w.merge ? data : null, w.data ?? const {}, merge: w.merge);
          known = true;
        case 'update':
          if (known && data != null) data = computeNext(data, w.data ?? const {}, update: true);
      }
    }
    return DocView(data, known, hasPending, stamp);
  }

  Iterable<String> _pendingPathsWhere(bool Function(String) test) => _pendingByPath.keys.where(test);

  Iterable<String> _cachedIn(QSpec q) sync* {
    if (!q.group) {
      yield* (_byCol[q.col] ?? const <String>{});
      return;
    }
    for (final e in _byCol.entries) {
      if (lastSegment(e.key) == q.col) yield* e.value;
    }
  }

  /// Документы запроса: по данным сервера (membership) или по кэшу, плюс
  /// свои неподтверждённые записи.
  List<String> evalQuery(QSpec q, List<String>? membership) {
    final pendingPaths = _pendingPathsWhere(q.inCollection).toSet();
    final out = <String>[];
    var touched = false;
    if (membership != null) {
      for (final p in membership) {
        if (pendingPaths.contains(p)) {
          touched = true;
          final v = view(p);
          if (v.data != null && q.matches(p, v.data!)) out.add(p);
        } else if (docs[p]?.data != null) {
          out.add(p);
        }
      }
      final inList = membership.toSet();
      for (final p in pendingPaths) {
        if (inList.contains(p)) continue;
        final v = view(p);
        if (v.data != null && q.matches(p, v.data!)) {
          out.add(p);
          touched = true;
        }
      }
      if (!touched) return out;
    } else {
      final all = <String>{..._cachedIn(q), ...pendingPaths};
      for (final p in all) {
        final v = view(p);
        if (v.data != null && q.matches(p, v.data!)) out.add(p);
      }
    }
    if (q.effectiveOrders.isNotEmpty) {
      final data = {for (final p in out) p: view(p).data!};
      final indexed = out.asMap().entries.toList()
        ..sort((a, b) {
          final c = q.compareDocs(a.value, data[a.value]!, b.value, data[b.value]!);
          return c != 0 ? c : a.key - b.key;
        });
      return q.applyLimit([for (final e in indexed) e.value]);
    }
    return q.applyLimit(out);
  }

  // ---------------------------------------------------------- уведомления

  final Set<Sub> _dirty = {};
  bool _flushQueued = false;

  void _changed(String path) {
    DocView? v;
    for (final s in _subs.values) {
      if (s.docPath != null) {
        if (s.docPath == path) _dirty.add(s);
        continue;
      }
      final q = s.spec!;
      if (!q.inCollection(path)) continue;
      final shown = s.localPaths;
      if (shown == null || shown.contains(path)) {
        _dirty.add(s);
        continue;
      }
      v ??= view(path);
      if (v.data != null && q.matches(path, v.data!)) _dirty.add(s);
    }
    _queueNotify();
  }

  void _queueNotify() {
    if (_flushQueued || _dirty.isEmpty) return;
    _flushQueued = true;
    scheduleMicrotask(() {
      _flushQueued = false;
      final list = _dirty.toList();
      _dirty.clear();
      for (final s in list) {
        for (final l in s.listeners.toList()) {
          l();
        }
      }
    });
  }

  void _notifySub(Sub s) {
    _dirty.add(s);
    _queueNotify();
  }

  // ---------------------------------------------------------- сеть

  Future<Map<String, String>> _headers({bool forceToken = false}) async {
    final h = {'Content-Type': 'application/json'};
    final token = await auth.token(force: forceToken);
    if (token != null) h['Authorization'] = 'Bearer $token';
    return h;
  }

  /// Недавно не было связи — не ждём таймаута (как Firestore без сети).
  bool get knownOffline =>
      !online.value && _lastFailure.isAfter(_lastSuccess) && DateTime.now().difference(_lastFailure) < const Duration(seconds: 20);
  DateTime _lastSuccess = DateTime.fromMillisecondsSinceEpoch(0);

  Future<Map<String, dynamic>> post(String route, Map<String, Object?> body, {Duration timeout = const Duration(seconds: 20)}) async {
    http.Response resp;
    try {
      resp = await _http.post(Uri.parse('$baseUrl$route'), headers: await _headers(), body: jsonEncode(body)).timeout(timeout);
    } on FirebaseAuthException {
      _lastFailure = DateTime.now();
      throw const _Offline();
    } catch (e) {
      if (e is FirebaseException) rethrow;
      _lastFailure = DateTime.now();
      throw const _Offline();
    }
    Map<String, dynamic> j;
    try {
      j = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      if (resp.statusCode == 413) throw dbError('payload-too-large', 'Слишком большая пачка записей');
      // Наш сервер всегда отвечает JSON. Страница вместо ответа — это вход в
      // чужой Wi-Fi, заглушка провайдера или сервер в эту минуту
      // обновляется: до него не дошли, записи остаются в очереди.
      _lastFailure = DateTime.now();
      throw const _Offline();
    }
    if (resp.statusCode < 500) {
      _lastSuccess = DateTime.now();
      ServerClock.syncFromHeader(resp.headers['date']);
      onServerContact?.call();
    }
    if (resp.statusCode == 200) return j;
    // «Слишком часто» — не отказ: чек подождёт в очереди и уйдёт позже.
    if (resp.statusCode == 429) throw const _Offline();
    final code = (j['code'] ?? '').toString();
    final msg = (j['error'] ?? 'Сервер ответил ошибкой ${resp.statusCode}').toString();
    if (resp.statusCode == 401) throw dbError('unauthenticated', msg);
    if (resp.statusCode == 413) throw dbError('payload-too-large', msg);
    if (code.isNotEmpty && code != 'unavailable' && code != 'internal') throw dbError(code, msg);
    // Сервер ответил, но упал на этом запросе: повтор возможен, но не вечный.
    if (resp.statusCode == 500) throw dbError('internal', msg);
    if (resp.statusCode >= 500 || code == 'unavailable') {
      _lastFailure = DateTime.now();
      throw const _Offline();
    }
    throw dbError(resp.statusCode == 403 ? 'permission-denied' : 'internal', msg);
  }

  void _absorbDocs(List docsJson) {
    for (final d in docsJson) {
      final m = d as Map;
      final path = m['path'] as String;
      final ver = (m['ver'] as num?)?.toInt() ?? 0;
      if (m['exists'] == true) {
        _putDoc(path, (m['data'] as Map).cast<String, Object?>(), ver);
      } else {
        _putDoc(path, null, ver);
      }
    }
  }

  // ---------------------------------------------------------- чтение

  Sub? _syncedDocSub(String path) {
    final s = _subs['d:$path'];
    return s != null && s.synced && s.error == null && online.value ? s : null;
  }

  /// Документ. source: 'default' | 'server' | 'cache'.
  Future<(DocView, bool fromCache)> getDoc(String path, String source) async {
    if (source == 'cache') return (_cachedDocOrThrow(path), true);
    if (source == 'default' && _syncedDocSub(path) != null) return (view(path), false);
    if (source == 'default' && knownOffline) return (_cachedDocOrThrow(path, missing: true), true);
    try {
      final j = await post('/db/get', {'paths': [path]}, timeout: const Duration(seconds: 12));
      _absorbDocs(j['docs'] as List);
      return (view(path), false);
    } on _Offline {
      if (source == 'server') throw dbError('unavailable', 'Нет связи с сервером');
      return (_cachedDocOrThrow(path, missing: true), true);
    }
  }

  DocView _cachedDocOrThrow(String path, {bool missing = false}) {
    final v = view(path);
    if (!v.known) {
      // Документа на сервере и правда нет — отметка снимется сама.
      if (missing) {
        _askAgain(() async {
          await getDoc(path, 'server');
          return !view(path).exists;
        });
      }
      throw dbError('unavailable', 'Документа нет в памяти устройства, а связи с сервером нет');
    }
    return v;
  }

  Future<(List<String>, bool fromCache)> getQuery(QSpec q, String source) async {
    if (source == 'cache') return (evalQuery(q, null), true);
    final live = _subs['q:${q.key}'];
    if (source == 'default' && live != null && live.synced && live.error == null && online.value) {
      return (evalQuery(q, live.membership), false);
    }
    (List<String>, bool) cached() {
      final paths = evalQuery(q, live?.membership);
      if (live?.membership == null && q.maybeIncomplete(paths)) {
        // Сравниваем и содержимое: список тот же, а суммы в нём другие.
        String seen(List<String> p) => [for (final x in p) '$x@${view(x).stamp}'].join('|');
        final shown = seen(paths);
        _askAgain(() async => seen((await getQuery(q, 'server')).$1) == shown);
      }
      return (paths, true);
    }

    if (source == 'default' && knownOffline) return cached();
    try {
      final j = await post('/db/query', {'query': q.toWire()});
      final list = j['docs'] as List;
      _absorbDocs(list);
      return (evalQuery(q, [for (final d in list) (d as Map)['path'] as String]), false);
    } on FirebaseException catch (e) {
      if (e.code == 'permission-denied') MissingData.deny(q.col);
      rethrow;
    } on _Offline {
      if (source == 'server') throw dbError('unavailable', 'Нет связи с сервером');
      return cached();
    }
  }

  /// Разовый запрос не дошёл (сервер перезапускался, моргнула связь): как
  /// только сервер ответит, переспрашиваем. Пришло то же, что уже показано, —
  /// просить открыть экран заново незачем.
  void _askAgain(Future<bool> Function() same) {
    final note = MissingData.noteOnce();
    if (note == null) return;
    var tries = 0;
    void ask() {
      if (_disposed || tries++ > 5) return;
      Timer(Duration(seconds: tries == 1 ? 2 : 10), () async {
        if (_disposed) return;
        try {
          if (await same()) MissingData.settle(note);
        } catch (_) {
          ask();
        }
      });
    }

    ask();
  }

  // ---------------------------------------------------------- запись

  /// Пачка записей: сразу видна на устройстве, на сервер уходит по очереди.
  /// [key] — ключ записи, которую уже пробовали отправить: ответ не пришёл, и
  /// сервер мог её применить — по ключу он её узнает и второй раз не запишет.
  /// [shown] — экран уже показал результат: отказ сервера кассир увидит плашкой.
  Future<void> enqueue(List<PendingWrite> writes,
      {Future<void> Function()? retry, String? key, WriteGuard? guard, Set<String> unverified = const {}, bool shown = false, bool rebase = false}) {
    if (writes.isEmpty) return Future.value();
    final b = PendingBatch(_nextBatch++, writes, retry: retry, key: key, guard: guard, unverified: unverified)..rebase = rebase;
    pending.add(b);
    _savePending();
    for (final w in writes) {
      _changed(w.path);
    }
    _kickFlush();
    if (knownOffline || shown) b.accept();
    return b.accepted.future;
  }

  /// Сервер принял [b]: следующим транзакциям, посчитанным поверх неё, —
  /// версия для сверки. Без неё правка с другой кассы, пришедшая между двумя
  /// нажатиями, затиралась бы целым списком позиций.
  void _verifyNext(PendingBatch b, List results) {
    for (final r in results) {
      final path = (r as Map)['path'] as String, ver = (r['ver'] as num?)?.toInt() ?? 0;
      for (final p in pending) {
        if (identical(p, b) || p.retry == null || p.rebase || !p.unverified.contains(path)) continue;
        if (r['gone'] == true || ver == 0) {
          p.rebase = true;
          continue;
        }
        final i = p.writes.indexWhere((w) => w.path == path);
        i < 0 ? p.writes.add(PendingWrite('check', path, ver: ver)) : p.writes[i] = p.writes[i].withVer(ver);
      }
    }
  }

  /// [b] отклонили или провели заново — всё, что посчитано поверх неё, тоже заново.
  void _rebaseNext(PendingBatch b) {
    final touched = {for (final w in b.writes) w.path};
    for (final p in pending) {
      if (!identical(p, b) && p.retry != null && p.unverified.any(touched.contains)) p.rebase = true;
    }
  }

  /// Столкнулась с другой кассой и сейчас считается заново.
  PendingBatch? _redoing;

  bool _flushing = false;
  Timer? _retryTimer;
  int _retryDelay = 1;

  void _kickFlush() {
    if (_flushing) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    unawaited(_flush());
  }

  Future<void> _flush() async {
    if (_flushing) return;
    _flushing = true;
    try {
      while (pending.isNotEmpty) {
        final b = pending.first;
        try {
          if (b.rebase) throw dbError('aborted', 'Посчитано поверх отклонённой записи');
          final j = await post('/db/commit', {'key': b.key, 'writes': [for (final w in b.writes) w.toWire()]});
          final results = j['results'] as List? ?? const [];
          _applyAck(b.writes, results);
          _verifyNext(b, results);
          _settle(b);
          // Своя запись могла дать доступ (гость занял чек и записал его в
          // профиль — теперь чек ему можно читать): подписки, которым
          // сервер отказал, спрашиваем снова. Раньше отказ оставался, и
          // «Мой стол» в приложении гостя был пустым.
          _retrySubs([for (final s in _subs.values) if (s.error?.code == 'permission-denied' && !s.sentToServer) s]);
          for (final w in b.writes) {
            _changed(w.path);
          }
          _retryDelay = 1;
          if (!b.done.isCompleted) b.done.complete();
        } on _Offline {
          // Связи нет: всё, что в очереди, принято — уйдёт, когда она вернётся.
          for (final p in pending) {
            p.accept();
          }
          _retryTimer = Timer(Duration(seconds: _retryDelay), _kickFlush);
          _retryDelay = min(_retryDelay * 2, 15);
          return;
        } on FirebaseException catch (e) {
          if (e.code == 'unauthenticated') {
            // Токен обновится — попробуем ещё раз чуть позже.
            try {
              await _headers(forceToken: true);
            } catch (_) {}
            _retryTimer = Timer(Duration(seconds: _retryDelay), _kickFlush);
            _retryDelay = min(_retryDelay * 2, 30);
            return;
          }
          if (e.code == 'subscription-blocked' || e.code == 'device-limit' || e.code == 'device-disabled') {
            // Подписка не оплачена или касса сверх лимита тарифа: записи
            // (чеки, закрытые без связи) не выбрасываем — ждут оплаты или
            // освободившегося места и уходят сами. Касса в это время
            // показывает экран блокировки.
            _retryTimer = Timer(const Duration(seconds: 60), _kickFlush);
            return;
          }
          if (e.code == 'aborted' && (b.rebase || b.writes.any((w) => w.ver != null))) {
            // Отложенная транзакция: прочитанное успело измениться на другом
            // устройстве. Выполняем её заново по свежим данным сервера (она
            // первая в очереди — порядок записей сохраняется).
            pending.remove(b);
            final retry = b.retry;
            // Пока считаем заново, запись ещё не ушла: и на диске, и для тех,
            // кто ждёт отправки (оплата, установка обновления).
            if (retry != null) _redoing = b;
            _savePending();
            for (final w in b.writes) {
              _changed(w.path);
            }
            _rebaseNext(b);
            if (retry != null) {
              try {
                try {
                  await retry();
                } finally {
                  _redoing = null;
                }
                _settle(b);
                if (!b.done.isCompleted) b.done.complete();
              } on TxOfflineSignal {
                pending.insert(0, b);
                _savePending();
                _retryTimer = Timer(Duration(seconds: _retryDelay), _kickFlush);
                return;
              } on FirebaseException catch (err) {
                // Блокировка подписки — как нет связи: повтор позже, не терять.
                // «aborted» — документ прямо сейчас правят другие кассы: очередь дойдёт.
                final wait = err.code == 'unavailable' || err.code == 'aborted' || err.code == 'subscription-blocked' || err.code == 'device-limit' || err.code == 'device-disabled';
                if (!wait) {
                  _settle(b);
                  debugPrint('local-db: транзакция после конфликта отклонена: $err');
                  if (b.accepted.isCompleted) reject(_rejectText(err));
                  if (!b.done.isCompleted) b.done.completeError(err);
                  continue;
                }
                pending.insert(0, b);
                _savePending();
                _retryTimer = Timer(
                    err.code == 'aborted' ? Duration(milliseconds: 100 + _batchRand.nextInt(300)) : Duration(seconds: _retryDelay),
                    _kickFlush);
                return;
              } catch (err) {
                _settle(b);
                debugPrint('local-db: транзакция после конфликта отклонена: $err');
                if (b.accepted.isCompleted) {
                  reject(err is StateError ? err.message : 'Сервер не принял изменение. Проверьте последний чек.');
                }
                if (!b.done.isCompleted) b.done.completeError(err);
              }
            } else {
              // Приложение перезапускали — повторить саму транзакцию нечем.
              final guard = b.guard;
              if (guard != null) {
                final Object? now;
                try {
                  final j = await post('/db/get', {'paths': [guard.path]});
                  _absorbDocs(j['docs'] as List);
                  now = docs[guard.path]?.data?[guard.field];
                } catch (_) {
                  // Связь снова пропала — вся очередь ждёт.
                  pending.insert(0, b);
                  _savePending();
                  _retryTimer = Timer(Duration(seconds: _retryDelay), _kickFlush);
                  _retryDelay = min(_retryDelay * 2, 15);
                  return;
                }
                if (now == guard.value) {
                  _settle(b);
                  reject(guard.text);
                  if (!b.done.isCompleted) b.done.completeError(e);
                  continue;
                }
              }
              // Последняя запись побеждает.
              final plain = [
                for (final w in b.writes)
                  if (w.op != 'check') PendingWrite(w.op, w.path, data: w.data, merge: w.merge, opt: w.opt)
              ];
              final nb = PendingBatch(b.id, plain);
              pending.insert(0, nb);
              nb.done.future.then((_) {
                if (!b.done.isCompleted) b.done.complete();
              }, onError: (Object err) {
                if (!b.done.isCompleted) b.done.completeError(err);
              });
              _savePending();
            }
            continue;
          }
          if (e.code == 'internal' && b.keepTrying(DateTime.now())) {
            // Сбой на сервере — ещё попытка позже. Касса тем временем работает,
            // как без связи: записи видны и лежат в очереди на устройстве.
            for (final p in pending) {
              p.accept();
            }
            _retryTimer = Timer(Duration(seconds: _retryDelay), _kickFlush);
            _retryDelay = min(_retryDelay * 2, 15);
            return;
          }
          if (e.code == 'payload-too-large' && b.writes.length > 1) {
            // Пачка больше, чем пропускает сервер, — отправим двумя половинами.
            final half = b.writes.length ~/ 2;
            final b1 = PendingBatch(b.id, b.writes.sublist(0, half), key: '${b.key}.1');
            final b2 = PendingBatch(b.id, b.writes.sublist(half), key: '${b.key}.2');
            pending.replaceRange(0, 1, [b1, b2]);
            Future.wait([b1.done.future, b2.done.future]).then((_) {
              if (!b.done.isCompleted) b.done.complete();
            }, onError: (Object err) {
              if (!b.done.isCompleted) b.done.completeError(err);
            });
            _savePending();
            continue;
          }
          // Отказ сервера (права, нет документа): запись снимается, как в Firestore.
          debugPrint('local-db: запись отклонена: ${e.code} ${e.message}');
          // Касса уже показала «сохранено» (запись принята без связи) — сообщаем.
          if (b.accepted.isCompleted) reject(_rejectText(e));
          _settle(b);
          _rebaseNext(b);
          for (final w in b.writes) {
            _changed(w.path);
          }
          if (!b.done.isCompleted) b.done.completeError(e);
        }
      }
      _drainWaiters();
    } finally {
      _flushing = false;
    }
  }

  static String _rejectText(FirebaseException e) {
    final why = switch (e.code) {
      'permission-denied' => 'нет прав (возможно, смену закрыли или устройство отключили)',
      'not-found' => 'документа уже нет — его удалили на другом устройстве',
      'already-exists' => 'такая запись уже создана на другом устройстве',
      'aborted' => 'данные изменились на другом устройстве',
      _ => (e.message ?? e.code),
    };
    return 'Сервер не принял изменение: $why. Проверьте последний чек.';
  }

  /// Подтверждённая запись — в кэш (подписка позже пришлёт точные данные).
  void _applyAck(List<PendingWrite> writes, List results) {
    final vers = <String, int>{for (final r in results) (r as Map)['path'] as String: (r['ver'] as num?)?.toInt() ?? 0};
    final gone = {for (final r in results) if ((r as Map)['gone'] == true) r['path'] as String};
    final now = _now;
    for (final w in writes) {
      if (w.op == 'check') continue;
      final ver = vers[w.path] ?? 0;
      final cur = docs[w.path];
      if (gone.contains(w.path)) {
        // Документ удалили раньше — запись сервер пропустил.
        if (_store != null) _ackedDocs.add(w.path);
        _putDoc(w.path, null, ver, notify: false, force: true);
        continue;
      }
      if (cur != null && cur.ver >= ver && ver != 0) continue;
      if (_store != null) _ackedDocs.add(w.path);
      if (w.op == 'delete') {
        _putDoc(w.path, null, ver, notify: false, force: true);
      } else if (w.op == 'set' && !w.merge) {
        _putDoc(w.path, _resolvePts(computeNext(null, w.data!, now: now)), ver, notify: false, force: true);
      } else if (cur?.data != null) {
        _putDoc(w.path, _resolvePts(computeNext(cur!.data, w.data!, merge: w.merge, update: w.op == 'update', now: now)), ver,
            notify: false, force: true);
      } else if (w.op == 'set') {
        _putDoc(w.path, _resolvePts(computeNext(null, w.data!, merge: true, now: now)), ver, notify: false, force: true);
      } else {
        // Обновили документ, которого нет в памяти: пусть прочитается заново.
        _dropDoc(w.path, notify: false);
      }
    }
  }

  static Map<String, Object?> _resolvePts(Map<String, Object?> m) => (_resolvePtsValue(m) as Map).cast<String, Object?>();

  static Object? _resolvePtsValue(Object? v) {
    if (isPendingTs(v)) return {'__ts': (v as Map)['__pts']};
    if (v is List) return v.map(_resolvePtsValue).toList();
    if (v is Map) return v.map((k, x) => MapEntry(k, _resolvePtsValue(x)));
    return v;
  }

  final List<(int, Completer<void>)> _waiters = [];

  Future<void> waitForPendingWrites() {
    final last = pending.lastOrNull ?? _redoing;
    if (last == null) return Future.value();
    final c = Completer<void>();
    _waiters.add((last.id, c));
    return c.future;
  }

  void _drainWaiters() {
    // Не «1 << 62»: в браузере это ноль, и касса на айфоне перед каждой
    // транзакцией впустую ждала 10 секунд.
    final minPending = _redoing?.id ?? pending.firstOrNull?.id ?? double.infinity;
    _waiters.removeWhere((w) {
      if (w.$1 < minPending) {
        if (!w.$2.isCompleted) w.$2.complete();
        return true;
      }
      return false;
    });
  }

  // ---------------------------------------------------------- транзакции

  /// Чтение внутри транзакции — всегда с сервера (с версией для сверки).
  Future<(DocView, int ver)> txGet(String path) async {
    if (knownOffline) throw dbError('unavailable', 'Нет связи с сервером');
    try {
      final j = await post('/db/get', {'paths': [path]}, timeout: const Duration(seconds: 10));
      final d = (j['docs'] as List).first as Map;
      _absorbDocs([d]);
      final ver = (d['ver'] as num?)?.toInt() ?? 0;
      final data = d['exists'] == true ? (d['data'] as Map).cast<String, Object?>() : null;
      return (DocView(data, true, false, '$ver'), d['exists'] == true ? ver : 0);
    } on _Offline {
      throw dbError('unavailable', 'Нет связи с сервером');
    }
  }

  /// Чтение транзакции без связи — из памяти устройства. Версия для сверки —
  /// серверная; если у документа есть свои неотправленные записи, сверять
  /// нечего (они уйдут раньше этой транзакции).
  (DocView, int?) txGetLocal(String path) {
    final v = view(path);
    if (!v.known) throw dbError('unavailable', 'Документа нет в памяти устройства, а связи с сервером нет');
    if (v.pending) return (v, null);
    final base = docs[path];
    return (v, base == null || base.data == null ? 0 : base.ver);
  }

  /// Каким транзакция видела документ: версия с сервера и последняя своя
  /// запись в очереди. Изменилось до постановки в очередь — считать заново.
  (int, int) stampOf(String path) {
    var last = -1;
    for (final b in pending) {
      if (b.id > last && b.writes.any((w) => w.path == path && w.op != 'check')) last = b.id;
    }
    return (docs[path]?.ver ?? 0, last);
  }

  /// Перед транзакцией — отправить свои записи из очереди (иначе транзакция
  /// прочитает данные без них).
  Future<void> drainBeforeTransaction() async {
    if (pending.isEmpty && _redoing == null) {
      if (knownOffline) throw const TxOfflineSignal();
      return;
    }
    if (knownOffline) throw const TxOfflineSignal();
    _kickFlush();
    await waitForPendingWrites().timeout(const Duration(seconds: 10), onTimeout: () {
      throw const TxOfflineSignal();
    });
  }

  /// Записи транзакции. [key] — как у пачки: ответ потерялся, а сервер запись
  /// уже применил, — повтор с тем же ключом он узнает. [tries] — сколько раз
  /// спросить, прежде чем сказать «нет связи».
  Future<void> commitTransaction(List<PendingWrite> writes, {required String key, int tries = 1}) async {
    final since = Stopwatch()..start();
    for (var i = 1;; i++) {
      try {
        final j = await post('/db/commit', {'key': key, 'writes': [for (final w in writes) w.toWire()]});
        _applyAck(writes, j['results'] as List? ?? const []);
        for (final w in writes) {
          _changed(w.path);
        }
        return;
      } on _Offline {
        // Ответ потерялся на плохом Wi-Fi: спрашиваем ещё раз с тем же ключом —
        // проведённое сервер узнает. Раньше касса сразу считала, что связи
        // нет, и закрывала счёт «вслепую», а в него в эту секунду дописывали
        // блюдо с другого телефона.
        final blink = i < 3 && since.elapsed < const Duration(seconds: 3);
        if (i >= tries && !blink) throw dbError('unavailable', 'Нет связи с сервером');
        await Future<void>.delayed(Duration(milliseconds: blink ? 150 * i : 500 * i));
      }
    }
  }

  /// Документы одним запросом (карточки блюд и продукты чека). Нет связи или
  /// [cacheOnly] — из памяти устройства; о чём память не знает — known: false.
  Future<Map<String, DocView>> getDocs(List<String> paths, {bool cacheOnly = false}) async {
    if (!cacheOnly && !knownOffline) {
      try {
        for (var i = 0; i < paths.length; i += 300) {
          final j = await post('/db/get', {'paths': paths.sublist(i, min(i + 300, paths.length))},
              timeout: const Duration(seconds: 12));
          _absorbDocs(j['docs'] as List);
        }
      } on _Offline {
        // Дальше — что помнит устройство.
      }
    }
    return {for (final p in paths) p: view(p)};
  }

  // ---------------------------------------------------------- подписки

  Sub listen({String? docPath, QSpec? spec, required SubListener onChange}) {
    final key = docPath != null ? 'd:$docPath' : 'q:${spec!.key}';
    var s = _subs[key];
    if (s == null) {
      s = Sub('s${_nextSub++}', docPath: docPath, spec: spec);
      _subs[key] = s;
      _subsById[s.id] = s;
      _sendSubs(add: [s]);
    } else if (s.error != null && !s.sentToServer &&
        (s.errorAt == null || DateTime.now().difference(s.errorAt!) > const Duration(seconds: 2))) {
      // Подписка с отказом (нет прав, сбой) и новый слушатель: права могли
      // появиться — спрашиваем сервер снова, а не отдаём старый отказ.
      _retrySubs([s]);
    }
    s.dropTimer?.cancel();
    s.dropTimer = null;
    s.listeners.add(onChange);
    _ensureStream();
    return s;
  }

  void unlisten(Sub s, SubListener l) {
    s.listeners.remove(l);
    if (s.listeners.isNotEmpty) return;
    MissingData.clear(s);
    // Экран перестроился — подписка вернётся через мгновение; не дёргаем сервер.
    s.dropTimer?.cancel();
    s.dropTimer = Timer(const Duration(seconds: 5), () {
      if (s.listeners.isNotEmpty) return;
      _subs.remove(s.key);
      _subsById.remove(s.id);
      if (s.sentToServer) _sendSubs(remove: [s.id]);
    });
  }

  String? _sid;
  String? _sidUid;
  http.Client? _streamClient;
  StreamSubscription<String>? _streamSub;
  bool _connecting = false;
  int _streamRetry = 1;
  Timer? _reconnectTimer;
  Timer? _watchdog;
  Timer? _refreshTimer;
  StreamSubscription<String>? _authSub;

  void start() {
    _authSub ??= auth.uidChanges.listen((uid) {
      if (_sidUid != null && uid != _sidUid) {
        // Другой вход — новая сессия с его правами.
        _sid = null;
        _restartStream();
      }
    });
    if (pending.isNotEmpty) _kickFlush();
  }

  void _ensureStream() {
    if (_streamSub != null || _connecting || _subs.isEmpty || replaced.value) return;
    unawaited(_connect());
  }

  void _restartStream() {
    _closeStream();
    online.value = false;
    for (final s in _subs.values) {
      s.sentToServer = false;
      s.synced = false;
    }
    _ensureStream();
  }

  void _closeStream() {
    _streamSub?.cancel();
    _streamSub = null;
    _streamClient?.close();
    _streamClient = null;
    _watchdog?.cancel();
  }

  Future<void> _openSession() async {
    final uid = auth.uid;
    final j = await post('/db/session', {if (_sid != null && _sidUid == uid) 'sid': _sid});
    final sid = j['sid'] as String;
    if (sid != _sid) {
      for (final s in _subs.values) {
        s.sentToServer = false;
      }
    }
    _sid = sid;
    _sidUid = uid;
    final exp = (j['expiresAt'] as num?)?.toInt();
    _refreshTimer?.cancel();
    if (exp != null) {
      final wait = Duration(milliseconds: max(60000, exp - _now - 4 * 60 * 1000));
      _refreshTimer = Timer(wait, () async {
        try {
          await _headers(forceToken: true);
          await _openSession();
        } catch (_) {
          _restartStream();
        }
      });
    }
  }

  Future<void> _connect() async {
    if (_stopped) return;
    _connecting = true;
    try {
      await _openSession();
      final client = http.Client();
      final req = http.Request('GET', Uri.parse('$baseUrl/db/listen?sid=$_sid'))
        ..headers['Accept'] = 'text/event-stream'
        ..headers['Cache-Control'] = 'no-cache';
      final resp = await client.send(req).timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        client.close();
        if (resp.statusCode == 404) _sid = null;
        throw const _Offline();
      }
      _streamClient = client;
      var buf = StringBuffer();
      _armWatchdog();
      _streamSub = resp.stream.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        _armWatchdog();
        if (line.isEmpty) {
          final s = buf.toString();
          buf = StringBuffer();
          if (s.isNotEmpty) _onEvent(s);
        } else if (line.startsWith('data:')) {
          buf.write(line.substring(5).trimLeft());
        }
      }, onError: (_) => _onStreamDown(), onDone: _onStreamDown, cancelOnError: true);
      online.value = true;
      _streamRetry = 1;
      final toAdd = _subs.values.where((s) => !s.sentToServer).toList();
      if (toAdd.isNotEmpty) _sendSubs(add: toAdd);
      _kickFlush();
    } catch (e) {
      _lastFailure = DateTime.now();
      online.value = false;
      _closeStream();
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  void _armWatchdog() {
    _watchdog?.cancel();
    _watchdog = Timer(const Duration(seconds: 50), _onStreamDown);
  }

  void _onStreamDown() {
    if (_streamSub == null) return;
    _closeStream();
    online.value = false;
    _lastFailure = DateTime.now();
    for (final p in pending) {
      p.accept();
    }
    for (final s in _subs.values) {
      if (s.synced) {
        s.synced = false;
        _notifySub(s);
      }
    }
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    _reconnectTimer?.cancel();
    if (_subs.isEmpty) return;
    _reconnectTimer = Timer(Duration(seconds: _streamRetry), _ensureStream);
    _streamRetry = min(_streamRetry * 2, 15);
  }

  void resumeHere() {
    replaced.value = false;
    reconnectNow();
  }

  /// Приложение снова на экране / появилась сеть — подключиться сразу.
  void reconnectNow() {
    if (_streamSub != null || replaced.value) return;
    _streamRetry = 1;
    _reconnectTimer?.cancel();
    _ensureStream();
    if (pending.isNotEmpty) _kickFlush();
  }

  void _sendSubs({List<Sub> add = const [], List<String> remove = const []}) {
    if (_sid == null || _streamSub == null) return; // при подключении отправятся все
    final adding = add.where((s) => !s.sentToServer).toList();
    for (final s in adding) {
      s.sentToServer = true;
    }
    if (adding.isEmpty && remove.isEmpty) return;
    unawaited(() async {
      try {
        final j = await post('/db/listen', {'sid': _sid, 'add': [for (final s in adding) s.toAdd()], 'remove': remove});
        for (final e in (j['errors'] as List? ?? const [])) {
          final s = _subsById[(e as Map)['id']];
          if (s != null) _subError(s, (e['code'] ?? 'internal').toString(), (e['error'] ?? '').toString());
        }
      } on FirebaseException catch (e) {
        if (e.code == 'not-found') {
          _sid = null;
          _restartStream();
        } else {
          for (final s in adding) {
            _subError(s, e.code, e.message ?? '');
          }
        }
      } catch (_) {
        for (final s in adding) {
          s.sentToServer = false;
        }
        _onStreamDown();
      }
    }());
  }

  void _subError(Sub s, String code, String message) {
    if (code == 'unauthenticated') {
      // Истёк токен — обновить сессию и подписаться заново.
      s.sentToServer = false;
      unawaited(() async {
        try {
          await _headers(forceToken: true);
          await _openSession();
          _sendSubs(add: [s]);
        } catch (_) {
          _onStreamDown();
        }
      }());
      return;
    }
    // Сервер подписку с ошибкой не держит — повторять её можно.
    s.sentToServer = false;
    s.error = dbError(code, message);
    s.errorAt = DateTime.now();
    _notifySub(s);
  }

  /// Сбросить отказ и подписаться заново (данные придут, если права есть).
  void _retrySubs(List<Sub> subs) {
    if (subs.isEmpty) return;
    for (final s in subs) {
      s.error = null;
      s.errorAt = null;
      s.synced = false;
    }
    _sendSubs(add: subs);
  }

  void _onEvent(String raw) {
    Map j;
    try {
      j = jsonDecode(raw) as Map;
    } catch (_) {
      return;
    }
    if (j['replaced'] == true) {
      replaced.value = true;
      _sid = null;
      _onStreamDown();
      return;
    }
    final s = _subsById[j['sub']];
    if (s == null) return;
    if (j['error'] != null) {
      s.sentToServer = false;
      _subError(s, (j['code'] ?? 'internal').toString(), j['error'].toString());
      return;
    }
    final list = j['docs'] as List? ?? const [];
    _absorbDocs(list);
    final removes = [for (final p in (j['removes'] as List? ?? const [])) p as String];
    if (s.docPath != null) {
      if (j['exists'] == false) _putDoc(s.docPath!, null, docs[s.docPath!]?.ver ?? 0, force: true);
    } else {
      final order = j['order'] as List?;
      if (order != null) {
        s.membership = [for (final p in order) p as String];
      } else if (removes.isNotEmpty) {
        s.membership = s.membership?.where((p) => !removes.contains(p)).toList();
      }
      // Ушёл из выборки — данные в памяти могли устареть: забываем документ
      // (если он не нужен другим подпискам).
      for (final p in removes) {
        final usedElsewhere = _subs.values.any((o) => o != s && (o.docPath == p || (o.membership?.contains(p) ?? false)));
        if (!usedElsewhere && !_hasPending(p)) _dropDoc(p);
      }
    }
    if (j['initial'] == true || !s.synced) s.synced = true;
    MissingData.clear(s);
    _notifySub(s);
  }

  bool _disposed = false, _stopped = false;

  /// Для проверок: и заново не подключаться.
  void debugStop() {
    _stopped = true;
    dispose();
  }

  /// Для проверок: снова работать после [debugStop].
  void debugResume() => _stopped = _disposed = false;

  void dispose() {
    _disposed = true;
    _closeStream();
    _authSub?.cancel();
    _refreshTimer?.cancel();
    _reconnectTimer?.cancel();
    _retryTimer?.cancel();
  }

  static String autoId() {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final r = Random.secure();
    return String.fromCharCodes(Iterable.generate(20, (_) => chars.codeUnitAt(r.nextInt(chars.length))));
  }
}
