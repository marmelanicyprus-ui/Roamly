// Фундамент 1.2: подписи записей, права при применении, порядок записей, организатор, удаление беседы,
// восстановление копии, повтор записей после обновления.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
String path() => '${tmp.path}/f${n++}.db';
Future<Repo> phone([String? p]) => Repo.open(path: p ?? path());

Trip trip(String id, {int kind = 0}) {
  final d = DateTime.now();
  final today = DateTime(d.year, d.month, d.day);
  return Trip(id: id, name: 'Тест', type: TripType.hike, start: today.subtract(const Duration(days: 1)), end: today.add(const Duration(days: 3)), created: today, kind: kind);
}

/// Все записи телефона [from] по поездке — другому телефону (как при обмене рядом/через сервер).
Future<void> sync(Repo from, Repo to, String tripId) async => to.ingest(await from.missingFor(tripId, await to.vector(tripId)));

/// Поездка: А — организатор (гид), Б и В вступили по приглашению (организатор известен).
Future<(Repo, Repo, Repo, String, Member, Member, Member)> group() async {
  final a = await phone(), b = await phone(), c = await phone();
  final id = newId();
  final w = Wallet(id: newId(), tripId: id, name: 'w');
  final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
  await a.createTrip(trip(id), [w], [ma]);
  final t = (await a.bundle(id)).trip;
  Future<Member> join(Repo r, String name) async {
    final wr = Wallet(id: newId(), tripId: id, name: name);
    final m = Member(id: newId(), tripId: id, name: name, isChild: false, walletId: wr.id, isMe: true, device: r.deviceId);
    await r.joinTrip(trip(id)..organizer = t.organizer, [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], name,
        newWallet: wr, newMember: m);
    return m;
  }

  final mb = await join(b, 'Боб'), mc = await join(c, 'Вика');
  for (var i = 0; i < 2; i++) {
    for (final x in [a, b, c]) {
      for (final y in [a, b, c]) {
        if (x != y) await sync(x, y, id);
      }
    }
  }
  return (a, b, c, id, ma, mb, mc);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_found');
    Repo.docsDir = () async => Directory('${tmp.path}/docs');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('новый телефон: id из ключа; записи подписаны, подделка и чужой ключ отвергаются', () async {
    final (a, b, _, id, _, _, _) = await group();
    expect(isKeyDerivedId(a.deviceId), isTrue);
    expect(deviceIdFromKey(a.signPub), a.deviceId);
    final evs = (await a.missingFor(id, {})).where((e) => e.device == a.deviceId).toList();
    expect(evs.every((e) => e.sig != null && e.pk == a.signPub), isTrue);
    // подделка: запись от имени А, подпись не сходится
    final good = evs.first;
    final forged = SyncEvent(newId(), id, a.deviceId, 999, good.ts, 'meeting', {'text': 'Ловушка', 'time': '1', '_g': good.sig, '_k': good.pk});
    expect(await b.ingest([forged]), isEmpty);
    // неподписанная от телефона 1.2 — тоже нет
    expect(await b.ingest([SyncEvent(newId(), id, a.deviceId, 1000, good.ts, 'meeting', {'text': 'Ловушка', 'time': '1'})]), isEmpty);
    expect((await b.bundle(id)).trip.meetingText, isNull);
  });

  test('ident: только о себе; телефон и ключ участника не перебить, гида не подменить', () async {
    final (a, b, _, id, ma, _, _) = await group();
    // Б публикует «ident» для участника Аня со своим телефоном
    await b.emitEvent(id, 'ident', {'member': ma.id, 'device': b.deviceId, 'pub': 'EVIL', 'name': 'Аня'});
    await sync(b, a, id);
    final me = (await a.bundle(id)).me!;
    expect(me.device, a.deviceId);
    expect(me.pub, isNot('EVIL'));
    expect((await a.roles(id)).guide, ma.id);
    // и у третьих — тоже
    final c = await phone();
    await c.joinTrip(trip(id)..organizer = a.deviceId, [], [], 'X', announce: false);
    await sync(a, c, id);
    await sync(b, c, id);
    expect((await c.bundle(id)).member(ma.id)!.device, a.deviceId);
  });

  test('права: точка сбора и завершение — только гид/помощник; роль, пришедшая позже, открывает отложенное', () async {
    final (a, b, c, id, _, mb, _) = await group();
    var tb = (await b.bundle(id)).trip;
    await b.setMeeting(tb, 'От Боба', '10:00', mb.id);
    await sync(b, c, id);
    expect((await c.bundle(id)).trip.meetingText, isNull); // Боб не гид
    await b.finishTrip(tb, 'Боб', forAll: true);
    await sync(b, c, id);
    expect((await c.bundle(id)).trip.finishedAt, 0);
    // гид делает Боба помощником — у В его прежняя точка сбора применяется (она позже роли? нет — раньше: остаётся отложенной)
    await a.setRole(id, mb.id, 'assistant');
    await sync(a, c, id);
    // помощник — доверенное лицо: его прежние записи теперь принимаются (поездка завершена — точка сбора скрыта)
    expect((await c.bundle(id)).trip.finishedAt, greaterThan(0));
    await a.unfinishTrip((await a.bundle(id)).trip, 'Аня');
    await sync(a, c, id);
    await sync(a, b, id);
    await sync(a, b, id);
    tb = (await b.bundle(id)).trip;
    await b.setMeeting(tb, 'Помощник', '11:00', mb.id);
    // В получает запись помощника раньше, чем запись о роли — запись ждёт, потом применяется
    final c2 = await phone();
    await c2.joinTrip(trip(id)..organizer = a.deviceId, [], [], 'Y', announce: false);
    final ev = await b.missingFor(id, {});
    final roleEv = ev.where((e) => e.type == 'role').toList();
    await c2.ingest(ev.where((e) => e.type != 'role').toList());
    expect((await c2.bundle(id)).trip.meetingText, isNull);
    await c2.ingest(roleEv);
    expect((await c2.bundle(id)).trip.meetingText, 'Помощник');
  });

  test('удаление сообщения: чужое — нет, даже если удаление пришло раньше сообщения', () async {
    final (a, b, c, id, ma, mb, _) = await group();
    final m = Message(id: newId(), tripId: id, authorId: ma.id, kind: MsgKind.text, text: 'Анино', created: DateTime.now());
    await a.sendText(m);
    // Боб (не гид) пытается удалить сообщение Ани; у В удаление приходит первым
    await b.deleteMessage(Message(id: m.id, tripId: id, authorId: ma.id, kind: MsgKind.text, text: '', created: DateTime.now()));
    await sync(b, c, id);
    await sync(a, c, id);
    expect((await c.messages(id)).any((x) => x.id == m.id), isTrue);
    // автор удаляет — пропадает
    final m2 = Message(id: newId(), tripId: id, authorId: mb.id, kind: MsgKind.text, text: 'Своё', created: DateTime.now());
    await b.sendText(m2);
    await b.deleteMessage(m2);
    final c2 = await phone();
    await c2.joinTrip(trip(id)..organizer = a.deviceId, [], [], 'Y', announce: false);
    final evs = await b.missingFor(id, {});
    await c2.ingest(evs.reversed.toList()); // удаление раньше
    expect((await c2.messages(id)).any((x) => x.id == m2.id), isFalse);
  });

  test('выход участника: решает журнал, а не порядок (трата после удаления возвращает его)', () async {
    final (a, b, c, id, ma, mb, _) = await group();
    final bw = (await a.bundle(id)).member(mb.id)!.walletId;
    final ex = Expense(
        id: newId(), tripId: id, title: 'Ужин', category: 'food', amountCents: 1000, currency: 'EUR', rate: 1, tripCents: 1000,
        payerId: ma.id, mode: SplitMode.equal, created: DateTime.now(), parts: {bw: 500, (await a.bundle(id)).member(ma.id)!.walletId: 500});
    await a.addExpense(ex, ma.id);
    final del = await b.leaveTrip(id);
    expect(del, isNotNull);
    // В: сначала выход, потом трата
    final evB = await b.missingFor(id, {});
    final evA = await a.missingFor(id, {});
    final c2 = await phone();
    await c2.joinTrip(trip(id)..organizer = a.deviceId, [], [], 'Y', announce: false);
    await c2.ingest([...evB, ...evA.where((e) => e.type != 'expense')]);
    expect((await c2.bundle(id)).member(mb.id), isNull);
    await c2.ingest(evA.where((e) => e.type == 'expense').toList());
    expect((await c2.bundle(id)).member(mb.id), isNotNull);
    // В (в обратном порядке) — тоже на месте
    await sync(a, c, id);
    await sync(b, c, id);
    expect((await c.bundle(id)).member(mb.id), isNotNull);
    expect((await a.expenses(id)).first.authorId, ma.id);
  });

  test('организатор: вступивший без связи себя гидом не считает', () async {
    final a = await phone(), b = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    await a.createTrip(trip(id), [w], [Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId)]);
    expect(await a.isOrganizer(id), isTrue);
    expect((await a.bundle(id)).trip.organizer, a.deviceId);
    // старое приглашение без организатора, связи ещё не было
    final wb = Wallet(id: newId(), tripId: id, name: 'b');
    await b.joinTrip(trip(id), [w], [], 'Боб',
        newWallet: wb, newMember: Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: wb.id, isMe: true, device: b.deviceId));
    expect(await b.isOrganizer(id), isFalse);
    expect(await b.isPrivileged(id), isFalse);
    await sync(a, b, id);
    expect(await b.organizerDevice(id), a.deviceId);
  });

  test('план: правки разных полей не затирают друг друга; ничья по времени — одинаково везде', () async {
    final (a, b, c, id, ma, mb, _) = await group();
    await a.setRole(id, mb.id, 'assistant');
    await sync(a, b, id);
    final item = PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: 'Музей');
    await a.addPlanItem(item);
    await sync(a, b, id);
    await a.editPlanFields(id, item.id, {'note': 'Билеты у гида'});
    await b.editPlanFields(id, item.id, {'title': 'Музей истории'});
    await sync(a, c, id);
    await sync(b, c, id);
    await sync(b, a, id);
    for (final r in [a, c]) {
      final i = (await r.plan(id)).single;
      expect(i.title, 'Музей истории');
      expect(i.note, 'Билеты у гида');
    }
    // одна и та же точка сбора в одну миллисекунду с двух телефонов — побеждает одна и та же
    final ts = DateTime.now().millisecondsSinceEpoch + 100000;
    final e1 = SyncEvent('b-$ts', id, 'old-phone-1', 1, ts, 'meeting', {'text': 'Один', 'time': '1'});
    final e2 = SyncEvent('c-$ts', id, 'old-phone-1', 2, ts, 'meeting', {'text': 'Два', 'time': '1'});
    final p1 = await phone(), p2 = await phone();
    for (final p in [p1, p2]) {
      await p.createTrip(trip(id, kind: 2), [], []); // группа: точку ставит любой
    }
    await p1.ingest([e1, e2]);
    await p2.ingest([e2]);
    await p2.ingest([e1]);
    expect((await p1.bundle(id)).trip.meetingText, (await p2.bundle(id)).trip.meetingText);
    expect((await p1.bundle(id)).trip.meetingText, 'Два');
  });

  test('ошибка в одной записи не ломает остальные; неизвестный тип применится после обновления', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    await a.createTrip(trip(id, kind: 2), [w], [Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId)]);
    final now = DateTime.now().millisecondsSinceEpoch;
    final bad = SyncEvent(newId(), id, 'old-1', 1, now, 'expense', {'oops': 1});
    final good = SyncEvent(newId(), id, 'old-1', 2, now, 'msg',
        Message(id: 'mm', tripId: id, kind: MsgKind.text, text: 'ok', created: DateTime.now()).toMap());
    final fresh = await a.ingest([bad, good]);
    expect(fresh.length, 2);
    expect((await a.messages(id)).any((m) => m.id == 'mm'), isTrue);
    expect(await a.notAppliedStats(id), {'expense/3': 1});
    expect(await a.vector(id), containsPair('old-1', 2)); // сломанную снова не просим
  });

  test('удаление беседы чистит всё; повторное вступление получает историю заново', () async {
    final (a, b, _, id, _, mb, _) = await group();
    await b.setSetting('roster_ok:$id', '3/3');
    await b.setSetting('srv_cur:${tripHashOf(id)}', '55');
    await b.setSetting('seen:$id', '1');
    await b.checkPack(id, 'x', mb.id, true);
    Directory('${tmp.path}/docs/org/$id').createSync(recursive: true);
    await b.deleteTrip(id);
    expect(Directory('${tmp.path}/docs/org/$id').existsSync(), isFalse);
    expect(await b.getSetting('roster_ok:$id'), isNull);
    expect(await b.getSetting('srv_cur:${tripHashOf(id)}'), isNull);
    expect(await b.getSetting('seen:$id'), isNull);
    expect(await b.vector(id), isEmpty);
    await b.joinTrip(trip(id)..organizer = a.deviceId, [], [], 'Боб', announce: false);
    await sync(a, b, id);
    expect((await b.messages(id)).isNotEmpty, isTrue);
  });

  test('восстановление копии: номера своих записей идут дальше, соседи их не теряют', () async {
    final p0 = path();
    final a = await phone(p0);
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    await a.createTrip(trip(id, kind: 2), [w], [Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId)]);
    final before = (await a.vector(id))[a.deviceId]!;
    await a.closeDb();
    File('$p0.restored').writeAsStringSync('1');
    final a2 = await phone(p0);
    await a2.addMessage(Message(id: newId(), tripId: id, kind: MsgKind.text, text: 'после копии', created: DateTime.now()));
    expect((await a2.vector(id))[a2.deviceId]!, greaterThan(before + 1000));
    expect(File('$p0.restored').existsSync(), isFalse);
  });
}
