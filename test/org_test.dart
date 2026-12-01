// 1.1: роли, общие объекты, запись с листом ожидания, выбывание, импорт маршрута, билеты по именам, треки.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/money.dart';
import 'package:roamly/org/funds_ui.dart' show recalcWithout;
import 'package:roamly/org/org.dart';
import 'package:roamly/org/plan_import.dart';
import 'package:roamly/org/tickets_ui.dart' show matchScore, nameVariants, translit;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
Future<Repo> phone() => Repo.open(path: '${tmp.path}/o${n++}.db');

Trip trip(String id) {
  final d = DateTime(2027, 1, 8);
  return Trip(id: id, name: 'Патагония', type: TripType.hike, start: d, end: d.add(const Duration(days: 10)), created: d);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_org');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('роли: гид назначает помощника; участник сам себя не повысит; порядок записей не важен', () async {
    final g = await phone(), u = await phone();
    final id = newId();
    final w1 = Wallet(id: newId(), tripId: id, name: 'Гид'), w2 = Wallet(id: newId(), tripId: id, name: 'Петя');
    final guide = Member(id: newId(), tripId: id, name: 'Гид', isChild: false, walletId: w1.id, isMe: true, device: g.deviceId);
    final petya = Member(id: newId(), tripId: id, name: 'Петя', isChild: false, walletId: w2.id, device: u.deviceId);
    await g.createTrip(trip(id), [w1, w2], [guide, petya]);
    await u.joinTrip(trip(id), [w1, w2], [Member(id: guide.id, tripId: id, name: 'Гид', isChild: false, walletId: w1.id, device: g.deviceId), petya..isMe = true], 'Петя', announce: false);
    await u.ingest(await g.missingFor(id, {}));
    // Петя пытается стать гидом — не принимается
    await u.setRole(id, petya.id, 'guide');
    expect((await u.roles(id)).isGuide(guide.id), true);
    expect((await u.roles(id)).privileged(petya.id), false);
    // гид делает Петю помощником — у обоих одинаково, в любом порядке
    await g.setRole(id, petya.id, 'assistant');
    final evs = await g.missingFor(id, {});
    await u.ingest(evs.reversed.toList());
    await g.ingest(await u.missingFor(id, {}));
    for (final r in [await g.roles(id), await u.roles(id)]) {
      expect(r.isGuide(guide.id), true);
      expect(r.isAssistant(petya.id), true);
    }
  });

  test('общий объект: последняя версия побеждает при любом порядке; удаление', () async {
    final a = await phone(), b = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [me]);
    await b.joinTrip(trip(id), [w], [Member(id: me.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб', announce: false);
    await a.putObj(id, kMemo, 'm1', {'title': 'Одежда', 'text': '1'});
    await a.putObj(id, kMemo, 'm1', {'title': 'Одежда', 'text': '2'});
    await a.putObj(id, kMemo, 'm2', {'title': 'Удалю'});
    await a.delObj(id, kMemo, 'm2');
    await b.ingest((await a.missingFor(id, {})).reversed.toList());
    final l = await b.objs(id, kMemo);
    expect(l.length, 1);
    expect(l.first.data['text'], '2');
  });

  test('запись: места по порядку записи, лист ожидания, вариант с лимитом', () {
    final su = Signup(planId: 'k', cap: 2, opts: [SignOpt(id: 'a', name: 'одноместный', cap: 1), SignOpt(id: 'b', name: 'двухместный')]);
    final s = [
      Sign(planId: 'k', memberId: '1', opt: 'a', joined: 10),
      Sign(planId: 'k', memberId: '2', opt: 'a', joined: 20), // вариант «a» уже занят
      Sign(planId: 'k', memberId: '3', opt: 'b', joined: 30),
      Sign(planId: 'k', memberId: '4', opt: 'b', joined: 40), // общих мест нет
      Sign(planId: 'k', memberId: '5', status: 'out', joined: 5),
    ];
    final (ins, wait) = splitSigns(su, s);
    expect(ins.map((x) => x.memberId), ['1', '3']);
    expect(wait.map((x) => x.memberId), ['2', '4']);
    // первый отписался — освободилось место
    s.first.status = 'out';
    final (ins2, _) = splitSigns(su, s);
    expect(ins2.map((x) => x.memberId), ['2', '3']);
  });

  test('выбывание: доля кошелька уменьшается на вес человека, сумма сходится', () {
    final id = 't';
    final w1 = Wallet(id: 'w1', tripId: id, name: 'Семья'), w2 = Wallet(id: 'w2', tripId: id, name: 'Петя');
    final mom = Member(id: 'mom', tripId: id, name: 'Мама', isChild: false, walletId: 'w1');
    final kid = Member(id: 'kid', tripId: id, name: 'Сын', isChild: true, walletId: 'w1');
    final petya = Member(id: 'p', tripId: id, name: 'Петя', isChild: false, walletId: 'w2');
    final t = trip(id)..childPercent = 50;
    final b = TripBundle(t, [w1, w2], [mom, kid, petya]);
    final e = Expense(
      id: 'e', tripId: id, title: 'Ужин', category: 'Еда', amountCents: 2500, currency: 'EUR', rate: 1, tripCents: 2500,
      payerId: 'p', mode: SplitMode.rules, created: DateTime(2027, 1, 10), parts: splitByWeights(2500, {'w1': 1.5, 'w2': 1}),
    );
    final parts = recalcWithout(b, e, mom)!;
    expect(parts.values.fold<int>(0, (a, v) => a + v), 2500);
    // остался только ребёнок (вес 0,5) против Пети (1): 1/3 и 2/3
    expect(parts['w1'], 833);
    expect(parts['w2'], 1667);
  });

  test('импорт маршрута: даты, «День N», время, описание', () {
    final days = parseRoute('''
Программа тура
8.01 — Пунта-Аренас
09:00 Встреча в аэропорту
14.30 - Обед
Ночёвка в отеле Diego
9 января Пуэрто-Наталес
10:00 Автобус
День 4: Торрес-дель-Пайне
07:00 старт трека W
''', DateTime(2027, 1, 8), DateTime(2027, 1, 18));
    expect(days.length, 3);
    expect(days[0].day, DateTime(2027, 1, 8));
    expect(days[0].title, 'Пунта-Аренас');
    expect([for (final i in days[0].items) '${i.hm} ${i.title}'], ['09:00 Встреча в аэропорту', '14:30 Обед']);
    expect(days[0].note, ['Ночёвка в отеле Diego']);
    expect(days[1].day, DateTime(2027, 1, 9));
    expect(days[2].day, DateTime(2027, 1, 11));
    expect(days[2].unsure, true);
    // поездка через Новый год: «2.01» без года — следующий год
    final ny = parseRoute('30.12 Москва\n2.01 Домой', DateTime(2026, 12, 29), DateTime(2027, 1, 3));
    expect(ny.map((d) => d.day), [DateTime(2026, 12, 30), DateTime(2027, 1, 2)]);
  });

  test('билеты: имя пассажира латиницей находится в тексте страницы', () {
    expect(translit('Александр Щукин'), 'aleksandr shchukin');
    final v = nameVariants('Александр Щукин', latin: 'ALEKSANDR SHCHUKIN');
    expect(matchScore('PASSENGER NAME: SHCHUKIN/ALEKSANDR MR\nFERRY PUERTO NATALES', v), 2);
    expect(matchScore('PASSENGER: SHCHUKIN/MARIA', v), 1);
    expect(matchScore('PASSENGER: IVANOVA/ANNA', v), 0);
    expect(matchScore('Mr Yuri Khan', nameVariants('Юрий Хан')), 2);
  });

  test('трек GPX и KML', () {
    expect(parseTrack('<gpx><trk><trkseg><trkpt lat="-51.1" lon="-73.2"/><trkpt lon="-73.3" lat="-51.2"></trkpt></trkseg></trk></gpx>'), [
      [-51.1, -73.2],
      [-51.2, -73.3],
    ]);
    expect(parseTrack('<kml><coordinates>-73.2,-51.1,0 -73.3,-51.2,0</coordinates></kml>'), [
      [-51.1, -73.2],
      [-51.2, -73.3],
    ]);
  });

  test('время поездки: один пояс начала; два времени, если телефон в другом поясе', () {
    final here = DateTime.now().timeZoneOffset.inSeconds;
    final same = TripTz(name: 'X', off: here);
    final when = DateTime(2027, 1, 8, 9, 30);
    expect(planTimeLabels(when, same), ('09:30', ''));
    final other = TripTz(name: 'Y', off: here - 6 * 3600);
    final (big, small) = planTimeLabels(when, other);
    expect(big, '03:30'); // возвращаемся в тот же пояс — главное время поездки
    expect(small.contains('09:30'), true);
    final oneWay = TripTz(name: 'Y', off: here - 6 * 3600, endName: 'Z', endOff: here);
    expect(planTimeLabels(when, oneWay).$1, '09:30'); // финиш в другом поясе — главное время телефона
  });
}
