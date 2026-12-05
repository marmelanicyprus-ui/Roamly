import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/org.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
String path() => '${tmp.path}/g${n++}.db';
Future<Repo> phone([String? p]) => Repo.open(path: p ?? path());

Trip trip(String id, {int kind = 0}) {
  final d = DateTime.now();
  final today = DateTime(d.year, d.month, d.day);
  return Trip(id: id, name: 'Тест', type: TripType.hike, start: today.subtract(const Duration(days: 1)), end: today.add(const Duration(days: 3)), created: today, kind: kind);
}

Future<void> sync(Repo from, Repo to, String tripId) async => to.ingest(await from.missingFor(tripId, await to.vector(tripId)));
Future<void> all3(List<Repo> rs, String id) async {
  for (var i = 0; i < 3; i++) {
    for (final x in rs) { for (final y in rs) { if (x != y) await sync(x, y, id); } }
  }
}

Future<String> state(Repo r, String id) async {
  final b = await r.bundle(id);
  final roles = await r.roles(id);
  final m = {
    'trip': [b.trip.meetingText, b.trip.finishedAt > 0],
    'roles': [roles.guide, (roles.assistants.toList()..sort())],
    'msgs': ((await r.messages(id)).map((x) => '${x.id}|${x.text}').toList()..sort()),
    'plan': ((await r.plan(id)).map((x) => '${x.id}|${x.title}|${x.done}|${x.note}').toList()..sort()),
    'exp': ((await r.expenses(id)).map((x) => '${x.id}|${x.title}|${x.amountCents}|${(x.parts.entries.map((e) => '${e.key}:${e.value}').toList()..sort())}').toList()..sort()),
    'tr': ((await r.transfers(id)).map((x) => '${x.id}|${x.cents}').toList()..sort()),
    'pins': ((await r.pins(id)).map((x) => x.id).toList()..sort()),
    'members': (b.members.map((x) => '${x.id}|${x.name}|${x.device}').toList()..sort()),
    'objs': [for (final k in [kMemo, kAns, kSign, kForm, kLeave, kFund, kAlloc, kDay]) ...((await r.objs(id, k)).map((o) => '${o.id}|${jsonEncode(o.data)}'))]..sort(),
    'pk': ((await r.bookings(id)).map((x) => x.id).toList()..sort()),
  };
  return jsonEncode(m);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_a2b');
    Repo.docsDir = () async => Directory('${tmp.path}/docs');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('сходимость: случайные порядки доставки дают то же состояние, ничего не зависает', () async {
    final a = await phone(), b = await phone(), c = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [ma]);
    final org = (await a.bundle(id)).trip.organizer;
    Future<Member> join(Repo r, String name) async {
      final wr = Wallet(id: newId(), tripId: id, name: name);
      final m = Member(id: newId(), tripId: id, name: name, isChild: false, walletId: wr.id, isMe: true, device: r.deviceId);
      await r.joinTrip(trip(id)..organizer = org, [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], name, newWallet: wr, newMember: m);
      return m;
    }
    final mb = await join(b, 'Боб'), mc = await join(c, 'Вика');
    final rs = [a, b, c];
    await all3(rs, id);
    final bw = (await a.bundle(id)).member(mb.id)!.walletId, aw = w.id, cw = (await a.bundle(id)).member(mc.id)!.walletId;
    // действия
    await a.setRole(id, mb.id, 'assistant');
    await all3(rs, id);
    final p1 = PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: 'Музей');
    await a.addPlanItem(p1);
    await b.addPlanItem(PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '10:00', title: 'Рынок'));
    await a.editPlanFields(id, p1.id, {'note': 'x'});
    
    await c.addPlanItem(PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '11:00', title: 'Вика предлагает'));
    await a.setMeeting((await a.bundle(id)).trip, 'Площадь', '10:00', ma.id);
    final ex = Expense(id: newId(), tripId: id, title: 'Ужин', category: 'food', amountCents: 3000, currency: 'EUR', rate: 1, tripCents: 3000, payerId: mc.id, mode: SplitMode.equal, created: DateTime.now(), parts: {aw: 1000, bw: 1000, cw: 1000});
    await c.addExpense(ex, mc.id);
    await all3(rs, id);
    ex.parts = {aw: 1500, bw: 1500};
    await a.editExpense(ex);
    await c.addTransfer(Transfer(id: newId(), tripId: id, fromWallet: bw, toWallet: cw, cents: 500, created: DateTime.now()), 'Боб вернул');
    await b.sendText(Message(id: newId(), tripId: id, authorId: mb.id, kind: MsgKind.text, text: 'Привет', created: DateTime.now()));
    await c.putObj(id, kSign, 'sg:${p1.id}:${mc.id}', {'plan': p1.id, 'member': mc.id});
    await b.putObj(id, kMemo, 'mm', {'title': 'm', 'text': 'x'});
    await a.putObj(id, kMemo, 'mm', {'title': 'm', 'text': 'y'});
    await c.putObj(id, kLeave, 'lv:${mc.id}', {'member': mc.id, 'from': 5});
    await b.addPin(id, authorId: mb.id, authorName: 'Боб', lat: 1, lng: 2, text: 'кафе', until: DateTime.now().millisecondsSinceEpoch + 99999);
    await a.setRole(id, mb.id, 'member');
    
    await a.togglePlanItem(PlanItem(id: p1.id, tripId: id, day: DateTime.now(), time: '09:00', title: 'x'));
    await c.setRole(id, mc.id, 'guide');
    await all3(rs, id);
    final ref = await state(a, id);
    final all = await a.missingFor(id, {});
    final rnd = Random(7);
    for (var k = 0; k < 8; k++) {
      final d = await phone();
      await d.joinTrip(trip(id)..organizer = org, [w], [], 'Д', announce: false);
      final list = all.toList()..shuffle(rnd);
      // батчами разного размера
      var i = 0;
      while (i < list.length) {
        final sz = 1 + rnd.nextInt(6);
        await d.ingest(list.skip(i).take(sz).toList());
        i += sz;
      }
      final s = await state(d, id);
      expect(s, ref, reason: 'порядок $k');
    }
  });

  test('сходимость 2: удаления, правки, завершение, выход', () async {
    final a = await phone(), b = await phone(), c = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [ma]);
    final org = (await a.bundle(id)).trip.organizer;
    Future<Member> join(Repo r, String name) async {
      final wr = Wallet(id: newId(), tripId: id, name: name);
      final m = Member(id: newId(), tripId: id, name: name, isChild: false, walletId: wr.id, isMe: true, device: r.deviceId);
      await r.joinTrip(trip(id)..organizer = org, [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], name, newWallet: wr, newMember: m);
      return m;
    }
    final mb = await join(b, 'Боб'), mc = await join(c, 'Вика');
    final rs = [a, b, c];
    await all3(rs, id);
    final bw = (await a.bundle(id)).member(mb.id)!.walletId, aw = w.id, cw = (await a.bundle(id)).member(mc.id)!.walletId;
    final m1 = Message(id: newId(), tripId: id, authorId: mb.id, kind: MsgKind.text, text: 'один', created: DateTime.now());
    final m2 = Message(id: newId(), tripId: id, authorId: mb.id, kind: MsgKind.text, text: 'два', created: DateTime.now());
    await b.sendText(m1);
    await b.sendText(m2);
    await b.editMessage(m1, 'один!');
    await b.deleteMessage(m2);
    await a.addPoll(id, ma.id, 'Куда?', ['а', 'б']);
    await all3(rs, id);
    final poll = (await a.polls(id)).keys.first;
    await b.vote(id, poll, mb.id, [1]);
    await c.react(id, m1.id, mc.id, '👍');
    await a.addPackItems(id, ['Паспорт'], each: true, authorId: ma.id);
    final ex1 = Expense(id: newId(), tripId: id, title: 'Е1', category: 'food', amountCents: 2000, currency: 'EUR', rate: 1, tripCents: 2000, payerId: ma.id, mode: SplitMode.equal, created: DateTime.now(), parts: {aw: 1000, bw: 1000});
    final ex2 = Expense(id: newId(), tripId: id, title: 'Е2', category: 'food', amountCents: 900, currency: 'EUR', rate: 1, tripCents: 900, payerId: mc.id, mode: SplitMode.equal, created: DateTime.now(), parts: {aw: 300, bw: 300, cw: 300});
    await a.addExpense(ex1, ma.id);
    await c.addExpense(ex2, mc.id);
    await all3(rs, id);
    await c.deleteExpense(ex2.id);

    await a.editExpenseFull(ex1);
    final tr = Transfer(id: newId(), tripId: id, fromWallet: bw, toWallet: aw, cents: 100, created: DateTime.now());
    await b.addTransfer(tr, 'Боб вернул');
    await a.deleteTransfer(id, tr.id, 'отмена');
    await a.addPin(id, authorId: ma.id, authorName: 'Аня', lat: 1, lng: 2, text: 'p', until: DateTime.now().millisecondsSinceEpoch + 999999);
    await all3(rs, id);
    final pin = (await a.pins(id)).first;
    await b.deletePin(pin, byName: 'Боб');
    await a.finishTrip((await a.bundle(id)).trip, 'Аня', forAll: true);
    await a.unfinishTrip((await a.bundle(id)).trip, 'Аня');
    await a.finishTrip((await a.bundle(id)).trip, 'Аня', forAll: true);
    await c.leaveTrip(id); // Вика платила (ex2 удалена) — теперь может выйти
    await a.removeMember(id, mb.id, 'Боб удалён'); // Боб в деле (доля в Е1) — остаётся
    await all3(rs, id);
    final ref = await state(a, id);
    final all = await a.missingFor(id, {});
    final rnd = Random(11);
    for (var k = 0; k < 10; k++) {
      final d = await phone();
      await d.joinTrip(trip(id)..organizer = org, [w], [], 'Д', announce: false);
      final list = all.toList()..shuffle(rnd);
      var i = 0;
      while (i < list.length) {
        final sz = 1 + rnd.nextInt(7);
        await d.ingest(list.skip(i).take(sz).toList());
        i += sz;
      }
      final s = await state(d, id);
      expect(s, ref, reason: 'порядок $k');
    }
  });

  test('миграция 1.1→1.2: старая база без подписей, организатор и объекты', () async {
    final p0 = path();
    var a = await phone(p0);
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: null);
    await a.createTrip(trip(id), [w], [ma]);
    final item = PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: 'Музей');
    await a.addPlanItem(item);
    await a.putObj(id, kForm, 'f1', {'title': 'Анкета', 'fields': []});
    await a.sendText(Message(id: newId(), tripId: id, authorId: ma.id, kind: MsgKind.text, text: 'мой текст', created: DateTime.now()));
    await a.closeDb();
    // превращаем базу в «1.1»: старый id, нет подписей/ключей/организатора, версия 16
    final db = await databaseFactoryFfi.openDatabase(p0);
    const old = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    final evs = await db.query('events');
    for (final e in evs) {
      final d = jsonDecode(e['data'] as String) as Map;
      d.remove('_g');
      d.remove('_k');
      await db.update('events', {'device': old, 'data': jsonEncode(d), 'st': 0}, where: 'id = ?', whereArgs: [e['id']]);
    }
    await db.update('kv', {'v': old}, where: "k = 'device_id'");
    await db.delete('kv', where: "k = 'ed25519_seed' OR k = 'apply_ver'");
    await db.delete('dev_keys');
    await db.update('trips', {'organizer': null});
    await db.update('members', {'device': null});
    await db.execute('PRAGMA user_version = 16');
    await db.close();
    a = await phone(p0);
    final t = (await a.bundle(id)).trip;
    expect(t.organizer, old, reason: 'организатор у создателя');
    expect(await a.isPrivileged(id), isTrue);
    expect((await a.plan(id)).length, 1);
    // новая запись подписана; вторая «1.1»-пара с неподписанными записями принимается
    await a.addPlanItem(PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '10:00', title: 'Рынок'));
    final evs2 = await a.missingFor(id, {});
    expect(evs2.where((e) => e.sig != null).length, greaterThan(0));
    final b = await phone();
    await b.joinTrip(trip(id)..organizer = old, [w], [], 'Б', announce: false);
    await b.ingest(evs2.reversed.toList());
    expect((await b.plan(id)).length, 2);
  });
}
