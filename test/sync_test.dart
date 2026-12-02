// Синхронизация: одни и те же записи журнала в любом порядке и с повторами дают одинаковый результат
// на всех телефонах (Repo._apply идемпотентен и не зависит от порядка).
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
Future<Repo> phone() => Repo.open(path: '${tmp.path}/p${n++}.db');

/// Идущая сейчас поездка (прошедшая считается завершённой сама — без точки сбора и меток).
Trip trip(String id) {
  final d = DateTime.now();
  final today = DateTime(d.year, d.month, d.day);
  return Trip(id: id, name: 'Тест', type: TripType.hike, start: today.subtract(const Duration(days: 1)), end: today.add(const Duration(days: 3)), created: today);
}

/// Всё, что видит пользователь, — в одну строку для сравнения.
Future<String> snapshot(Repo r, String tripId) async {
  final b = await r.bundle(tripId);
  final members = [for (final m in b.members) '${m.id}:${m.name}:${m.device}'..toString()]..sort();
  final msgs = [for (final m in await r.messages(tripId)) '${m.id}:${m.text}:${m.edited > 0}']..sort();
  final ex = [for (final e in await r.expenses(tripId)) '${e.id}:${e.tripCents}']..sort();
  final plan = [for (final i in await r.plan(tripId)) '${i.id}:${i.done}']..sort();
  final pins = [for (final p in await r.pins(tripId)) p.id]..sort();
  final t = b.trip;
  return [members, msgs, ex, plan, pins, '${t.meetingText}:${t.meetingTime}'].join('\n');
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_test');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('порядок и повторы записей не меняют результат', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'Кошелёк: Аня');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [me]);
    // действия на телефоне А
    final m1 = Message(id: newId(), tripId: id, authorId: me.id, kind: MsgKind.text, text: 'Привет', created: DateTime.now());
    await a.sendText(m1);
    await a.editMessage(m1, 'Привет всем');
    final m2 = Message(id: newId(), tripId: id, authorId: me.id, kind: MsgKind.text, text: 'Удалю', created: DateTime.now());
    await a.sendText(m2);
    await a.deleteMessage(m2);
    final b0 = await a.bundle(id);
    await a.setMeeting(b0.trip, 'У причала', '10:00', me.id);
    await a.setMeeting(b0.trip, 'У кафе', '11:00', me.id);
    final item = PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: 'Завтрак');
    await a.addPlanItem(item);
    await a.togglePlanItem(item);
    final ex = Expense(
        id: newId(), tripId: id, title: 'Ужин', category: 'food', amountCents: 5000, currency: 'EUR', rate: 1, tripCents: 5000,
        payerId: me.id, mode: SplitMode.equal, created: DateTime.now(), parts: {w.id: 5000});
    await a.addExpense(ex, me.id);
    await a.addPin(id, authorId: me.id, authorName: 'Аня', lat: 34.9, lng: 33.6, text: 'Сбор здесь', until: DateTime.now().add(const Duration(hours: 5)).millisecondsSinceEpoch);
    await a.emitEvent(id, 'ident', {'member': me.id, 'device': a.deviceId, 'pub': 'k', 'name': 'Анна', 'wallet': {'id': w.id, 'name': w.name}});

    final events = await a.missingFor(id, {});
    expect(events.length, greaterThan(10));

    // телефоны Б и В знают поездку (вступили по QR), записи приходят в разном порядке и с повторами
    Future<Repo> joined() async {
      final r = await phone();
      await r.joinTrip(trip(id), [w], [Member(id: me.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб', announce: false);
      return r;
    }

    final b = await joined();
    final c = await joined();
    await b.ingest(events);
    await c.ingest(events.reversed.toList());
    await c.ingest(events); // повтор
    for (final e in events.reversed) {
      await c.ingest([e]); // и по одной
    }

    final sa = await snapshot(a, id);
    expect(await snapshot(b, id), sa);
    expect(await snapshot(c, id), sa);
    expect(sa, contains('Привет всем'));
    expect(sa, isNot(contains('Удалю')));
    expect(sa, contains('Анна')); // новое имя победило
    expect(sa, contains('У кафе:11:00')); // последняя точка сбора
  });

  test('участник из записи ident появляется, даже если записи member нет', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true);
    await a.createTrip(trip(id), [w], [me]);
    final ident = SyncEvent(newId(), id, 'dev-x', 1, DateTime.now().millisecondsSinceEpoch, 'ident', {
      'member': 'm-x', 'device': 'dev-x', 'pub': 'k', 'name': 'Икс', 'wallet': {'id': 'w-x', 'name': 'Кошелёк: Икс'},
    });
    await a.ingest([ident]);
    final b = await a.bundle(id);
    expect(b.members.map((m) => m.name), contains('Икс'));
    expect(b.wallets.map((x) => x.id), contains('w-x'));
  });

  test('себя и прежнее имя в контактах нет', () async {
    final a = await phone();
    await a.setSetting('my_name', 'Александр');
    await a.rememberOldName('А');
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    await a.createTrip(trip(id), [w], [
      Member(id: newId(), tripId: id, name: 'Александр', isChild: false, walletId: w.id, isMe: true, device: a.deviceId),
      Member(id: newId(), tripId: id, name: 'А', isChild: false, walletId: w.id),
      Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: w.id, device: 'dev-bob'),
    ]);
    final names = [for (final c in await a.contacts()) c.name];
    expect(names, ['Боб']);
  });

  test('«звонок завершён» раньше самого звонка — строка всё равно «пропущенный»', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true);
    await a.createTrip(trip(id), [w], [me]);
    final now = DateTime.now().millisecondsSinceEpoch;
    final call = SyncEvent(newId(), id, 'dev-b', 1, now, 'call', {'room': 'r1', 'by': 'm-b', 'name': 'Боб', 'video': false});
    final end = SyncEvent(newId(), id, 'dev-b', 2, now + 1000, 'call.end', {'room': 'r1', 'missed': true});
    await a.ingest([end]);
    await a.ingest([call]);
    final msgs = await a.messages(id);
    final line = msgs.firstWhere((m) => m.refId?.contains('r1') ?? false);
    expect(line.refId, 'callx:r1:0:missed');
    expect(line.text, contains('Пропущенный звонок от Боб'));
    expect(await a.callEnded(id, 'r1'), isTrue);
  });

  test('точка сбора пропадает после срока или когда все на месте', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    final bob = Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: w.id, device: 'dev-bob');
    await a.createTrip(trip(id), [w], [me, bob]);
    var b = await a.bundle(id);
    final now = DateTime.now();
    await a.setMeeting(b.trip, 'Кафе', '18:00', me.id, lat: 1, lng: 2, until: now.add(const Duration(hours: 1)).millisecondsSinceEpoch);
    expect((await a.bundle(id)).trip.meetingText, 'Кафе');
    // все на месте — точка пропала
    final key = '1.0,2.0,18:00';
    // «на месте» отмечает сам участник со своего телефона (1.2: за другого — не принимается)
    await a.emitEvent(id, 'arrived', {'member': me.id, 'key': key, 'name': me.name});
    await a.ingest([SyncEvent(newId(), id, 'dev-bob', 1, now.millisecondsSinceEpoch, 'arrived', {'member': bob.id, 'key': key, 'name': bob.name})]);
    expect((await a.bundle(id)).trip.meetingText, isNull);
    // срок вышел
    b = await a.bundle(id);
    await a.setMeeting(b.trip, 'Пляж', '10:00', me.id, until: now.subtract(const Duration(minutes: 1)).millisecondsSinceEpoch);
    expect((await a.bundle(id)).trip.meetingText, isNull);
    // снять
    await a.setMeeting(b.trip, 'Порт', '12:00', me.id, until: now.add(const Duration(hours: 2)).millisecondsSinceEpoch);
    expect((await a.bundle(id)).trip.meetingText, 'Порт');
    await a.clearMeeting(b.trip, me.id, 'Аня');
    expect((await a.bundle(id)).trip.meetingText, isNull);
  });

  test('завершение: у всех — записью организатора, у себя — только локально, само — через 3 дня', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    final now = DateTime.now();
    final t = Trip(id: id, name: 'Т', type: TripType.hike, start: now.subtract(const Duration(days: 2)), end: now.add(const Duration(days: 2)), created: now);
    await a.createTrip(t, [w], [me]);
    expect(await a.isOrganizer(id), isTrue);
    expect((await a.finishState((await a.bundle(id)).trip)).finished, isFalse);
    // у себя
    await a.finishTrip(t, 'Аня', forAll: false);
    var st = await a.finishState((await a.bundle(id)).trip);
    expect(st.finished && !st.forAll, isTrue);
    // у всех
    await a.finishTrip(t, 'Аня', forAll: true);
    st = await a.finishState((await a.bundle(id)).trip);
    expect(st.finished && st.forAll, isTrue);
    expect(st.deleteAt.difference(DateTime.fromMillisecondsSinceEpoch(st.at)).inDays, 8);
    expect(await a.isFinished(id), isTrue);
    expect(await a.pins(id), isEmpty);
    // само: поездка, закончившаяся 5 дней назад
    final id2 = newId();
    final w2 = Wallet(id: newId(), tripId: id2, name: 'w');
    await a.createTrip(Trip(id: id2, name: 'Старая', type: TripType.hike, start: now.subtract(const Duration(days: 9)), end: now.subtract(const Duration(days: 5)), created: now),
        [w2], [Member(id: newId(), tripId: id2, name: 'Аня', isChild: false, walletId: w2.id, isMe: true)]);
    st = await a.finishState((await a.bundle(id2)).trip);
    expect(st.finished && st.forAll && st.auto, isTrue);
  });

  test('тревога SOS: снятие раньше тревоги — всё равно снята; аватарка чата — последняя побеждает', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    await a.createTrip(trip(id), [w], [Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true)]);
    final now = DateTime.now().millisecondsSinceEpoch;
    final sos = SyncEvent(newId(), id, 'dev-b', 1, now, 'sos', {'id': 's1', 'member': 'm-b', 'name': 'Боб', 'lat': 1.0, 'lng': 2.0});
    final end = SyncEvent(newId(), id, 'dev-b', 2, now + 1000, 'sos.end', {'id': 's1', 'name': 'Боб'});
    await a.ingest([sos]);
    expect((await a.activeSos(tripId: id)).length, 1);
    final b = await phone();
    await b.joinTrip(trip(id), [w], [], 'X', announce: false);
    await b.ingest([end]);
    await b.ingest([sos]);
    expect(await b.activeSos(tripId: id), isEmpty);
    await a.ingest([end]);
    expect(await a.activeSos(tripId: id), isEmpty);
    // аватарка (личный чат: ставит любой из двоих; в поездке — гид)
    final dm = newId();
    final wd = Wallet(id: newId(), tripId: dm, name: 'w');
    await a.createTrip(Trip(id: dm, name: 'Боб', type: TripType.hike, start: DateTime.now(), end: DateTime.now(), created: DateTime.now(), kind: 1), [wd],
        [Member(id: newId(), tripId: dm, name: 'Аня', isChild: false, walletId: wd.id, isMe: true, device: a.deviceId)]);
    await a.ingest([
      SyncEvent(newId(), dm, 'dev-b', 3, now + 5000, 'trip.avatar', {'img': 'NEW', 'name': 'Боб'}),
      SyncEvent(newId(), dm, 'dev-c', 1, now + 2000, 'trip.avatar', {'img': 'OLD', 'name': 'Кира'}),
    ]);
    expect((await a.bundle(dm)).trip.avatar, 'NEW');
    // в поездке чужой (не гид) фото чата не сменит
    await a.ingest([SyncEvent(newId(), id, 'dev-b', 4, now + 6000, 'trip.avatar', {'img': 'BAD', 'name': 'Боб'})]);
    expect((await a.bundle(id)).trip.avatar, isNull);
    await a.setMyTripAvatar(id, 'MINE');
    expect((await a.bundle(id)).trip.avatar, 'MINE');
  });
}
