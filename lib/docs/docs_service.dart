// Документы (ТЗ 6.13): паспорт, виза, страховка, билеты.
//
// Свои документы лежат только на этом телефоне (kv `my_docs` + файлы в папке docs/), на сервер не уходят.
// «Поделиться с гидом»: копия документа шифруется случайным ключом, файл — на сервер (/blob/<хеш>/doc-…),
// а ключ и название — записью «doc.share», зашифрованной открытым ключом телефона гида (организатора):
// остальные участники и сервер прочитать не могут. Сервер удаляет файл, как только гид его скачал.
// «Отозвать» — запись «doc.unshare»: у гида удаляется сразу. Поездка завершилась — у гида удаляется всё.
// Гид открыл документ — запись «doc.seen» (участник видит «Гид открыл ваш паспорт 12 мая 10:30»).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_state.dart' show TrafficMeter;
import '../bookings/recognize.dart';
import 'doc_recognize.dart';
import '../data.dart';
import '../sync/direct.dart';
import '../sync/nearby_sync.dart';
import '../sync/server_sync.dart' show serverHost;

/// Свой документ.
class MyDoc {
  final String id;
  String name;
  String path;
  String? mime;
  int size;
  final int created;
  int expires; // мс, 0 — не указан
  Map<String, String> fields; // распознанные данные (doc_recognize.dart), можно поправить
  MyDoc({required this.id, required this.name, required this.path, this.mime, this.size = 0, required this.created, this.expires = 0, Map<String, String>? fields})
      : fields = fields ?? {};

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'path': path, 'mime': mime, 'size': size, 'created': created, 'expires': expires, 'fields': fields};
  static MyDoc fromJson(Map j) => MyDoc(
        id: j['id'] as String,
        name: j['name'] as String? ?? 'Документ',
        path: j['path'] as String? ?? '',
        mime: j['mime'] as String?,
        size: (j['size'] as num?)?.toInt() ?? 0,
        created: (j['created'] as num?)?.toInt() ?? 0,
        expires: (j['expires'] as num?)?.toInt() ?? 0,
        fields: {for (final e in ((j['fields'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}'},
      );
  bool get isImage => (mime ?? '').startsWith('image/') || RegExp(r'\.(jpe?g|png|webp|heic)$', caseSensitive: false).hasMatch(path);
}

/// Документ участника у гида.
class GuideDoc {
  final String share, from, fromName, name;
  final String? mime;
  final int size, expires, ts;
  final String key; // base64, ключ файла
  String? path; // скачан
  GuideDoc({
    required this.share,
    required this.from,
    required this.fromName,
    required this.name,
    this.mime,
    this.size = 0,
    this.expires = 0,
    required this.ts,
    required this.key,
    this.path,
  });
  Map<String, Object?> toJson() =>
      {'share': share, 'from': from, 'fromName': fromName, 'name': name, 'mime': mime, 'size': size, 'expires': expires, 'ts': ts, 'key': key, 'path': path};
  static GuideDoc fromJson(Map j) => GuideDoc(
        share: j['share'] as String,
        from: j['from'] as String? ?? '',
        fromName: j['fromName'] as String? ?? '',
        name: j['name'] as String? ?? 'Документ',
        mime: j['mime'] as String?,
        size: (j['size'] as num?)?.toInt() ?? 0,
        expires: (j['expires'] as num?)?.toInt() ?? 0,
        ts: (j['ts'] as num?)?.toInt() ?? 0,
        key: j['key'] as String? ?? '',
        path: j['path'] as String?,
      );
  bool get isImage => (mime ?? '').startsWith('image/') || RegExp(r'\.(jpe?g|png|webp|heic)$', caseSensitive: false).hasMatch(name);
}

/// Предупреждение о сроке действия: до конца поездки / меньше 6 месяцев после неё. null — всё хорошо.
String? expiryWarning(int expires, DateTime tripEnd) {
  if (expires <= 0) return null;
  final e = DateTime.fromMillisecondsSinceEpoch(expires);
  final end = DateTime(tripEnd.year, tripEnd.month, tripEnd.day);
  if (e.isBefore(DateTime.now())) return 'Срок действия истёк';
  if (e.isBefore(end.add(const Duration(days: 1)))) return 'Истекает до конца поездки';
  if (e.isBefore(DateTime(end.year, end.month + 6, end.day))) return 'Меньше 6 месяцев после поездки';
  return null;
}

class DocsService extends ChangeNotifier {
  DocsService(this.repo, this.direct, {required this.serverOn}) {
    repo.ingestListeners.add(_onIngested);
    _timer = Timer.periodic(const Duration(minutes: 10), (_) => maintain());
    Future.delayed(const Duration(seconds: 30), maintain);
  }

  final Repo repo;
  final DirectService direct;
  final bool Function() serverOn;
  Timer? _timer;

  // ---------------- свои документы ----------------

  Future<List<MyDoc>> list() async => [for (final j in (await repo.getJson('my_docs') as List? ?? const [])) MyDoc.fromJson(j as Map)];

  Future<void> _save(List<MyDoc> docs) async {
    await repo.setJson('my_docs', [for (final d in docs) d.toJson()]);
    notifyListeners();
  }

  Future<Directory> _dir(String sub) async {
    final d = Directory(p.join((await getApplicationDocumentsDirectory()).path, sub));
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  static String _ext(String path) {
    final e = p.extension(path).toLowerCase();
    return e.length <= 6 ? e : '';
  }

  static String? mimeOf(String path) => switch (_ext(path)) {
        '.jpg' || '.jpeg' => 'image/jpeg',
        '.png' => 'image/png',
        '.webp' => 'image/webp',
        '.heic' => 'image/heic',
        '.pdf' => 'application/pdf',
        _ => null,
      };

  /// Добавить документ: название «Документ N» (потом можно поправить).
  Future<MyDoc> add(String srcPath) async {
    final docs = await list();
    final id = newId();
    final dest = p.join((await _dir('docs')).path, '$id${_ext(srcPath)}');
    await File(srcPath).copy(dest);
    var n = docs.length + 1;
    while (docs.any((d) => d.name == 'Документ $n')) {
      n++;
    }
    final d = MyDoc(id: id, name: 'Документ $n', path: dest, mime: mimeOf(srcPath), size: await File(dest).length(), created: DateTime.now().millisecondsSinceEpoch);
    await _save([...docs, d]);
    return d;
  }

  /// Распознать документ на телефоне: тип, ФИО, номер, даты, срок действия (ТЗ 6.13).
  /// Название «Документ N» заменяется на «Паспорт — Anna», срок действия подставляется сам.
  /// [again] — «Распознать ещё раз»: новые данные заменяют распознанные раньше, но не исправленные вручную.
  Future<MyDoc> recognize(MyDoc d, {bool again = false}) async {
    try {
      final text = await recognizeText(d.path);
      if (text.trim().isEmpty) return d;
      final f = recognizeDoc(text);
      final manual = manualKeys(d);
      final autoName = isAutoName(d);
      d.fields = again ? {...d.fields, ...f, for (final k in manual) if (d.fields[k] != null) k: d.fields[k]!} : {...f, ...d.fields};
      if (autoName) d.name = docTitle(d.fields);
      if (d.expires == 0) d.expires = dmyToMs(d.fields['expiry']);
      await update(d);
    } catch (e) {
      debugPrint('docs: распознавание: $e');
    }
    return d;
  }

  /// Поля, исправленные вручную (их не перезаписывает «Распознать ещё раз»).
  static Set<String> manualKeys(MyDoc d) => {for (final k in (d.fields['_manual'] ?? '').split(',')) if (k.isNotEmpty) k};

  static void markManual(MyDoc d, String key) => d.fields['_manual'] = {...manualKeys(d), key}.join(',');

  /// Название придумано приложением («Документ 3», «Паспорт — Anna»), а не вписано человеком.
  static bool isAutoName(MyDoc d) =>
      RegExp(r'^Документ \d+$').hasMatch(d.name) || docTypes.keys.any((t) => d.name == docTitle({...d.fields, 'type': t}));

  Future<void> update(MyDoc d) async {
    final docs = await list();
    await _save([for (final x in docs) x.id == d.id ? d : x]);
  }

  /// Заменить файл документа (название и срок остаются).
  Future<void> replace(MyDoc d, String srcPath) async {
    final dest = p.join((await _dir('docs')).path, '${d.id}-${DateTime.now().millisecondsSinceEpoch}${_ext(srcPath)}');
    await File(srcPath).copy(dest);
    final old = d.path;
    d
      ..path = dest
      ..mime = mimeOf(srcPath)
      ..size = await File(dest).length();
    await update(d);
    try {
      await File(old).delete();
    } catch (_) {}
  }

  Future<void> remove(MyDoc d) async {
    // у гидов — отозвать
    for (final id in await repo.tripIds()) {
      if ((await sharedIn(id)).containsKey(d.id)) await unshare(id, d.id);
    }
    await _save([for (final x in await list()) if (x.id != d.id) x]);
    try {
      await File(d.path).delete();
    } catch (_) {}
  }

  // ---------------- «Поделиться с гидом» ----------------

  /// Гид поездки (роль «гид»; без ролей — организатор).
  Future<Member?> guideOf(TripBundle b) async {
    final r = await repo.roles(b.trip.id);
    return b.member(r.guide);
  }

  /// Кто получает документы: гид и помощники (кроме меня).
  Future<List<Member>> staffOf(TripBundle b) async {
    final r = await repo.roles(b.trip.id);
    return [for (final id in r.staff) if (b.member(id) case final m? when !m.isMe) m];
  }

  /// Что я отправил гиду этой поездки: id документа → {share, name, ts}.
  Future<Map<String, Map>> sharedIn(String tripId) async {
    final j = await repo.getJson('doc_shared:$tripId');
    return j is Map ? {for (final e in j.entries) '${e.key}': e.value as Map} : {};
  }

  Future<void> _setShared(String tripId, Map<String, Map> m) => repo.setJson('doc_shared:$tripId', m);

  Future<bool> consentGiven() async => await repo.getSetting('docs_consent') == '1';
  Future<void> giveConsent() => repo.setSetting('docs_consent', '1');

  /// Отправить документы гиду и помощникам. Нужен интернет: файл идёт через сервер
  /// (отдельная копия каждому; сервер удалит её сразу после доставки).
  Future<void> share(TripBundle b, List<MyDoc> docs) async {
    final me = b.me;
    final staff = await staffOf(b);
    if (me == null) throw 'Вы не участник этой поездки';
    if (staff.isEmpty) throw 'Гид этой поездки пока неизвестен';
    final ready = staff.where((m) => m.pub != null).toList();
    if (ready.isEmpty) throw 'Ключ телефона гида ещё не пришёл — попробуйте позже';
    if (!serverOn()) throw 'Нужен интернет: документ уходит гиду через сервер в зашифрованном виде';
    final shared = await sharedIn(b.trip.id);
    for (final d in docs) {
      final old = shared[d.id];
      if (old != null) {
        for (final e in ((old['all'] as Map?) ?? {old['to'] ?? '': old['share']}).entries) {
          if ('${e.key}'.isNotEmpty) await _emitUnshare(b.trip.id, '${e.key}', '${e.value}');
        }
        if (old['all'] == null && old['to'] == null) {
          for (final m in staff) {
            await _emitUnshare(b.trip.id, m.id, old['share'] as String);
          }
        }
      }
      final plain = await File(d.path).readAsBytes();
      final all = <String, String>{};
      for (final guide in ready) {
        final shareId = 'doc-${newId()}';
        final key = Uint8List.fromList(List.generate(32, (_) => Random.secure().nextInt(256)));
        final enc = await compute(_encrypt, [key, plain]);
        final r = await http
            .put(Uri.https(serverHost, '/blob/${NearbySync.tripHash(b.trip.id)}/$shareId'),
                body: enc, headers: {'content-type': 'application/octet-stream', 'x-dev': repo.deviceId})
            .timeout(const Duration(minutes: 3));
        TrafficMeter.add(enc.length);
        if (r.statusCode != 200) throw 'Сервер ответил ${r.statusCode}';
        final sealed = await direct.sealFor(
          guide.pub!,
          utf8.encode(jsonEncode({
            'share': shareId,
            'from': me.id,
            'fromName': me.name,
            'name': d.name,
            'mime': d.mime ?? mimeOf(d.path),
            'size': enc.length,
            'expires': d.expires,
            'key': base64Encode(key),
          })),
        );
        await repo.emitEvent(b.trip.id, 'doc.share', {'to': guide.id, ...sealed});
        all[guide.id] = shareId;
      }
      shared[d.id] = {'share': all.values.first, 'all': all, 'name': d.name, 'ts': DateTime.now().millisecondsSinceEpoch};
    }
    await _setShared(b.trip.id, shared);
    notifyListeners();
  }

  Future<void> _emitUnshare(String tripId, String guideId, String shareId) => repo.emitEvent(tripId, 'doc.unshare', {'to': guideId, 'share': shareId});

  /// Отозвать документ у гида и помощников: удалится у них сразу, как запись дойдёт.
  Future<void> unshare(String tripId, String docId) async {
    final shared = await sharedIn(tripId);
    final s = shared.remove(docId);
    if (s == null) return;
    final all = s['all'] as Map?;
    if (all != null) {
      for (final e in all.entries) {
        await _emitUnshare(tripId, '${e.key}', '${e.value}');
      }
    } else {
      final b = await repo.bundle(tripId);
      final guide = await guideOf(b);
      if (guide != null) await _emitUnshare(tripId, guide.id, s['share'] as String);
    }
    await _setShared(tripId, shared);
    notifyListeners();
  }

  /// Журнал для участника: когда гид открывал мои документы. (название, время)
  Future<List<(String, DateTime)>> seenLog(TripBundle b) async {
    final me = b.me;
    if (me == null) return [];
    final names = <String, String>{};
    for (final v in (await sharedIn(b.trip.id)).values) {
      names[v['share'] as String] = v['name'] as String? ?? 'Документ';
      for (final sh in ((v['all'] as Map?) ?? const {}).values) {
        names['$sh'] = v['name'] as String? ?? 'Документ';
      }
    }
    final old = await repo.getJson('doc_names:${b.trip.id}');
    if (old is Map) {
      for (final e in old.entries) {
        names.putIfAbsent('${e.key}', () => '${e.value}');
      }
    }
    return [
      for (final e in (await repo.eventsOfType(b.trip.id, 'doc.seen')).reversed)
        if (e.data['to'] == me.id) (names[e.data['share']] ?? (e.data['name'] as String? ?? 'документ'), DateTime.fromMillisecondsSinceEpoch(e.ts)),
    ];
  }

  // ---------------- у гида ----------------

  Future<List<GuideDoc>> guideDocs(String tripId) async => [for (final j in (await repo.getJson('guide_docs:$tripId') as List? ?? const [])) GuideDoc.fromJson(j as Map)];

  Future<void> _setGuideDocs(String tripId, List<GuideDoc> l) async {
    await repo.setJson('guide_docs:$tripId', [for (final d in l) d.toJson()]);
    notifyListeners();
  }

  void _onIngested(List<SyncEvent> events) {
    for (final e in events) {
      if (e.type == 'doc.share') _receive(e);
      if (e.type == 'doc.unshare') _drop(e.tripId, e.data['to'] as String?, e.data['share'] as String?);
      if (e.type == 'doc.seen') notifyListeners();
      if (e.type == 'member.del') _dropFrom(e.tripId, e.data['member'] as String?);
    }
  }

  Future<String?> _myId(String tripId) async => (await repo.bundle(tripId)).me?.id;

  Future<void> _receive(SyncEvent e) async {
    try {
      if (e.data['to'] != await _myId(e.tripId)) return;
      if (await repo.isFinished(e.tripId)) return;
      final j = jsonDecode(utf8.decode(await direct.openSealed(e.data['eph'] as String, e.data['box'] as String))) as Map;
      final d = GuideDoc.fromJson({...j, 'ts': e.ts});
      final l = await guideDocs(e.tripId);
      if (l.any((x) => x.share == d.share)) return;
      // уже отозван (запись «отозвать» пришла раньше)?
      final un = await repo.eventsOfType(e.tripId, 'doc.unshare');
      if (un.any((u) => u.data['share'] == d.share)) return;
      await _setGuideDocs(e.tripId, [...l, d]);
      unawaited(_download(e.tripId, d));
    } catch (err) {
      debugPrint('docs: не открылся документ: $err');
    }
  }

  Future<void> _download(String tripId, GuideDoc d) async {
    if (!serverOn() || d.path != null) return;
    try {
      final r = await http.get(Uri.https(serverHost, '/blob/${NearbySync.tripHash(tripId)}/${d.share}')).timeout(const Duration(minutes: 3));
      if (r.statusCode != 200) return;
      TrafficMeter.add(r.bodyBytes.length);
      final plain = await compute(_decrypt, [Uint8List.fromList(base64Decode(d.key)), r.bodyBytes]);
      final ext = _ext(d.name).isNotEmpty ? _ext(d.name) : (d.mime == 'application/pdf' ? '.pdf' : (d.isImage ? '.jpg' : ''));
      final path = p.join((await _dir('guide/$tripId')).path, '${d.share}$ext');
      await File(path).writeAsBytes(plain);
      final l = await guideDocs(tripId);
      for (final x in l) {
        if (x.share == d.share) x.path = path;
      }
      await _setGuideDocs(tripId, l);
      // сервер удалит копию сразу (ТЗ 6.13)
      await http.post(Uri.https(serverHost, '/blob-have'),
          headers: {'content-type': 'application/json'}, body: jsonEncode({'t': NearbySync.tripHash(tripId), 'dev': repo.deviceId, 'ids': [d.share]}));
    } catch (err) {
      debugPrint('docs: скачивание ${d.share}: $err');
    }
  }

  Future<void> _drop(String tripId, String? to, String? share) async {
    if (share == null || to != await _myId(tripId)) return;
    final l = await guideDocs(tripId);
    final keep = <GuideDoc>[];
    for (final d in l) {
      if (d.share == share) {
        await _deleteFile(d.path);
      } else {
        keep.add(d);
      }
    }
    if (keep.length != l.length) await _setGuideDocs(tripId, keep);
  }

  Future<void> _dropFrom(String tripId, String? member) async {
    if (member == null) return;
    final l = await guideDocs(tripId);
    if (!l.any((d) => d.from == member)) return;
    for (final d in l.where((d) => d.from == member)) {
      await _deleteFile(d.path);
    }
    await _setGuideDocs(tripId, [for (final d in l) if (d.from != member) d]);
  }

  Future<void> _deleteFile(String? path) async {
    if (path == null) return;
    try {
      await File(path).delete();
    } catch (_) {}
  }

  /// Гид открыл документ: запись участнику (журнал «Гид открыл ваш …»).
  Future<void> opened(String tripId, GuideDoc d) => repo.emitEvent(tripId, 'doc.seen', {'to': d.from, 'share': d.share});

  /// Гид просит документы: сообщение в «Важное».
  Future<void> ask(TripBundle b) => repo.addMessage(Message(
        id: newId(),
        tripId: b.trip.id,
        authorId: b.me?.id,
        kind: MsgKind.text,
        text: '📄 Пожалуйста, отправьте гиду документы для поездки: меню поездки ⋮ → «Документы для гида». '
            'Их увидит только гид и только до конца поездки.',
        created: DateTime.now(),
        channel: 1,
      ));

  /// Когда удалятся документы у гида (поездка завершена — сразу; забыли завершить — через 3 дня после окончания).
  Future<DateTime> deleteAt(Trip t) async {
    final st = await repo.finishState(t);
    if (st.finished) return DateTime.fromMillisecondsSinceEpoch(st.at);
    return DateTime(t.end.year, t.end.month, t.end.day).add(const Duration(days: 4));
  }

  /// Раз в 10 минут: докачать документы гиду, удалить после завершения поездки, забыть отправленное.
  Future<void> maintain() async {
    try {
      for (final id in await repo.tripIds()) {
        final l = await guideDocs(id);
        final finished = await repo.isFinished(id);
        if (l.isNotEmpty) {
          if (finished) {
            for (final d in l) {
              await _deleteFile(d.path);
            }
            await _setGuideDocs(id, []);
            continue;
          }
          for (final d in l.where((d) => d.path == null)) {
            await _download(id, d);
          }
        }
        if (finished) {
          final sh = await sharedIn(id);
          if (sh.isNotEmpty) {
            // названия — для журнала «гид открыл», сами отметки «отправлено» больше не нужны
            await repo.setJson('doc_names:$id', {for (final v in sh.values) v['share']: v['name']});
            await _setShared(id, {});
          }
        }
      }
    } catch (e) {
      debugPrint('docs: $e');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}

Future<Uint8List> _encrypt(List<Uint8List> a) async {
  final box = await AesGcm.with256bits().encrypt(a[1], secretKey: SecretKey(a[0]));
  return Uint8List.fromList(box.concatenation());
}

Future<Uint8List> _decrypt(List<Uint8List> a) async {
  final box = SecretBox.fromConcatenation(a[1], nonceLength: 12, macLength: 16);
  return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: SecretKey(a[0])));
}
