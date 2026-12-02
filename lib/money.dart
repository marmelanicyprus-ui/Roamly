import 'data.dart';
import 'i18n.dart' show lang;

/// Валюты для трат и сборов: сначала частые, дальше — по регионам (курсы ЕЦБ и open.er-api знают их все).
const currencies = [
  'EUR', 'USD', 'GBP', 'CHF', 'RUB', 'TRY', //
  'GEL', 'AMD', 'AZN', 'KZT', 'UZS', 'KGS', 'BYN', 'UAH', 'MDL',
  'PLN', 'CZK', 'HUF', 'RON', 'BGN', 'RSD', 'BAM', 'MKD', 'ALL',
  'SEK', 'NOK', 'DKK', 'ISK',
  'AED', 'ILS', 'EGP', 'MAD', 'TND', 'JOD', 'QAR', 'SAR', 'OMR',
  'THB', 'VND', 'IDR', 'MYR', 'SGD', 'PHP', 'KHR', 'LAK', 'LKR', 'MVR', 'NPR', 'INR',
  'JPY', 'CNY', 'HKD', 'KRW', 'TWD', 'MNT',
  'CAD', 'AUD', 'NZD', 'MXN', 'BRL', 'ARS', 'CLP', 'COP', 'PEN', 'CUP', 'DOP',
  'ZAR', 'KES', 'TZS',
];

String money(int cents, String currency) {
  final neg = cents < 0;
  final abs = cents.abs();
  final whole = (abs ~/ 100).toString();
  final buf = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) buf.write(' ');
    buf.write(whole[i]);
  }
  final frac = (abs % 100).toString().padLeft(2, '0');
  final sym = switch (currency) {
    'EUR' => '€',
    'USD' => '\$',
    'GBP' => '£',
    'RUB' => '₽',
    'TRY' => '₺',
    'GEL' => '₾',
    'THB' => '฿',
    'ILS' => '₪',
    'JPY' => '¥',
    'INR' => '₹',
    'KRW' => '₩',
    'UAH' => '₴',
    'KZT' => '₸',
    'AMD' => '֏',
    'VND' => '₫',
    _ => '$currency ',
  };
  // в английском — точка, в остальных языках — запятая
  return '${neg ? '−' : ''}$sym$buf${lang == 'en' ? '.' : ','}$frac';
}

/// "86,40" / "86.4" / "1.234,50" / "1,234.50" / "1 234" -> центы.
int? parseCents(String s) {
  var t = s.replaceAll(RegExp(r"[\s\u00A0\u202F'’]"), '');
  final lastDot = t.lastIndexOf('.'), lastComma = t.lastIndexOf(',');
  if (lastDot >= 0 && lastComma >= 0) {
    // оба знака: последний — десятичный, остальные — разделители тысяч
    final dec = lastDot > lastComma ? '.' : ',';
    final thou = dec == '.' ? ',' : '.';
    t = t.replaceAll(thou, '').replaceAll(dec, '.');
  } else if (lastComma >= 0 || lastDot >= 0) {
    final sep = lastComma >= 0 ? ',' : '.';
    final n = sep.allMatches(t).length;
    final tail = t.length - t.lastIndexOf(sep) - 1;
    // «1.234.567» — несколько знаков с тройками цифр: это тысячи
    t = n > 1 && tail == 3 ? t.replaceAll(sep, '') : t.replaceAll(sep, '.');
  }
  final v = double.tryParse(t);
  if (v == null || v < 0) return null;
  return (v * 100).round();
}

/// Вес участника при делении по правилам поездки.
double weightOf(Member m, int childPercent) => m.isChild ? childPercent / 100.0 : 1.0;

/// Делит сумму между кошельками пропорционально весам; копейки-остаток уходят
/// кошелькам с наибольшими дробными частями, чтобы сумма сходилась точно.
Map<String, int> splitByWeights(int total, Map<String, double> weights) {
  final sum = weights.values.fold<double>(0, (a, b) => a + b);
  if (sum <= 0) return {};
  final raw = {for (final e in weights.entries) e.key: total * e.value / sum};
  final out = {for (final e in raw.entries) e.key: e.value.floor()};
  var rest = total - out.values.fold<int>(0, (a, b) => a + b);
  final order = raw.keys.toList()..sort((a, b) => (raw[b]! - raw[b]!.floor()).compareTo(raw[a]! - raw[a]!.floor()));
  for (var i = 0; rest > 0 && order.isNotEmpty; i++, rest--) {
    final k = order[i % order.length];
    out[k] = out[k]! + 1;
  }
  return out;
}

/// Баланс кошелька: + ему должны, − он должен.
Map<String, int> balances(TripBundle b, List<Expense> expenses, List<Transfer> transfers) {
  final bal = {for (final w in b.wallets) w.id: 0};
  for (final e in expenses) {
    final payer = b.member(e.payerId);
    if (payer != null) bal[payer.walletId] = (bal[payer.walletId] ?? 0) + e.tripCents;
    for (final part in e.parts.entries) {
      bal[part.key] = (bal[part.key] ?? 0) - part.value;
    }
  }
  for (final t in transfers) {
    bal[t.fromWallet] = (bal[t.fromWallet] ?? 0) + t.cents;
    bal[t.toWallet] = (bal[t.toWallet] ?? 0) - t.cents;
  }
  return bal;
}

class Settlement {
  final String fromWallet;
  final String toWallet;
  final int cents;
  Settlement(this.fromWallet, this.toWallet, this.cents);
}

/// Минимум переводов: жадно сводим самого большого должника с самым большим кредитором.
List<Settlement> settle(Map<String, int> bal) {
  final debtors = bal.entries.where((e) => e.value < 0).map((e) => [e.key, -e.value]).toList();
  final creditors = bal.entries.where((e) => e.value > 0).map((e) => [e.key, e.value]).toList();
  final out = <Settlement>[];
  while (debtors.isNotEmpty && creditors.isNotEmpty) {
    debtors.sort((a, b) => (b[1] as int).compareTo(a[1] as int));
    creditors.sort((a, b) => (b[1] as int).compareTo(a[1] as int));
    final d = debtors.first;
    final c = creditors.first;
    final amt = (d[1] as int) < (c[1] as int) ? d[1] as int : c[1] as int;
    if (amt > 0) out.add(Settlement(d[0] as String, c[0] as String, amt));
    d[1] = (d[1] as int) - amt;
    c[1] = (c[1] as int) - amt;
    if (d[1] == 0) debtors.removeAt(0);
    if (c[1] == 0) creditors.removeAt(0);
  }
  return out;
}

/// Доли траты без выбывшего, по тому, как трату делили ([Expense.mode]):
/// «по правилам» — доля кошелька уменьшается на вес человека (дети — по проценту поездки),
/// «поровну» — на одну долю из числа людей кошелька, «вручную» — только если в кошельке больше
/// никого не остаётся (иначе null: правит гид в самой трате). [alreadyLeft] — выбывшие раньше:
/// их в кошельке уже не считаем, чтобы не резать долю повторно.
Map<String, int>? recalcWithout(TripBundle b, Expense e, Member m, {Set<String> alreadyLeft = const {}}) {
  final wallet = b.membersOf(m.walletId).where((x) => !alreadyLeft.contains(x.id) || x.id == m.id).toList();
  final cp = b.trip.childPercent;
  double w(Member x) => e.mode == SplitMode.equal ? 1.0 : weightOf(x, cp);
  final double keep;
  if (e.mode == SplitMode.manual) {
    if (wallet.any((x) => x.id != m.id)) return null;
    keep = 0;
  } else {
    final total = wallet.fold<double>(0, (a, x) => a + w(x));
    if (total <= 0) return null;
    keep = 1 - w(m) / total;
  }
  final weights = {
    for (final p in e.parts.entries)
      if (p.key == m.walletId) p.key: p.value * keep else p.key: p.value.toDouble(),
  }..removeWhere((k, v) => v <= 0);
  if (weights.isEmpty) return null;
  return splitByWeights(e.tripCents, weights);
}
