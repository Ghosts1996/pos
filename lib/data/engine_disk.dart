import 'cache_store.dart' show CacheEntry;

/// Память кассы на устройстве: копия документов и очередь записей, которые
/// ещё не дошли до сервера.
///
/// Android и Windows — файлы в папке приложения ([CacheStore]), веб-касса
/// (айфон) — база данных браузера (web_disk.dart).
abstract class EngineDisk {
  /// Всё, что запомнили.
  Future<List<CacheEntry>> load();

  /// Дописать строки журнала (CacheStore.line). Вернулись — сохранено.
  Future<void> append(Iterable<String> lines);

  /// Привести в порядок, если пора.
  Future<void> mergeIfDue();

  Future<String?> readText(String name);

  /// Записать целиком: либо новое содержимое, либо прежнее, но не обрывок.
  Future<void> writeText(String name, String content);

  /// Отложить испорченный файл рядом — поддержка восстановит.
  Future<void> setAside(String name, String to);
}
