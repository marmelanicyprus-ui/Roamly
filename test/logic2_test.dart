// Логика данных 1.2.x (проверка 02.12): правки плана в любом порядке, права при позднем приходе роли,
// организатор после обновления, чужой телефон, «Вернул», потеря ключа, отбор записей для соседа, предел отложенных.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/org.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
String path() => '${tmp.path}/l${n++}.db';
Future<Repo> phone([String? p]) => Repo.open(path: p ?? path());

Trip trip(String id) {
  final d = DateTime.now();
  final today = DateTime(d.year, d.month, d.day);
  return Trip(id: id, name: 'Тест', type: TripType.hike, start: today.subtract(const Duration(days: 1)), end: today.add(const Duration(days: 3)), created: today);
}

Future<void> sync(Repo from, Repo to, String tripId) async => to.ingest(await from.missingFor(tripId, await to.vector(tripId)));

Future<void> all3(List<Repo> rs, String id) async {
  for (var i = 0; i < 2; i++) {
    for (final x in rs) {
      for (final y in rs) {
        if (x != y) await sync(x, y, id);
      }
    }
  }
}

class G {
  G(this.a, this.b, this.c, this.id, this.ma, this.mb, this.mc, this.w);
  final Repo a, b, c;
  final String id;
  final Member ma, mb, mc;
  final Wallet w;
  List<Repo> get all => [a, b, c];
}

/// Аня (гид), Боб и Вика вступили по приглашению с организатором.
Future<G> group() async {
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
  final g = G(a, b, c, id, ma, mb, mc, w);
  await all3(g.all, id);
  return g;
}

Future<Repo> blank(String id, String org) async {
  final d = await phone();
  await d.joinTrip(trip(id)..organizer = org, [], [], 'D', announce: false);
  return d;
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_logic2');
    Repo.docsDir = () async => Directory('${tmp.path}/docs');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('план: правки разных полей не теряются при обратном порядке прихода', () async {
    final g = await group();
    final it = PlanItem(id: newId(), tripId: g.id, day: DateTime.now(), time: '09:00', title: 'Музей');
    await g.a.addPlanItem(it);
    await g.a.editPlanFields(g.id, it.id, {'note': 'N'});
    await Future.delayed(const Duration(milliseconds: 5));
    await g.a.editPlanFields(g.id, it.id, {'title': 'T'});
    final evs = await g.a.missingFor(g.id, {});
    final d = await blank(g.id, g.a.deviceId);
    await d.ingest([...evs.where((e) => e.type != 'plan.edit'), ...evs.where((e) => e.type == 'plan.edit').toList().reversed]);
    final i = (await d.plan(g.id)).single;
    expect((i.title, i.note), ('T', 'N'));
  });

  test('трата: правка названия раньше самой траты — в чате актуальное название', () async {
    final g = await group();
    final aw = g.w.id;
    final ex = Expense(id: newId(), tripId: g.id, title: 'Е1', category: 'food', amountCents: 1000, currency: 'EUR', rate: 1, tripCents: 1000, payerId: g.ma.id, mode: SplitMode.equal, created: DateTime.now(), parts: {aw: 1000});
    await g.a.addExpense(ex, g.ma.id);
    ex.title = 'Е1 исправлено';
    await g.a.editExpenseFull(ex);
    final evs = await g.a.missingFor(g.id, {});
    final d = await blank(g.id, g.a.deviceId);
    await d.ingest([...evs.where((e) => !e.type.startsWith('expense')), ...evs.where((e) => e.type == 'expense.edit2'), ...evs.where((e) => e.type == 'expense')]);
    expect((await d.messages(g.id)).where((m) => m.refId == ex.id).single.text, 'Е1 исправлено');
  });

  test('«Вернул»: записывает должник, получатель или гид; чужой участник — нет', () async {
    final g = await group();
    final bw = (await g.a.bundle(g.id)).member(g.mb.id)!.walletId, cw = (await g.a.bundle(g.id)).member(g.mc.id)!.walletId;
    Transfer tr(String from, String to) => Transfer(id: newId(), tripId: g.id, fromWallet: from, toWallet: to, cents: 500, created: DateTime.now());
    final bad = tr(g.w.id, cw); // между Аней и Викой — записывает Боб
    final byDebtor = tr(bw, cw), byGuide = tr(bw, cw);
    await g.b.addTransfer(bad, 'Аня вернул Вике');
    await g.b.addTransfer(byDebtor, 'Боб вернул Вике');
    await g.a.addTransfer(byGuide, 'гид записал');
    await all3(g.all, g.id);
    for (final r in g.all) {
      final ids = (await r.transfers(g.id)).map((t) => t.id).toSet();
      expect(ids, {byDebtor.id, byGuide.id}, reason: 'у каждого телефона одно и то же');
    }
  });

  test('чужой телефон: сообщение «от имени» и чужая запись member не занимают место участника без телефона', () async {
    final a = await phone(), b = await phone(), c = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    final wk = Wallet(id: newId(), tripId: id, name: 'k');
    final kate = Member(id: newId(), tripId: id, name: 'Катя', isChild: false, walletId: wk.id);
    final wl = Wallet(id: newId(), tripId: id, name: 'l');
    final lena = Member(id: newId(), tripId: id, name: 'Лена', isChild: false, walletId: wl.id);
    await a.createTrip(trip(id), [w, wk, wl], [ma, kate, lena]);
    final org = a.deviceId;
    final roster = [
      Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id),
      Member(id: kate.id, tripId: id, name: 'Катя', isChild: false, walletId: wk.id),
      Member(id: lena.id, tripId: id, name: 'Лена', isChild: false, walletId: wl.id),
    ];
    final wb = Wallet(id: newId(), tripId: id, name: 'b');
    final mb = Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: wb.id, isMe: true, device: b.deviceId);
    await b.joinTrip(trip(id)..organizer = org, [w, wk, wl], roster, 'Боб', newWallet: wb, newMember: mb);
    // Боб пишет «от имени Кати», а запись member объявляет Лену своей
    await b.sendText(Message(id: newId(), tripId: id, authorId: kate.id, kind: MsgKind.text, text: 'я Катя', created: DateTime.now()));
    await b.emitEvent(id, 'member', {'id': lena.id, 'trip_id': id, 'name': 'Лена', 'is_child': 0, 'wallet_id': wl.id, 'device': a.deviceId});
    await sync(b, a, id);
    final ba = await a.bundle(id);
    expect(ba.member(lena.id)!.device, isNull);
    // настоящая Катя занимает своё место
    await c.joinTrip(trip(id)..organizer = org, [w, wk, wl], [roster[0], Member(id: kate.id, tripId: id, name: 'Катя', isChild: false, walletId: wk.id, isMe: true, device: c.deviceId), roster[2]], 'Катя', announce: false);
    await c.emitEvent(id, 'ident', {'member': kate.id, 'device': c.deviceId, 'pub': 'KEY', 'name': 'Катя', 'wallet': {'id': wk.id, 'name': 'k'}});
    await sync(c, a, id);
    expect((await a.bundle(id)).member(kate.id)!.device, c.deviceId);
    expect(await a.notAppliedStats(id), isEmpty);
  });

  test('снятие роли не откатывает правки помощника; результат один у всех при любом порядке', () async {
    final g = await group();
    await g.a.setRole(g.id, g.mb.id, 'assistant');
    await all3(g.all, g.id);
    await Future.delayed(const Duration(milliseconds: 20));
    await g.a.setRole(g.id, g.mb.id, 'member'); // Боб об этом ещё не знает
    await Future.delayed(const Duration(milliseconds: 20));
    final p = PlanItem(id: newId(), tripId: g.id, day: DateTime.now(), time: '09:00', title: 'Рынок');
    await g.b.addPlanItem(p);
    await g.b.putObj(g.id, kMemo, 'mm1', {'title': 'x', 'text': 'y'});
    await g.b.setMeeting((await g.b.bundle(g.id)).trip, 'Боб тут', '10:00', g.mb.id);
    // С: сначала правки Боба, потом снятие роли. Д: наоборот. Е: пачкой в случайном порядке
    final evs = await g.a.missingFor(g.id, {}) + (await g.b.missingFor(g.id, {}));
    final seen = <String>{};
    final all = [for (final e in evs) if (seen.add(e.id)) e];
    final roleDemote = all.where((e) => e.type == 'role').reduce((x, y) => x.ts >= y.ts ? x : y);
    final bobs = all.where((e) => e.device == g.b.deviceId && const {'plan', 'obj', 'meeting'}.contains(e.type)).toList();
    final rest = all.where((e) => e != roleDemote && !bobs.contains(e)).toList();
    final c1 = await blank(g.id, g.a.deviceId), d1 = await blank(g.id, g.a.deviceId);
    await c1.ingest(rest);
    await c1.ingest(bobs);
    expect((await c1.plan(g.id)).length, 1); // пока о снятии неизвестно — применено
    await c1.ingest([roleDemote]);
    await d1.ingest(rest);
    await d1.ingest([roleDemote]);
    await d1.ingest(bobs);
    for (final r in [c1, d1]) {
      expect((await r.plan(g.id)).length, 1);
      expect((await r.objs(g.id, kMemo)).length, 1);
      expect((await r.bundle(g.id)).trip.meetingText, 'Боб тут');
      // но сейчас Боб — участник: кнопок гида у него нет
      expect((await r.roles(g.id)).privileged(g.mb.id), false);
    }
  });

  test('правка незадолго до назначения помощником применяется при любом порядке', () async {
    final g = await group();
    final p = PlanItem(id: newId(), tripId: g.id, day: DateTime.now(), time: '09:00', title: 'Рынок');
    await g.b.addPlanItem(p); // Боб ещё не помощник
    await Future.delayed(const Duration(milliseconds: 20));
    await g.a.setRole(g.id, g.mb.id, 'assistant');
    final all = [...await g.a.missingFor(g.id, {}), ...await g.b.missingFor(g.id, {})];
    final seen = <String>{};
    final list = [for (final e in all) if (seen.add(e.id)) e];
    final role = list.where((e) => e.type == 'role').toList();
    final plan = list.where((e) => e.type == 'plan').toList();
    final rest = list.where((e) => e.type != 'role' && e.type != 'plan').toList();
    final x = await blank(g.id, g.a.deviceId), y = await blank(g.id, g.a.deviceId);
    await x.ingest(rest);
    await x.ingest(plan);
    await x.ingest(role);
    await y.ingest(rest);
    await y.ingest(role);
    await y.ingest(plan);
    expect((await x.plan(g.id)).length, 1);
    expect((await y.plan(g.id)).length, 1);
  });

  Future<void> to11(String p0, String old) async {
    final db = await databaseFactoryFfi.openDatabase(p0);
    for (final e in await db.query('events')) {
      final d = jsonDecode(e['data'] as String) as Map;
      d.remove('_g');
      d.remove('_k');
      await db.update('events', {'device': old, 'data': jsonEncode(d), 'st': 0}, where: 'id = ?', whereArgs: [e['id']]);
    }
    await db.update('kv', {'v': old}, where: "k = 'device_id'");
    await db.delete('kv', where: "k = 'ed25519_seed' OR k = 'apply_ver'");
    await db.delete('dev_keys');
    await db.update('trips', {'organizer': null});
    await db.execute('PRAGMA user_version = 16');
    await db.close();
  }

  test('обновление 1.1→1.2: вступивший офлайн (с публикацией состава) не становится организатором', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [ma]);
    final p0 = path();
    var b = await phone(p0);
    final wb = Wallet(id: newId(), tripId: id, name: 'b');
    final mb = Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: wb.id, isMe: true, device: b.deviceId);
    await b.joinTrip(trip(id), [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб', newWallet: wb, newMember: mb);
    final (ms, ws) = await b.rosterGaps(id);
    await b.publishRoster(id, ms, ws); // как в 1.1: запись member о чужом участнике
    await b.closeDb();
    await to11(p0, 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb');
    b = await phone(p0);
    expect((await b.bundle(id)).trip.organizer, isNull);
    await a.addPlanItem(PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: 'Музей'));
    await sync(a, b, id);
    expect((await b.plan(id)).length, 1);
    expect(await b.isPrivileged(id), isFalse);
  });

  test('исправление: телефон, которому обновление записало организатором себя по ошибке, возвращается в обычное состояние', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [ma]);
    final p0 = path();
    var b = await phone(p0);
    final wb = Wallet(id: newId(), tripId: id, name: 'b');
    final mb = Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: wb.id, isMe: true, device: b.deviceId);
    await b.joinTrip(trip(id), [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб', newWallet: wb, newMember: mb);
    await a.addPlanItem(PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: 'Музей'));
    await sync(a, b, id);
    final bDev = b.deviceId;
    await b.closeDb();
    // 1.2.0 записала организатором себя
    final db = await databaseFactoryFfi.openDatabase(p0);
    await db.update('trips', {'organizer': bDev});
    await db.update('events', {'st': EvSt.pending}, where: "type = 'plan'");
    await db.delete('kv', where: "k = 'org_fix18'");
    await db.close();
    b = await phone(p0);
    expect((await b.bundle(id)).trip.organizer, isNull);
    expect(await b.organizerDevice(id), a.deviceId);
    expect((await b.plan(id)).length, 1);
    // создатель остаётся организатором
    expect((await a.bundle(id)).trip.organizer, a.deviceId);
  });

  test('потеря ключа: копия 1.1 восстановлена после работы в 1.2 — телефон получает новый id и его записи принимаются', () async {
    final a = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [ma]);
    // телефон 1.2 со старым (случайным) id
    final p0 = path();
    await (await phone(p0)).closeDb();
    var db = await databaseFactoryFfi.openDatabase(p0);
    const legacy = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
    await db.update('kv', {'v': legacy}, where: "k = 'device_id'");
    await db.delete('dev_keys');
    await db.close();
    var b = await phone(p0);
    final wb = Wallet(id: newId(), tripId: id, name: 'b');
    final mb = Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: wb.id, isMe: true, device: b.deviceId);
    await b.joinTrip(trip(id)..organizer = a.deviceId, [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб', newWallet: wb, newMember: mb);
    expect(b.deviceId, legacy);
    await b.closeDb();
    final copy = path(); // «копия 1.1»: до дальнейшей работы, без ключа подписи
    File(p0).copySync(copy);
    b = await phone(p0);
    await b.sendText(Message(id: newId(), tripId: id, authorId: mb.id, kind: MsgKind.text, text: 'после копии', created: DateTime.now()));
    await sync(b, a, id);
    expect((await a.messages(id)).any((m) => m.text == 'после копии'), isTrue);
    await b.closeDb();
    db = await databaseFactoryFfi.openDatabase(copy);
    await db.delete('kv', where: "k = 'ed25519_seed'");
    await db.delete('dev_keys');
    await db.close();
    File('$copy.restored').writeAsStringSync('1');
    final r = await phone(copy);
    expect(r.deviceId, legacy);
    // другие присылают нам наши же записи, подписанные потерянным ключом
    await sync(a, r, id);
    final stale = (await a.missingFor(id, {})).where((e) => e.device == legacy).toList();
    await r.ingest(stale);
    expect(r.deviceId, isNot(legacy));
    expect(isKeyDerivedId(r.deviceId), isTrue);
    await r.sendText(Message(id: newId(), tripId: id, authorId: mb.id, kind: MsgKind.text, text: 'с нового id', created: DateTime.now()));
    await sync(r, a, id);
    expect((await a.messages(id)).any((m) => m.text == 'с нового id'), isTrue);
  });

  test('missingFor (отбор в SQL) отдаёт то же, что и полный перебор', () async {
    final g = await group();
    for (var i = 0; i < 6; i++) {
      await g.a.sendText(Message(id: newId(), tripId: g.id, authorId: g.ma.id, kind: MsgKind.text, text: 'a$i', created: DateTime.now()));
      await g.b.sendText(Message(id: newId(), tripId: g.id, authorId: g.mb.id, kind: MsgKind.text, text: 'b$i', created: DateTime.now()));
    }
    await all3(g.all, g.id);
    final full = await g.a.missingFor(g.id, {});
    final va = await g.a.vector(g.id);
    for (final have in <Map<String, int>>[
      {},
      {g.a.deviceId: 3},
      {g.a.deviceId: va[g.a.deviceId]!, g.b.deviceId: 2},
      va,
      {'unknown': 5, g.c.deviceId: 1},
    ]) {
      final got = (await g.a.missingFor(g.id, have)).map((e) => e.id).toSet();
      final want = {for (final e in full) if (e.seq > (have[e.device] ?? 0)) e.id};
      expect(got, want, reason: '$have');
    }
  });

  test('отложенных записей одного телефона не больше предела, беседа не замирает', () async {
    final g = await group();
    // Боб не гид: записи «штабных» объектов навсегда ждут прав
    for (var i = 0; i < 330; i++) {
      await g.b.putObj(g.id, kMemo, 'mm$i', {'title': 'x$i', 'text': 'y'});
    }
    await sync(g.b, g.c, g.id);
    final pend = await g.c.notAppliedStats(g.id);
    expect(pend['obj/${EvSt.pending}'], 300); // предел
    expect(pend['obj/${EvSt.overflow}'], 30); // лишние — «сверх предела»: пересмотр, когда автор получит права
    final sw = Stopwatch()..start();
    await g.c.sendText(Message(id: newId(), tripId: g.id, authorId: g.mc.id, kind: MsgKind.text, text: 'привет', created: DateTime.now()));
    expect(sw.elapsedMilliseconds < 300, isTrue, reason: '${sw.elapsedMilliseconds} мс');
  });

  test('индексы схемы 18 есть и используются', () async {
    final p0 = path();
    final a = await phone(p0);
    await a.closeDb();
    final db = await databaseFactoryFfi.openDatabase(p0);
    final plan1 = (await db.rawQuery("EXPLAIN QUERY PLAN SELECT * FROM events WHERE (sent = 0 OR sent IS NULL) AND (st IS NULL OR st != ${EvSt.rejected}) ORDER BY ts ASC LIMIT 200"))
        .map((r) => r['detail']).join(' ');
    final plan2 = (await db.rawQuery("EXPLAIN QUERY PLAN SELECT 1 FROM events WHERE trip_id = 'x' AND st = ${EvSt.pending} LIMIT 1")).map((r) => r['detail']).join(' ');
    await db.close();
    expect(plan1, contains('events_unsent'));
    expect(plan2, contains('events_pending'));
  });
}
