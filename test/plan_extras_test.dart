// Список вещей, брони, распознавание брони.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/bookings/parse_booking.dart';
import 'package:roamly/data.dart';
import 'package:roamly/invite_code.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
Future<Repo> phone() => Repo.open(path: '${tmp.path}/x${n++}.db');

Trip trip(String id) {
  final d = DateTime.now();
  final today = DateTime(d.year, d.month, d.day);
  return Trip(id: id, name: 'Тест', type: TripType.hike, start: today, end: today.add(const Duration(days: 5)), created: today);
}

Future<String> snap(Repo r, String id) async {
  final pack = [for (final i in await r.packItems(id)) '${i.text}:${i.each}:${(i.checks.entries.map((e) => '${e.key}=${e.value}').toList()..sort()).join(',')}']..sort();
  final bk = [for (final b in await r.bookings(id)) '${b.title}:${b.code}:${b.start}']..sort();
  return '$pack|$bk';
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_extras');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('вещи и брони одинаковы при любом порядке записей', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [me]);
    await a.addPackItems(id, ['Паспорт', 'Зарядка'], each: true, authorId: me.id);
    await a.addPackItems(id, ['Аптечка', 'Удалю'], each: false, authorId: me.id);
    final items = await a.packItems(id);
    final pass = items.firstWhere((i) => i.text == 'Паспорт');
    await a.checkPack(id, pass.id, me.id, true);
    await a.checkPack(id, pass.id, me.id, false);
    await a.checkPack(id, pass.id, me.id, true);
    await a.checkPack(id, items.firstWhere((i) => i.text == 'Аптечка').id, me.id, true);
    await a.deletePack(id, items.firstWhere((i) => i.text == 'Удалю').id);
    final bid = newId();
    await a.saveBooking(id, Booking(id: bid, kind: BookingKind.flight, title: 'LH 1234', code: 'ABC123'));
    await a.saveBooking(id, Booking(id: bid, kind: BookingKind.flight, title: 'LH 1234', code: 'XYZ789'));
    final del = newId();
    await a.saveBooking(id, Booking(id: del, kind: BookingKind.hotel, title: 'Отель'));
    await a.deleteBooking(id, del);

    final events = await a.missingFor(id, {});
    final b = await phone();
    await b.joinTrip(trip(id), [w], [Member(id: me.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб', announce: false);
    await b.ingest(events.reversed.toList());
    await b.ingest(events);

    final sa = await snap(a, id);
    expect(await snap(b, id), sa);
    expect(sa, contains('Паспорт:true:${me.id}=true'));
    expect(sa, contains('Аптечка:false:${me.id}=true'));
    expect(sa, isNot(contains('Удалю')));
    expect(sa, contains('XYZ789'));
    expect(sa, isNot(contains('Отель')));
  });

  test('распознавание: авиабилет', () {
    final g = parseBooking('''
LUFTHANSA  BOARDING PASS
Booking reference: K7Q2LM
Flight LH 1234   FRA - LCA
Date 12 MAY 2027  Departure 14:35
''', now: DateTime(2027, 1, 1));
    expect(g.kind, BookingKind.flight);
    expect(g.code, 'K7Q2LM');
    expect(g.title, contains('LH 1234'));
    expect(g.title, contains('FRA → LCA'));
    expect(g.start, DateTime(2027, 5, 12, 14, 35));
  });

  test('распознавание: отель', () {
    final g = parseBooking('''
Booking.com confirmation
Confirmation number: 4471223
Hotel Aphrodite Beach
Address: 12 Poseidonos Ave, Larnaca
Check-in 03.06.2027 from 15:00
Check-out 07.06.2027 until 11:00
''', now: DateTime(2027, 1, 1));
    expect(g.kind, BookingKind.hotel);
    expect(g.code, '4471223');
    expect(g.title, 'Hotel Aphrodite Beach');
    expect(g.place, contains('Larnaca'));
    expect(g.start, DateTime(2027, 6, 3, 15, 0));
    expect(g.end, DateTime(2027, 6, 7, 11, 0));
  });

  test('ссылка-приглашение: roamly:// и страница https, в том числе внутри текста', () {
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final d = DateTime.now();
    final t = Trip(id: id, name: 'Тест', type: TripType.hike, start: d, end: d.add(const Duration(days: 3)), created: d, kind: 2);
    final b = TripBundle(t, [w], [Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id)]);
    final app = buildInviteLink(b);
    final web = buildInviteWebLink(b);
    expect(web, startsWith('https://'));
    expect(parseInvite(app)!.trip.id, id);
    expect(parseInvite(web)!.trip.kind, 2);
    expect(parseInvite('Приглашаю в группу «Тест»: $web — жду!')!.members.first.name, 'Аня');
    expect(parseInvite('просто текст'), isNull);
  });
}
