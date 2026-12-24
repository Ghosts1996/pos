/// Чем гость может заплатить наличными: круглые суммы не меньше [due] —
/// до сотни, пятисот, тысячи и пяти тысяч (1450 → 1500, 2000, 5000).
List<double> cashNotes(double due) {
  if (due <= 0.004) return const [];
  final kop = (due * 100).round();
  final out = <double>{};
  for (final step in const [100, 500, 1000, 2000, 5000]) {
    final n = (kop + step * 100 - 1) ~/ (step * 100) * step;
    if (n * 100 > kop) out.add(n.toDouble());
  }
  return (out.toList()..sort()).take(4).toList();
}
