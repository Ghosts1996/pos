import 'package:flutter/material.dart';

import '../models/client_models.dart';
import '../services/guest_link_service.dart';
import '../theme/app_colors.dart';
import '../utils/human_error.dart';
import '../utils/money.dart';
import '../utils/typed_code.dart';

/// Привязать приложение гостя к его карточке по «ID устройства»: сначала
/// показываем, что за приложение нашлось, и только потом переносим — ошибка в
/// одной букве не должна слить двух разных гостей. true — привязали.
Future<bool> showLinkApp(BuildContext context, ClientProfile guest, {GuestLinkService? service}) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _LinkAppDialog(guest: guest, service: service ?? GuestLinkService()),
    ) ??
    false;

class _LinkAppDialog extends StatefulWidget {
  final ClientProfile guest;
  final GuestLinkService service;
  const _LinkAppDialog({required this.guest, required this.service});

  @override
  State<_LinkAppDialog> createState() => _LinkAppDialogState();
}

class _LinkAppDialogState extends State<_LinkAppDialog> {
  final _id = TextEditingController();
  ClientProfile? _app;
  bool _busy = false;
  String? _error;

  @override
  void dispose() {
    _id.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() job) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await job();
    } catch (e) {
      _error = humanError(e);
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _find() => _run(() async {
        final id = GuestLinkService.normalizeDeviceId(_id.text);
        if (id.length < 6) {
          _error = 'В ID устройства 6 знаков';
          return;
        }
        final app = await widget.service.findApp(_id.text);
        if (app == null) {
          _error = 'Приложение с ID $id не найдено. Попросите гостя закрыть приложение, открыть снова и зайти в «Профиль»';
        } else if (app.uid == widget.guest.uid) {
          _error = 'Это приложение уже привязано к этому гостю';
        } else {
          _app = app;
        }
      });

  Future<void> _link() => _run(() async {
        await widget.service.linkApp(guest: widget.guest, app: _app!);
        if (mounted) Navigator.pop(context, true);
      });

  @override
  Widget build(BuildContext context) {
    final g = widget.guest, app = _app;
    final name = g.name.isEmpty ? 'Гость' : g.name;
    return AlertDialog(
      scrollable: true,
      title: Text(app == null ? 'Привязать приложение' : 'Это приложение гостя?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (app == null) ...[
            Text('$name открывает приложение, заходит в «Профиль» и показывает «ID устройства» внизу экрана.'),
            const SizedBox(height: 16),
            TextField(
              controller: _id,
              autofocus: true,
              enabled: !_busy,
              autocorrect: false,
              enableSuggestions: false,
              textCapitalization: TextCapitalization.characters,
              textInputAction: TextInputAction.search,
              onChanged: (_) => _error == null ? null : setState(() => _error = null),
              onSubmitted: (_) => _find(),
              decoration: const InputDecoration(labelText: 'ID устройства', hintText: 'Например, K7QM4X'),
            ),
          ] else ...[
            Text(typedCode(_id.text).length <= 10 ? 'ID ${GuestLinkService.normalizeDeviceId(_id.text)}' : 'Найдено приложение',
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(_about(app), style: TextStyle(color: AppColors.textMuted)),
            const SizedBox(height: 16),
            Text('В него перейдёт всё из карточки «$name»: ${_carries(g)}.'),
            if (_foreign(app)) ...[
              const SizedBox(height: 12),
              Text(
                'В приложении записан другой номер: ${app.phone}. Если это другой человек — нажмите «Назад». '
                'Если гость сменил номер — привязывайте, останется новый.',
                style: TextStyle(color: AppColors.danger),
              ),
            ],
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: TextStyle(color: AppColors.danger)),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: _busy
              ? null
              : app == null
                  ? () => Navigator.pop(context, false)
                  : () => setState(() {
                        _app = null;
                        _error = null;
                      }),
          child: Text(app == null ? 'Отмена' : 'Назад'),
        ),
        FilledButton(
          onPressed: _busy ? null : (app == null ? _find : _link),
          child: _busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(app == null ? 'Найти' : 'Привязать'),
        ),
      ],
    );
  }

  bool _foreign(ClientProfile app) =>
      app.phone.isNotEmpty && widget.guest.phone.isNotEmpty && app.phone != widget.guest.phone;

  static String _about(ClientProfile a) => [
        a.name.isEmpty ? 'Имя не указано' : a.name,
        if (a.phone.isNotEmpty) a.phone,
        a.visits == 0 ? 'новый профиль, визитов ещё не было' : 'визитов ${a.visits}, бонусов ${rub(a.bonusBalance)}',
      ].join(', ');

  static String _carries(ClientProfile g) => [
        'бонусы ${rub(g.bonusBalance)}',
        'визиты (${g.visits})',
        if (g.depositBalance > 0.004) 'депозит ${rub(g.depositBalance)}',
        if (g.debtBalance > 0.004) 'долг ${rub(g.debtBalance)}',
        'история и брони',
      ].join(', ');
}
