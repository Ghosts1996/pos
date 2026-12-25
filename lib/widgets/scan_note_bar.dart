import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/scanner_service.dart' show ScanNote;
import '../theme/app_colors.dart';

/// Ответ на скан: «Кола 0,33 · 12 шт» или что не так. Живёт над списком,
/// исчезает сам; хороший и плохой код отличаются на слух и по вибрации.
mixin ScanNotes<T extends StatefulWidget> on State<T> {
  ScanNote? note;
  Timer? _noteTimer;

  void showNote(ScanNote n) {
    n.ok ? HapticFeedback.mediumImpact() : HapticFeedback.heavyImpact();
    SystemSound.play(n.ok ? SystemSoundType.click : SystemSoundType.alert);
    _noteTimer?.cancel();
    _noteTimer = Timer(Duration(seconds: n.ok ? 3 : 7), () {
      if (mounted) setState(() => note = null);
    });
    setState(() => note = n);
  }

  @override
  void dispose() {
    _noteTimer?.cancel();
    super.dispose();
  }
}

class ScanNoteBar extends StatelessWidget {
  final ScanNote? note;
  const ScanNoteBar(this.note, {super.key});

  @override
  Widget build(BuildContext context) {
    final n = note;
    if (n == null) return const AnimatedSize(duration: Duration(milliseconds: 180), child: SizedBox(width: double.infinity));
    final color = n.ok ? AppColors.success : AppColors.warning;
    return AnimatedSize(
      duration: const Duration(milliseconds: 180),
      alignment: Alignment.topCenter,
      child: Container(
        key: const Key('scan-note'),
        width: double.infinity,
        margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
        padding: const EdgeInsets.fromLTRB(14, 11, 14, 11),
        decoration: BoxDecoration(color: AppColors.wash(color, .13), borderRadius: BorderRadius.circular(18)),
        child: Row(children: [
          Icon(n.ok ? Icons.check_circle_rounded : Icons.error_rounded, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(
            child: Text(n.text, style: TextStyle(fontSize: 14, height: 1.3, fontWeight: FontWeight.w600, color: AppColors.textPrimary)),
          ),
        ]),
      ),
    );
  }
}
