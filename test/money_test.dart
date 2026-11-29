import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/money.dart';

void main() {
  test('деление по весам сходится до цента', () {
    final parts = splitByWeights(1000, {'a': 1, 'b': 1, 'c': 1});
    expect(parts.values.fold<int>(0, (x, y) => x + y), 1000);
    expect(parts.values.toSet().difference({333, 334}), isEmpty);
  });

  test('ребёнок за полцены', () {
    final parts = splitByWeights(3000, {'adult': 1, 'child': 0.5});
    expect(parts['adult'], 2000);
    expect(parts['child'], 1000);
  });

  test('минимум переводов закрывает все долги', () {
    final bal = {'a': 3000, 'b': -1000, 'c': -2000};
    final plan = settle(bal);
    final after = Map.of(bal);
    for (final s in plan) {
      after[s.fromWallet] = after[s.fromWallet]! + s.cents;
      after[s.toWallet] = after[s.toWallet]! - s.cents;
    }
    expect(after.values.every((v) => v == 0), isTrue);
    expect(plan.length, 2);
  });

  test('суммы и ввод', () {
    expect(money(123456, 'EUR').replaceAll(RegExp('[\u00a0\u202f]'), ' '), '€1 234,56'); // пробел — неразрывный
    expect(money(-50, 'USD'), '−\$0,50');
    expect(parseCents('86,40'), 8640);
    expect(parseCents('abc'), isNull);
  });
}
