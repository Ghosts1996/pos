import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart' hide Text;
import 'package:http/http.dart' as http;

import '../../build_info.dart';
import '../i18n/tr_text.dart';
import '../theme/kolibri_theme.dart';

/// Приложение гостя не открылось. Гость видит, что делать, а не код ошибки:
/// нет связи — пробуем сами каждые 15 секунд; отказал сервер — говорим, что
/// сбой у нас, и сообщаем о нём на сервер (без номера и имени), чтобы о такой
/// поломке узнавали сразу, а не от гостей.
class GuestStartupError extends StatefulWidget {
  const GuestStartupError({super.key, this.details, this.onRetry, this.report = reportStartupError});

  final String? details;
  final Future<void> Function()? onRetry;
  final Future<void> Function(String details) report;

  /// Похоже на обрыв связи, а не на отказ сервера.
  static bool offline(String? details) => RegExp(
        r'SocketException|TimeoutException|ClientException|HandshakeException|HttpException|unavailable|network|deadline|проверьте интернет',
        caseSensitive: false,
      ).hasMatch(details ?? '');

  /// Объяснение по-русски (не привязано к заведению) показываем как есть.
  static bool readable(String? details) => RegExp(r'^[А-ЯЁ]').hasMatch(details ?? '');

  static Future<void> reportStartupError(String details) async {
    if (kSaasGatewayUrl.isEmpty) return;
    try {
      await http
          .post(Uri.parse('$kSaasGatewayUrl/clientError'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'kind': 'fatal', 'page': 'guest-app $kBuildNumber', 'message': details}))
          .timeout(const Duration(seconds: 10));
    } catch (_) {}
  }

  @override
  State<GuestStartupError> createState() => _GuestStartupErrorState();
}

class _GuestStartupErrorState extends State<GuestStartupError> {
  Timer? _auto;
  bool _busy = false;
  String? _reported;

  bool get _offline => GuestStartupError.offline(widget.details);

  @override
  void initState() {
    super.initState();
    _watch();
  }

  @override
  void didUpdateWidget(GuestStartupError old) {
    super.didUpdateWidget(old);
    _watch();
  }

  void _watch() {
    _auto?.cancel();
    if (_offline) {
      if (widget.onRetry != null) _auto = Timer(const Duration(seconds: 15), _retry);
    } else if (widget.details != null && !GuestStartupError.readable(widget.details) && _reported != widget.details) {
      _reported = widget.details;
      unawaited(widget.report(widget.details!));
    }
  }

  Future<void> _retry() async {
    if (_busy || !mounted) return;
    _auto?.cancel();
    setState(() => _busy = true);
    try {
      await widget.onRetry!();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _auto?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final readable = GuestStartupError.readable(widget.details) && !_offline;
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(_offline ? Icons.wifi_off : Icons.build_circle_outlined, size: 48, color: KolibriColors.textMuted),
              const SizedBox(height: 16),
              Text(
                _offline ? 'Не удалось подключиться' : 'Приложение не открылось',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 8),
              Text(
                readable
                    ? widget.details!
                    : _offline
                        ? 'Проверьте интернет. Попробуем ещё раз сами.'
                        : 'Сбой на нашей стороне, ваши бонусы на месте. Попробуйте ещё раз через минуту.',
                textAlign: TextAlign.center,
                style: TextStyle(color: KolibriColors.textMuted, height: 1.4),
              ),
              if (widget.onRetry != null) ...[
                const SizedBox(height: 24),
                FilledButton(
                  key: const Key('guest-retry'),
                  style: FilledButton.styleFrom(minimumSize: const Size(200, 52)),
                  onPressed: _busy ? null : _retry,
                  child: _busy
                      ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.4))
                      : const Text('Повторить'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
