// 1.2: вкладка «Гид» — запись участника, гид не адресат своих запросов, единицы распределения отдельными объектами, лист ожидания.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/org.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
Future<Repo> phone() => Repo.open(path: '${tmp.path}/g${n++}.db');

Trip trip(String id) {
  final d = DateTime(2027, 1, 8);
  return Trip(id: id, name: 'Патагония', type: TripType.hike, start: d, end: d.add(const Duration(days: 10)), created: d);
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_guide2');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  /// Гид (g) и участник (u) в одной поездке; u принял записи гида.
  Future<(Repo, Repo, String, Member, Member)> pair() async {
    final g = await phone(), u = await phone();
    final id = newId();
    final w1 = Wallet(id: newId(), tripId: id, name: 'Гид'), w2 = Wallet(id: newId(), tripId: id, name: 'Петя');
    final guide = Member(id: newId(), tripId: id, name: 'Гид', isChild: false, walletId: w1.id, isMe: true, device: g.deviceId);
    final petya = Member(id: newId(), tripId: id, name: 'Петя', isChild: false, walletId: w2.id, device: u.deviceId);
    await g.createTrip(trip(id), [w1, w2], [guide, petya]);
    await u.joinTrip(trip(id), [w1, w2], [Member(id: guide.id, tripId: id, name: 'Гид', isChild: false, walletId: w1.id, device: g.deviceId), petya..isMe = true], 'Петя', announce: false);
    await u.ingest(await g.missingFor(id, {}));
    return (g, u, id, guide, petya);
  }

  test('запись: участник записывается сам, чужую запись за другого телефон не принимает', () async {
    final (g, u, id, guide, petya) = await pair();
    await g.putObj(id, kSignup, Signup.idFor('plan1'), Signup(planId: 'plan1', cap: 5).toJson());
    await u.ingest(await g.missingFor(id, {}));
    expect((await u.objs(id, kSignup)).length, 1);
    // Петя записывает себя
    await u.putObj(id, kSign, Sign.idFor('plan1', petya.id), Sign(planId: 'plan1', memberId: petya.id, joined: 10).toJson());
    // и пробует записать за гида
    await u.putObj(id, kSign, Sign.idFor('plan1', guide.id), Sign(planId: 'plan1', memberId: guide.id, joined: 11).toJson());
    await g.ingest(await u.missingFor(id, {}));
    final signs = [for (final o in await g.objs(id, kSign)) Sign.fromJson(o.data).memberId];
    expect(signs, contains(petya.id));
    expect(signs, isNot(contains(guide.id)));
    // участник не может сам создать запись на активность (штабной объект)
    await u.putObj(id, kSignup, Signup.idFor('plan2'), Signup(planId: 'plan2', cap: 1).toJson());
    await g.ingest(await u.missingFor(id, {}));
    expect((await g.objs(id, kSignup)).length, 1);
  });

  test('гид и помощники не адресаты своих запросов, пока не отмечено «и мне тоже»', () {
    final f = FormDef(title: 'Паспорт');
    const staff = {'guide', 'asst'};
    expect(f.isFor('guide', {}, staff: staff), false);
    expect(f.isFor('asst', {}, staff: staff), false);
    expect(f.isFor('petya', {}, staff: staff), true);
    f.staffToo = true;
    expect(f.isFor('guide', {}, staff: staff), true);
    // выбранных поимённо спрашиваем всегда
    final some = FormDef(title: 'Права', to: 'some', some: ['guide']);
    expect(some.isFor('guide', {}, staff: staff), true);
    // старшие в распределениях
    final lead = FormDef(title: 'Права', to: 'leaders');
    expect(lead.isFor('petya', {'petya'}, staff: staff), true);
    expect(lead.isFor('anna', {'petya'}, staff: staff), false);
  });

  test('единицы распределения — отдельные объекты: правки двух людей в разных единицах не затирают друг друга', () async {
    final (g, u, id, _, petya) = await pair();
    await g.setRole(id, petya.id, 'assistant');
    await u.ingest(await g.missingFor(id, {}));
    final a = Alloc(name: 'Машины', type: 'Машины', units: [Unit(id: 'u1', name: 'Машина 1', cap: 4), Unit(id: 'u2', name: 'Машина 2', cap: 4)]);
    await g.putObj(id, kAlloc, a.id, a.toHeadJson());
    for (var i = 0; i < a.units.length; i++) {
      await g.putObj(id, kAlloc, Alloc.unitObjId(a.id, a.units[i].id), Alloc.unitObjData(a.id, a.units[i], i));
    }
    await u.ingest(await g.missingFor(id, {}));
    // гид правит первую машину, помощник — вторую, одновременно
    final u1 = Unit(id: 'u1', name: 'Машина 1', cap: 4, members: ['x']);
    final u2 = Unit(id: 'u2', name: 'Машина 2', cap: 4, members: ['y']);
    await g.putObj(id, kAlloc, Alloc.unitObjId(a.id, 'u1'), Alloc.unitObjData(a.id, u1, 0));
    await u.putObj(id, kAlloc, Alloc.unitObjId(a.id, 'u2'), Alloc.unitObjData(a.id, u2, 1));
    await g.ingest(await u.missingFor(id, {}));
    await u.ingest(await g.missingFor(id, {}));
    for (final r in [g, u]) {
      final got = Alloc.assemble(await r.objs(id, kAlloc));
      expect(got.length, 1);
      expect(got.first.units.map((x) => x.id), ['u1', 'u2']);
      expect(got.first.units[0].members, ['x']);
      expect(got.first.units[1].members, ['y']);
      expect(got.first.legacy, false);
    }
    // единица удаляется отдельно
    await g.delObj(id, kAlloc, Alloc.unitObjId(a.id, 'u2'));
    expect(Alloc.assemble(await g.objs(id, kAlloc)).first.units.map((x) => x.id), ['u1']);
  });

  test('старое распределение с единицами внутри читается, а единицы-объекты перекрывают его', () async {
    final (g, _, id, _, _) = await pair();
    final old = Alloc(name: 'Номера', units: [Unit(id: 'a', name: '1'), Unit(id: 'b', name: '2')]);
    await g.putObj(id, kAlloc, old.id, old.toJson());
    var got = Alloc.assemble(await g.objs(id, kAlloc)).first;
    expect(got.legacy, true);
    expect(got.units.length, 2);
    await g.putObj(id, kAlloc, Alloc.unitObjId(old.id, 'b'), Alloc.unitObjData(old.id, Unit(id: 'b', name: '2А', cap: 2), 1));
    got = Alloc.assemble(await g.objs(id, kAlloc)).first;
    expect(got.units.map((x) => x.name), ['1', '2А']);
  });

  test('лист ожидания: по времени записи, при равенстве — одинаково по id; освободилось место — первый из очереди', () {
    final su = Signup(planId: 'k', cap: 1);
    final s = [
      Sign(planId: 'k', memberId: 'b', joined: 10),
      Sign(planId: 'k', memberId: 'a', joined: 10), // то же время — решает id, а не часы телефона
      Sign(planId: 'k', memberId: 'c', joined: 20),
    ];
    final (ins, wait) = splitSigns(su, s);
    expect(ins.map((x) => x.memberId), ['a']);
    expect(wait.map((x) => x.memberId), ['b', 'c']);
    s.firstWhere((x) => x.memberId == 'a').status = 'out';
    final (ins2, wait2) = splitSigns(su, s);
    expect(ins2.map((x) => x.memberId), ['b']);
    expect(wait2.map((x) => x.memberId), ['c']);
  });
}
