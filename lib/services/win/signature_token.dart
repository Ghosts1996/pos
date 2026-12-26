import 'dart:convert';
import 'dart:io';

/// Электронная подпись на компьютере с кассой (Windows): вставлен ли носитель
/// (Рутокен, JaCarta) и до какого числа действует сертификат. Только читает —
/// ничего не подписывает и никуда не отправляет.
class SignatureToken {
  /// Названия вставленных носителей.
  final List<String> readers;

  /// Сертификаты с ключом: владелец и срок.
  final List<({String owner, DateTime until})> certs;
  const SignatureToken({this.readers = const [], this.certs = const []});

  static const _script = r'''
$ErrorActionPreference='SilentlyContinue'
[Console]::OutputEncoding=[Text.Encoding]::UTF8
$r=@(Get-PnpDevice -PresentOnly -Class SmartCardReader,SmartCard | ForEach-Object { $_.FriendlyName })
$c=@(Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.HasPrivateKey } | ForEach-Object { @{ s=$_.Subject; u=$_.NotAfter.ToString('yyyy-MM-dd') } })
@{ r=$r; c=$c } | ConvertTo-Json -Depth 4 -Compress
''';

  /// Тесты подменяют запуск PowerShell.
  static Future<String> Function(String script) run = (s) async {
    // Команда — в UTF-16 base64: кавычки и переносы доходят как есть.
    final bytes = <int>[for (final u in s.codeUnits) ...[u & 0xff, u >> 8]];
    final p = await Process.run(
      'powershell',
      ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', base64Encode(bytes)],
      stdoutEncoding: utf8,
    ).timeout(const Duration(seconds: 25));
    return '${p.stdout}';
  };

  static Future<SignatureToken> read() async => parse(await run(_script));

  static SignatureToken parse(String out) {
    final from = out.indexOf('{');
    if (from < 0) return const SignatureToken();
    final j = jsonDecode(out.substring(from).trim()) as Map;
    // PowerShell список из одного элемента отдаёт самим элементом.
    List<Object?> list(Object? v) => v is List ? v : [if (v != null) v];
    return SignatureToken(
      readers: {
        for (final x in list(j['r']))
          if (RegExp('rutoken|рутокен|jacarta|aladdin|esmart', caseSensitive: false).hasMatch('$x')) '$x'
      }.toList(),
      certs: [
        for (final x in list(j['c']))
          if (x is Map && DateTime.tryParse('${x['u']}') != null)
            (owner: _owner('${x['s']}'), until: DateTime.parse('${x['u']}')),
      ],
    );
  }

  /// «CN=ООО "Ромашка", O=…» → «ООО "Ромашка"».
  static String _owner(String subject) {
    final m = RegExp(r'CN=("(?:[^"]|"")*"|[^,]+)').firstMatch(subject)?[1] ?? '';
    return m.startsWith('"') ? m.substring(1, m.length - 1).replaceAll('""', '"') : m.trim();
  }

  /// Итог словами.
  (bool ok, String text) describe([DateTime? at]) {
    final now = at ?? DateTime.now();
    String d(DateTime t) => '${'${t.day}'.padLeft(2, '0')}.${'${t.month}'.padLeft(2, '0')}.${t.year}';
    final live = certs.where((c) => c.until.isAfter(now)).toList()..sort((a, b) => b.until.compareTo(a.until));
    if (readers.isEmpty) return (false, 'Рутокен не виден. Проверьте:');
    if (live.isEmpty) {
      final old = [...certs]..sort((a, b) => b.until.compareTo(a.until));
      return old.isEmpty
          ? (true, 'Рутокен вставлен. Сертификат в Windows не установлен: для ЕГАИС это не нужно, а для входа в '
              '«Честный знак» откройте «Панель управления Рутокен» → «Сертификаты» и установите его.')
          : (false, 'Рутокен вставлен, но подпись закончилась ${d(old.first.until)}. Получите новую в налоговой.');
    }
    final c = live.first, days = c.until.difference(now).inDays;
    return (
      true,
      'Рутокен вставлен. Подпись: ${c.owner.isEmpty ? 'без имени' : c.owner}, действует до ${d(c.until)}'
          '${days <= 30 ? ' — осталось $days дн., закажите новую в налоговой' : ''}.'
    );
  }
}
