// Резервная копия и перенос на новый телефон (ТЗ 10А).
//
// Копия — один файл: база (поездки, чаты, расходы, ключ телефона), свои документы и, по галочке, фото и файлы.
// Шифруется паролем (PBKDF2 → AES-GCM); сохраняется куда скажет человек (Google Диск, Telegram, «Файлы»).
// Перенос: старый телефон шифрует копию случайным ключом и кладёт на сервер (/blob/<случайный>/xfer-…),
// новый сканирует QR (адрес + ключ), скачивает, проверяет копию, а ПОСЛЕ применения при запуске подтверждает серверу
// («получено», blob-have) — только тогда сервер удаляет файл и отвечает старому телефону «забрали». Старый телефон
// стирает свои данные лишь по этому подтверждению: обрыв сети, истёкший срок, ошибка распаковки — не повод стирать
// единственную копию (два телефона с одним ключом сломали бы журнал, но потеря данных хуже).
// Восстановление применяется при следующем запуске (до открытия базы) — см. applyPendingRestore в main.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'dart:async';

import 'package:archive/archive.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

import '../data.dart';
import '../i18n.dart';
import '../sync/server_sync.dart' show serverHost, ServerAuth;

const _magic = [0x52, 0x4D, 0x42, 0x31]; // RMB1
const _maxWithMedia = 300 * 1024 * 1024;
const _maxTransfer = 55 * 1024 * 1024;

Future<String> _dbFile() async => p.join(await getDatabasesPath(), 'roamly.db');

/// Собрать копию (zip в памяти). [media] — с фото и файлами; [limit] — предел размера, больше — без них.
Future<Uint8List> _pack(Repo repo, {required bool media, int limit = _maxWithMedia}) async {
  await repo.checkpoint();
  final docs = await getApplicationDocumentsDirectory();
  final files = <String, String>{'roamly.db': await _dbFile()}; // имя в архиве → путь
  var total = await File(files['roamly.db']!).length();
  if (await docs.exists()) {
    final all = await docs.list(recursive: true).where((e) => e is File).cast<File>().toList();
    // сначала документы, потом остальное (фото, файлы, фотокниги); чужие документы гида не берём
    all.sort((a, b) => (a.path.contains('${p.separator}docs${p.separator}') ? 0 : 1).compareTo(b.path.contains('${p.separator}docs${p.separator}') ? 0 : 1));
    for (final f in all) {
      final rel = p.relative(f.path, from: docs.path);
      if (rel.startsWith('guide')) continue;
      final isDoc = rel.startsWith('docs');
      if (!isDoc && !media) continue;
      final len = await f.length();
      if (!isDoc && total + len > limit) continue;
      total += len;
      files['files/$rel'] = f.path;
    }
  }
  return compute(_zip, files);
}

Uint8List _zip(Map<String, String> files) {
  final a = Archive();
  for (final e in files.entries) {
    final bytes = File(e.value).readAsBytesSync();
    a.addFile(ArchiveFile(e.key, bytes.length, bytes));
  }
  return Uint8List.fromList(ZipEncoder().encode(a));
}

Future<SecretKey> _passKey(String password, List<int> salt) =>
    Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: 60000, bits: 256).deriveKeyFromPassword(password: password, nonce: salt);

Future<Uint8List> _seal(Uint8List zip, SecretKey key, List<int> salt, int mode) async {
  final box = await AesGcm.with256bits().encrypt(zip, secretKey: key);
  return Uint8List.fromList([..._magic, mode, ...salt, ...box.concatenation()]);
}

Future<Uint8List> _unseal(Uint8List data, {String? password, List<int>? rawKey}) async {
  if (data.length < 40 || !listEquals(data.sublist(0, 4), _magic)) throw tr('Это не копия Roamly');
  final mode = data[4];
  final salt = data.sublist(5, 21);
  final key = mode == 0 ? await _passKey(password ?? '', salt) : SecretKey(rawKey ?? const []);
  try {
    final box = SecretBox.fromConcatenation(data.sublist(21), nonceLength: 12, macLength: 16);
    return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: key));
  } on SecretBoxAuthenticationError {
    throw mode == 0 ? tr('Неверный пароль') : tr('Копия повреждена');
  }
}

List<int> _random(int n) => List.generate(n, (_) => Random.secure().nextInt(256));

/// Копия в файл, зашифрованная паролем. Возвращает путь к файлу.
Future<String> makeBackupFile(Repo repo, String password, {required bool media}) async {
  final zip = await _pack(repo, media: media);
  final salt = _random(16);
  final data = await _seal(zip, await _passKey(password, salt), salt, 0);
  final d = DateTime.now();
  final name = 'roamly-${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}.roamly';
  final path = p.join((await getTemporaryDirectory()).path, name);
  await File(path).writeAsBytes(data);
  await repo.setSetting('backup_last', '${d.millisecondsSinceEpoch}');
  return path;
}

/// Проверить копию и подготовить восстановление (применится при следующем запуске).
Future<void> stageRestore(Uint8List data, {String? password, List<int>? rawKey}) async {
  final zip = await _unseal(data, password: password, rawKey: rawKey);
  final a = ZipDecoder().decodeBytes(zip);
  if (a.findFile('roamly.db') == null) throw tr('В копии нет данных');
  final dir = await getApplicationSupportDirectory();
  await File(p.join(dir.path, 'restore_pending.zip')).writeAsBytes(zip);
}

/// При запуске, до открытия базы: заменить данные копией, если она ждёт.
Future<bool> applyPendingRestore() async {
  _confirmTransferSoon(); // перенос с другого телефона: подтвердить серверу, когда копия применена (повторяется при каждом запуске)
  try {
    final f = File(p.join((await getApplicationSupportDirectory()).path, 'restore_pending.zip'));
    if (!await f.exists()) return false;
    final a = ZipDecoder().decodeBytes(await f.readAsBytes());
    final db = await _dbFile();
    for (final suffix in ['', '-wal', '-shm', '-journal']) {
      final x = File('$db$suffix');
      if (await x.exists()) await x.delete();
    }
    final docs = await getApplicationDocumentsDirectory();
    for (final e in a.files) {
      if (!e.isFile) continue;
      final out = e.name == 'roamly.db'
          ? db
          : e.name.startsWith('files/')
              ? p.join(docs.path, e.name.substring(6))
              : null;
      if (out == null || p.isWithin(docs.path, out) == false && out != db) continue;
      await File(out).parent.create(recursive: true);
      await File(out).writeAsBytes(e.content as List<int>);
    }
    // метка для Repo.open: номера своих записей — вперёд, курсоры сервера — заново (иначе соседи
    // посчитают новые записи уже полученными)
    await File('$db.restored').writeAsString('${DateTime.now().millisecondsSinceEpoch}');
    await f.delete();
    return true;
  } catch (e) {
    debugPrint('backup: восстановление: $e');
    return false;
  }
}

// ---------------- перенос по QR ----------------

class Transfer {
  final String hash, name, key; // key — base64url
  Transfer(this.hash, this.name, this.key);
  String get link => 'roamly://move?b=$hash/$name&k=$key';
  static Transfer? parse(String raw) {
    final u = Uri.tryParse(raw);
    if (u == null || u.scheme != 'roamly' || u.host != 'move') return null;
    final b = (u.queryParameters['b'] ?? '').split('/');
    final k = u.queryParameters['k'];
    if (b.length != 2 || k == null || !RegExp(r'^[0-9a-f]{24}$').hasMatch(b[0]) || !b[1].startsWith('xfer-')) return null;
    return Transfer(b[0], b[1], k);
  }

  Uri get uri => Uri.https(serverHost, '/blob/$hash/$name');
}

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// Старый телефон: собрать, зашифровать случайным ключом, положить на сервер. Возвращает QR и признак «без фото».
Future<(Transfer, bool)> startTransfer(Repo repo) async {
  var zip = await _pack(repo, media: true, limit: _maxTransfer);
  var noMedia = false;
  if (zip.length > _maxTransfer) {
    zip = await _pack(repo, media: false);
    noMedia = true;
  }
  final key = _random(32);
  final data = await _seal(zip, SecretKey(key), _random(16), 1);
  final t = Transfer(_hex(_random(12)), 'xfer-${newId()}', base64Url.encode(key).replaceAll('=', ''));
  final r = await http
      .put(t.uri, body: data, headers: {'content-type': 'application/octet-stream', ...await ServerAuth.headers('PUT', t.uri.path)})
      .timeout(const Duration(minutes: 5));
  if (r.statusCode != 200) throw trf('Сервер ответил {0}', [r.statusCode]);
  return (t, noMedia);
}

/// Что сервер говорит о копии для переноса (старый телефон спрашивает его HEAD-ом).
enum TransferState {
  /// Копия на сервере, новый телефон ещё не подтвердил (или нет связи): ждём.
  waiting,

  /// Новый телефон скачал, применил копию и подтвердил: данные здесь можно стирать.
  confirmed,

  /// Копии на сервере нет, а подтверждения не было (прошло больше суток, сбой): ничего не стираем.
  lost,
}

/// Спросить сервер о переносе. Ошибка сети — не результат: остаёмся в «waiting».
Future<TransferState> transferState(Transfer t) async {
  try {
    final r = await http.head(t.uri).timeout(const Duration(seconds: 10));
    if (r.statusCode == 404) return r.headers['x-xfer'] == 'done' ? TransferState.confirmed : TransferState.lost;
  } catch (_) {}
  return TransferState.waiting;
}

/// Новый телефон: скачать, проверить, подготовить восстановление. Подтверждение серверу («получено») — позже,
/// когда копия применена при запуске (см. [applyPendingRestore]), иначе старый телефон стёр бы данные раньше времени.
Future<void> receiveTransfer(Transfer t) async {
  final r = await http.get(t.uri).timeout(const Duration(minutes: 5));
  if (r.statusCode == 404) throw tr('Копия не найдена: её уже забрали или прошло много времени. Начните перенос заново');
  if (r.statusCode != 200) throw trf('Сервер ответил {0}', [r.statusCode]);
  var k = t.key;
  while (k.length % 4 != 0) {
    k += '=';
  }
  await stageRestore(r.bodyBytes, rawKey: base64Url.decode(k));
  await (await _confirmFile()).writeAsString(jsonEncode({'t': t.hash, 'name': t.name}));
}

Future<File> _confirmFile() async => File(p.join((await getApplicationSupportDirectory()).path, 'xfer_confirm.json'));

bool _confirmScheduled = false;

/// После запуска: если ждёт подтверждение переноса и копия уже применена — сказать серверу «получено».
/// Первая попытка через 20 с, не вышло (нет сети) — ещё через 2, 10 и 30 минут; дальше — при следующем запуске
/// (файл остаётся). Старый телефон ждёт этого подтверждения, чтобы стереть свои данные.
void _confirmTransferSoon() {
  if (_confirmScheduled) return;
  _confirmScheduled = true;
  () async {
    for (final wait in const [Duration(seconds: 20), Duration(minutes: 2), Duration(minutes: 10), Duration(minutes: 30)]) {
      await Future.delayed(wait);
      try {
        final f = await _confirmFile();
        if (!await f.exists()) return;
        final pending = File(p.join((await getApplicationSupportDirectory()).path, 'restore_pending.zip'));
        if (await pending.exists()) return; // копия ещё не применена
        final j = (jsonDecode(await f.readAsString()) as Map).cast<String, dynamic>();
        final r = await http
            .post(Uri.https(serverHost, '/blob-have'),
                headers: {'content-type': 'application/json'}, body: jsonEncode({'t': j['t'], 'dev': 'new-${newId()}', 'ids': [j['name']]}))
            .timeout(const Duration(seconds: 15));
        if (r.statusCode == 200) {
          await f.delete();
          return;
        }
      } catch (e) {
        debugPrint('backup: подтверждение переноса: $e');
      }
    }
  }();
}

// Начатый перенос (старый телефон): QR и ожидание переживают закрытие экрана и приложения. Хранится файлом рядом
// с базой, а не в ней: запись в базе уехала бы в копию и на новый телефон.
Future<File> _pendingOutFile() async => File(p.join((await getApplicationSupportDirectory()).path, 'xfer_out.json'));

Future<void> savePendingTransfer(Transfer t, bool noMedia) async {
  try {
    await (await _pendingOutFile()).writeAsString(jsonEncode({'l': t.link, 'n': noMedia, 'ts': DateTime.now().millisecondsSinceEpoch}));
  } catch (_) {}
}

/// Перенос, начатый не больше 26 часов назад (копия живёт на сервере сутки), и признак «без фото».
Future<(Transfer, bool)?> loadPendingTransfer() async {
  try {
    final f = await _pendingOutFile();
    if (!await f.exists()) return null;
    final j = (jsonDecode(await f.readAsString()) as Map).cast<String, dynamic>();
    final t = Transfer.parse('${j['l']}');
    final age = DateTime.now().millisecondsSinceEpoch - ((j['ts'] as num?)?.toInt() ?? 0);
    if (t == null || age < 0 || age > 26 * 3600 * 1000) {
      await f.delete();
      return null;
    }
    return (t, j['n'] == true);
  } catch (_) {
    return null;
  }
}

Future<void> clearPendingTransfer() async {
  try {
    final f = await _pendingOutFile();
    if (await f.exists()) await f.delete();
  } catch (_) {}
}

/// Старый телефон после переноса: стереть свои данные (база и файлы). Приложение нужно открыть заново.
Future<void> wipeThisPhone(Repo repo) async {
  await clearPendingTransfer();
  await repo.closeDb();
  final db = await _dbFile();
  for (final suffix in ['', '-wal', '-shm', '-journal']) {
    final x = File('$db$suffix');
    if (await x.exists()) await x.delete();
  }
  final docs = await getApplicationDocumentsDirectory();
  if (await docs.exists()) {
    for (final e in docs.listSync()) {
      try {
        await e.delete(recursive: true);
      } catch (_) {}
    }
  }
}
