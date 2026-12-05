// Экраны 1.2 (вторая проверка): логика, которую можно проверить без экрана.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/forms_ui.dart' show passportFieldValue;
import 'package:roamly/org/funds_ui.dart' show fundPayer;
import 'package:roamly/org/org.dart';
import 'package:roamly/sync/direct.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;

Member mem(String id, {bool child = false, String? device}) => Member(id: id, tripId: 't', name: id, isChild: child, walletId: 'w$id', device: device);

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_ui2');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('«Заполнить из паспорта»: телефон, номер брони и срок оплаты паспортом не заполняются', () {
    final k = {'number': '75 1234567', 'surname': 'Иванов', 'given': 'Анна', 'birth': '01.02.1990', 'expiry': '03.04.2030', 'nationality': 'RUS'};
    expect(passportFieldValue('Номер телефона', k), isNull);
    expect(passportFieldValue('Номер брони', k), isNull);
    expect(passportFieldValue('Срок оплаты', k), isNull);
    expect(passportFieldValue('Имя контакта для экстренной связи', k), isNull);
    expect(passportFieldValue('username', k), isNull);
    expect(passportFieldValue('Номер паспорта', k), '75 1234567');
    expect(passportFieldValue('Срок действия паспорта', k), '03.04.2030');
    expect(passportFieldValue('Дата рождения', k), '01.02.1990');
    expect(passportFieldValue('Гражданство', k), 'RUS');
    expect(passportFieldValue('Фамилия', k), 'Иванов');
    expect(passportFieldValue('Имя', k), 'Анна Иванов');
    expect(passportFieldValue('Фамилия и имя', k), 'Анна Иванов');
    expect(passportFieldValue('Name as in passport', k), 'Анна Иванов');
  });

  test('сбор: ребёнок, выбывший и получатель не «должны»', () {
    final f = Fund(title: 'Аванс', to: 'g', cents: 1000);
    final withKids = Fund(title: 'Аванс', to: 'g', cents: 1000, child: 500);
    final now = DateTime.now().millisecondsSinceEpoch;
    expect(fundPayer(f, mem('g')), false);
    expect(fundPayer(f, mem('a')), true);
    expect(fundPayer(f, mem('k', child: true)), false);
    expect(fundPayer(withKids, mem('k', child: true)), true);
    expect(fundPayer(f, mem('a'), left: now - 1000, now: now), false);
    expect(fundPayer(f, mem('a'), left: now + 86400000, now: now), true);
  });

  test('права: гид и помощник определяются по телефону, даже если у гида нет строки участника', () {
    final r = Roles('g', {'h'}, devOf: {'g': 'dev-g', 'h': 'dev-h'});
    expect(r.privilegedDevice('dev-g'), true);
    expect(r.privilegedDevice('dev-h'), true);
    expect(r.privilegedDevice('dev-x'), false);
    final noGuideRow = Roles(null, {}, orgDevice: 'dev-org');
    expect(noGuideRow.privilegedDevice('dev-org'), true);
  });

  test('ответы и записи на активности читаются за один проход и совпадают с поштучными', () async {
    final repo = await Repo.open(path: '${tmp.path}/u${n++}.db');
    final id = newId();
    final w = Wallet(id: newId(), tripId: id, name: 'w');
    final me = Member(id: newId(), tripId: id, name: 'Гид', isChild: false, walletId: w.id, isMe: true, device: repo.deviceId);
    final d = DateTime(2027, 1, 8);
    await repo.createTrip(Trip(id: id, name: 'T', type: TripType.hike, start: d, end: d.add(const Duration(days: 3)), created: d), [w], [me]);
    final org = OrgService(repo, DirectService(repo), serverOn: () => false);
    await repo.putObj(id, kAns, 'a1', {'form': 'f1', 'member': me.id, 'values': {}});
    await repo.putObj(id, kAns, 'a2', {'form': 'f2', 'member': me.id, 'values': {}});
    await repo.putObj(id, kSign, 's1', {'plan': 'p1', 'member': me.id, 'status': 'in', 'joined': 1});
    final byForm = await org.answeredByAll(id);
    expect(byForm['f1'], await org.answeredBy(id, 'f1'));
    expect(byForm['f2'], {me.id});
    expect(byForm['f3'], isNull);
    final all = await org.signsAll(id);
    final one = await org.signsOf(id, 'p1');
    expect(all['p1']!.$1.length, one.$1.length);
    expect(all['p1']!.$1.single.memberId, me.id);
    expect(all['p2'], isNull);
  });
}
