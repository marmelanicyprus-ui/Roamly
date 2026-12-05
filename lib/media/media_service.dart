// Вложения: фото, видео, кружки, голосовые, файлы.
//
// Миниатюра и описание едут записью «media» в журнале поездки — даже в роуминге.
// Сами части (просмотр фото, видео, звук, файл) передаются отдельно:
//   • рядом — файлом через Nearby Connections (sync/nearby_sync.dart: want / file);
//   • через сервер — PUT/GET /blob/<хеш поездки>/<id>.<часть>, зашифрованные ключом поездки.
// Оригинал фото (часть «o») на сервер не уходит: только рядом и по запросу.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:fc_native_video_thumbnail/fc_native_video_thumbnail.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_image_compress/flutter_image_compress.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app_state.dart' show TrafficMeter;
import '../data.dart';
import '../i18n.dart';
import '../sync/nearby_sync.dart';
import '../sync/server_sync.dart' show serverHost, ServerAuth;
import 'photo_geo.dart';

/// Что можно качать само, без кнопки.
enum Via { nearby, server, roaming }

const _serverMax = 50 * 1024 * 1024; // больше — только рядом
const _roamingFileMax = 2 * 1024 * 1024; // файлы до 2 МБ идут даже в роуминге

/// Сервер отказал в загрузке: код ответа и через сколько секунд есть смысл пробовать снова (заголовок retry-after).
class UploadRefused implements Exception {
  UploadRefused(this.code, [this.retry]);
  final int code;
  final int? retry;
  @override
  String toString() => 'сервер ответил $code';
}

/// Пауза после отказа сервера в загрузке — чтобы не слать тот же файл целиком каждые две минуты (трафик!).
/// [scope]: 'all' — все загрузки ждут (квота на сутки, диск, подпись), 'trip' — загрузки этой беседы,
/// 'part' — только эта часть, 'never' — сервер не примет эту часть никогда (считаем отправленной).
/// [n] — который отказ подряд (паузы растут). Вынесено отдельно ради тестов.
({String scope, Duration wait}) uploadPause(int code, {int? retry, int n = 1, DateTime? now}) {
  const steps = [2, 5, 15, 60, 180]; // минут
  final step = Duration(minutes: steps[(n - 1).clamp(0, steps.length - 1)]);
  Duration given(Duration fallback) => retry != null && retry > 0 ? Duration(seconds: retry.clamp(30, 25 * 3600)) : fallback;
  switch (code) {
    case 429:
      // суточная квота: сутки сервера — по UTC; до их конца (плюс минута) не пробуем вовсе
      final t = (now ?? DateTime.now()).toUtc();
      final midnight = DateTime.utc(t.year, t.month, t.day).add(const Duration(days: 1, minutes: 1));
      return (scope: 'all', wait: given(midnight.difference(t)));
    case 507: // на сервере кончилось место
      return (scope: 'all', wait: given(const Duration(hours: 1)));
    case 401: // подпись не принята (часы телефона) — поправится после новой связи с сервером
      return (scope: 'all', wait: const Duration(minutes: 10));
    case 403: // сервер ещё не знает, что мы в этой беседе (или телефон заблокирован)
      return (scope: 'trip', wait: step);
    case 409: // под этим именем уже лежит файл
    case 413: // больше предела сервера
      return (scope: 'never', wait: Duration.zero);
    default:
      // 5xx — сервер перезапускается или недоступен: ждём все; прочее — только эта часть
      return (scope: code >= 500 ? 'all' : 'part', wait: code >= 500 ? const Duration(minutes: 2) : step);
  }
}

class MediaService extends ChangeNotifier {
  MediaService(this.repo, {required this.isRoaming, required this.isEconomy, required this.serverOn}) {
    instance = this;
    repo.ingestListeners.add((evs) {
      if (evs.any((e) => e.type == 'media' || e.type == 'media.del')) _todo = null;
      if (evs.any((e) => e.type == 'media')) schedule();
    });
    repo.localEventListeners.add((evs) {
      if (evs.any((e) => e.type == 'media' || e.type == 'media.del')) _todo = null;
      if (evs.any((e) => e.type == 'media')) schedule();
    });
    _timer = Timer.periodic(const Duration(minutes: 2), (_) => schedule());
    _loadHaveQueue();
  }

  /// Единственный экземпляр (для «получено» из документов и анкет — та же очередь с повтором).
  static MediaService? instance;

  final Repo repo;
  final bool Function() isRoaming;

  /// Экономный режим (или платная сеть): само качается только лёгкое, остальное — по нажатию.
  final bool Function() isEconomy;
  final bool Function() serverOn;
  NearbySync? nearby;
  Timer? _timer;
  Timer? _soon;
  bool _pumping = false;

  /// Что сейчас качается: "mediaId:part" → доля 0..1 (или -1 — неизвестно).
  final Map<String, double> active = {};
  final Map<String, DateTime> _lastTry = {};
  final Map<String, String> _failed = {}; // "id:part" → причина (для подписи)
  final Map<String, int> _missing = {}; // "id:part" → сколько раз сервер ответил 404 (файла нет)

  /// Через сколько минут после 404 пробовать сам: 1, 5, 30, 120, 360; после пяти раз — только по «Загрузить».
  static const _missBackoff = [1, 5, 30, 120, 360];

  /// Свои вложения, которые экономный режим пока не отправил (видео, большие файлы): ждут Wi‑Fi или кнопку.
  final Set<String> held = {};
  final Set<String> _force = {};

  // Паузы после отказов сервера (см. [uploadPause]).
  DateTime? _upHold; // все загрузки ждут до этого времени (переживает перезапуск: kv up_hold)
  bool _holdLoaded = false;
  final Map<String, DateTime> _waitUntil = {}; // 'trip:<id>' или '<mediaId>:<part>' → не раньше
  final Map<String, int> _refusals = {}; // тот же ключ → сколько отказов подряд
  final Set<String> _urgent = {}; // «Отправить сейчас»: одна попытка мимо пауз

  /// Вложения, которых на телефоне ещё нет и которые можно получить без кнопки: (вложение, часть).
  /// Собирается одним чтением базы и дальше живёт в памяти — фоновый таймер не перечитывает всю таблицу
  /// с миниатюрами каждые две минуты. null — пора собрать заново (пришло или удалено вложение).
  List<(Media, String)>? _todo;
  DateTime _todoAt = DateTime(2000);

  /// Кнопка «Отправить сейчас» у своего вложения в экономном режиме.
  void sendNow(Media m) {
    _force.add(m.id);
    _urgent.add(m.id);
    held.remove(m.id);
    notifyListeners();
    schedule(const Duration(milliseconds: 300));
  }

  /// Экономный режим: само уходит лёгкое — миниатюры, голосовые, файлы до 2 МБ; видео и большое — по кнопке или в Wi‑Fi.
  static bool _sendInEconomy(Media m, String part) {
    if (part == 'o') return false;
    if (part == 'p' || part == 'a') return true;
    return (m.parts[part]?.size ?? 0) <= _roamingFileMax;
  }

  String? failure(String mediaId, String part) => _failed['$mediaId:$part'];
  bool isActive(String mediaId, String part) => active.containsKey('$mediaId:$part');

  // ---------------- файлы ----------------

  Future<Directory> _dir(String tripId) async {
    final base = await getApplicationDocumentsDirectory();
    final d = Directory(p.join(base.path, 'media', tripId));
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  Future<String> _pathFor(String tripId, String mediaId, String part, String ext) async =>
      p.join((await _dir(tripId)).path, '$mediaId.$part$ext');

  static String _ext(String path, String fallback) {
    final e = p.extension(path).toLowerCase();
    return e.isEmpty || e.length > 6 ? fallback : e;
  }

  // ---------------- создание ----------------

  Future<String?> _thumbFromImage(String path) async {
    try {
      final b = await FlutterImageCompress.compressWithFile(path, minWidth: 200, minHeight: 200, quality: 50);
      return b == null ? null : base64Encode(b);
    } catch (e) {
      debugPrint('media: миниатюра: $e');
      return null;
    }
  }

  Future<String?> _thumbFromVideo(String path) async {
    try {
      final tmp = p.join((await getTemporaryDirectory()).path, 'th_${newId()}.jpg');
      final ok = await FcNativeVideoThumbnail()
          .saveThumbnailToFile(srcFile: path, destFile: tmp, width: 240, height: 240, format: 'jpeg', quality: 60);
      if (!ok) return null;
      final t = await _thumbFromImage(tmp);
      try {
        await File(tmp).delete();
      } catch (_) {}
      return t;
    } catch (e) {
      debugPrint('media: кадр видео: $e');
      return null;
    }
  }

  Future<MediaPart> _part(String path) async {
    final f = File(path);
    final size = await f.length();
    final h = await hash.sha256.bind(f.openRead()).first;
    return MediaPart(size, h.toString());
  }

  /// Фото из галереи или с камеры: миниатюра → журнал, просмотр 1600 px, оригинал остаётся у нас.
  /// [geo] — место съёмки, если известно (из галереи); иначе читаем из EXIF.
  Future<void> addPhoto(TripBundle b, String srcPath, {int channel = 0, String? caption, (double, double)? geo}) async {
    final id = newId();
    final t = b.trip.id;
    final orig = await _pathFor(t, id, 'o', _ext(srcPath, '.jpg'));
    await File(srcPath).copy(orig);
    geo ??= await exifLatLng(orig);
    final prevPath = await _pathFor(t, id, 'p', '.jpg');
    final prev = await FlutterImageCompress.compressWithFile(orig, minWidth: 1600, minHeight: 1600, quality: 80);
    if (prev == null) throw tr('Не удалось обработать фото');
    await File(prevPath).writeAsBytes(prev);
    final thumb = await _thumbFromImage(prevPath);
    final m = Media(
      id: id,
      tripId: t,
      authorId: b.me?.id,
      kind: MediaKind.photo,
      created: DateTime.now(),
      mime: 'image/jpeg',
      thumb: thumb,
      parts: {'p': await _part(prevPath), 'o': await _part(orig)},
      channel: channel,
      caption: caption,
      lat: geo?.$1,
      lng: geo?.$2,
    );
    await repo.addMedia(m, {'p': prevPath, 'o': orig});
  }

  /// Видео из галереи / с камеры или кружок.
  Future<void> addVideo(TripBundle b, String srcPath, {bool note = false, int durMs = 0, int channel = 0}) async {
    final id = newId();
    final t = b.trip.id;
    final path = await _pathFor(t, id, 'v', _ext(srcPath, '.mp4'));
    await File(srcPath).copy(path);
    final m = Media(
      id: id,
      tripId: t,
      authorId: b.me?.id,
      kind: note ? MediaKind.note : MediaKind.video,
      created: DateTime.now(),
      mime: 'video/mp4',
      durMs: durMs,
      thumb: await _thumbFromVideo(path),
      parts: {'v': await _part(path)},
      channel: channel,
    );
    await repo.addMedia(m, {'v': path});
  }

  Future<void> addVoice(TripBundle b, String srcPath, int durMs, {int channel = 0}) async {
    final id = newId();
    final path = await _pathFor(b.trip.id, id, 'a', _ext(srcPath, '.m4a'));
    await File(srcPath).copy(path);
    final m = Media(
      id: id,
      tripId: b.trip.id,
      authorId: b.me?.id,
      kind: MediaKind.voice,
      created: DateTime.now(),
      mime: 'audio/mp4',
      durMs: durMs,
      parts: {'a': await _part(path)},
      channel: channel,
    );
    await repo.addMedia(m, {'a': path});
  }

  Future<String> addFile(TripBundle b, String srcPath, String name, {String? mime, int channel = 0}) async {
    final id = newId();
    final path = await _pathFor(b.trip.id, id, 'f', _ext(name, ''));
    await File(srcPath).copy(path);
    final lower = name.toLowerCase();
    final isImage = lower.endsWith('.jpg') || lower.endsWith('.jpeg') || lower.endsWith('.png') || lower.endsWith('.webp');
    final m = Media(
      id: id,
      tripId: b.trip.id,
      authorId: b.me?.id,
      kind: MediaKind.file,
      created: DateTime.now(),
      name: name,
      mime: mime,
      thumb: isImage ? await _thumbFromImage(path) : null,
      parts: {'f': await _part(path)},
      channel: channel,
    );
    await repo.addMedia(m, {'f': path});
    return id;
  }

  // ---------------- что качать само ----------------

  /// Можно ли эту часть передавать без кнопки данным путём.
  static bool auto(Media m, String part, Via via) {
    final size = m.parts[part]?.size ?? 0;
    if (part == 'o') return false; // оригинал — только по кнопке
    switch (via) {
      case Via.nearby:
        return size <= 200 * 1024 * 1024;
      case Via.roaming:
        return part == 'a' || (part == 'f' && size <= _roamingFileMax);
      case Via.server:
        if (size > _serverMax) return false;
        if (m.kind == MediaKind.video || part == 'f') return size <= 25 * 1024 * 1024;
        return true;
    }
  }

  // ---------------- обмен ----------------

  void schedule([Duration d = const Duration(seconds: 2)]) {
    _soon?.cancel();
    _soon = Timer(d, pump);
  }

  /// Загрузить свои части на сервер и подтянуть недостающие чужие.
  Future<void> pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      await _uploadAll();
      await _downloadAll();
    } catch (e) {
      debugPrint('media: обмен: $e');
    } finally {
      _pumping = false;
    }
  }

  Future<void> _uploadAll() async {
    if (!serverOn()) return;
    if (!_holdLoaded) {
      _holdLoaded = true;
      final ms = int.tryParse(await repo.getSetting('up_hold') ?? '') ?? 0;
      if (ms > DateTime.now().millisecondsSinceEpoch) _upHold = DateTime.fromMillisecondsSinceEpoch(ms);
    }
    bool holdAll() => _upHold != null && DateTime.now().isBefore(_upHold!);
    bool waits(String key) => _waitUntil[key]?.isAfter(DateTime.now()) ?? false;
    // сервер просил подождать (квота, диск) и срочного нет — даже список не читаем
    if (holdAll() && _urgent.isEmpty) return;
    final roaming = isRoaming();
    final economy = isEconomy();
    final stillHeld = <String>{};
    for (final (m, part, path) in await repo.pendingUploads()) {
      if (roaming && !auto(m, part, Via.roaming)) continue;
      if (economy && !_force.contains(m.id) && !_sendInEconomy(m, part)) {
        stillHeld.add(m.id);
        continue;
      }
      if ((m.parts[part]?.size ?? 0) > _serverMax) {
        await repo.markUploaded(m.id, part); // только рядом
        continue;
      }
      final key = '${m.id}:$part';
      final tripKey = 'trip:${m.tripId}';
      final urgent = _urgent.remove(m.id);
      if (!urgent && (holdAll() || waits(tripKey) || waits(key))) continue;
      try {
        await _upload(m, part, path);
        await repo.markUploaded(m.id, part);
        _refusals.remove(key);
        _refusals.remove(tripKey);
        _waitUntil.remove(key);
      } on UploadRefused catch (e) {
        debugPrint('media: загрузка $key: $e');
        final which = e.code == 403 ? tripKey : key;
        final n = _refusals[which] = (_refusals[which] ?? 0) + 1;
        final pause = uploadPause(e.code, retry: e.retry, n: n);
        final until = DateTime.now().add(pause.wait);
        switch (pause.scope) {
          case 'never':
            await repo.markUploaded(m.id, part);
          case 'all':
            _upHold = until;
            // долгую паузу (квота до конца суток, диск) помним и после перезапуска
            if (pause.wait > const Duration(minutes: 30)) await repo.setSetting('up_hold', '${until.millisecondsSinceEpoch}');
          case 'trip':
            _waitUntil[tripKey] = until;
          default:
            _waitUntil[key] = until;
        }
      } catch (e) {
        // нет связи или обрыв: эту часть — с растущей паузой, остальные в этот раз не трогаем (сети всё равно нет)
        debugPrint('media: загрузка $key: $e');
        final n = _refusals[key] = (_refusals[key] ?? 0) + 1;
        _waitUntil[key] = DateTime.now().add(uploadPause(0, n: n).wait);
        break;
      }
    }
    if (!(held.length == stillHeld.length && held.containsAll(stillHeld))) {
      held
        ..clear()
        ..addAll(stillHeld);
      notifyListeners();
    }
  }

  Future<void> _downloadAll() async {
    // список недостающего — из памяти; базу читаем, только когда он устарел (новое или удалённое вложение, раз в час)
    var todo = _todo;
    if (todo == null || DateTime.now().difference(_todoAt) > const Duration(hours: 1)) {
      final local = await repo.localMediaFiles();
      todo = [
        for (final m in await repo.mediaList())
          for (final part in m.parts.keys)
            if (part != 'o' && !(local[m.id]?.containsKey(part) ?? false)) (m, part), // оригинал — только по кнопке
      ];
      _todo = todo;
      _todoAt = DateTime.now();
    }
    if (todo.isEmpty) return; // качать нечего
    final wantNearby = <String, List<String>>{}; // tripId → ["id:part"]
    for (final (m, part) in List.of(todo)) {
      final key = '${m.id}:$part';
      if (active.containsKey(key)) continue;
      final miss = _missing[key] ?? 0;
      if (miss >= _missBackoff.length) {
        todo.remove((m, part)); // файла на сервере нет — само больше не просим
        continue;
      }
      final last = _lastTry[key];
      if (last != null && DateTime.now().difference(last) < Duration(minutes: miss == 0 ? 1 : _missBackoff[miss - 1])) continue;
      if ((nearby?.peersFor(m.tripId) ?? 0) > 0 && auto(m, part, Via.nearby)) {
        (wantNearby[m.tripId] ??= []).add(key);
        _lastTry[key] = DateTime.now();
        continue;
      }
      final via = isRoaming() || isEconomy() ? Via.roaming : Via.server;
      if (serverOn() && auto(m, part, via)) {
        _lastTry[key] = DateTime.now();
        await _fetch(m, part);
      }
    }
    for (final e in wantNearby.entries) {
      nearby?.want(e.key, e.value);
    }
  }

  /// Кнопка «Загрузить»: рядом, если есть свои; иначе через сервер (и в роуминге тоже).
  Future<void> request(Media m, String part) async {
    final key = '${m.id}:$part';
    _failed.remove(key);
    _missing.remove(key); // ручная попытка — счёт заново
    _todo = null;
    if ((nearby?.peersFor(m.tripId) ?? 0) > 0) {
      active[key] = -1;
      notifyListeners();
      nearby?.want(m.tripId, [key]);
      // если рядом никто не отдаст за 40 с — пробуем сервер
      Future.delayed(const Duration(seconds: 40), () async {
        if (await repo.mediaPath(m.id, part) != null) return;
        active.remove(key);
        if (serverOn() && part != 'o') await _fetch(m, part);
        notifyListeners();
      });
      return;
    }
    if (part == 'o') {
      _failed[key] = tr('Оригинал передаётся только рядом');
      notifyListeners();
      return;
    }
    if (!serverOn()) {
      _failed[key] = isRoaming() ? tr('Роуминг: интернет выключен') : tr('Нет связи');
      notifyListeners();
      return;
    }
    await _fetch(m, part);
  }

  SecretKey _key(String tripId) => SecretKey(hash.sha256.convert(utf8.encode('roamly-key:$tripId')).bytes);

  Uri _blobUri(Media m, String part) => Uri.https(serverHost, '/blob/${NearbySync.tripHash(m.tripId)}/${m.id}.$part');

  static int? _retryAfter(http.BaseResponse r) => int.tryParse(r.headers['retry-after'] ?? '');

  Future<void> _upload(Media m, String part, String path) async {
    final key = '${m.id}:$part';
    active[key] = -1;
    notifyListeners();
    final client = http.Client(); // одно соединение на «можно?» и саму загрузку
    try {
      final u = _blobUri(m, part);
      final size = await File(path).length();
      // Сначала спросить (сервер 1.2.6+): откажет — файл не шлём вовсе. Иначе отказ (квота, «не участник», нет места)
      // приходил бы уже после того, как файл целиком ушёл в сеть. Мелочь шлём сразу: вопрос стоил бы столько же.
      if (size > 200 * 1024) {
        final c = await client
            .post(Uri.https(serverHost, '/blob-check'),
                headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/blob-check')},
                body: jsonEncode({'t': NearbySync.tripHash(m.tripId), 'n': '${m.id}.$part', 'size': size + 28}))
            .timeout(const Duration(seconds: 20));
        if (c.statusCode == 200) {
          try {
            if ((jsonDecode(c.body) as Map)['exists'] == true) return; // уже лежит на сервере
          } catch (_) {}
        } else if (c.statusCode != 404 && c.statusCode != 405) {
          throw UploadRefused(c.statusCode, _retryAfter(c)); // 404/405 — старый сервер без этой проверки: шлём как раньше
        }
      }
      final plain = await File(path).readAsBytes();
      final k = await _key(m.tripId).extractBytes();
      final enc = await compute(_encrypt, [Uint8List.fromList(k), plain]);
      // x-need — сколько ещё телефонов в беседе должны получить файл (сервер удалит его, когда получат все)
      final need = (await repo.phonesInTrip(m.tripId)) - 1;
      final r = await client.put(u, body: enc, headers: {
        'content-type': 'application/octet-stream',
        ...await ServerAuth.headers('PUT', u.path),
        'x-need': '${need < 0 ? 0 : need}',
      });
      TrafficMeter.add(enc.length);
      if (r.statusCode != 200) throw UploadRefused(r.statusCode, _retryAfter(r));
    } finally {
      client.close();
      active.remove(key);
      notifyListeners();
    }
  }

  Future<void> _fetch(Media m, String part) async {
    final key = '${m.id}:$part';
    active[key] = -1;
    if ((_missing[key] ?? 0) == 0) notifyListeners(); // повторные попытки после 404 тихие: пузыри не перерисовываем
    try {
      final r = await http.get(_blobUri(m, part));
      if (r.statusCode == 404) {
        _missing[key] = (_missing[key] ?? 0) + 1;
        _failed[key] = tr('Ещё не загружено отправителем');
        return;
      }
      _missing.remove(key);
      if (r.statusCode != 200) throw 'сервер ответил ${r.statusCode}';
      TrafficMeter.add(r.bodyBytes.length);
      final k = await _key(m.tripId).extractBytes();
      final plain = await compute(_decrypt, [Uint8List.fromList(k), r.bodyBytes]);
      final tmp = p.join((await getTemporaryDirectory()).path, 'dl_${newId()}');
      await File(tmp).writeAsBytes(plain);
      await accept(m.id, part, tmp);
    } catch (e) {
      _failed[key] = tr('Не загрузилось');
      debugPrint('media: скачивание $key: $e');
    } finally {
      active.remove(key);
      if ((_missing[key] ?? 0) <= 1) notifyListeners();
    }
  }

  /// Часть пришла (рядом или с сервера) во временный файл: проверить и положить на место.
  Future<bool> accept(String mediaId, String part, String tmpPath) async {
    final m = await repo.media(mediaId);
    final want = m?.parts[part];
    if (m == null || want == null) return false;
    final got = await _part(tmpPath);
    if (got.hash != want.hash) {
      debugPrint('media: $mediaId.$part — не совпала контрольная сумма');
      try {
        await File(tmpPath).delete();
      } catch (_) {}
      return false;
    }
    final ext = switch (part) {
      'p' => '.jpg',
      'a' => '.m4a',
      'v' => '.mp4',
      'f' => _ext(m.name ?? '', ''),
      _ => '.jpg',
    };
    final dest = await _pathFor(m.tripId, mediaId, part, ext);
    await File(tmpPath).copy(dest);
    try {
      await File(tmpPath).delete();
    } catch (_) {}
    _failed.remove('$mediaId:$part');
    _missing.remove('$mediaId:$part');
    active.remove('$mediaId:$part');
    _todo?.removeWhere((e) => e.$1.id == mediaId && e.$2 == part);
    await repo.setMediaFile(mediaId, part, dest);
    haveHash(NearbySync.tripHash(m.tripId), '$mediaId.$part');
    notifyListeners();
    return true;
  }

  // «Вложение получено» — серверу (ТЗ 6.12): когда скачали все участники, он сразу удаляет файл.
  // Очередь переживает перезапуск (kv have_q): неотправленное «получено» иначе держало бы файл на сервере до конца срока.
  final Map<String, Set<String>> _haveQueue = {};
  final Map<String, int> _haveDenied = {}; // хеш беседы → сколько раз сервер ответил 403 («ещё не участник»)
  Timer? _haveTimer;

  Future<void> _loadHaveQueue() async {
    try {
      final j = await repo.getJson('have_q');
      if (j is! Map) return;
      for (final e in j.entries) {
        (_haveQueue['${e.key}'] ??= {}).addAll([for (final n in e.value as List) '$n']);
      }
      if (_haveQueue.isNotEmpty) _haveTimer ??= Timer(const Duration(seconds: 30), _flushHave);
    } catch (_) {}
  }

  Future<void> _saveHaveQueue() =>
      repo.setSetting('have_q', jsonEncode({for (final e in _haveQueue.entries) e.key: e.value.toList()}));

  /// Файл [name] беседы с хешем [hash] получен этим телефоном — сказать серверу (с повтором, пока не примет).
  /// Сюда же приходят документы для гида и приватные файлы анкет.
  void haveHash(String hash, String name) {
    (_haveQueue[hash] ??= {}).add(name);
    _saveHaveQueue();
    _haveTimer?.cancel();
    _haveTimer = Timer(const Duration(seconds: 5), _flushHave);
  }

  Future<void> _flushHave() async {
    if (_haveQueue.isEmpty) return;
    if (!serverOn()) {
      _haveTimer = Timer(const Duration(minutes: 10), _flushHave);
      return;
    }
    final batch = Map.of(_haveQueue);
    _haveQueue.clear();
    var denied = false;
    for (final e in batch.entries) {
      // по 200 за запрос (предел сервера); остаток и неудачные пакеты возвращаются в очередь
      final all = e.value.toList();
      for (var i = 0; i < all.length; i += 200) {
        final part = all.sublist(i, min(i + 200, all.length));
        try {
          final r = await http
              .post(Uri.https(serverHost, '/blob-have'),
                  headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/blob-have')},
                  body: jsonEncode({'t': e.key, 'dev': repo.deviceId, 'ids': part}))
              .timeout(const Duration(seconds: 20));
          if (r.statusCode == 200) {
            _haveDenied.remove(e.key);
            continue;
          }
          // 403 «не участник»: файл пришёл рядом раньше, чем сервер узнал о нашей подписке, — повторим позже (до 10 раз)
          if (r.statusCode == 403) {
            final n = _haveDenied[e.key] = (_haveDenied[e.key] ?? 0) + 1;
            if (n > 10) continue;
            denied = true;
          } else if (r.statusCode >= 400 && r.statusCode < 500 && ![401, 408, 429].contains(r.statusCode)) {
            continue; // 400 и подобное повторять бессмысленно
          }
          (_haveQueue[e.key] ??= {}).addAll(part);
        } catch (_) {
          (_haveQueue[e.key] ??= {}).addAll(part); // нет связи — отправим позже
        }
      }
    }
    await _saveHaveQueue();
    if (_haveQueue.isNotEmpty) {
      _haveTimer?.cancel();
      _haveTimer = Timer(Duration(minutes: denied ? 10 : 2), _flushHave);
    }
  }

  @override
  void dispose() {
    _haveTimer?.cancel();
    _timer?.cancel();
    _soon?.cancel();
    super.dispose();
  }
}

// Шифрование в отдельном потоке: большие файлы не подвешивают экран.
Future<Uint8List> _encrypt(List<Uint8List> a) async {
  final box = await AesGcm.with256bits().encrypt(a[1], secretKey: SecretKey(a[0]));
  return Uint8List.fromList(box.concatenation());
}

Future<Uint8List> _decrypt(List<Uint8List> a) async {
  final box = SecretBox.fromConcatenation(a[1], nonceLength: 12, macLength: 16);
  return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: SecretKey(a[0])));
}

String formatSize(int bytes) {
  if (bytes < 1024) return '$bytes ${tr('Б')}';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).round()} ${tr('КБ')}';
  return '${(bytes / 1024 / 1024).toStringAsFixed(bytes < 10 * 1024 * 1024 ? 1 : 0)} ${tr('МБ')}';
}

String formatDur(int ms) {
  final s = (ms / 1000).round();
  return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
}
