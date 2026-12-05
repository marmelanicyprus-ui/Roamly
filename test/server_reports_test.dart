// Отчёты серверу: пауза после отказа в загрузке вложения и повтор «поездка завершена / возвращена».
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/media/media_service.dart' show uploadPause;
import 'package:roamly/trip_end/trip_end.dart' show syncFinishReport;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  late Directory tmp;
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    tmp = Directory.systemTemp.createTempSync('roamly_rep');
  });
  tearDownAll(() => tmp.deleteSync(recursive: true));

  test('отказ в загрузке: квота — до конца суток UTC, без повтора каждые две минуты', () {
    final now = DateTime.utc(2026, 12, 5, 21, 30);
    final q = uploadPause(429, now: now);
    expect(q.scope, 'all');
    expect(q.wait, const Duration(hours: 2, minutes: 31));
    expect(uploadPause(429, retry: 600).wait, const Duration(minutes: 10)); // сервер сказал сам
    expect(uploadPause(429, retry: 999999).wait, const Duration(hours: 25)); // но не дольше суток с запасом
    expect(uploadPause(507).scope, 'all');
    expect(uploadPause(507).wait, const Duration(hours: 1));
    expect(uploadPause(403, n: 1), (scope: 'trip', wait: const Duration(minutes: 2)));
    expect(uploadPause(403, n: 4).wait, const Duration(minutes: 60));
    expect(uploadPause(403, n: 50).wait, const Duration(minutes: 180));
    expect(uploadPause(409).scope, 'never');
    expect(uploadPause(413).scope, 'never');
    expect(uploadPause(400).scope, 'part');
    expect(uploadPause(502).scope, 'all');
    expect(uploadPause(0, n: 2), (scope: 'part', wait: const Duration(minutes: 5))); // обрыв связи
  });

  test('завершение и возврат поездки: повтор до успеха, возврат раньше нового завершения', () async {
    final r = await Repo.open(path: '${tmp.path}/a.db');
    final calls = <String>[];
    var net = false;
    Future<bool> fin(String t, int at) async {
      calls.add('fin:$at');
      return net;
    }

    Future<bool> unfin(String t, int at) async {
      calls.add('unfin:$at');
      return net;
    }

    Future<bool> run(FinishState st) => syncFinishReport(r, 't1', st, finished: fin, unfinished: unfin);
    const done = FinishState(1000, true);
    const going = FinishState(0, false);

    // сети нет: отметки «сообщили» не появляется, попытка повторяется
    expect(await run(done), false);
    expect(await r.getSetting('fin_reported:t1') ?? '', '');
    net = true;
    expect(await run(done), true);
    expect(await r.getSetting('fin_reported:t1'), '1000');
    calls.clear();
    expect(await run(done), true);
    expect(calls, isEmpty); // уже сообщили — больше не шлём

    // «Вернуть поездку» без сети: флаг ждёт
    await r.setSetting('unfin_pending:t1', '1000');
    net = false;
    expect(await run(going), false);
    expect(await r.getSetting('unfin_pending:t1'), '1000');
    expect(calls, ['unfin:1000']);
    // сеть появилась, а поездку уже завершили снова: сначала возврат старого завершения, потом новое
    net = true;
    calls.clear();
    expect(await run(const FinishState(5000, true)), true);
    expect(calls, ['unfin:1000', 'fin:5000']);
    expect(await r.getSetting('unfin_pending:t1') ?? '', '');
    expect(await r.getSetting('fin_reported:t1'), '5000');

    // поездку вернули на другом телефоне: мы о завершении сообщали, а она снова идёт — сообщаем о возврате
    calls.clear();
    expect(await run(going), true);
    expect(calls, ['unfin:5000']);
    expect(await r.getSetting('fin_reported:t1') ?? '', '');
    calls.clear();
    expect(await run(going), true);
    expect(calls, isEmpty);
    // завершение только у себя серверу не сообщается
    expect(await run(const FinishState(7000, false)), true);
    expect(calls, isEmpty);
  });
}
