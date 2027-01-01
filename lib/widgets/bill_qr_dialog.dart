import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../models/session_model.dart';
import '../services/bill_link.dart';
import '../services/firestore_service.dart';
import '../theme/app_colors.dart';
import '../utils/money.dart';
import '../utils/share_text.dart';

/// «Счёт по QR»: официант показывает код, гости платят каждый за себя, а тут
/// видно, сколько уже внесли.
Future<void> showBillQr(BuildContext context, SessionModel session) =>
    showDialog<void>(context: context, builder: (_) => _BillQrDialog(session: session));

class _BillQrDialog extends StatefulWidget {
  const _BillQrDialog({required this.session});
  final SessionModel session;

  @override
  State<_BillQrDialog> createState() => _BillQrDialogState();
}

class _BillQrDialogState extends State<_BillQrDialog> {
  late Future<BillLink> _link = BillLink.of(widget.session.id);
  late final _live = FirestoreService().sessionStream(widget.session.id);

  @override
  Widget build(BuildContext context) => AlertDialog(
        scrollable: true,
        title: const Text('Счёт по QR'),
        content: FutureBuilder<BillLink>(
          future: _link,
          builder: (context, snap) {
            final l = snap.data;
            if (l == null) return const SizedBox(height: 280, child: Center(child: CircularProgressIndicator()));
            if (l.url == null) return Text('${l.reason}. Примите оплату на кассе.');
            return Column(mainAxisSize: MainAxisSize.min, children: [
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
                child: SizedBox.square(
                  dimension: 232,
                  child: QrImageView(key: const Key('bill-qr'), data: l.url!, backgroundColor: Colors.white, padding: EdgeInsets.zero),
                ),
              ),
              const SizedBox(height: 14),
              _paid(),
              const SizedBox(height: 8),
              Text('Гость наводит камеру телефона, видит счёт и платит весь или свою часть. Чаевые выберет там же.',
                  textAlign: TextAlign.center, style: TextStyle(fontSize: 14, height: 1.4, color: AppColors.textMuted)),
            ]);
          },
        ),
        actions: [
          FutureBuilder<BillLink>(
            future: _link,
            builder: (context, snap) {
              final l = snap.data;
              if (l == null) return const SizedBox.shrink();
              if (l.url == null) return TextButton(onPressed: () => setState(() => _link = BillLink.of(widget.session.id)), child: const Text('Ещё раз'));
              return TextButton(
                onPressed: () async {
                  final shared = await shareText('Счёт', l.url!);
                  if (!shared && context.mounted) {
                    ScaffoldMessenger.maybeOf(context)?.showSnackBar(const SnackBar(content: Text('Ссылка на счёт скопирована')));
                  }
                },
                child: const Text('Отправить ссылку'),
              );
            },
          ),
          FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Готово')),
        ],
      );

  Widget _paid() => StreamBuilder<SessionModel?>(
        stream: _live,
        builder: (context, snap) {
          final s = snap.data ?? widget.session;
          final paid = s.guestPaidTotal, total = s.totalWithDiscount;
          final full = paid > 0.004 && paid + 0.004 >= total;
          return Column(children: [
            Text(rub(total), style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w800)),
            if (paid > 0.004)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(full ? 'Оплачено полностью, можно закрывать' : 'Уже внесли ${rub(paid)}',
                    key: const Key('bill-paid'),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppColors.success)),
              ),
          ]);
        },
      );
}
