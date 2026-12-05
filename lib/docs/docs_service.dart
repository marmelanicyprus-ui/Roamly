// Документы (ТЗ 6.13): паспорт, виза, страховка, билеты.
//
// Свои документы лежат только на этом телефоне (kv `my_docs` + файлы в папке docs/), на сервер не уходят.
// «Документы для гида» — единственный путь, которым документ попадает к гиду (и из анкеты тоже, решено 02.12.2026):
// получатели — гид и все помощники (Repo.roles), каждому — своя копия. Файл шифруется случайным ключом и
// кладётся на сервер (/blob/<хеш>/doc-…), а ключ, название и распознанные поля — записью «doc.share»,
// зашифрованной открытым ключом телефона получателя: остальные участники и сервер прочитать не могут.
// Сервер удаляет копию, как только получатель её скачал (не скачал — через 10 дней; тогда получатель шлёт
// «doc.lost», и отправитель сам присылает заново).
//
// Отправка — очередью (kv `doc_shared:<поездка>`): нет связи, ещё нет ключа гида или гид пока неизвестен —
// документ ждёт и уходит сам. Назначили нового гида или помощника — ему досылается; сняли — у него отзывается.
// «Отозвать» — запись «doc.unshare»: у получателя удаляется, как только запись до него дойдёт.
// Поездка завершилась — у гида и помощников удаляется всё. Открыли документ — запись «doc.seen»
// (у отправителя: «Анна (гид) открыла «Паспорт» 12 мая 10:30»; не чаще раза в сутки на документ).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../app_state.dart' show TrafficMeter;
import '../bookings/recognize.dart';
import '../data.dart';
import '../i18n.dart';
import '../media/media_service.dart' show MediaService;
import '../sync/direct.dart';
import '../sync/nearby_sync.dart';
import '../sync/push.dart' show showTripNotice;
import '../sync/server_sync.dart' show serverHost, ServerAuth;
import 'doc_recognize.dart';

/// Свой документ.
class MyDoc {
  final String id;
  String name;
  String path;
  String? mime;
  int size;
  final int created;
  int expires; // мс, 0 — не указан
  Map<String, String> fields; // распознанные данные (doc_recognize.dart), можно поправить; ключи «_…» — служебные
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
  bool get isPdf => mime == 'application/pdf' || path.toLowerCase().endsWith('.pdf');

  /// Поля для показа и отправки — без служебных («_manual», «_guess»).
  Map<String, String> get publicFields => {for (final e in fields.entries) if (!e.key.startsWith('_')) e.key: e.value};

  /// Распознано ли хоть что-то, кроме типа.
  bool get recognized => publicFields.keys.any((k) => k != 'type');

  /// Поля, которые приложение угадало (их стоит проверить).
  Set<String> get guessed => {for (final k in (fields['_guess'] ?? '').split(',')) if (k.isNotEmpty) k};

  /// Отпечаток содержимого: изменился — у гида старая версия.
  String get signature => '$name|$path|$expires|${jsonEncode(publicFields)}';
}

/// Документ участника у гида или помощника.
class GuideDoc {
  final String share, from, fromName, name;
  final String by, byName; // кто отправил (за ребёнка отправляет взрослый; иначе by == from)
  final String doc; // ключ документа у отправителя: новая копия того же документа заменяет старую
  final String? mime;
  final int size, expires, ts;
  final String key; // base64, ключ файла
  final Map<String, String> fields;
  String? path; // скачан
  bool lost; // сервер уже не отдаёт (устарел) — попросили прислать заново
  GuideDoc({
    required this.share,
    required this.from,
    required this.fromName,
    required this.name,
    String? by,
    String? byName,
    this.doc = '',
    this.mime,
    this.size = 0,
    this.expires = 0,
    required this.ts,
    required this.key,
    Map<String, String>? fields,
    this.path,
    this.lost = false,
  })  : by = by ?? from,
        byName = byName ?? fromName,
        fields = fields ?? {};
  Map<String, Object?> toJson() => {
        'share': share,
        'from': from,
        'fromName': fromName,
        'by': by,
        'byName': byName,
        'doc': doc,
        'name': name,
        'mime': mime,
        'size': size,
        'expires': expires,
        'ts': ts,
        'key': key,
        'fields': fields,
        'path': path,
        if (lost) 'lost': true,
      };
  static GuideDoc fromJson(Map j) => GuideDoc(
        share: j['share'] as String,
        from: j['from'] as String? ?? '',
        fromName: j['fromName'] as String? ?? '',
        by: j['by'] as String?,
        byName: j['byName'] as String?,
        doc: j['doc'] as String? ?? '',
        name: j['name'] as String? ?? 'Документ',
        mime: j['mime'] as String?,
        size: (j['size'] as num?)?.toInt() ?? 0,
        expires: (j['expires'] as num?)?.toInt() ?? 0,
        ts: (j['ts'] as num?)?.toInt() ?? 0,
        key: j['key'] as String? ?? '',
        fields: {for (final e in ((j['fields'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}'},
        path: j['path'] as String?,
        lost: j['lost'] == true,
      );
  bool get isImage => (mime ?? '').startsWith('image/') || RegExp(r'\.(jpe?g|png|webp|heic)$', caseSensitive: false).hasMatch(path ?? name);
  bool get isPdf => mime == 'application/pdf' || (path ?? '').toLowerCase().endsWith('.pdf');
}

/// Предупреждение о сроке действия: до конца поездки / меньше 6 месяцев после неё. null — всё хорошо.
String? expiryWarning(int expires, DateTime tripEnd, {DateTime? now}) {
  if (expires <= 0) return null;
  final e = DateTime.fromMillisecondsSinceEpoch(expires);
  final end = DateTime(tripEnd.year, tripEnd.month, tripEnd.day);
  if (e.isBefore(now ?? DateTime.now())) return tr('Срок действия истёк');
  if (e.isBefore(end.add(const Duration(days: 1)))) return tr('Истекает до конца поездки');
  if (e.isBefore(DateTime(end.year, end.month + 6, end.day))) return tr('Меньше 6 месяцев после поездки');
  return null;
}

/// Предупреждение в «Моих документах» (без поездки): истёк / меньше 6 месяцев. null — всё хорошо.
String? expirySoon(int expires, {DateTime? now}) {
  if (expires <= 0) return null;
  final n = now ?? DateTime.now();
  final e = DateTime.fromMillisecondsSinceEpoch(expires);
  if (e.isBefore(n)) return tr('срок действия истёк');
  if (e.isBefore(DateTime(n.year, n.month + 6, n.day))) return tr('истекает меньше чем через 6 месяцев');
  return null;
}

/// Почему документ ещё не у получателя.
enum DocWait { none, guide, key, net, big, error }

/// Состояние отправки одного документа: у кого уже есть, кто ждёт и почему.
class DocShareStatus {
  final String key; // ключ записи в sharedIn
  final String docId, forId, forName, name;
  final int ts;
  final List<Member> delivered; // отправлено (копия на сервере или уже у получателя)
  final List<Member> waiting; // ещё не отправлено
  final DocWait reason;
  final bool stale; // документ изменили после отправки — у гида старая версия
  DocShareStatus({
    required this.key,
    required this.docId,
    required this.forId,
    required this.forName,
    required this.name,
    required this.ts,
    required this.delivered,
    required this.waiting,
    required this.reason,
    required this.stale,
  });
}

/// Итог отправки: кому ушло сразу и кто подождёт.
class DocShareResult {
  final List<String> sent, waiting;
  final DocWait reason;
  const DocShareResult(this.sent, this.waiting, this.reason);
}

/// Ошибка документов: код (`notMember`, `finished`, `net`, `big`, `srv…`); текст — [docsErrorText].
class DocsError implements Exception {
  const DocsError(this.code);
  final String code;
  @override
  String toString() => 'DocsError($code)';
}

/// Понятный текст ошибки (с переводом).
String docsErrorText(Object e) {
  final c = e is DocsError ? e.code : '$e';
  if (c == 'notMember') return tr('Вы не участник этой поездки');
  if (c == 'finished') return tr('Поездка уже завершена — документы больше не отправляются');
  if (c == 'big') return tr('Файл слишком большой для отправки — сожмите фото или возьмите PDF поменьше');
  if (c == 'net' || e is TimeoutException || e is SocketException || e is http.ClientException) return tr('Нет связи с сервером — документ отправится сам, когда появится интернет');
  if (c.startsWith('srv')) return tr('Сервер не принял документ — попробуем ещё раз позже');
  return tr('Не получилось отправить документ');
}

/// Поля документа с понятными подписями: «Фамилия» → «ERIKSSON», «Тип» → «Паспорт», «Действует до» → «15.04.2032».
/// Для «Заполнить из паспорта» в анкете гида. Подписи — русские, как в [docFieldNames] (применять tr при показе).
Map<String, String> docFieldsFor(MyDoc d) {
  final out = <String, String>{};
  for (final e in docFieldNames.entries) {
    var v = d.fields[e.key] ?? '';
    if (e.key == 'type') v = docTypes[v.isEmpty ? 'other' : v] ?? v;
    if (e.key == 'expiry' && v.isEmpty && d.expires > 0) {
      final t = DateTime.fromMillisecondsSinceEpoch(d.expires);
      v = '${t.day.toString().padLeft(2, '0')}.${t.month.toString().padLeft(2, '0')}.${t.year}';
    }
    if (v.isNotEmpty) out[e.value] = v;
  }
  return out;
}

/// То же по ключам полей ([docFieldNames]): `surname`, `given`, `number`, `birth`, `expiry`… (без служебных).
Map<String, String> docFieldsByKey(MyDoc d) => {for (final e in d.publicFields.entries) if (e.value.isNotEmpty) e.key: e.value};

/// Запись журнала «открыли документ»: название, время, кто открыл (null — неизвестно, старые версии).
typedef DocSeen = ({String name, DateTime at, String? who});

class DocsService extends ChangeNotifier {
  DocsService(
    this.repo,
    this.direct, {
    required this.serverOn,
    Future<int> Function(String tripHash, String id, Uint8List body)? put,
    Future<Uint8List?> Function(String tripHash, String id)? get,
    Future<void> Function(String tripHash, String id)? have,
    Future<Directory> Function()? baseDir,
    Future<void> Function(String tripId, String title, String body)? notify,
    bool timers = true,
  })  : _put = put ?? _httpPut(repo.deviceId),
        _get = get ?? _httpGet,
        _have = have ?? _httpHave(repo.deviceId),
        _baseDir = baseDir ?? getApplicationDocumentsDirectory,
        _notify = notify ?? ((t, title, body) => showTripNotice(tripId: t, title: title, body: body)) {
    repo.ingestListeners.add(_onIngested);
    repo.memberKeyListeners.add(_onKey);
    if (timers) {
      _timer = Timer.periodic(const Duration(minutes: 10), (_) => maintain());
      // очередь: пока есть что досылать СЕЙЧАС (получатель с ключом, а связи или сервера не было) — проверяем
      // через 1, 2, 4, 8 минут. То, что ждёт ключа получателя или гида, досылается по событию (_onKey, роли),
      // а не опросом; раз в 10 минут всё равно идёт общий maintain.
      _queueTimer = Timer.periodic(const Duration(minutes: 1), (_) {
        if (!_hasQueue || !serverOn()) return; // без связи досылать нечего
        if (++_queueTick < _queueEvery) return;
        _queueTick = 0;
        unawaited(pumpAll().then((_) {
          if (_hasQueue && _queueEvery < 8) _queueEvery *= 2;
        }));
      });
      Future.delayed(const Duration(seconds: 30), maintain);
    }
  }

  final Repo repo;
  final DirectService direct;
  final bool Function() serverOn;
  final Future<int> Function(String tripHash, String id, Uint8List body) _put;
  final Future<Uint8List?> Function(String tripHash, String id) _get;
  final Future<void> Function(String tripHash, String id) _have;
  final Future<Directory> Function() _baseDir;
  final Future<void> Function(String tripId, String title, String body) _notify;
  Timer? _timer, _queueTimer;
  final _shareLock = _Lock(), _guideLock = _Lock();
  bool _hasQueue = true; // уточняется при первой проверке
  int _queueEvery = 1, _queueTick = 0; // пауза между проходами очереди (минуты) растёт, пока не выходит

  /// В очереди появилось новое (или пришёл ключ) — досылать без паузы.
  void _wake() {
    _hasQueue = true;
    _queueEvery = 1;
    _queueTick = 0;
  }

  /// Есть ли что досылать опросом (для теста).
  @visibleForTesting
  bool get hasQueue => _hasQueue;

  // x-dev — владелец копии: по нему сервер понимает, что получатель скачал, и удаляет её
  static Future<int> Function(String, String, Uint8List) _httpPut(String dev) => (trip, id, body) async {
        final r = await http
            .put(Uri.https(serverHost, '/blob/$trip/$id'),
                body: body, headers: {'content-type': 'application/octet-stream', 'x-dev': dev, ...await ServerAuth.headers('PUT', '/blob/$trip/$id')})
            .timeout(const Duration(minutes: 3));
        return r.statusCode;
      };

  static Future<Uint8List?> _httpGet(String trip, String id) async {
    final r = await http.get(Uri.https(serverHost, '/blob/$trip/$id')).timeout(const Duration(minutes: 3));
    if (r.statusCode == 404) throw const DocGone();
    return r.statusCode == 200 ? r.bodyBytes : null;
  }

  static Future<void> Function(String, String) _httpHave(String dev) => (trip, id) async {
        // общая очередь «получено» с повтором (нет сети, 403 «ещё не участник») — иначе копия лежала бы на сервере до срока
        final q = MediaService.instance;
        if (q != null) {
          q.haveHash(trip, id);
          return;
        }
        await http.post(Uri.https(serverHost, '/blob-have'),
            headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/blob-have')}, body: jsonEncode({'t': trip, 'dev': dev, 'ids': [id]}));
      };

  // ---------------- свои документы ----------------

  Future<List<MyDoc>> list() async => [for (final j in (await repo.getJson('my_docs') as List? ?? const [])) MyDoc.fromJson(j as Map)];

  Future<MyDoc?> byId(String id) async => (await list()).where((d) => d.id == id).firstOrNull;

  Future<void> _save(List<MyDoc> docs) async {
    await repo.setJson('my_docs', [for (final d in docs) d.toJson()]);
    notifyListeners();
  }

  Future<Directory> _dir(String sub) async {
    final d = Directory(p.join((await _baseDir()).path, sub));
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

  /// Несколько снимков (страницы) — один документ: PDF из страниц; одна страница — обычное фото.
  Future<MyDoc> addPages(List<String> pages) async {
    if (pages.length == 1) return add(pages.first);
    final doc = pw.Document();
    for (final path in pages) {
      final img = pw.MemoryImage(await File(path).readAsBytes());
      doc.addPage(pw.Page(pageFormat: PdfPageFormat.a4, margin: const pw.EdgeInsets.all(12), build: (_) => pw.Center(child: pw.Image(img, fit: pw.BoxFit.contain))));
    }
    final tmp = p.join((await _dir('tmp')).path, '${newId()}.pdf');
    await File(tmp).writeAsBytes(await doc.save());
    try {
      return await add(tmp);
    } finally {
      try {
        await File(tmp).delete();
      } catch (_) {}
    }
  }

  /// Распознать документ на телефоне: тип, ФИО, номер, даты, срок действия (ТЗ 6.13).
  /// Название «Документ N» заменяется на «Паспорт — Anna», срок действия подставляется сам.
  /// [again] — «Распознать ещё раз»: новые данные заменяют распознанные раньше, но не исправленные вручную.
  /// Возвращает true, если что-то распознано.
  Future<bool> recognize(MyDoc d, {bool again = false, List<String> sources = const []}) async {
    try {
      final text = (await Future.wait([for (final s in (sources.isEmpty ? [d.path] : sources)) recognizeText(s)])).join('\n');
      if (text.trim().isEmpty) return false;
      applyRecognized(d, recognizeDoc(text), again: again, others: [for (final x in await list()) if (x.id != d.id) x]);
      await update(d);
      return d.recognized;
    } catch (e) {
      debugPrint('docs: распознавание: $e');
      return false;
    }
  }

  /// Слить распознанное [f] в документ (без телефона — для тестов).
  static void applyRecognized(MyDoc d, DocFields f, {bool again = false, List<MyDoc> others = const []}) {
    final manual = manualKeys(d);
    final autoName = isAutoName(d);
    final oldExpiry = d.fields['expiry'];
    final guess = {for (final k in (f['_guess'] ?? '').split(',')) if (k.isNotEmpty && !manual.contains(k)) k};
    final merged = again
        ? {...d.fields, ...f, for (final k in manual) if (d.fields[k] != null) k: d.fields[k]!}
        : {...f, ...d.fields};
    // «угадано» — только для полей, которые взяты из этого распознавания
    final keepGuess = again ? guess : {...d.guessed, for (final k in guess) if (d.fields[k] == null) k};
    merged.remove('_guess');
    if (keepGuess.isNotEmpty) merged['_guess'] = keepGuess.join(',');
    d.fields = merged;
    if (autoName) d.name = uniqueTitle(d, others);
    // срок действия: новый, если не вписан вручную (раньше «ещё раз» его не обновлял)
    if (d.expires == 0 || (again && !manual.contains('expiry') && d.fields['expiry'] != oldExpiry)) {
      final ms = dmyToMs(d.fields['expiry']);
      if (ms > 0 || d.expires == 0) d.expires = ms;
    }
  }

  /// Название по типу и имени; если такое уже есть — с хвостом номера («Паспорт — Anna ·1234») или «(2)».
  static String uniqueTitle(MyDoc d, List<MyDoc> others) {
    final base = docTitle(d.fields);
    bool taken(String n) => others.any((o) => o.name == n);
    if (!taken(base)) return base;
    final num = (d.fields['number'] ?? '').replaceAll(RegExp(r'\s'), '');
    if (num.length >= 4) {
      final n = '$base ·${num.substring(num.length - 4)}';
      if (!taken(n)) return n;
    }
    var i = 2;
    while (taken('$base ($i)')) {
      i++;
    }
    return '$base ($i)';
  }

  /// Поля, исправленные вручную (их не перезаписывает «Распознать ещё раз»).
  static Set<String> manualKeys(MyDoc d) => {for (final k in (d.fields['_manual'] ?? '').split(',')) if (k.isNotEmpty) k};

  static void markManual(MyDoc d, String key) {
    d.fields['_manual'] = {...manualKeys(d), key}.join(',');
    final g = d.guessed..remove(key);
    if (g.isEmpty) {
      d.fields.remove('_guess');
    } else {
      d.fields['_guess'] = g.join(',');
    }
  }

  /// Название придумано приложением («Документ 3», «Паспорт — Anna», «Паспорт — Anna ·1234», «Паспорт (2)»),
  /// а не вписано человеком.
  static bool isAutoName(MyDoc d) {
    if (RegExp(r'^Документ \d+$').hasMatch(d.name)) return true;
    for (final t in docTypes.keys) {
      final base = docTitle({...d.fields, 'type': t});
      if (d.name == base) return true;
      if (RegExp('^${RegExp.escape(base)}( ·[0-9A-Za-z]{4}| \\(\\d+\\))\$').hasMatch(d.name)) return true;
    }
    return false;
  }

  /// Срок действия поменяли вручную (диалог «Название и срок»): поле «Действует до» — то же самое.
  static void setExpires(MyDoc d, int ms) {
    d.expires = ms;
    if (ms > 0) {
      final t = DateTime.fromMillisecondsSinceEpoch(ms);
      d.fields['expiry'] = '${t.day.toString().padLeft(2, '0')}.${t.month.toString().padLeft(2, '0')}.${t.year}';
    } else {
      d.fields.remove('expiry');
    }
    markManual(d, 'expiry');
  }

  Future<void> update(MyDoc d) async {
    final docs = await list();
    await _save([for (final x in docs) x.id == d.id ? d : x]);
  }

  /// Заменить файл документа (название и срок остаются). У гидов, которым он отправлен, — заменится сам.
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
    for (final id in await repo.tripIds()) {
      for (final e in (await sharedIn(id)).entries) {
        if (e.value['doc'] == d.id || (e.value['doc'] == null && e.key == d.id)) await resend(id, e.key);
      }
    }
  }

  /// Удалить документ: с телефона и у всех, кому он отправлен.
  Future<void> remove(MyDoc d) async {
    for (final id in await repo.tripIds()) {
      for (final e in (await sharedIn(id)).entries) {
        if (e.value['doc'] == d.id || (e.value['doc'] == null && e.key == d.id)) await unshare(id, e.key);
      }
    }
    await _save([for (final x in await list()) if (x.id != d.id) x]);
    try {
      await File(d.path).delete();
    } catch (_) {}
  }

  // ---------------- «Документы для гида»: отправка ----------------

  /// Гид поездки (роль «гид»; без ролей — организатор).
  Future<Member?> guideOf(TripBundle b) async {
    final r = await repo.roles(b.trip.id);
    return b.member(r.guide);
  }

  /// Кто получает мои документы: гид и помощники (кроме меня).
  Future<List<Member>> staffOf(TripBundle b) async {
    final r = await repo.roles(b.trip.id);
    return [for (final id in r.staff) if (b.member(id) case final m? when !m.isMe) m];
  }

  /// Что я отправил в этой поездке: ключ → {doc, for, forName, name, ts, sig, all: {получатель: share}, share, err}.
  /// Ключ — id документа (за себя) или «id@участник» (за ребёнка). Запись есть — документ «отправляется»:
  /// получатели из `all` его получили (или получат с сервера), остальные гид и помощники — в очереди.
  Future<Map<String, Map>> sharedIn(String tripId) async {
    final j = await repo.getJson('doc_shared:$tripId');
    return j is Map ? {for (final e in j.entries) '${e.key}': Map.of(e.value as Map)} : {};
  }

  Future<void> _setShared(String tripId, Map<String, Map> m) async {
    await repo.setJson('doc_shared:$tripId', m);
    notifyListeners();
  }

  static String shareKey(String docId, String forId, String meId) => forId == meId ? docId : '$docId@$forId';

  /// Согласие — для каждой поездки (получатели в разных поездках разные).
  Future<bool> consentGiven(String tripId) async => await repo.getSetting('docs_consent:$tripId') == '1';
  Future<void> giveConsent(String tripId) => repo.setSetting('docs_consent:$tripId', '1');

  /// Отправить документы гиду и помощникам — за себя или за ребёнка ([forMemberId]).
  /// Без связи, без ключа телефона гида или пока гид неизвестен — документ встаёт в очередь и уйдёт сам.
  /// Уже отправленный документ отправляется заново (старые копии отзываются).
  Future<DocShareResult> share(TripBundle b, List<MyDoc> docs, {String? forMemberId}) async {
    final me = b.me;
    if (me == null) throw const DocsError('notMember');
    if (await repo.isFinished(b.trip.id)) throw const DocsError('finished');
    final forM = b.member(forMemberId) ?? me;
    await _shareLock.run(() async {
      final shared = await sharedIn(b.trip.id);
      for (final d in docs) {
        final k = shareKey(d.id, forM.id, me.id);
        final old = shared[k];
        if (old != null) await _revokeAll(b.trip.id, old);
        shared[k] = {
          'doc': d.id,
          'for': forM.id,
          'forName': forM.name,
          'name': d.name,
          'sig': d.signature,
          'ts': DateTime.now().millisecondsSinceEpoch,
          'all': <String, String>{},
        };
      }
      await _setShared(b.trip.id, shared);
    });
    _wake();
    await pump(b.trip.id);
    // итог — по всем отправленным сейчас документам
    final sent = <String>{}, waiting = <String>{};
    var reason = DocWait.none;
    for (final s in await statusIn(b)) {
      if (!docs.any((d) => s.docId == d.id) || s.forId != forM.id) continue;
      sent.addAll(s.delivered.map((m) => m.name));
      waiting.addAll(s.waiting.map((m) => m.name));
      if (s.reason != DocWait.none) reason = s.reason;
    }
    return DocShareResult(sent.toList(), waiting.toList(), reason);
  }

  /// Отправить заново (документ изменили или получатель потерял копию).
  Future<void> resend(String tripId, String key) async {
    final d0 = await byId(key) ?? await byId(key.split('@').first);
    await _shareLock.run(() async {
      final shared = await sharedIn(tripId);
      final s = shared[key];
      if (s == null) return;
      await _revokeAll(tripId, s);
      final d = await byId('${s['doc'] ?? key}') ?? d0;
      if (d == null) {
        shared.remove(key);
      } else {
        s
          ..['all'] = <String, String>{}
          ..['name'] = d.name
          ..['sig'] = d.signature
          ..remove('err')
          ..remove('share');
      }
      await _setShared(tripId, shared);
    });
    _wake();
    await pump(tripId);
  }

  Future<void> _revokeAll(String tripId, Map s) async {
    final all = s['all'] as Map?;
    if (all != null && all.isNotEmpty) {
      for (final e in all.entries) {
        await _emitUnshare(tripId, '${e.key}', '${e.value}');
      }
    } else if (s['share'] is String) {
      // до 1.1: только гиду, без списка получателей
      final b = await repo.bundle(tripId);
      for (final m in await staffOf(b)) {
        await _emitUnshare(tripId, m.id, s['share'] as String);
      }
    }
  }

  Future<void> _emitUnshare(String tripId, String toId, String shareId) => repo.emitEvent(tripId, 'doc.unshare', {'to': toId, 'share': shareId});

  /// Отозвать документ у гида и помощников: удалится у них, как только запись дойдёт.
  Future<void> unshare(String tripId, String key) => _shareLock.run(() async {
        final shared = await sharedIn(tripId);
        final s = shared.remove(key);
        if (s == null) return;
        await _revokeAll(tripId, s);
        await _setShared(tripId, shared);
      });

  final _pumping = <String, Future<void>>{};

  /// Досылка очереди во всех поездках.
  Future<void> pumpAll() async {
    var any = false;
    for (final id in await repo.tripIds()) {
      if ((await sharedIn(id)).isEmpty) continue;
      await pump(id);
      if ((await _pendingCount(id, sendable: true)) > 0) any = true;
    }
    _hasQueue = any;
  }

  /// Сколько документов ещё не у всех. [sendable] — только те, что можно отправить прямо сейчас:
  /// у получателя есть ключ и файл не отвергнут сервером как слишком большой (остальное ждёт события).
  Future<int> _pendingCount(String tripId, {bool sendable = false}) async {
    if (sendable && await repo.isFinished(tripId)) return 0;
    final b = await repo.bundle(tripId);
    final staff = await staffOf(b);
    var n = 0;
    for (final s in (await sharedIn(tripId)).values) {
      final all = (s['all'] as Map?) ?? const {};
      if (sendable) {
        if (s['err'] != 'big' && staff.any((m) => !all.containsKey(m.id) && m.pub != null)) n++;
      } else if (staff.isEmpty || staff.any((m) => !all.containsKey(m.id))) {
        n++;
      }
    }
    return n;
  }

  /// Привести отправленное в порядок: досылка гиду и помощникам, которых ещё нет; отзыв у тех,
  /// кто больше не гид и не помощник. Ничего не бросает — ошибки остаются в записи (`err`).
  Future<void> pump(String tripId) {
    // строго по очереди: хвост цепочки — последний запрошенный проход (иначе два прохода сразу пошлют документ дважды)
    final f = (_pumping[tripId] ?? Future<void>.value()).then((_) => _pump(tripId));
    _pumping[tripId] = f;
    unawaited(f.whenComplete(() {
      if (identical(_pumping[tripId], f)) _pumping.remove(tripId);
    }));
    return f;
  }

  Future<void> _pump(String tripId) async {
    try {
      if (await repo.isFinished(tripId)) return;
      final b = await repo.bundle(tripId);
      final me = b.me;
      if (me == null) return;
      final staff = await staffOf(b);
      final staffIds = {for (final m in staff) m.id};
      final docs = {for (final d in await list()) d.id: d};
      // 1) быстро и под замком: отозвать у снятых с роли, убрать удалённые документы, составить список «что отправить»
      final jobs = await _shareLock.run(() async {
        final shared = await sharedIn(tripId);
        final out = <(String, Map, List<Member>)>[];
        if (shared.isEmpty) return out;
        var changed = false;
        for (final k in shared.keys.toList()) {
          final s = shared[k]!;
          final all = Map<String, String>.from((s['all'] as Map?) ?? const {});
          // до 1.1: {share, to?} без all
          if (s['all'] == null && s['share'] is String) {
            final g = b.member((await repo.roles(tripId)).guide);
            if (g != null && !g.isMe) all[g.id] = s['share'] as String;
          }
          // сняли с роли (или вышел) — отозвать у него
          for (final rid in all.keys.toList()) {
            if (!staffIds.contains(rid)) {
              await _emitUnshare(tripId, rid, all.remove(rid)!);
              changed = true;
            }
          }
          s['all'] = all;
          final d = docs['${s['doc'] ?? k}'];
          if (d == null || !File(d.path).existsSync()) {
            // документ удалили с телефона — отзываем везде
            for (final e in all.entries) {
              await _emitUnshare(tripId, e.key, e.value);
            }
            shared.remove(k);
            changed = true;
            continue;
          }
          final todo = staff.where((m) => !all.containsKey(m.id)).toList();
          if (todo.isEmpty) {
            if (s.remove('err') != null) changed = true;
            continue;
          }
          if (todo.every((m) => m.pub == null) || !serverOn()) continue; // ждём ключ или связь
          out.add((k, Map.of(s), todo.where((m) => m.pub != null).toList()));
        }
        if (changed) await _setShared(tripId, shared);
        return out;
      });
      // 2) отправка: каждая учитывается сразу, как ушла (оборвётся на следующей — эта уже учтена и её можно отозвать)
      for (final (k, s, todo) in jobs) {
        final d = docs['${s['doc'] ?? k}']!;
        final forId = '${s['for'] ?? me.id}';
        final forName = '${s['forName'] ?? b.member(forId)?.name ?? me.name}';
        Uint8List? plain;
        for (final m in todo) {
          plain ??= await File(d.path).readAsBytes();
          final shareId = 'doc-${newId()}';
          final key = Uint8List.fromList(List.generate(32, (_) => Random.secure().nextInt(256)));
          final enc = await compute(_encrypt, [key, plain]);
          int code;
          try {
            code = await _put(NearbySync.tripHash(tripId), shareId, enc);
          } catch (e) {
            debugPrint('docs: отправка: $e');
            await _record(tripId, k, err: 'net');
            break;
          }
          TrafficMeter.add(enc.length);
          if (code != 200) {
            await _record(tripId, k, err: code == 413 ? 'big' : 'srv$code');
            break;
          }
          final sealed = await direct.sealFor(
            m.pub!,
            utf8.encode(jsonEncode({
              'share': shareId,
              'doc': k,
              'from': forId,
              'fromName': forName,
              'by': me.id,
              'byName': me.name,
              'name': d.name,
              'mime': d.mime ?? mimeOf(d.path),
              'size': enc.length,
              'expires': d.expires,
              'fields': d.publicFields,
              'key': base64Encode(key),
            })),
          );
          await repo.emitEvent(tripId, 'doc.share', {'to': m.id, ...sealed});
          await _record(tripId, k, to: m.id, shareId: shareId);
        }
      }
    } catch (e) {
      debugPrint('docs: очередь $tripId: $e');
    }
  }

  /// Записать результат отправки (под замком, по свежему состоянию): получатель получил копию / ошибка.
  Future<void> _record(String tripId, String k, {String? to, String? shareId, String? err}) => _shareLock.run(() async {
        final shared = await sharedIn(tripId);
        final s = shared[k];
        if (s == null) {
          // пока грузили, документ отозвали — копия уже ушла, отзываем и её
          if (to != null && shareId != null) await _emitUnshare(tripId, to, shareId);
          return;
        }
        if (to != null && shareId != null) {
          final all = Map<String, String>.from((s['all'] as Map?) ?? const {});
          all[to] = shareId;
          s
            ..['all'] = all
            ..['share'] ??= shareId
            ..remove('err');
        } else if (err != null) {
          s['err'] = err;
        }
        await _setShared(tripId, shared);
      });

  /// Состояние отправленного в поездке — для экрана участника.
  Future<List<DocShareStatus>> statusIn(TripBundle b) async {
    final me = b.me;
    if (me == null) return [];
    final staff = await staffOf(b);
    final docs = {for (final d in await list()) d.id: d};
    final out = <DocShareStatus>[];
    for (final e in (await sharedIn(b.trip.id)).entries) {
      final s = e.value;
      final all = (s['all'] as Map?) ?? (s['share'] != null ? {'?': s['share']} : const {});
      final delivered = [for (final m in staff) if (all.containsKey(m.id)) m];
      final waiting = [for (final m in staff) if (!all.containsKey(m.id)) m];
      var reason = DocWait.none;
      if (staff.isEmpty) {
        reason = DocWait.guide;
      } else if (waiting.isNotEmpty) {
        final err = s['err'] as String?;
        reason = waiting.every((m) => m.pub == null)
            ? DocWait.key
            : !serverOn() || err == 'net'
                ? DocWait.net
                : err == 'big'
                    ? DocWait.big
                    : err != null
                        ? DocWait.error
                        : waiting.any((m) => m.pub == null)
                            ? DocWait.key
                            : DocWait.none; // отправляется прямо сейчас
      }
      final docId = '${s['doc'] ?? e.key}';
      final d = docs[docId];
      out.add(DocShareStatus(
        key: e.key,
        docId: docId,
        forId: '${s['for'] ?? me.id}',
        forName: '${s['forName'] ?? me.name}',
        name: '${s['name'] ?? d?.name ?? 'Документ'}',
        ts: (s['ts'] as num?)?.toInt() ?? 0,
        delivered: delivered,
        waiting: waiting,
        reason: reason,
        stale: d != null && s['sig'] != null && s['sig'] != d.signature,
      ));
    }
    return out;
  }

  /// Журнал для отправителя: кто и когда открывал мои документы (новые сверху).
  Future<List<DocSeen>> seenLog(TripBundle b) async {
    final me = b.me;
    if (me == null) return [];
    final names = <String, String>{};
    for (final v in (await sharedIn(b.trip.id)).values) {
      final n = v['for'] != null && v['for'] != me.id ? '${v['name']} (${v['forName']})' : '${v['name'] ?? 'Документ'}';
      if (v['share'] is String) names[v['share'] as String] = n;
      for (final sh in ((v['all'] as Map?) ?? const {}).values) {
        names['$sh'] = n;
      }
    }
    final old = await repo.getJson('doc_names:${b.trip.id}');
    if (old is Map) {
      for (final e in old.entries) {
        names.putIfAbsent('${e.key}', () => '${e.value}');
      }
    }
    final r = await repo.roles(b.trip.id);
    String? who(SyncEvent e) {
      final by = e.data['by'] as String? ?? b.members.where((m) => m.device == e.device).firstOrNull?.id;
      final m = b.member(by);
      if (m == null) return null;
      return r.isGuide(m.id) ? trf('{0} (гид)', [m.name]) : r.isAssistant(m.id) ? trf('{0} (помощник)', [m.name]) : m.name;
    }

    return [
      for (final e in (await repo.eventsOfType(b.trip.id, 'doc.seen')).reversed)
        if (e.data['to'] == me.id && names.containsKey(e.data['share']))
          (name: names[e.data['share']]!, at: DateTime.fromMillisecondsSinceEpoch(e.ts), who: who(e)),
    ];
  }

  // ---------------- у гида и помощников ----------------

  Future<List<GuideDoc>> guideDocs(String tripId) async => [for (final j in (await repo.getJson('guide_docs:$tripId') as List? ?? const [])) GuideDoc.fromJson(j as Map)];

  /// Кого не хватает: взрослые участники (не сотрудники), от которых у меня нет документов.
  /// [noApp] — у кого нет своего телефона в поездке (им не написать — гид добавляет документы сам или просит лично).
  Future<({List<Member> missing, List<Member> noApp})> missingDocs(TripBundle b) async {
    final r = await repo.roles(b.trip.id);
    final got = await receivedBy(b.trip.id);
    final missing = <Member>[], noApp = <Member>[];
    for (final m in b.members) {
      if (m.isMe || m.isChild || r.privileged(m.id) || (got[m.id] ?? 0) > 0) continue;
      (m.device == null ? noApp : missing).add(m);
    }
    return (missing: missing, noApp: noApp);
  }

  /// Сколько документов у меня от каждого участника (участник → число).
  Future<Map<String, int>> receivedBy(String tripId) async {
    final out = <String, int>{};
    for (final d in await guideDocs(tripId)) {
      out[d.from] = (out[d.from] ?? 0) + 1;
    }
    return out;
  }

  Future<void> _setGuideDocs(String tripId, List<GuideDoc> l) async {
    await repo.setJson('guide_docs:$tripId', [for (final d in l) d.toJson()]);
    notifyListeners();
  }

  void _onIngested(List<SyncEvent> events) {
    final pumpTrips = <String>{};
    for (final e in events) {
      switch (e.type) {
        case 'doc.share':
          unawaited(_receive(e));
        case 'doc.unshare':
          unawaited(_drop(e.tripId, e.data['to'] as String?, e.data['share'] as String?));
        case 'doc.seen':
          notifyListeners();
        case 'doc.lost':
          unawaited(_lost(e));
        case 'member.del':
          unawaited(_dropFrom(e.tripId, e.data['member'] as String?));
          pumpTrips.add(e.tripId);
        case 'role':
          unawaited(_roleChanged(e.tripId));
          pumpTrips.add(e.tripId);
        case 'ident' || 'member':
          pumpTrips.add(e.tripId); // пришёл ключ телефона гида — досылаем очередь
      }
    }
    for (final t in pumpTrips) {
      unawaited(pump(t));
    }
  }

  /// У участника появился ключ телефона — досылаем то, что ждало его (гиду или помощнику).
  void _onKey(String tripId, String memberId) {
    _wake();
    unawaited(pump(tripId));
  }

  Future<String?> _myId(String tripId) async => (await repo.bundle(tripId)).me?.id;

  Future<void> _receive(SyncEvent e) async {
    try {
      if (e.data['to'] != await _myId(e.tripId)) return;
      if (await repo.isFinished(e.tripId)) return;
      final j = jsonDecode(utf8.decode(await direct.openSealed(e.data['eph'] as String, e.data['box'] as String))) as Map;
      final d = GuideDoc.fromJson({...j, 'ts': e.ts});
      // уже отозван (запись «отозвать» пришла раньше)?
      final un = await repo.eventsOfType(e.tripId, 'doc.unshare');
      if (un.any((u) => u.data['share'] == d.share)) return;
      var replaced = false;
      final added = await _guideLock.run(() async {
        final l = await guideDocs(e.tripId);
        if (l.any((x) => x.share == d.share)) return false;
        // новая копия того же документа — заменяет старую
        final keep = <GuideDoc>[];
        for (final x in l) {
          if (d.doc.isNotEmpty && x.doc == d.doc && x.by == d.by) {
            await _deleteFile(x.path);
            replaced = true;
          } else {
            keep.add(x);
          }
        }
        await _setGuideDocs(e.tripId, [...keep, d]);
        return true;
      });
      if (!added) return;
      unawaited(_notify(e.tripId, tr('Документы для гида'),
          replaced ? trf('{0} обновил(а) «{1}»', [d.byName, d.name]) : trf('{0} прислал(а) «{1}»', [d.fromName == d.byName ? d.byName : '${d.byName} → ${d.fromName}', d.name])).catchError((_) {}));
      unawaited(_download(e.tripId, d));
    } catch (err) {
      debugPrint('docs: не открылся документ: $err');
    }
  }

  Future<void> _download(String tripId, GuideDoc d) async {
    if (!serverOn() || d.path != null || d.lost) return;
    try {
      final hash = NearbySync.tripHash(tripId);
      Uint8List? body;
      try {
        body = await _get(hash, d.share);
      } on DocGone {
        // сервер уже не хранит (прошло 10 дней) — попросить отправителя прислать заново
        await _guideLock.run(() async {
          final l = await guideDocs(tripId);
          for (final x in l) {
            if (x.share == d.share) x.lost = true;
          }
          await _setGuideDocs(tripId, l);
        });
        await repo.emitEvent(tripId, 'doc.lost', {'to': d.by, 'share': d.share});
        return;
      }
      if (body == null) return;
      TrafficMeter.add(body.length);
      final plain = await compute(_decrypt, [Uint8List.fromList(base64Decode(d.key)), body]);
      final ext = d.mime == 'application/pdf' ? '.pdf' : (d.isImage ? (_ext(d.name).isNotEmpty ? _ext(d.name) : '.jpg') : _ext(d.name));
      final path = p.join((await _dir('guide/$tripId')).path, '${d.share}$ext');
      await File(path).writeAsBytes(plain);
      final kept = await _guideLock.run(() async {
        final l = await guideDocs(tripId);
        if (!l.any((x) => x.share == d.share)) return false;
        for (final x in l) {
          if (x.share == d.share) x.path = path;
        }
        await _setGuideDocs(tripId, l);
        return true;
      });
      if (!kept) {
        await _deleteFile(path); // пока качали — отозвали
        return;
      }
      // сервер удалит копию сразу (ТЗ 6.13)
      await _have(hash, d.share);
    } catch (err) {
      debugPrint('docs: скачивание ${d.share}: $err');
    }
  }

  /// Скачать всё, что ещё не скачано (кнопка «Повторить» у гида).
  Future<void> retryDownloads(String tripId) async {
    for (final d in (await guideDocs(tripId)).where((d) => d.path == null && !d.lost)) {
      await _download(tripId, d);
    }
  }

  /// Получатель потерял копию — отправить ему заново.
  Future<void> _lost(SyncEvent e) async {
    try {
      final share = e.data['share'] as String?;
      if (share == null || e.data['to'] != await _myId(e.tripId)) return;
      final found = await _shareLock.run(() async {
        final shared = await sharedIn(e.tripId);
        for (final s in shared.values) {
          final all = Map<String, String>.from((s['all'] as Map?) ?? const {});
          final who = all.entries.where((x) => x.value == share).firstOrNull?.key;
          if (who == null) continue;
          all.remove(who);
          s['all'] = all;
          await _setShared(e.tripId, shared);
          return true;
        }
        return false;
      });
      if (found) {
        _wake();
        await pump(e.tripId);
      }
    } catch (err) {
      debugPrint('docs: lost $err');
    }
  }

  Future<void> _drop(String tripId, String? to, String? share) async {
    if (share == null) return;
    await _guideLock.run(() async {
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
    });
  }

  Future<void> _dropFrom(String tripId, String? member) async {
    if (member == null) return;
    await _guideLock.run(() async {
      final l = await guideDocs(tripId);
      if (!l.any((d) => d.from == member || d.by == member)) return;
      for (final d in l.where((d) => d.from == member || d.by == member)) {
        await _deleteFile(d.path);
      }
      await _setGuideDocs(tripId, [for (final d in l) if (d.from != member && d.by != member) d]);
    });
  }

  /// Меня сняли с роли гида или помощника — чужие документы удаляются сразу (не ждём отзыва).
  Future<void> _roleChanged(String tripId) async {
    try {
      if (await repo.isPrivileged(tripId)) return;
      await _guideLock.run(() async {
        final l = await guideDocs(tripId);
        if (l.isEmpty) return;
        for (final d in l) {
          await _deleteFile(d.path);
        }
        await _setGuideDocs(tripId, []);
      });
    } catch (e) {
      debugPrint('docs: роль $e');
    }
  }

  Future<void> _deleteFile(String? path) async {
    if (path == null) return;
    try {
      await File(path).delete();
    } catch (_) {}
  }

  /// Открыли документ: запись отправителю (журнал «Анна (гид) открыла …»), не чаще раза в сутки на документ.
  Future<void> opened(String tripId, GuideDoc d) async {
    final k = 'doc_seen_day:${d.share}';
    final day = DateTime.now().toIso8601String().substring(0, 10);
    if (await repo.getSetting(k) == day) return;
    await repo.setSetting(k, day);
    final me = await _myId(tripId);
    await repo.emitEvent(tripId, 'doc.seen', {'to': d.by, 'share': d.share, if (me != null) 'by': me});
  }

  /// Гид просит документы: сообщение в «Важное» с @упоминанием тех, кто ещё не прислал ([who]; пусто — всем).
  Future<void> ask(TripBundle b, {List<Member> who = const []}) {
    final at = [for (final m in who) if (m.device != null) m.device!];
    final names = who.map((m) => '@${m.name}').join(' ');
    return repo.sendText(
      Message(
        id: newId(),
        tripId: b.trip.id,
        authorId: b.me?.id,
        kind: MsgKind.text,
        text: '📄 Пожалуйста, пришлите документы для поездки${names.isEmpty ? '' : ' — $names'}: '
            '(меню поездки ⋮ → «Документы для гида»). Их увидят только гид и помощники, только в приложении и только до конца поездки.',
        created: DateTime.now(),
        channel: 1,
      ),
      at: at,
    );
  }

  /// Когда удалятся документы у гида (поездка завершена — сразу; забыли завершить — через 3 дня после окончания).
  Future<DateTime> deleteAt(Trip t) async {
    final st = await repo.finishState(t);
    if (st.finished) return DateTime.fromMillisecondsSinceEpoch(st.at);
    return DateTime(t.end.year, t.end.month, t.end.day).add(const Duration(days: 4));
  }

  /// Раз в 10 минут: докачать документы гиду, удалить после завершения поездки, досылка очереди, забыть отправленное.
  Future<void> maintain() async {
    try {
      for (final id in await repo.tripIds()) {
        final l = await guideDocs(id);
        final finished = await repo.isFinished(id);
        if (l.isNotEmpty) {
          if (finished) {
            await _guideLock.run(() async {
              for (final d in await guideDocs(id)) {
                await _deleteFile(d.path);
              }
              await _setGuideDocs(id, []);
            });
          } else {
            for (final d in l.where((d) => d.path == null)) {
              await _download(id, d);
            }
          }
        }
        if (finished) {
          final sh = await sharedIn(id);
          if (sh.isNotEmpty) {
            // названия — для журнала «открыл», сами отметки «отправлено» больше не нужны
            await repo.setJson('doc_names:$id', {
              for (final v in sh.values) ...{
                if (v['share'] is String) v['share']: v['name'],
                for (final s in ((v['all'] as Map?) ?? const {}).values) '$s': v['name'],
              },
            });
            await _shareLock.run(() => _setShared(id, {}));
          }
        }
      }
      await pumpAll();
    } catch (e) {
      debugPrint('docs: $e');
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _queueTimer?.cancel();
    repo.ingestListeners.remove(_onIngested);
    repo.memberKeyListeners.remove(_onKey);
    super.dispose();
  }
}

/// Очередь операций: записи в kv читаются и пишутся целиком, поэтому одновременные изменения нельзя смешивать.
class _Lock {
  Future<void> _tail = Future.value();
  Future<T> run<T>(Future<T> Function() f) {
    final c = Completer<T>();
    final prev = _tail;
    _tail = c.future.then((_) {}, onError: (_) {});
    prev.then((_) async {
      try {
        c.complete(await f());
      } catch (e, st) {
        c.completeError(e, st);
      }
    });
    return c.future;
  }
}

class DocGone implements Exception {
  const DocGone();
}

Future<Uint8List> _encrypt(List<Uint8List> a) async {
  final box = await AesGcm.with256bits().encrypt(a[1], secretKey: SecretKey(a[0]));
  return Uint8List.fromList(box.concatenation());
}

Future<Uint8List> _decrypt(List<Uint8List> a) async {
  final box = SecretBox.fromConcatenation(a[1], nonceLength: 12, macLength: 16);
  return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: SecretKey(a[0])));
}
