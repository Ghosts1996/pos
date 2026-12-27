import 'package:flutter/material.dart' hide Text;

import '../../models/client_models.dart';
import '../../services/guest_receipt.dart';
import '../../services/people_directory.dart';
import '../../services/venue_service.dart';
import '../i18n/guest_lang.dart';
import '../i18n/tr_text.dart';
import '../services/guest_consent.dart';
import '../theme/kolibri_theme.dart';
import 'guest_consent_checks.dart';

/// Почта гостя для чеков: в справочник в РФ. Пусто — убрать.
Future<void> saveGuestEmail(String uid, String email) =>
    People.instance.put('guest', uid, email: email.trim().toLowerCase(), confirm: true);

/// «Чек на почту» под счётом стола: адрес, если он уже есть, и нажатие —
/// вписать или поменять, не уходя со стола.
class GuestEmailTile extends StatelessWidget {
  final ClientProfile? profile;
  const GuestEmailTile({super.key, required this.profile});

  @override
  Widget build(BuildContext context) {
    final p = profile;
    if (p == null || p.uid.isEmpty) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([People.instance, VenueService.instance.notifier]),
      builder: (context, _) {
        if (!VenueService.instance.cached.mailReceipts) return const SizedBox.shrink();
        final email = Pd.guestEmail(p.uid);
        return InkWell(
          key: const Key('guest-email'),
          borderRadius: BorderRadius.circular(12),
          onTap: () => GuestEmailSheet.show(context, p),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 52),
            child: Row(children: [
              Icon(Icons.forward_to_inbox_outlined, size: 22, color: KolibriColors.primary),
              const SizedBox(width: 12),
              Expanded(
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Text('Чек на почту', style: TextStyle(fontWeight: FontWeight.w600)),
                  Text(email.isEmpty ? 'Укажите адрес, и чек придёт после оплаты' : email,
                      style: TextStyle(color: KolibriColors.textMuted, fontSize: 13)),
                ]),
              ),
            ]),
          ),
        );
      },
    );
  }
}

class GuestEmailSheet extends StatefulWidget {
  final ClientProfile profile;
  const GuestEmailSheet({super.key, required this.profile});

  static Future<void> show(BuildContext context, ClientProfile p) => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: true,
        backgroundColor: KolibriColors.surface,
        builder: (_) => GuestEmailSheet(profile: p),
      );

  @override
  State<GuestEmailSheet> createState() => _GuestEmailSheetState();
}

class _GuestEmailSheetState extends State<GuestEmailSheet> {
  late final _before = Pd.guestEmail(widget.profile.uid);
  late final _email = TextEditingController(text: _before);
  final _consent = GuestConsent();
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _consent.load(widget.profile.uid, widget.profile);
  }

  @override
  void dispose() {
    _email.dispose();
    _consent.dispose();
    super.dispose();
  }

  Future<void> _save(String email) async {
    if (email.isNotEmpty && !GuestReceipt.emailOk(email)) {
      return setState(() => _error = 'Проверьте адрес почты');
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await _consent.commit(widget.profile.uid);
      await saveGuestEmail(widget.profile.uid, email);
      if (!mounted) return;
      Navigator.pop(context);
      messenger?.showSnackBar(SnackBar(content: Text(email.isEmpty ? 'Чеки больше не присылаем' : 'Чек придёт на почту')));
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = 'Не удалось сохранить: проверьте интернет и попробуйте снова';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
            20, 0, 20, 20 + MediaQuery.viewInsetsOf(context).bottom + MediaQuery.paddingOf(context).bottom),
        child: ListenableBuilder(
          listenable: _consent,
          builder: (context, _) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Text('Чек на почту', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            Text('Чек придёт сюда после оплаты. Не пришёл — спросите официанта.', style: TextStyle(color: KolibriColors.textMuted, height: 1.45)),
            const SizedBox(height: 16),
            TextField(
              key: const Key('guest-email-field'),
              controller: _email,
              autofocus: _before.isEmpty,
              keyboardType: TextInputType.emailAddress,
              autocorrect: false,
              autofillHints: const [AutofillHints.email],
              decoration: InputDecoration(
                labelText: tr(context, 'Почта для чеков'),
                hintText: 'anna@mail.ru',
                errorText: _error == null ? null : tr(context, _error!),
                errorMaxLines: 3,
              ),
            ),
            const SizedBox(height: 14),
            if (!_consent.given) GuestConsentChecks(consent: _consent),
            FilledButton(
              onPressed: _busy || !_consent.ready ? null : () => _save(_email.text.trim()),
              child: Text(_busy ? 'Сохраняем…' : 'Сохранить'),
            ),
            if (_before.isNotEmpty)
              TextButton(onPressed: _busy ? null : () => _save(''), child: const Text('Не присылать чеки')),
          ]),
        ),
      );
}
