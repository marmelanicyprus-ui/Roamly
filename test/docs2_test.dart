// Документы 1.2: очередь и досылка, смена ролей, отзыв, учёт после обрыва, потеря копии, поля и срок.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/docs/doc_recognize.dart';
import 'package:roamly/docs/docs_service.dart';
import 'package:roamly/sync/direct.dart';
import 'package:roamly/sync/nearby_sync.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

late Directory tmp;
var n = 0;

class Phone {
  Phone(this.repo, this.direct, this.docs, this.dir);
  final Repo repo;
  final DirectService direct;
  final DocsService docs;
  final Directory dir;
}

class Net {
  final blobs = <String, Uint8List>{};
  bool online = true;
  int failPutAfter = 1 << 30; // сколько загрузок проходит, потом обрыв
  var puts = 0;
  bool gone = false; // сервер «забыл» копии (404)
}

Future<Phone> phone(Net net) async {
  final repo = await Repo.open(path: '${tmp.path}/d${n++}.db');
  final dir = Directory('${tmp.path}/f${n++}')..createSync();
  final direct = DirectService(repo);
  final docs = DocsService(
    repo,
    direct,
    serverOn: () => net.online,
    timers: false,
    baseDir: () async => dir,
    notify: (t, a, b) async {},
    put: (t, id, body) async {
      if (net.puts++ >= net.failPutAfter) throw TimeoutException('обрыв');
      net.blobs['$t/$id'] = body;
      return 200;
    },
    get: (t, id) async {
      if (net.gone) throw const DocGone();
      return net.blobs['$t/$id'];
    },
    have: (t, id) async => net.blobs.remove('$t/$id'),
  );
  return Phone(repo, direct, docs, dir);
}

Future<void> settle() => Future.delayed(const Duration(milliseconds: 800));

/// Ждать условие (приём и скачивание идут в фоне).
Future<void> until(Future<bool> Function() cond) async {
  for (var i = 0; i < 100; i++) {
    if (await cond()) return;
    await Future.delayed(const Duration(milliseconds: 100));
  }
}

Future<File> file(Phone p, String name) async {
  final f = File('${p.dir.path}/$name.jpg');
  await f.writeAsBytes(List.generate(300, (i) => i % 251));
  return f;
}

/// Обмен записями в обе стороны.
Future<void> sync(String id, List<Repo> rs) async {
  for (var k = 0; k < 2; k++) {
    for (final a in rs) {
      for (final b in rs) {
        if (a != b) await b.ingest(await a.missingFor(id, {}));
      }
    }
  }
}

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_docs2');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  // гид g, участник u, второй участник k (потом помощник)
  Future<({Phone g, Phone u, Phone k, String id, Member mg, Member mu, Member mk, Net net})> setup({bool keys = true}) async {
    final net = Net();
    final g = await phone(net), u = await phone(net), k = await phone(net);
    final id = newId();
    final d = DateTime(2027, 1, 8);
    final trip = Trip(id: id, name: 'Тур', type: TripType.hike, start: d, end: d.add(const Duration(days: 5)), created: d);
    final ws = [for (final nm in ['Гид', 'Ира', 'Костя']) Wallet(id: newId(), tripId: id, name: nm)];
    Member mem(int i, String nm, Phone p, {bool me = false}) => Member(id: newId(), tripId: id, name: nm, isChild: false, walletId: ws[i].id, isMe: me, device: p.repo.deviceId);
    final mg = mem(0, 'Гид', g), mu = mem(1, 'Ира', u), mk = mem(2, 'Костя', k);
    Member copy(Member m, {bool me = false}) => Member(id: m.id, tripId: id, name: m.name, isChild: false, walletId: m.walletId, isMe: me, device: m.device);
    await g.repo.createTrip(trip, ws, [copy(mg, me: true), copy(mu), copy(mk)]);
    await u.repo.joinTrip(trip, ws, [copy(mg), copy(mu, me: true), copy(mk)], 'Ира', announce: false);
    await k.repo.joinTrip(trip, ws, [copy(mg), copy(mu), copy(mk, me: true)], 'Костя', announce: false);
    await sync(id, [g.repo, u.repo, k.repo]);
    if (keys) {
      for (final p in [g, u, k]) {
        await p.direct.ensureIdent(force: true);
      }
      await sync(id, [g.repo, u.repo, k.repo]);
    }
    return (g: g, u: u, k: k, id: id, mg: mg, mu: mu, mk: mk, net: net);
  }

  test('очередь: без связи и без ключа гида документ ждёт и уходит сам', () async {
    final t = await setup(keys: false);
    final d = await t.u.docs.add((await file(t.u, 'p1')).path);
    t.net.online = false;
    var b = await t.u.repo.bundle(t.id);
    final r = await t.u.docs.share(b, [d]);
    expect(r.sent, isEmpty);
    expect(r.waiting, contains('Гид'));
    var st = (await t.u.docs.statusIn(b)).single;
    expect(st.delivered, isEmpty);
    expect(st.reason, DocWait.key); // ключа гида ещё нет
    // появился ключ гида, но нет связи
    await t.g.direct.ensureIdent(force: true);
    await sync(t.id, [t.g.repo, t.u.repo]);
    b = await t.u.repo.bundle(t.id);
    expect((await t.u.docs.statusIn(b)).single.reason, DocWait.net);
    // связь появилась — очередь уходит
    t.net.online = true;
    await t.u.docs.pumpAll();
    st = (await t.u.docs.statusIn(b)).single;
    expect(st.delivered.map((m) => m.name), ['Гид']);
    expect(st.waiting, isEmpty);
    // гид получает и скачивает
    await sync(t.id, [t.g.repo, t.u.repo]);
    await until(() async => t.net.blobs.isEmpty && (await t.g.docs.guideDocs(t.id)).any((d) => d.path != null));
    expect((await t.g.docs.receivedBy(t.id))[t.mu.id], 1);
    final gd = (await t.g.docs.guideDocs(t.id)).single;
    expect(gd.path, isNotNull);
    expect(File(gd.path!).readAsBytesSync().length, 300);
    expect(t.net.blobs, isEmpty); // сервер копию удалил
  });

  test('ключ гида пришёл позже — досылка сама (memberKeyListeners)', () async {
    final t = await setup(keys: false);
    final d = await t.u.docs.add((await file(t.u, 'p1')).path);
    final b = await t.u.repo.bundle(t.id);
    await t.u.docs.share(b, [d]);
    expect((await t.u.docs.statusIn(b)).single.delivered, isEmpty);
    await t.g.direct.ensureIdent(force: true);
    await t.u.repo.ingest(await t.g.repo.missingFor(t.id, {}));
    await settle();
    expect((await t.u.docs.statusIn(await t.u.repo.bundle(t.id))).single.delivered.map((m) => m.name), ['Гид']);
  });

  test('смена ролей: новому помощнику досылается, снятому — отзывается', () async {
    final t = await setup();
    final d = await t.u.docs.add((await file(t.u, 'p1')).path);
    await t.u.docs.share(await t.u.repo.bundle(t.id), [d]);
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    await settle();
    expect(await t.k.docs.guideDocs(t.id), isEmpty); // Костя — обычный участник
    expect((await t.g.docs.guideDocs(t.id)).length, 1);
    // гид назначает Костю помощником
    await t.g.repo.setRole(t.id, t.mk.id, 'assistant');
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    await settle();
    await t.u.docs.pump(t.id);
    var st = (await t.u.docs.statusIn(await t.u.repo.bundle(t.id))).single;
    expect(st.delivered.map((m) => m.name).toSet(), {'Гид', 'Костя'});
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    await settle();
    expect((await t.k.docs.guideDocs(t.id)).length, 1);
    expect((await t.k.docs.receivedBy(t.id))[t.mu.id], 1);
    // снимаем — у Кости удаляется, у гида остаётся
    await t.g.repo.setRole(t.id, t.mk.id, 'member');
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    await settle();
    await t.u.docs.pump(t.id);
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    await settle();
    expect(await t.k.docs.guideDocs(t.id), isEmpty);
    expect((await t.g.docs.guideDocs(t.id)).length, 1);
    st = (await t.u.docs.statusIn(await t.u.repo.bundle(t.id))).single;
    expect(st.delivered.map((m) => m.name), ['Гид']);
  });

  test('отзыв и удаление документа удаляют копию у гида', () async {
    final t = await setup();
    final d = await t.u.docs.add((await file(t.u, 'p1')).path);
    final d2 = await t.u.docs.add((await file(t.u, 'p2')).path);
    final b = await t.u.repo.bundle(t.id);
    await t.u.docs.share(b, [d, d2]);
    await sync(t.id, [t.g.repo, t.u.repo]);
    await until(() async => (await t.g.docs.guideDocs(t.id)).length == 2 && (await t.g.docs.guideDocs(t.id)).every((d) => d.path != null));
    expect((await t.g.docs.guideDocs(t.id)).length, 2);
    final path = (await t.g.docs.guideDocs(t.id)).first.path!;
    await t.u.docs.unshare(t.id, d.id);
    await t.u.docs.remove(d2);
    await sync(t.id, [t.g.repo, t.u.repo]);
    await settle();
    expect(await t.g.docs.guideDocs(t.id), isEmpty);
    expect(File(path).existsSync(), false);
    expect(await t.u.docs.sharedIn(t.id), isEmpty);
  });

  test('обрыв на середине: что ушло — учтено и отзывается', () async {
    final t = await setup();
    final a = await t.u.docs.add((await file(t.u, 'p1')).path);
    final c = await t.u.docs.add((await file(t.u, 'p2')).path);
    t.net.failPutAfter = 1; // первая загрузка проходит, вторая рвётся
    final b = await t.u.repo.bundle(t.id);
    await t.u.docs.share(b, [a, c]);
    final sh = await t.u.docs.sharedIn(t.id);
    expect((sh[a.id]!['all'] as Map).length, 1); // первый учтён сразу
    expect((sh[c.id]!['all'] as Map), isEmpty);
    expect(sh[c.id]!['err'], 'net');
    // связь вернулась — второй досылается, первый не дублируется
    t.net.failPutAfter = 1 << 30;
    await t.u.docs.pump(t.id);
    final sh2 = await t.u.docs.sharedIn(t.id);
    expect((sh2[c.id]!['all'] as Map).length, 1);
    expect((sh2[a.id]!['all'] as Map).length, 1);
    expect(t.net.blobs.length, 2);
  });

  test('копия устарела на сервере: гид просит заново, отправитель присылает', () async {
    final t = await setup();
    final d = await t.u.docs.add((await file(t.u, 'p1')).path);
    t.net.online = true;
    await t.u.docs.share(await t.u.repo.bundle(t.id), [d]);
    t.net.gone = true; // сервер забыл копию
    await sync(t.id, [t.g.repo, t.u.repo]);
    await settle();
    var gd = (await t.g.docs.guideDocs(t.id)).single;
    expect(gd.lost, true);
    expect(gd.path, isNull);
    await sync(t.id, [t.g.repo, t.u.repo]);
    await settle();
    t.net.gone = false;
    await t.u.docs.pump(t.id);
    await sync(t.id, [t.g.repo, t.u.repo]);
    await settle();
    gd = (await t.g.docs.guideDocs(t.id)).single; // новая копия заменила старую
    expect(gd.lost, false);
    expect(gd.path, isNotNull);
  });

  test('документы ребёнка — от его имени; поля без служебных ключей уходят гиду', () async {
    final t = await setup();
    final d = await t.u.docs.add((await file(t.u, 'kid')).path);
    d.fields = {'type': 'passport', 'surname': 'IVANOVA', '_manual': 'type', '_guess': 'expiry'};
    await t.u.docs.update(d);
    final me = (await t.u.repo.bundle(t.id)).me!;
    expect(DocsService.shareKey(d.id, me.id, me.id), d.id);
    await t.u.docs.share(await t.u.repo.bundle(t.id), [d]);
    await sync(t.id, [t.g.repo, t.u.repo]);
    await settle();
    final gd = (await t.g.docs.guideDocs(t.id)).single;
    expect(gd.fields['surname'], 'IVANOVA');
    expect(gd.fields.keys.any((k) => k.startsWith('_')), false);
    expect(gd.from, t.mu.id);
  });

  test('гид отправляет свои документы помощнику; «кого не хватает»', () async {
    final t = await setup();
    await t.g.repo.setRole(t.id, t.mk.id, 'assistant');
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    final d = await t.g.docs.add((await file(t.g, 'gp')).path);
    await t.g.docs.share(await t.g.repo.bundle(t.id), [d]);
    await sync(t.id, [t.g.repo, t.u.repo, t.k.repo]);
    await settle();
    expect((await t.k.docs.receivedBy(t.id))[t.mg.id], 1);
    // у гида пока нет документов Иры; Костя — сотрудник, в списке «не прислали» его нет
    final miss = await t.g.docs.missingDocs(await t.g.repo.bundle(t.id));
    expect(miss.missing.map((m) => m.name), ['Ира']);
  });

  test('завершённая поездка: документы больше не отправляются', () async {
    final t = await setup();
    final d = await t.u.docs.add((await file(t.u, 'p1')).path);
    final tr0 = (await t.u.repo.bundle(t.id)).trip;
    await t.u.repo.finishTrip(tr0, 'Ира', forAll: false);
    expect(t.u.docs.share(await t.u.repo.bundle(t.id), [d]), throwsA(isA<DocsError>()));
  });

  test('срок действия и поля: диалог и «Распознать ещё раз» согласованы', () {
    final d = MyDoc(id: 'x', name: 'Документ 1', path: '/x', created: 0);
    DocsService.setExpires(d, DateTime(2031, 6, 15).millisecondsSinceEpoch);
    expect(d.fields['expiry'], '15.06.2031');
    expect(DocsService.manualKeys(d), contains('expiry'));
    // вписанное вручную «ещё раз» не перезаписывает
    DocsService.applyRecognized(d, {'type': 'passport', 'expiry': '01.01.2040'}, again: true);
    expect(d.fields['expiry'], '15.06.2031');
    expect(d.expires, DateTime(2031, 6, 15).millisecondsSinceEpoch);
    // не вписанное вручную — обновляется и поле, и срок
    final e = MyDoc(id: 'y', name: 'Документ 2', path: '/y', created: 0);
    DocsService.applyRecognized(e, {'type': 'passport', 'expiry': '01.02.2030', '_guess': 'expiry'});
    expect(e.expires, DateTime(2030, 2, 1).millisecondsSinceEpoch);
    DocsService.applyRecognized(e, {'type': 'passport', 'expiry': '03.04.2033'}, again: true);
    expect(e.fields['expiry'], '03.04.2033');
    expect(e.expires, DateTime(2033, 4, 3).millisecondsSinceEpoch);
    expect(e.publicFields.keys.any((k) => k.startsWith('_')), false);
    final f = docFieldsFor(e);
    expect(f['Тип'], 'Паспорт');
    expect(f['Действует до'], '03.04.2033');
  });

  test('внутренний паспорт РФ отличается от загранпаспорта', () {
    final f = recognizeDoc('ПАСПОРТ\nРОССИЙСКАЯ ФЕДЕРАЦИЯ\nФамилия ИВАНОВ', now: DateTime(2026, 12, 2));
    expect(f['type'], 'passport_ru');
    expect(f.containsKey('expiry'), false);
    expect(docTitle({'type': 'passport_ru', 'given': 'Иван'}), 'Паспорт РФ — Иван');
    expect(recognizeDoc('ЗАГРАНИЧНЫЙ ПАСПОРТ\nPASSPORT', now: DateTime(2026, 12, 2))['type'], 'passport');
  });

  test('ошибки — понятным текстом', () {
    expect(docsErrorText(const DocsError('big')), contains('большой'));
    expect(docsErrorText(TimeoutException('x')), contains('связи'));
    expect(NearbySync.tripHash('a'), isNotEmpty);
  });
}
