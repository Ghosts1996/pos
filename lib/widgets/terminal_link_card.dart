import 'package:flutter/material.dart';

import '../services/payment_terminal_service.dart';
import '../theme/app_colors.dart';

/// «Связан ли терминал с кассой» — первым в настройках терминала: раньше это
/// было нигде не написано, и люди искали, как его подключить.
class TerminalLinkCard extends StatelessWidget {
  const TerminalLinkCard({super.key, required this.ok, required this.title, required this.text, this.action, this.onAction, this.busy = false});

  /// true — связан и отвечает, false — связан, но не отвечает, null — не связан.
  final bool? ok;
  final String title, text;
  final String? action;
  final VoidCallback? onAction;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    final color = ok == null ? AppColors.textMuted : ok! ? AppColors.success : AppColors.danger;
    return Container(
      key: const Key('terminal-link'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: AppColors.wash(color, 0.12), borderRadius: BorderRadius.circular(20)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(ok == null ? Icons.link_off_rounded : ok! ? Icons.check_circle_rounded : Icons.error_rounded, color: color, size: 26),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, height: 1.25)),
              const SizedBox(height: 3),
              Text(text, style: TextStyle(fontSize: 14, height: 1.4, color: AppColors.textMuted)),
            ]),
          ),
        ]),
        if (action != null) ...[
          const SizedBox(height: 12),
          FilledButton(
            key: const Key('terminal-link-action'),
            onPressed: busy ? null : onAction,
            child: busy ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.4)) : Text(action!),
          ),
        ],
      ]),
    );
  }
}

/// Одна строка на экране оплаты: отвечает ли терминал сейчас.
class TerminalLinkLine extends StatefulWidget {
  const TerminalLinkLine({super.key});

  @override
  State<TerminalLinkLine> createState() => _TerminalLinkLineState();
}

class _TerminalLinkLineState extends State<TerminalLinkLine> {
  bool? _ok;

  @override
  void initState() {
    super.initState();
    _check();
  }

  Future<void> _check() async {
    final t = paymentTerminalService;
    if (t is! NetworkTerminalService) return;
    final ok = await t.reach();
    if (mounted) setState(() => _ok = ok);
  }

  @override
  Widget build(BuildContext context) {
    final ok = _ok;
    if (ok == null) return const SizedBox.shrink();
    final color = ok ? AppColors.success : AppColors.danger;
    return InkWell(
      key: const Key('terminal-link-line'),
      onTap: ok
          ? null
          : () {
              setState(() => _ok = null);
              _check();
            },
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: ok ? 0 : 44),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(children: [
            Icon(ok ? Icons.check_circle_rounded : Icons.error_rounded, size: 17, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                ok ? 'Терминал на связи' : 'Терминал не отвечает: включите его и проверьте сеть. Нажмите, чтобы проверить ещё раз',
                style: TextStyle(fontSize: 13.5, height: 1.35, color: color),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
