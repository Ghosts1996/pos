import 'dart:math' as math;

/// С какой части живых денег начислять кешбэк.
///
/// Скидка и бонусы гасят только то, что можно удешевлять, а позиции 18+,
/// доставка и обслуживание оплачены деньгами целиком — с них кешбэка нет
/// (PromoPolicy). Поэтому доля считается после скидки и списанных бонусов, а
/// не по ценам меню: иначе счёт «еда 1000 + кальян 1000», где еду закрыли
/// бонусами, принёс бы кешбэк за кальян.
///
/// [paid] — деньги, [bill] — счёт со скидкой, [total] — счёт по ценам
/// позиций, [promoBase] — его часть, которую можно удешевлять, [bonusSpent] —
/// сколько оплатили бонусами.
double cashbackBase({required double paid, required double bill, required double total, required double promoBase, double bonusSpent = 0}) {
  if (!(paid > 0)) return 0;
  if (!(total > 0)) return paid;
  final sum = bill > 0 ? bill : total;
  final money = sum - bonusSpent;
  if (!(money > 0)) return 0;
  final promo = promoBase - math.max(0.0, total - sum) - bonusSpent;
  return paid * (promo / money).clamp(0.0, 1.0);
}
