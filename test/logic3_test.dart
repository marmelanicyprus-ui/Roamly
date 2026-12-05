// Логика данных после повторной проверки 05.12: правка траты по двум отметкам, телефон убранного участника,
// роли без зависимости от часов, «взять роль гида», записи «из будущего», предел отложенных без потерь,
// права на отметки и «билет получен», пересмотр отложенных после обновления, случайные порядки.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/org.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
String path() => '${tmp.path}/l${n++}.db';
Future<Repo> phone([String? p]) => Repo.open(path: p ?? path());
Future<void> tick() => Future.delayed(const Duration(milliseconds: 4));
int now() => DateTime.now().millisecondsSinceEpoch;

Trip trip(String id) {
  final d = DateTime.now();
  final today = DateTime(d.year, d.month, d.day);
  return Trip(id: id, name: 'Тест', type: TripType.hike, start: today.subtract(const Duration(days: 1)), end: today.add(const Duration(days: 3)), created: today);
}

Future<void> sync(Repo from, Repo to, String tripId) async => to.ingest(await from.missingFor(tripId, await to.vector(tripId)));

Future<void> all3(List<Repo> rs, String id) async {
  for (var i = 0; i < 3; i++) {
    for (final x in rs) {
      for (final y in rs) {
        if (x != y) await sync(x, y, id);
      }
    }
  }
}

class G {
  G(this.rs, this.id, this.ms, this.w, this.org);
  final List<Repo> rs; // [0] — гид
  final String id;
  final List<Member> ms;
  final Wallet w;
  final String org;
  Repo get a => rs[0];
  Repo get b => rs[1];
  Repo get c => rs[2];
}

/// Аня (гид) и ещё [count] человек, вступивших по приглашению с организатором.
Future<G> group([int count = 2]) async {
  final a = await phone();
  final id = newId();
  final w = Wallet(id: newId(), tripId: id, name: 'w');
  final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
  await a.createTrip(trip(id), [w], [ma]);
  final org = (await a.bundle(id)).trip.organizer!;
  final rs = [a], ms = [ma];
  for (var i = 0; i < count; i++) {
    final r = await phone();
    final wr = Wallet(id: newId(), tripId: id, name: 'w$i');
    final m = Member(id: newId(), tripId: id, name: 'P$i', isChild: false, walletId: wr.id, isMe: true, device: r.deviceId);
    await r.joinTrip(trip(id)..organizer = org, [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'P$i', newWallet: wr, newMember: m);
    rs.add(r);
    ms.add(m);
  }
  await all3(rs, id);
  return G(rs, id, ms, w, org);
}

Future<Repo> blank(G g) async {
  final d = await phone();
  await d.joinTrip(trip(g.id)..organizer = g.org, [], [], 'Ф', announce: false);
  return d;
}

var _fseq = 1000000000000;

/// Подписанная запись телефона [r] с любым временем (часы телефона врут / изменённый клиент).
/// Номер по умолчанию — заведомо больше настоящих (после неё телефон [r] в обменах по вектору не участвует);
/// [seq] — свой номер, если телефон ещё будет писать.
Future<SyncEvent> forge(Repo r, String tripId, String type, Map<String, dynamic> data, int ts, {int? seq0}) async {
  final d = Map<String, dynamic>.of(data);
  final id = newId();
  final seq = seq0 ?? ++_fseq;
  final u = SyncEvent(id, tripId, r.deviceId, seq, ts, type, d);
  d['_g'] = await r.sign(u.signedBytes());
  d['_k'] = r.signPub;
  return SyncEvent(id, tripId, r.deviceId, seq, ts, type, d);
}

PlanItem pi(String id, String t) => PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '09:00', title: t);

Future<String> state(Repo r, String id) async {
  final b = await r.bundle(id);
  final roles = await r.roles(id);
  return jsonEncode({
    'trip': [b.trip.meetingText, b.trip.finishedAt > 0],
    'roles': [roles.guide, (roles.assistants.toList()..sort())],
    'msgs': ((await r.messages(id)).map((x) => '${x.id}|${x.text}').toList()..sort()),
    'plan': ((await r.plan(id)).map((x) => '${x.id}|${x.title}|${x.done}|${x.note}|${x.time}').toList()..sort()),
    'exp': ((await r.expenses(id)).map((x) => '${x.id}|${x.title}|${x.amountCents}|${(x.parts.entries.map((e) => '${e.key}:${e.value}').toList()..sort())}').toList()..sort()),
    'tr': ((await r.transfers(id)).map((x) => '${x.id}|${x.cents}').toList()..sort()),
    'pins': ((await r.pins(id)).map((x) => x.id).toList()..sort()),
    'members': (b.members.map((x) => '${x.id}|${x.name}|${x.device}').toList()..sort()),
    'objs': [for (final k in [kMemo, kAns]) ...((await r.objs(id, k)).map((o) => '${o.id}|${jsonEncode(o.data)}'))]..sort(),
    'na': (await r.notAppliedStats(id)).entries.map((e) => '${e.key}=${e.value}').toList()..sort(),
  });
}

Future<void> replayRandom(Repo d, List<SyncEvent> all, Random rnd, {int maxBatch = 6}) async {
  final list = all.toList()..shuffle(rnd);
  var i = 0;
  while (i < list.length) {
    final sz = 1 + rnd.nextInt(maxBatch);
    await d.ingest(list.skip(i).take(sz).toList());
    i += sz;
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_logic3');
    Repo.docsDir = () async => Directory('${tmp.path}/docs');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));
  tearDown(() => Repo.clockSkewMs = 0);

  test('трата: правка названия и более поздний пересчёт долей не теряют друг друга при любом порядке', () async {
    final g = await group(1);
    final a = g.a, id = g.id;
    final w2 = g.ms[1].walletId;
    final ex = Expense(id: newId(), tripId: id, title: 'Ужин', category: 'food', amountCents: 3000, currency: 'EUR', rate: 1, tripCents: 3000,
        payerId: g.ms[0].id, mode: SplitMode.equal, created: DateTime.now(), parts: {g.w.id: 1500, w2: 1500});
    await a.addExpense(ex, g.ms[0].id);
    await tick();
    ex.title = 'Ужин в ресторане';
    await a.editExpenseFull(ex);
    await tick();
    ex.parts = {g.w.id: 3000};
    await a.editExpense(ex);
    final all = await a.missingFor(id, {});
    final rest = all.where((e) => !e.type.startsWith('expense')).toList();
    List<SyncEvent> of(String t) => all.where((e) => e.type == t).toList();
    for (final order in [
      ['expense', 'expense.edit', 'expense.edit2'],
      ['expense.edit', 'expense.edit2', 'expense'],
      ['expense.edit2', 'expense', 'expense.edit'],
      ['expense.edit', 'expense', 'expense.edit2'],
    ]) {
      final f = await blank(g);
      await f.ingest(rest);
      for (final t in order) {
        await f.ingest(of(t));
      }
      final e = (await f.expenses(id)).single;
      expect(e.title, 'Ужин в ресторане', reason: '$order');
      expect(e.parts, {g.w.id: 3000}, reason: '$order');
      expect((await f.messages(id)).where((m) => m.refId == ex.id).single.text, 'Ужин в ресторане', reason: '$order');
    }
  });

  test('телефон убранного помощника запоминается, даже если member.del пришёл раньше ident', () async {
    final a = await phone(), m = await phone();
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final wm = Wallet(id: newId(), tripId: id, name: 'wm');
    final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
    await a.createTrip(trip(id), [w], [ma]);
    final org = (await a.bundle(id)).trip.organizer;
    final t0 = now() - 1000;
    final mid = newId();
    final e0 = await forge(a, id, 'wallet', {'id': wm.id, 'trip_id': id, 'name': 'wm'}, t0 + 9);
    final e1 = await forge(a, id, 'member', {'id': mid, 'trip_id': id, 'name': 'Мила', 'is_child': 0, 'wallet_id': wm.id, 'device': null, 'pub': null}, t0 + 10);
    final e2 = await forge(a, id, 'role', {'member': mid, 'role': 'assistant'}, t0 + 20);
    final e3 = await forge(m, id, 'ident', {'member': mid, 'device': m.deviceId, 'pub': null, 'name': 'Мила', 'wallet': {'id': wm.id, 'name': 'wm'}}, t0 + 30);
    final e4 = await forge(m, id, 'plan', {'i': pi(id, 'Мила-помощник').toMap()}, t0 + 40);
    final e5 = await forge(a, id, 'member.del', {'member': mid, 'text': 'Мила убрана'}, t0 + 50);
    final base = await a.missingFor(id, {});
    Future<String> run(List<SyncEvent> order) async {
      final f = await phone();
      await f.joinTrip(trip(id)..organizer = org, [w], [], 'Ф', announce: false);
      await f.ingest(base);
      for (final e in order) {
        await f.ingest([e]);
      }
      return '${(await f.plan(id)).map((p) => p.title)} ${await f.notAppliedStats(id)}';
    }

    final x = await run([e0, e1, e2, e3, e4, e5]);
    expect(x, contains('Мила-помощник'));
    expect(await run([e0, e1, e2, e5, e3, e4]), x);
    expect(await run([e5, e4, e3, e2, e1, e0]), x);
    expect(await run([e4, e5, e0, e1, e3, e2]), x);
  });

  test('роли: помощник с отстающими часами назначает помощника — действует у всех', () async {
    final g = await group(2);
    await g.a.setRole(g.id, g.ms[1].id, 'assistant');
    await all3(g.rs, g.id);
    // часы Боба отстают на час: его запись «раньше» его собственного назначения
    final ev = await forge(g.b, g.id, 'role', {'member': g.ms[2].id, 'role': 'assistant'}, now() - 3600000);
    for (final r in g.rs) {
      await r.ingest([ev]);
      final rl = await r.roles(g.id);
      expect(rl.assistants, {g.ms[1].id, g.ms[2].id});
      expect(rl.guide, g.ms[0].id);
    }
    // а запись Вики, пришедшая раньше её назначения, начинает действовать вместе с ним (порядок прихода не важен)
    final all = await g.a.missingFor(g.id, {});
    final f = await blank(g);
    await f.ingest(all.reversed.toList());
    expect((await f.roles(g.id)).assistants, {g.ms[1].id, g.ms[2].id});
    // участник сам себя не повысит; позднее назначение гида перекрывает его раннюю запись «я гид»
    final self = await forge(g.c, g.id, 'role', {'member': g.ms[2].id, 'role': 'guide'}, now() - 7200000);
    for (final r in [...g.rs, f]) {
      await r.ingest([self]);
      expect((await r.roles(g.id)).guide, g.ms[0].id);
    }
  });

  test('роли: передача гида, прежний гид — помощник, «участник» снимает; случайный порядок даёт то же', () async {
    final g = await group(3);
    final id = g.id, ms = g.ms;
    await g.a.setRole(id, ms[1].id, 'assistant');
    await tick();
    await all3(g.rs, id);
    await g.b.setRole(id, ms[2].id, 'assistant');
    await tick();
    await g.a.setRole(id, ms[3].id, 'guide');
    await tick();
    await all3(g.rs, id);
    await g.rs[3].setRole(id, ms[1].id, 'member');
    await tick();
    await all3(g.rs, id);
    final rl = await g.a.roles(id);
    expect(rl.guide, ms[3].id);
    expect(rl.assistants, {ms[0].id, ms[2].id});
    // Боб снят, но его телефон остаётся доверенным в слое данных [Решено 05.12.2026]
    expect(rl.everDevice(g.b.deviceId), true);
    final all = await g.a.missingFor(id, {});
    final rnd = Random(7);
    for (var k = 0; k < 8; k++) {
      final f = await blank(g);
      await replayRandom(f, all, rnd);
      final x = await f.roles(id);
      expect([x.guide, x.assistants], [rl.guide, rl.assistants]);
    }
  });

  test('запись «из будущего» (больше суток вперёд) не действует, не теряется и применяется, когда время подошло', () async {
    final g = await group(2);
    final id = g.id;
    await g.a.sendText(Message(id: newId(), tripId: id, authorId: g.ms[0].id, kind: MsgKind.text, text: 'я тут', created: DateTime.now()));
    await all3(g.rs, id);
    final far = now() + 3 * 86400000;
    final take = await forge(g.b, id, 'role', {'member': g.ms[1].id, 'role': 'guide', 'take': true}, far);
    final meet = await forge(g.a, id, 'obj', {'id': 'mm1', 'kind': kMemo, 'data': {'title': 'Через три дня'}}, far, seq0: 0);
    for (final r in g.rs) {
      final fresh = await r.ingest([take, meet]);
      expect(fresh, isEmpty); // слушателям (звонки, уведомления) не отдаётся
      expect((await r.roles(id)).guide, g.ms[0].id);
      expect(await r.obj('mm1'), isNull);
      expect((await r.notAppliedStats(id))['obj/${EvSt.future}'], 1);
    }
    // запись хранится и передаётся дальше
    final f = await blank(g);
    await f.ingest(await g.c.missingFor(id, {}));
    expect((await f.notAppliedStats(id))['obj/${EvSt.future}'], 1);
    // гид написал обычную памятку — она не проигрывает записи из будущего
    await g.a.putObj(id, kMemo, 'mm1', {'title': 'Сегодня'});
    await all3([...g.rs, f], id);
    expect((await g.c.obj('mm1'))!.data['title'], 'Сегодня');
    // время подошло (часы ушли вперёд на трое суток) — запись применяется сама при следующем приёме
    Repo.clockSkewMs = 3 * 86400000;
    for (final r in [...g.rs, f]) {
      await r.ingest(const []);
      expect((await r.obj('mm1'))!.data['title'], 'Через три дня');
      expect((await r.notAppliedStats(id)).keys.where((k) => k.endsWith('/${EvSt.future}')), isEmpty);
    }
  });

  test('«взять роль гида»: итог не зависит от того, когда дошли записи гида', () async {
    final g = await group(2);
    final id = g.id;
    final t = now();
    // гид писал 10 часов назад (офлайн), Боб этого не видел и взял роль; потом Боб правит план
    final old = await forge(g.a, id, 'msg',
        {'id': newId(), 'trip_id': id, 'author_id': g.ms[0].id, 'kind': 0, 'text': 'старое', 'created': t - 10 * 3600000, 'channel': 1}, t - 10 * 3600000);
    final take = await forge(g.b, id, 'role', {'member': g.ms[1].id, 'role': 'guide', 'take': true}, t);
    final plan = await forge(g.b, id, 'plan', {'i': pi(id, 'Боб-гид').toMap()}, t + 1);
    final base = await g.a.missingFor(id, {});
    final f1 = await blank(g), f2 = await blank(g), f3 = await blank(g);
    for (final f in [f1, f2, f3]) {
      await f.ingest(base);
    }
    await f1.ingest([take, plan]);
    await f1.ingest([old]);
    await f2.ingest([old]);
    await f2.ingest([take, plan]);
    await f3.ingest([plan, old, take]);
    for (final f in [f1, f2, f3]) {
      // сделанное взявшим роль не зависает и не расходится; гидом остаётся прежний: он не молчал сутки
      expect((await f.plan(id)).map((p) => p.title), ['Боб-гид']);
      expect((await f.roles(id)).guide, g.ms[0].id);
      expect(await f.notAppliedStats(id), isEmpty);
    }
  });

  test('«взять роль гида»: гид молчит сутки — роль переходит; гида нет вовсе — тоже', () async {
    final g = await group(2);
    final id = g.id;
    // все записи гида — «двое суток назад» не подделать, поэтому берём роль записью «через 25 часов» с подведёнными часами
    Repo.clockSkewMs = 25 * 3600000;
    expect(await g.b.canTakeGuide(id), false); // по своим часам Боба гид был в сети только что
    final take = await forge(g.b, id, 'role', {'member': g.ms[1].id, 'role': 'guide', 'take': true}, now() + 25 * 3600000);
    for (final r in g.rs) {
      await r.ingest([take]);
      final rl = await r.roles(id);
      expect(rl.guide, g.ms[1].id);
      expect(rl.assistants, {g.ms[0].id}); // прежний гид — помощник и может вернуть роль
    }
    Repo.clockSkewMs = 0;

    // организатор вышел из поездки: гида нет — взрослый участник берёт роль сразу
    final h = await group(2);
    await h.a.leaveTrip(h.id);
    await all3(h.rs, h.id);
    expect((await h.b.roles(h.id)).guide, isNull);
    expect(await h.b.canTakeGuide(h.id), true);
    await h.b.takeGuideRole(h.id);
    await all3(h.rs, h.id);
    for (final r in [h.b, h.c]) {
      expect((await r.roles(h.id)).guide, h.ms[1].id);
    }
    await h.b.addPlanItem(pi(h.id, 'новый гид'));
    await all3(h.rs, h.id);
    expect((await h.c.plan(h.id)).length, 1);
  });

  test('предел отложенных: записи помощника, пришедшие раньше роли, не теряются', () async {
    final g = await group(1);
    final id = g.id;
    await g.a.setRole(id, g.ms[1].id, 'assistant');
    await all3(g.rs, id);
    for (var i = 0; i < 330; i++) {
      await g.b.addPlanItem(pi(id, 'p$i'));
    }
    await all3(g.rs, id);
    final f = await blank(g);
    final all = await g.a.missingFor(id, {});
    final bs = all.where((e) => e.device == g.b.deviceId).toList();
    for (var i = 0; i < bs.length; i += 50) {
      await f.ingest(bs.skip(i).take(50).toList());
    }
    final st = await f.notAppliedStats(id);
    expect(st['plan/${EvSt.pending}'], 300);
    expect(st['plan/${EvSt.overflow}'], 30);
    await f.ingest(all.where((e) => e.device != g.b.deviceId).toList());
    expect((await f.plan(id)).length, 330);
    expect(await f.notAppliedStats(id), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('отметки гида (mark) — только штаб; «билет получен» — только получатель билета', () async {
    final g = await group(2);
    final id = g.id;
    await g.a.putObj(id, kMark, 'mk:$id:line', {'k': 'line', 'v': 'Сбор в 9'});
    await g.a.putObj(id, kTicket, 'tk:b1:${g.ms[1].id}:0', {'booking': 'b1', 'member': g.ms[1].id, 'to': g.ms[1].id, 'title': 'Рейс'});
    await tick();
    await all3(g.rs, id);
    // Вика (обычный участник, изменённый клиент) переписывает строку гида и отмечает чужой билет
    await g.c.putObj(id, kMark, 'mk:$id:line', {'k': 'line', 'v': 'ВСЕ ОТМЕНЯЕТСЯ'});
    await g.c.putObj(id, kTicketGot, 'tg:tk:b1:${g.ms[1].id}:0', {'t': 'tk:b1:${g.ms[1].id}:0', 'sig': 'x'});
    await all3(g.rs, id);
    expect((await g.a.obj('mk:$id:line'))!.data['v'], 'Сбор в 9');
    expect(await g.a.objs(id, kTicketGot), isEmpty);
    // получатель отмечает сам — принимается, в том числе если отметка пришла раньше самого билета
    await g.b.putObj(id, kTicketGot, 'tg:tk:b1:${g.ms[1].id}:0', {'t': 'tk:b1:${g.ms[1].id}:0', 'sig': 'ok'});
    await all3(g.rs, id);
    expect((await g.a.objs(id, kTicketGot)).single.data['sig'], 'ok');
    final f = await blank(g);
    await f.ingest((await g.a.missingFor(id, {})).reversed.toList());
    expect((await f.objs(id, kTicketGot)).single.data['sig'], 'ok');
    expect((await f.obj('mk:$id:line'))!.data['v'], 'Сбор в 9');
  });

  test('после обновления отложенные записи пересматриваются во всех беседах', () async {
    final p0 = path();
    var a = await phone(p0);
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    await a.createTrip(trip(id), [w], [Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId)]);
    final item = pi(id, 'пункт');
    await a.addPlanItem(item);
    await a.closeDb();
    // как после прежней версии: запись осталась «отложенной» по старым правилам, версия правил — прежняя
    final db = await databaseFactoryFfi.openDatabase(p0);
    await db.execute("UPDATE events SET st = ${EvSt.pending} WHERE type = 'plan'");
    await db.execute('DELETE FROM plan_items');
    await db.execute("UPDATE kv SET v = '17' WHERE k = 'apply_ver'");
    await db.close();
    a = await phone(p0);
    expect((await a.plan(id)).single.title, 'пункт');
    expect(await a.notAppliedStats(id), isEmpty);
  });

  test('две отмены одного перевода: одна строка с одним текстом при любом порядке; правка удалённого не висит', () async {
    final g = await group(2);
    final id = g.id;
    final tr = Transfer(id: newId(), tripId: id, fromWallet: g.ms[1].walletId, toWallet: g.w.id, cents: 500, created: DateTime.now());
    await g.b.addTransfer(tr, 'Боб вернул 5');
    await tick();
    await all3(g.rs, id);
    await g.a.deleteTransfer(id, tr.id, 'отмена от Ани');
    await tick();
    await g.b.deleteTransfer(id, tr.id, 'отмена от Боба');
    await all3(g.rs, id);
    String line(List<Message> l) => l.where((m) => m.id == 'm-del-${tr.id}').map((m) => m.text).join('|');
    for (final r in g.rs) {
      expect(line(await r.messages(id)), 'отмена от Ани');
      expect((await r.messages(id)).where((m) => m.text.startsWith('отмена')).length, 1);
    }
    // обычный участник (не автор) правит план-пункт, которого ещё нет, потом пункт удаляют: запись не остаётся отложенной
    final item = pi(id, 'временный');
    await g.a.addPlanItem(item);
    await tick();
    await g.a.editPlanFields(id, item.id, {'note': 'x'});
    await tick();
    await g.a.deletePlanItem(item.id);
    final all = await g.a.missingFor(id, {});
    final f = await blank(g);
    await f.ingest(all.where((e) => e.type == 'plan.edit').toList());
    expect((await f.notAppliedStats(id))['plan.edit/${EvSt.pending}'], 1);
    await f.ingest(all.where((e) => e.type != 'plan.edit' && e.type != 'plan').toList());
    expect(await f.notAppliedStats(id), isEmpty);
  });

  test('отдача соседу: записи телефона идут по его номерам, даже если часы переводили назад', () async {
    final g = await group(1);
    final id = g.id;
    final t = now();
    // номера растут, а время убывает (часы Боба перевели назад)
    final evs = [
      for (var i = 0; i < 6; i++)
        await forge(g.b, id, 'msg', {'id': newId(), 'trip_id': id, 'author_id': g.ms[1].id, 'kind': 0, 'text': 'm$i', 'created': t - i * 60000, 'channel': 0}, t - i * 60000),
    ];
    await g.a.ingest(evs);
    final out = (await g.a.missingFor(id, {})).where((e) => e.device == g.b.deviceId && e.seq >= evs.first.seq).toList();
    expect(out.map((e) => e.seq), evs.map((e) => e.seq));
    // передача оборвалась после первой записи — остальные всё равно будут запрошены
    final f = await blank(g);
    final all = await g.a.missingFor(id, {});
    final cut = all.indexWhere((e) => e.id == evs.first.id);
    await f.ingest(all.take(cut + 1).toList());
    await sync(g.a, f, id);
    expect((await f.messages(id)).where((m) => m.text.startsWith('m')).length, 6);
  });

  // Случайные операции на четырёх телефонах с частичными обменами: живые телефоны сходятся, новый телефон,
  // получивший те же записи в случайном порядке, приходит к тому же состоянию (включая состояние записей).
  Future<void> fuzz(int seed, {bool leave = false}) async {
    final rnd = Random(seed);
    final g = await group(3);
    final id = g.id, rs = g.rs;
    final mem = {for (var i = 0; i < rs.length; i++) rs[i]: g.ms[i]};
    final wallets = [for (final m in g.ms) m.walletId];
    await g.a.setRole(id, g.ms[1].id, 'assistant');
    await tick();
    await all3(rs, id);
    T pick<T>(List<T> l) => l[rnd.nextInt(l.length)];
    for (var step = 0; step < 70; step++) {
      final r = pick(rs);
      final me = mem[r]!;
      try {
        switch (rnd.nextInt(24)) {
          case 0 || 1:
            await r.sendText(Message(id: newId(), tripId: id, authorId: me.id, kind: MsgKind.text, text: 't$step', created: DateTime.now(), channel: rnd.nextInt(2)));
          case 2:
            final l = (await r.messages(id)).where((m) => m.authorId == me.id && m.kind == MsgKind.text).toList();
            if (l.isNotEmpty) await r.editMessage(pick(l), 'ed$step');
          case 3:
            final l = (await r.messages(id)).where((m) => m.kind == MsgKind.text).toList();
            if (l.isNotEmpty) await r.deleteMessage(pick(l));
          case 4 || 5:
            await r.addPlanItem(PlanItem(id: newId(), tripId: id, day: DateTime.now(), time: '0${rnd.nextInt(9)}:00', title: 'pl$step'));
          case 6 || 7:
            final ps = await r.plan(id);
            if (ps.isNotEmpty) await r.editPlanFields(id, pick(ps).id, {pick(['title', 'note', 'time', 'link']): 'v$step'});
          case 8:
            final ps = await r.plan(id);
            if (ps.isNotEmpty) await r.togglePlanItem(pick(ps));
          case 9:
            final ps = await r.plan(id);
            if (ps.isNotEmpty && rnd.nextInt(3) == 0) await r.deletePlanItem(pick(ps).id);
          case 10 || 11:
            final cents = 100 * (1 + rnd.nextInt(50));
            final ws = (wallets.toList()..shuffle(rnd)).take(2 + rnd.nextInt(2)).toList();
            await r.addExpense(
                Expense(id: newId(), tripId: id, title: 'e$step', category: 'food', amountCents: cents, currency: 'EUR', rate: 1, tripCents: cents,
                    payerId: me.id, mode: SplitMode.equal, created: DateTime.now(), parts: {for (final x in ws) x: cents ~/ ws.length}),
                me.id);
          case 12:
            final es = await r.expenses(id);
            if (es.isNotEmpty) {
              final e = pick(es);
              e.title = 'ee$step';
              e.parts = {wallets[0]: e.amountCents ~/ 2, wallets[1]: e.amountCents - e.amountCents ~/ 2};
              await r.editExpenseFull(e);
            }
          case 13:
            final es = await r.expenses(id);
            if (es.isNotEmpty) {
              final e = pick(es);
              e.parts = {wallets[2]: e.amountCents};
              await r.editExpense(e);
            }
          case 14:
            final es = await r.expenses(id);
            if (es.isNotEmpty && rnd.nextInt(2) == 0) await r.deleteExpense(pick(es).id);
          case 15:
            await r.addTransfer(
                Transfer(id: newId(), tripId: id, fromWallet: me.walletId, toWallet: pick(wallets.where((x) => x != me.walletId).toList()), cents: 100 + step, created: DateTime.now()),
                'tr$step');
          case 16:
            final ts = await r.transfers(id);
            if (ts.isNotEmpty) await r.deleteTransfer(id, pick(ts).id, 'отмена$step');
          case 17:
            await r.putObj(id, kMemo, 'mm${rnd.nextInt(4)}', {'title': 'm$step', 'text': 'x'});
          case 18:
            await r.delObj(id, kMemo, 'mm${rnd.nextInt(4)}');
          case 19:
            await r.putObj(id, kAns, 'an${rnd.nextInt(3)}:${me.id}', {'member': me.id, 'v': step});
          case 20:
            await r.setRole(id, pick(g.ms.skip(1).toList()).id, pick(['assistant', 'member', 'member']));
          case 21:
            await r.setMeeting((await r.bundle(id)).trip, 'M$step', '10:00', me.id);
          case 22:
            await r.addPin(id, authorId: me.id, authorName: 'x', lat: 1, lng: 2, text: 'p$step', until: now() + 999999);
          case 23:
            if (leave && r == rs[3] && rnd.nextInt(8) == 0) await r.leaveTrip(id);
        }
      } catch (_) {} // интерфейс не дал бы — пропускаем
      await tick();
      for (var j = rnd.nextInt(4); j > 0; j--) {
        final x = pick(rs), y = pick(rs);
        if (x != y) await sync(x, y, id);
      }
    }
    await all3(rs, id);
    final live = leave ? rs.take(3).toList() : rs;
    final ref = await state(g.a, id);
    for (final r in live) {
      expect(await state(r, id), ref, reason: 'сид $seed: живые телефоны расходятся');
    }
    final all = await g.a.missingFor(id, {});
    for (var k = 0; k < 4; k++) {
      final f = await blank(g);
      await replayRandom(f, all, rnd, maxBatch: 1 + rnd.nextInt(40));
      expect(await state(f, id), ref, reason: 'сид $seed: новый телефон, случайный порядок №$k');
    }
  }

  test('случайные операции и порядки: все телефоны сходятся', () async {
    for (final s in [12, 21, 33, 38]) {
      await fuzz(s);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('случайные операции и порядки с выходом участника', () async {
    for (final s in [34, 43]) {
      await fuzz(s, leave: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
