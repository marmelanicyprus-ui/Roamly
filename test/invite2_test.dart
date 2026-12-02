// 1.2: приглашения — QR со ссылкой https, организатор в QR, лимит телефонов, занятое место, падежи.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/i18n.dart';
import 'package:roamly/invite_code.dart';
import 'package:roamly/plural.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;
Future<Repo> phone() => Repo.open(path: '${tmp.path}/i${n++}.db');

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_inv');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  Future<(Repo, String, TripBundle)> make({int adults = 2}) async {
    final a = await phone();
    final id = newId();
    final d = DateTime(2027, 1, 8);
    final t = Trip(id: id, name: 'Кипр', type: TripType.city, start: d, end: d.add(const Duration(days: 5)), created: d);
    final ws = <Wallet>[], ms = <Member>[];
    for (var i = 0; i < adults; i++) {
      final w = Wallet(id: newId(), tripId: id, name: 'Кошелёк: $i');
      ws.add(w);
      ms.add(Member(id: newId(), tripId: id, name: i == 0 ? 'Аня' : 'Пётр$i', isChild: false, walletId: w.id, isMe: i == 0, device: i == 0 ? a.deviceId : null));
    }
    await a.createTrip(t, ws, ms);
    return (a, id, await a.bundle(id));
  }

  test('QR — ссылка https://roamly.rest/j#…, её читает parseInvite; roamly:// тоже', () async {
    final (a, _, b) = await make();
    final web = buildInviteWebLink(b, organizer: a.deviceId, limit: 4);
    expect(web.startsWith('https://roamly.rest/j#'), true);
    final p = parseInvite(web)!;
    expect(p.trip.name, 'Кипр');
    expect(p.trip.type, TripType.city);
    expect(parseInvite('Приглашаю! $web Открой ссылку')!.trip.id, p.trip.id);
    expect(parseInvite(buildInviteLink(b))!.trip.id, p.trip.id);
    expect(parseInvite('https://example.com/x#abc'), null);
  });

  test('организатор в QR: вступивший без интернета не считает организатором себя', () async {
    final (a, id, b) = await make();
    expect(b.trip.organizer, a.deviceId);
    final p = parseInvite(buildInviteWebLink(b, organizer: b.trip.organizer))!;
    expect(p.organizer, a.deviceId);
    final u = await phone();
    await joinInvite(u, p, myName: 'Боб');
    expect(await u.organizerDevice(id), a.deviceId);
    expect(await u.isOrganizer(id), false);
    expect(await a.isOrganizer(id), true);
  });

  test('место с телефоном занять нельзя; «я» из QR считается телефоном; лимит закрывает только новых', () async {
    final (a, _, b) = await make(adults: 4);
    final p = parseInvite(buildInviteWebLink(b, organizer: a.deviceId, limit: 2))!;
    // телефон только у создателя (isMe) — взрослые «по имени» телефонов не считаются
    expect(p.phones, 1);
    final meId = b.members.firstWhere((m) => m.isMe).id;
    expect(inviteJoinBlock(p, meId), 'taken');
    final free = b.members.firstWhere((m) => !m.isMe).id;
    expect(inviteJoinBlock(p, free), null);
    expect(inviteJoinBlock(p, null), null); // 1 + 1 <= 2
    final p2 = parseInvite(buildInviteWebLink(b, organizer: a.deviceId, limit: 1))!;
    expect(inviteJoinBlock(p2, null), 'limit'); // «Меня нет в списке» закрыт
    expect(inviteJoinBlock(p2, free), null); // вписанный организатором вступает
    expect(inviteJoinBlock(p, null), isNull);
    final p0 = parseInvite(buildInviteWebLink(b))!; // старая ссылка — без лимита
    expect(inviteJoinBlock(p0, null), null);
  });

  test('вступление по QR занимает выбранное место, а не создаёт двойника; приглашение из контактов убирается', () async {
    final (a, id, b) = await make(adults: 3);
    final p = parseInvite(buildInviteWebLink(b, organizer: a.deviceId))!;
    final u = await phone();
    await u.savePendingInvite(id, {'link': 'x', 'ts': DateTime.now().millisecondsSinceEpoch});
    final free = b.members.firstWhere((m) => !m.isMe).id;
    await joinInvite(u, p, myName: 'Петя', meId: free, announce: false);
    final ub = await u.bundle(id);
    expect(ub.members.length, 3);
    expect(ub.me!.id, free);
    expect(ub.me!.name, 'Петя');
    expect((await u.pendingInvites()).containsKey(id), false);
  });

  test('удалили и вступили снова: курсор сервера сброшен', () async {
    final (a, id, b) = await make();
    final u = await phone();
    final p = parseInvite(buildInviteWebLink(b, organizer: a.deviceId))!;
    await joinInvite(u, p, myName: 'Боб', announce: false);
    await u.setSetting('roster_ok:$id', '9/9');
    await u.deleteTrip(id);
    expect(await u.hasTrip(id), false);
    await joinInvite(u, p, myName: 'Боб', announce: false);
    expect(await u.hasTrip(id), true);
    expect(await u.getSetting('roster_ok:$id') ?? '', '');
  });

  test('личный чат: имя пригласившего — первый участник', () async {
    final (_, _, b) = await make();
    final p = parseInvite(buildInviteWebLink(b))!;
    expect(p.inviterName, 'Аня');
  });

  test('падежи: участник, участника, участников', () {
    setLanguage('ru');
    expect([for (final k in [1, 2, 4, 5, 11, 12, 14, 21, 22, 25, 101, 111]) membersLabel(k)], [
      '1 участник', '2 участника', '4 участника', '5 участников', '11 участников', '12 участников', '14 участников',
      '21 участник', '22 участника', '25 участников', '101 участник', '111 участников',
    ]);
    expect(phonesLabel(1), '1 телефон');
    expect(phonesLabel(3), '3 телефона');
    expect(phonesLabel(10), '10 телефонов');
  });
}
