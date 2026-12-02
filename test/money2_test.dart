import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/money.dart';

TripBundle bundle({int child = 50}) {
  final t = Trip(id: 't', name: 'T', type: TripType.car, start: DateTime(2026, 1, 1), end: DateTime(2026, 1, 5), childPercent: child, created: DateTime(2026));
  return TripBundle(t, [
    Wallet(id: 'w1', tripId: 't', name: 'Семья'),
    Wallet(id: 'w2', tripId: 't', name: 'Борис'),
  ], [
    Member(id: 'a', tripId: 't', name: 'Аня', isChild: false, walletId: 'w1'),
    Member(id: 'k', tripId: 't', name: 'Ким', isChild: true, walletId: 'w1'),
    Member(id: 'b', tripId: 't', name: 'Борис', isChild: false, walletId: 'w2'),
  ]);
}

Expense ex(SplitMode mode, Map<String, int> parts, int total) => Expense(
    id: 'e', tripId: 't', title: 'x', category: 'Еда', amountCents: total, currency: 'EUR', rate: 1, tripCents: total, payerId: 'b', mode: mode, created: DateTime(2026), parts: parts);

void main() {
  test('parseCents: тысячи и десятичные в любом написании', () {
    expect(parseCents('1.234,50'), 123450);
    expect(parseCents('1,234.50'), 123450);
    expect(parseCents('1 234'), 123400);
    expect(parseCents('86,4'), 8640);
    expect(parseCents('1.234.567'), 123456700);
    expect(parseCents('abc'), isNull);
  });

  test('выбывание: по правилам ребёнок весит половину', () {
    final b = bundle();
    // 3000: семья (взрослый 1 + ребёнок 0,5) и Борис (1) → 1800 / 1200
    final e = ex(SplitMode.rules, {'w1': 1800, 'w2': 1200}, 3000);
    final p = recalcWithout(b, e, b.member('k')!)!;
    expect(p.values.fold<int>(0, (a, v) => a + v), 3000);
    expect(p['w1']! < 1800, isTrue); // семья платит меньше
  });

  test('выбывание: «поровну» считает ребёнка за полного', () {
    final b = bundle();
    final e = ex(SplitMode.equal, {'w1': 2000, 'w2': 1000}, 3000);
    final p = recalcWithout(b, e, b.member('k')!)!;
    // в семье из двух остаётся один: доля кошелька — половина
    expect(p['w1']! < p['w2']! * 2, isTrue);
    expect(p.values.fold<int>(0, (a, v) => a + v), 3000);
  });

  test('выбывание: вручную без других людей в кошельке — доля пропадает; с другими — null', () {
    final b = bundle();
    final e = ex(SplitMode.manual, {'w1': 1000, 'w2': 2000}, 3000);
    expect(recalcWithout(b, e, b.member('k')!), isNull);
    final solo = recalcWithout(b, e, b.member('b')!)!;
    expect(solo.containsKey('w2'), isFalse);
    expect(solo['w1'], 3000);
  });

  test('повторное выбывание не режет долю дважды', () {
    final b = bundle();
    final e = ex(SplitMode.equal, {'w1': 2000, 'w2': 1000}, 3000);
    // Ким уже выбыл: при выбывании Ани в кошельке никого не остаётся → доля семьи исчезает
    final p = recalcWithout(b, e, b.member('a')!, alreadyLeft: {'k'})!;
    expect(p.containsKey('w1'), isFalse);
    expect(p['w2'], 3000);
  });

  test('балансы сходятся в ноль', () {
    final b = bundle();
    final bal = balances(b, [ex(SplitMode.rules, {'w1': 1800, 'w2': 1200}, 3000)], []);
    expect(bal.values.fold<int>(0, (a, v) => a + v), 0);
    expect(bal['w2'], 1800);
    expect(bal['w1'], -1800);
  });
}
