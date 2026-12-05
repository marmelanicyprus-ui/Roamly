// 1.2.6: смена пояса поездки — точка сбора, пункты другого телефона, вопрос «обратно»; проверка архитектуры
// перед обновлением.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/org.dart';
import 'package:roamly/screens/meeting.dart';
import 'package:roamly/sync/direct.dart';
import 'package:roamly/update/updater.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var _n = 0;
Future<Repo> phone() => Repo.open(path: '${tmp.path}/u${_n++}.db');
Future<void> tick() => Future.delayed(const Duration(milliseconds: 4));
Future<void> sync(Repo from, Repo to, String tripId) async => to.ingest(await from.missingFor(tripId, await to.vector(tripId)));
Future<void> both(Repo a, Repo b, String id) async {
  for (var i = 0; i < 3; i++) {
    await sync(a, b, id);
    await sync(b, a, id);
  }
}

const msk = TripTz(name: 'Europe/Moscow', off: 10800, manual: true);
const bkk = TripTz(name: 'Asia/Bangkok', off: 25200, manual: true);
const tok = TripTz(name: 'Asia/Tokyo', off: 32400, manual: true);

final _orgs = <OrgService>[];

/// Два телефона в одной поездке: Аня — гид, Боб — помощник. Поездка идёт сейчас.
Future<(Repo, Repo, OrgService, OrgService, String)> pair() async {
  final a = await phone(), b = await phone();
  final id = newId();
  final now = DateTime.now();
  final d0 = DateTime(now.year, now.month, now.day).subtract(const Duration(days: 1));
  Trip trip() => Trip(id: id, name: 'T', type: TripType.hike, start: d0, end: d0.add(const Duration(days: 5)), created: d0);
  final w = Wallet(id: newId(), tripId: id, name: 'w');
  final ma = Member(id: newId(), tripId: id, name: 'Аня', isChild: false, walletId: w.id, isMe: true, device: a.deviceId);
  await a.createTrip(trip(), [w], [ma]);
  final org = (await a.bundle(id)).trip.organizer;
  final wr = Wallet(id: newId(), tripId: id, name: 'B');
  final mb = Member(id: newId(), tripId: id, name: 'Боб', isChild: false, walletId: wr.id, isMe: true, device: b.deviceId);
  await b.joinTrip(trip()..organizer = org, [w], [Member(id: ma.id, tripId: id, name: 'Аня', isChild: false, walletId: w.id)], 'Боб',
      newWallet: wr, newMember: mb);
  await both(a, b, id);
  await a.setRole(id, mb.id, 'assistant');
  await tick();
  await both(a, b, id);
  final oa = OrgService(a, DirectService(a), serverOn: () => false), ob = OrgService(b, DirectService(b), serverOn: () => false);
  _orgs.addAll([oa, ob]);
  return (a, b, oa, ob, id);
}

/// «Название=ЧЧ:ММ|день» всех пунктов плана в поясе поездки.
Future<List<String>> walls(Repo r, OrgService o, String id) async {
  final tz = await o.tripTz(id);
  return [
    for (final i in await r.plan(id)) '${i.title}=${tripWall(tz, i.when).$2}|${tripWall(tz, i.when).$1.day}',
  ]..sort();
}

Future<int> planEdits(Repo r, String id) async => (await r.timeLog(id)).where((e) => e.type == 'plan.edit').length;

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_ui3');
    Repo.docsDir = () async => Directory('${tmp.path}/docs');
  });
  tearDownAll(() {
    for (final o in _orgs) {
      o.dispose();
    }
    tmp.deleteSync(recursive: true);
  });

  group('точка сбора при смене пояса', () {
    for (final shift in [5, -5, 3]) {
      test('«09:00» и срок после сбора сохраняются, сдвиг $shift ч', () {
        final here = DateTime.now().timeZoneOffset.inSeconds;
        final a = TripTz(name: 'UTC+X', off: here + 2 * 3600, manual: true);
        final b = TripTz(name: 'UTC+Y', off: here + (2 + shift) * 3600, manual: true);
        final d = DateTime(2027, 1, 8);
        final at = tripMoment(a, d, '09:00');
        final t = Trip(id: 't', name: 'x', type: TripType.hike, start: d, end: d.add(const Duration(days: 3)), created: d)
          ..meetingText = 'Причал'
          ..meetingTime = '09:00'
          ..meetingUntil = at + 3600 * 1000;
        final until = retimeMeetingUntil(t, a, b)!;
        expect(until - t.meetingUntil, -shift * 3600 * 1000, reason: 'сбор сдвигается на разницу поясов');
        t.meetingUntil = until;
        final m = meetingAt(t, b)!;
        expect(hhmm(tripWallClock(b, m)), '09:00');
        expect(tripWallClock(b, m).day, 8, reason: 'день сбора тот же');
        expect(until - m.millisecondsSinceEpoch, 3600 * 1000, reason: '«висит» столько же после сбора');
      });
    }

    test('нет точки сбора или времени — нечего двигать', () {
      final d = DateTime(2027, 1, 8);
      final t = Trip(id: 't', name: 'x', type: TripType.hike, start: d, end: d, created: d);
      expect(retimeMeetingUntil(t, msk, bkk), isNull);
      t.meetingText = 'Причал';
      expect(retimeMeetingUntil(t, msk, bkk), isNull);
    });

    test('changeTripTz двигает «висит до» у всех', () async {
      final (a, b, oa, ob, id) = await pair();
      await oa.setTripTz(id, msk);
      await tick();
      final d = DateTime(2027, 1, 8);
      final at = tripMoment(msk, d, '09:00');
      await a.setMeeting((await a.bundle(id)).trip, 'Причал', '09:00', null, until: at + 3600000);
      await tick();
      await oa.changeTripTz(await a.bundle(id), bkk);
      await tick();
      await both(a, b, id);
      await ob.fixTzLag(id);
      for (final r in [a, b]) {
        final t = (await r.bundle(id)).trip;
        expect(t.meetingUntil, at + 3600000 - 4 * 3600000);
        expect(hhmm(tripWallClock(bkk, meetingAt(t, bkk)!)), '09:00');
      }
    });
  });

  group('пункты другого телефона и смена пояса', () {
    test('пункт, добавленный помощником до получения смены, не уезжает; повторов нет', () async {
      final (a, b, oa, ob, id) = await pair();
      await oa.setTripTz(id, msk);
      await tick();
      await both(a, b, id);
      final d = DateTime(2027, 1, 8);
      await a.addPlanItem(PlanItem(id: newId(), tripId: id, day: d, time: '09:00', title: 'A09', at: tripMoment(msk, d, '09:00')));
      await tick();
      await b.addPlanItem(PlanItem(id: newId(), tripId: id, day: d, time: '12:00', title: 'B12', at: tripMoment(msk, d, '12:00')));
      await tick();
      await sync(b, a, id); // B12 гид уже видит — пересчитает сам
      await oa.changeTripTz(await a.bundle(id), bkk);
      await tick();
      // помощник ещё не знает о смене: пункт и точка сбора — по старому поясу
      await b.addPlanItem(PlanItem(id: newId(), tripId: id, day: d, time: '14:00', title: 'B14', at: tripMoment(msk, d, '14:00')));
      await tick();
      final mAt = tripMoment(msk, d, '18:00');
      await b.setMeeting((await b.bundle(id)).trip, 'Кафе', '18:00', null, until: mAt + 3600000);
      await tick();
      await both(a, b, id);
      await ob.fixTzLag(id);
      await oa.fixTzLag(id);
      await tick();
      await both(a, b, id);
      const want = ['A09=09:00|8', 'B12=12:00|8', 'B14=14:00|8'];
      expect(await walls(a, oa, id), want);
      expect(await walls(b, ob, id), want);
      for (final r in [a, b]) {
        final t = (await r.bundle(id)).trip;
        expect(hhmm(tripWallClock(bkk, meetingAt(t, bkk)!)), '18:00');
        expect(t.meetingUntil, mAt + 3600000 - 4 * 3600000);
      }
      // сходимость: повторные проходы на обоих телефонах ничего не пишут
      final ea = await planEdits(a, id), eb = await planEdits(b, id);
      expect(ea, eb);
      await a.setSetting('tz_fix:$id', '');
      await b.setSetting('tz_fix:$id', '');
      expect(await oa.fixTzLag(id), 0);
      expect(await ob.fixTzLag(id), 0);
      await both(a, b, id);
      expect(await planEdits(a, id), ea);
      expect(await planEdits(b, id), eb);
      expect(await walls(a, oa, id), want);
    });

    test('своя смена пояса не пересчитывает дважды; туда-обратно возвращает моменты', () async {
      final (a, b, oa, _, id) = await pair();
      await oa.setTripTz(id, msk);
      await tick();
      final d = DateTime(2027, 1, 8);
      for (final h in ['09:00', '18:30', '23:30']) {
        await a.addPlanItem(PlanItem(id: newId(), tripId: id, day: d, time: h, title: 'i$h', at: tripMoment(msk, d, h)));
      }
      final before = (await a.plan(id)).map((i) => '${i.title} ${i.at}').toList()..sort();
      await oa.changeTripTz(await a.bundle(id), bkk);
      await tick();
      await a.setSetting('tz_fix:$id', '');
      expect(await oa.fixTzLag(id), 0);
      expect(await walls(a, oa, id), ['i09:00=09:00|8', 'i18:30=18:30|8', 'i23:30=23:30|8']);
      await oa.changeTripTz(await a.bundle(id), msk);
      await tick();
      expect((await a.plan(id)).map((i) => '${i.title} ${i.at}').toList()..sort(), before);
      await both(a, b, id);
    });

    test('две смены вперемешку: побеждает один пояс, «ЧЧ:ММ» те же у обоих', () async {
      final (a, b, oa, ob, id) = await pair();
      await oa.setTripTz(id, msk);
      await tick();
      final d = DateTime(2027, 1, 8);
      for (final h in ['09:00', '10:00', '11:00']) {
        await a.addPlanItem(PlanItem(id: newId(), tripId: id, day: d, time: h, title: 'i$h', at: tripMoment(msk, d, h)));
        await tick();
      }
      await both(a, b, id);
      // помощник меняет пояс первым, но его правки пунктов «позже» правок гида: гид — вторым, а пункты правит раньше
      await ob.setTripTz(id, tok); // смена помощника (раньше по времени)
      await tick();
      await oa.changeTripTz(await a.bundle(id), bkk); // гид: смена и пересчёт (позже — пояс его)
      await tick();
      // помощник досчитывает свою смену уже после гида: его правки времени новее, но от пояса Токио
      for (final i in await b.plan(id)) {
        final (dd, hm) = tripWall(msk, i.when);
        await b.editPlanFields(id, i.id, {'at': tripMoment(tok, dd, hm), 'day': dd.millisecondsSinceEpoch, 'time': hm});
      }
      await tick();
      await both(a, b, id);
      await oa.fixTzLag(id);
      await ob.fixTzLag(id);
      await tick();
      await both(a, b, id);
      await oa.fixTzLag(id);
      await ob.fixTzLag(id);
      await both(a, b, id);
      expect((await oa.tripTz(id)).name, 'Asia/Bangkok');
      expect((await ob.tripTz(id)).name, 'Asia/Bangkok');
      const want = ['i09:00=09:00|8', 'i10:00=10:00|8', 'i11:00=11:00|8'];
      expect(await walls(a, oa, id), want);
      expect(await walls(b, ob, id), want);
    });
  });

  group('вопрос «Обновить часовой пояс поездки?»', () {
    test('пояс только что выбрал другой помощник — «обратно» не предлагаем', () async {
      final (a, b, oa, ob, id) = await pair();
      final here = DateTime.now().timeZoneOffset.inSeconds;
      final other = TripTz(name: utcLabel(here + 7200), off: here + 7200, manual: true);
      // гид сам выбрал пояс, а телефон в другом — спрашиваем
      await oa.setTripTz(id, other);
      await tick();
      expect(await oa.tzMoveOffer(await a.bundle(id)), here);
      await both(a, b, id);
      // помощник (его телефон «переехал») ставит свой пояс — у гида, который пояс телефона не менял, вопроса нет
      await tick();
      final his = TripTz(name: utcLabel(here + 10800), off: here + 10800, manual: true);
      await ob.changeTripTz(await b.bundle(id), his);
      await tick();
      await both(a, b, id);
      expect(await oa.tzMoveOffer(await a.bundle(id)), isNull);
      expect(await oa.tzMoveOffer(await a.bundle(id)), isNull, reason: 'и при следующем открытии тоже');
      // «Не менять» у самого помощника: пока телефон в том же поясе — не спрашиваем
      expect(await ob.tzMoveOffer(await b.bundle(id)), here);
      await ob.declineTzMove(id);
      expect(await ob.tzMoveOffer(await b.bundle(id)), isNull);
    });
  });

  group('обновление и архитектура телефона', () {
    test('сборка только для arm64', () {
      expect(apkAbisOf({}), ['arm64-v8a']);
      expect(apkAbisOf({'abis': ['arm64-v8a', 'armeabi-v7a']}), ['arm64-v8a', 'armeabi-v7a']);
      expect(abiSupported('arm64-v8a', apkAbisOf({})), true);
      expect(abiSupported('armeabi-v7a', apkAbisOf({})), false);
      expect(abiSupported('x86_64', apkAbisOf({})), false);
      expect(abiSupported('armeabi-v7a', apkAbisOf({'abis': ['arm64-v8a', 'armeabi-v7a']})), true);
      // архитектуру узнать не удалось — не мешаем
      expect(abiSupported(null, apkAbisOf({})), true);
      expect(abiSupported('', apkAbisOf({})), true);
    });
  });
}
