// Синхронизация через сервер-«почту» (когда телефоны не рядом).
//
// Сервер хранит и пересылает записи журнала, но прочитать их не может: каждая запись
// шифруется AES-GCM ключом поездки (выводится из id поездки, который знают только участники
// по QR), а поездка называется серверу только хешем. Протокол — см. server/index.mjs.
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../app_state.dart' show TrafficMeter;
import '../data.dart';
import '../i18n.dart';
import 'nearby_sync.dart' show NearbySync;

/// Адрес сервера: свой домен (старый адрес 88-218-76-167.sslip.io тоже работает — для старых версий).
const serverHost = 'api.roamly.rest';

const _maxBlob = 64 * 1024; // предел сервера на одну запись (base64)
const _maxPut = 1 << 20; // пакет `put` не больше ~1 МБ

enum ServerState { off, connecting, online, offline }

/// Подпись запросов к серверу ключом телефона (1.2): сервер знает открытый ключ телефона (из hello) и проверяет,
/// что запрос от этого телефона, — подменить чужой id (push-токен, «получено», звонок) нельзя.
/// Заголовки: x-dev, x-ts, x-pk, x-sig = Ed25519(`roamly-http1\n<МЕТОД> <путь>\n<dev>\n<ts>`).
class ServerAuth {
  static Repo? repo;

  /// Поправка часов: время сервера минус время телефона (мс). Подпись запросов живёт ±10 минут, и телефон
  /// с неверными часами иначе получал бы 401; сервер 1.2.2+ присылает своё время в «nonce».
  static int skewMs = 0;

  static Future<Map<String, String>> headers(String method, String path) async {
    final r = repo;
    if (r == null) return const {};
    final ts = '${DateTime.now().millisecondsSinceEpoch + skewMs}';
    final sig = await r.sign(utf8.encode('roamly-http1\n$method $path\n${r.deviceId}\n$ts'));
    return {'x-dev': r.deviceId, 'x-ts': ts, 'x-pk': r.signPub, 'x-sig': sig};
  }
}

class ServerSync extends ChangeNotifier {
  ServerSync(this.repo) {
    ServerAuth.repo = repo;
    repo.addListener(_scheduleFlush);
  }

  final Repo repo;
  final _aes = AesGcm.with256bits();
  final Map<String, SecretKey> _keys = {};
  Map<String, String> _hashToTrip = {};

  WebSocketChannel? _ch;
  StreamSubscription? _sub;
  Timer? _retry;
  Timer? _flushTimer;
  int _attempt = 0;
  bool _enabled = false;
  bool _flushing = false;
  final Set<String> _inFlight = {};

  ServerState state = ServerState.off;
  DateTime? lastSync;
  String? _pushToken;
  bool _fg = true;
  bool blocked = false;

  /// Сервер не принял ключ этого телефона (за этим id закреплён другой ключ): связи не будет, пока владелец не сбросит
  /// закрепление в админке («Сбросить ключ» у этого телефона). Телефон повторяет попытку раз в 5 минут.
  bool authFailed = false;
  bool _helloSigned = false;
  bool _needNonce = false; // сервер ответил auth на hello без подписи: в следующий раз ждём вызов дольше
  bool _newServer = false; // сервер 1.2.2+ (присылает время и помечает страницы истории)
  final Set<String> _histDone = {}; // поездки, история которых выдана целиком (после этого «живые» записи двигают курсор)

  /// Версия приложения (для дашборда админки).
  String appVersion = '';

  /// Приложение на экране или свёрнуто: свёрнутому сервер шлёт push, даже если связь жива.
  void setForeground(bool fg) {
    _fg = fg;
    if (state == ServerState.online) _send({'k': 'state', 'fg': fg});
    _sleepTimer?.cancel();
    if (fg) {
      if (_sleeping) {
        _sleeping = false;
        _connect();
      }
      return;
    }
    // Аккумулятор: свёрнутое приложение через 3 минуты отключается от сервера — дальше будит push.
    // Не отключаемся, если в фоне идёт показ места (ему нужна связь).
    _sleepTimer = Timer(const Duration(minutes: 3), () {
      if (_fg || (keepInBackground?.call() ?? false) || !_enabled) return;
      _sleeping = true;
      _retry?.cancel();
      _close();
      _set(ServerState.offline);
    });
  }

  Timer? _sleepTimer;
  bool _sleeping = false;

  /// Держать связь и в фоне (например, идёт показ места) — задаёт AppState.
  bool Function()? keepInBackground;

  /// Push-токен FCM этого телефона: сервер будит по нему, когда приложение закрыто.
  void setPushToken(String token) {
    _pushToken = token;
    if (state == ServerState.online) _send({'k': 'push', 'token': token, 'rich': true});
  }

  String get label => switch (state) {
        ServerState.off => tr('Интернет выключен (роуминг)'),
        ServerState.connecting => tr('Подключаюсь к серверу'),
        ServerState.online => tr('Сервер: на связи'),
        _ when blocked => tr('Телефон заблокирован администратором'),
        _ when authFailed => tr('Сервер не принял ключ этого телефона — напишите в поддержку'),
        ServerState.offline => tr('Нет интернета — отправлю позже'),
      };

  /// Включить/выключить (режим «Роуминг» — без интернета).
  void setEnabled(bool on) {
    if (on == _enabled) return;
    _enabled = on;
    if (on) {
      _connect();
    } else {
      _close();
      _set(ServerState.off);
    }
  }

  /// Принудительно переподключиться (например, после появления сети или push).
  void poke() {
    if (!_enabled) return;
    _sleeping = false;
    if (state == ServerState.online) {
      _subscribe();
      _scheduleFlush();
    } else {
      _retry?.cancel();
      _connect();
    }
  }

  // ---------------- соединение ----------------

  Future<void> _connect() async {
    if (!_enabled) return;
    _close();
    _set(ServerState.connecting);
    try {
      final ch = WebSocketChannel.connect(Uri.parse('wss://$serverHost/ws'));
      _ch = ch;
      await ch.ready.timeout(const Duration(seconds: 15));
      _nonce = Completer<String?>();
      _sub = ch.stream.listen(_onData, onDone: _onClosed, onError: (_) => _onClosed());
      _attempt = 0;
      // сервер 1.2 сразу шлёт вызов: подписываем его ключом телефона (старый сервер — без подписи)
      // (медленная сеть: если без подписи сервер ответил auth — в следующий раз ждём вызов до 20 с)
      final n = await _nonce!.future.timeout(Duration(seconds: _needNonce ? 20 : 5), onTimeout: () => null);
      if (_ch != ch) return;
      final sigStr = n == null ? null : await repo.sign(utf8.encode('roamly-ws1\n$n\n${repo.deviceId}'));
      if (_ch != ch) return;
      _helloSigned = n != null;
      _set(ServerState.online);
      _send({
        'k': 'hello',
        'dev': repo.deviceId,
        'v': 2,
        if (appVersion.isNotEmpty) 'app': appVersion,
        if (n != null) 'pk': repo.signPub,
        if (sigStr != null) 'sig': sigStr,
      });
      _send({'k': 'state', 'fg': _fg});
      if (_pushToken != null) _send({'k': 'push', 'token': _pushToken, 'rich': true});
      await _subscribe(force: true);
      _scheduleFlush();
    } catch (e) {
      debugPrint('server: нет соединения: $e');
      _onClosed();
    }
  }

  void _onClosed() {
    _close();
    if (!_enabled || _sleeping) return;
    _set(ServerState.offline);
    final delays = [2, 5, 10, 30, 60];
    final d = blocked || authFailed ? 300 : delays[min(_attempt, delays.length - 1)];
    _attempt++;
    _retry?.cancel();
    _retry = Timer(Duration(seconds: d), _connect);
  }

  Completer<String?>? _nonce;
  Future<void> _evQueue = Future.value();

  void _close() {
    _subLater?.cancel();
    _lastSubKey = '';
    _sub?.cancel();
    _sub = null;
    _ch?.sink.close();
    _ch = null;
    _inFlight.clear();
    _histDone.clear();
  }

  void _send(Map<String, Object?> m) {
    final raw = jsonEncode(m);
    TrafficMeter.add(raw.length);
    _ch?.sink.add(raw);
  }

  DateTime _lastSub = DateTime(2000);
  String _lastSubKey = '';
  Timer? _subLater;

  /// Подписаться на свои беседы. Сервер принимает не больше 20 подписок в минуту с соединения и лишние молча
  /// отбрасывает, поэтому: тот же набор бесед (возврат приложения на экран) — не чаще раза в 5 с, новый — не чаще
  /// раза в 3 с. [force] — первая подписка после соединения.
  Future<void> _subscribe({bool force = false}) async {
    final ids = await repo.tripIds();
    final map = {for (final id in ids) NearbySync.tripHash(id): id};
    final muted = await repo.mutedTrips();
    final key = '${(map.keys.toList()..sort()).join(',')}|${([for (final id in muted) NearbySync.tripHash(id)]..sort()).join(',')}';
    if (!force) {
      final since = DateTime.now().difference(_lastSub);
      if (key == _lastSubKey && since < const Duration(seconds: 5)) return;
      if (since < const Duration(seconds: 3)) {
        final ch = _ch;
        await Future.delayed(const Duration(seconds: 3) - since);
        if (_ch != ch || ch == null) return; // связь за это время сменилась — там подписка своя
      }
    }
    _lastSub = DateTime.now();
    _lastSubKey = key;
    _hashToTrip = map;
    final trips = <String, int>{};
    _histDone.clear(); // сервер начнёт выдачу истории заново
    for (final h in _hashToTrip.keys) {
      trips[h] = int.tryParse(await repo.getSetting('srv_cur:$h') ?? '') ?? 0;
    }
    _send({
      'k': 'sub',
      'trips': trips,
      'mute': [for (final id in muted) NearbySync.tripHash(id)],
    });
  }

  // ---------------- приём ----------------

  Future<void> _onData(dynamic raw) async {
    if (raw is String) TrafficMeter.add(raw.length);
    Map<String, dynamic> m;
    try {
      m = (jsonDecode(raw as String) as Map).cast<String, dynamic>();
    } catch (_) {
      return;
    }
    switch (m['k']) {
      case 'nonce':
        final c = _nonce;
        final st = m['t'];
        if (st is num) {
          _newServer = true;
          final diff = st.toInt() - DateTime.now().millisecondsSinceEpoch;
          ServerAuth.skewMs = diff.abs() > 5000 ? diff : 0; // мелкую разницу (задержка сети) не трогаем
          Repo.clockSkewMs = ServerAuth.skewMs; // «сейчас» для записей «из будущего» — с поправкой по серверу
        }
        if (c != null && !c.isCompleted) c.complete(m['n'] as String?);
      case 'auth':
        // сервер не принял hello. Без подписи (медленная сеть) — повторить, дождавшись вызова; с подписью — ключ чужой
        if (_helloSigned) {
          authFailed = true;
        } else {
          _needNonce = true;
        }
        _onClosed();
        notifyListeners();
      case 'sublater':
        // сервер принял подписку не целиком (лимит на адрес или частоту): повторить позже
        final s = ((m['s'] as num?)?.toInt() ?? 60).clamp(5, 900);
        _subLater?.cancel();
        _subLater = Timer(Duration(seconds: s), () {
          if (state == ServerState.online) _subscribe(force: true);
        });
      case 'blocked':
        blocked = true;
        notifyListeners();
      case 'typing':
        final tripId = _hashToTrip[m['t']];
        final dev = m['dev'] as String?;
        if (tripId == null || dev == null) return;
        (typing[tripId] ??= {})[dev] = DateTime.now();
        notifyListeners();
        Timer(const Duration(seconds: 6), notifyListeners); // «печатает» гаснет само
      case 'seen':
        final devs = (m['devs'] as Map?) ?? const {};
        for (final e in devs.entries) {
          seen['${e.key}'] = (e.value as num).toInt();
        }
        notifyListeners();
      case 'welcome':
        // сервер принял телефон — если блокировку сняли, сразу убрать пометку
        _needNonce = false;
        if (blocked || authFailed) {
          blocked = false;
          authFailed = false;
          notifyListeners();
        }
      case 'ev':
        // пакеты — строго по очереди, курсор только растёт (иначе поздний меньший пакет откатил бы его)
        _evQueue = _evQueue.then((_) => _onEvents(m)).catchError((e) => debugPrint('server: приём: $e'));
      case 'loc':
        final tripId = _hashToTrip[m['t']];
        if (tripId == null) return;
        try {
          final box = SecretBox.fromConcatenation(base64Decode(m['b'] as String), nonceLength: 12, macLength: 16);
          final clear = await _aes.decrypt(box, secretKey: _key(tripId));
          onLoc?.call(tripId, (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>());
        } catch (_) {}
      case 'retry':
        // сервер просит прислать позже (слишком много за раз)
        final ids = [for (final i in (m['ids'] as List? ?? const [])) '$i'];
        Timer(const Duration(seconds: 30), () {
          _inFlight.removeAll(ids);
          _scheduleFlush();
        });
      case 'ack':
        final ids = [for (final i in (m['ids'] as List)) i as String];
        // rej — записи, которые сервер не примет никогда (слишком большие, неверный хеш): считаем отправленными, иначе
        // они вечно стояли бы первыми в очереди и уходили снова после каждого переподключения
        final rej = [for (final i in (m['rej'] as List? ?? const [])) '$i'];
        if (rej.isNotEmpty) debugPrint('server: отклонены записи: ${rej.length}');
        _inFlight.removeAll(ids);
        _inFlight.removeAll(rej);
        await repo.markSent([...ids, ...rej]);
        lastSync = DateTime.now();
        notifyListeners();
    }
  }

  Future<void> _onEvents(Map<String, dynamic> m) async {
    final h = m['t'] as String;
    final tripId = _hashToTrip[h];
    if (tripId == null) return;
    final out = <SyncEvent>[];
    var cursor = 0;
    for (final row in (m['e'] as List)) {
      final r = (row as Map).cast<String, dynamic>();
      cursor = max(cursor, (r['s'] as num).toInt());
      final e = await _decrypt(tripId, r['b'] as String);
      if (e != null && e.tripId == tripId) out.add(e);
    }
    if (out.isNotEmpty) await repo.ingest(out, fromServer: true);
    // Курсор двигают страницы истории (h) и, когда история выдана целиком, «живые» записи; пока история идёт,
    // живая запись с большим номером перескочила бы пропуск (сервер 1.2.2+; старый сервер страниц не помечает).
    final history = m['h'] != null;
    if (history && m['done'] != null) _histDone.add(h);
    final move = history || !_newServer || _histDone.contains(h);
    final old = int.tryParse(await repo.getSetting('srv_cur:$h') ?? '') ?? 0;
    if (move && cursor > old) await repo.setSetting('srv_cur:$h', '$cursor');
    // подтвердить приём: сервер 1.2 шлёт историю дальше по подтверждениям (живые записи — не страницы, их не подтверждаем)
    if (history || !_newServer) _send({'k': 'got', 't': h, 's': cursor});
    lastSync = DateTime.now();
    notifyListeners();
  }

  /// «Печатает…»: беседа → телефон → когда пришло (живёт 6 с).
  final Map<String, Map<String, DateTime>> typing = {};

  /// «В сети / был(а)»: телефон → 0 (сейчас в сети) или время последнего появления (мс).
  final Map<String, int> seen = {};
  DateTime _lastTyping = DateTime(2000);

  /// Я печатаю в беседе (не чаще раза в 4 с; только при интернете).
  void sendTyping(String tripId) {
    if (state != ServerState.online || DateTime.now().difference(_lastTyping) < const Duration(seconds: 4)) return;
    _lastTyping = DateTime.now();
    _send({'k': 'typing', 't': NearbySync.tripHash(tripId)});
  }

  /// Кто из этих телефонов печатает в беседе прямо сейчас.
  Set<String> typingIn(String tripId) {
    final now = DateTime.now();
    return {for (final e in (typing[tripId] ?? const <String, DateTime>{}).entries) if (now.difference(e.value) < const Duration(seconds: 6)) e.key};
  }

  /// Спросить сервер, когда эти телефоны были в сети.
  void askSeen(List<String> devs) {
    if (state != ServerState.online || devs.isEmpty) return;
    _send({'k': 'seen?', 'devs': devs});
  }

  /// id беседы по хешу (для уведомлений).
  String? tripByHash(String h) => _hashToTrip[h];

  // ---------------- места участников ----------------

  /// Пришло место участника: (tripId, данные).
  void Function(String tripId, Map<String, dynamic> data)? onLoc;

  /// Своё место — только тем, кто сейчас на связи (сервер хранит лишь последнюю точку в памяти).
  Future<void> sendLoc(String tripId, Map<String, Object?> data) async {
    if (state != ServerState.online) return;
    try {
      final box = await _aes.encrypt(utf8.encode(jsonEncode(data)), secretKey: _key(tripId));
      _send({'k': 'loc', 't': NearbySync.tripHash(tripId), 'b': base64Encode(box.concatenation())});
    } catch (e) {
      debugPrint('server: место: $e');
    }
  }

  // ---------------- отправка ----------------

  void _scheduleFlush() {
    if (state != ServerState.online) return;
    _flushTimer?.cancel();
    _flushTimer = Timer(const Duration(milliseconds: 300), _flush);
  }

  Future<void> _flush() async {
    if (_flushing || state != ServerState.online) return;
    _flushing = true;
    try {
      // Новая поездка (вступили по QR) — подписаться и на неё.
      final ids = await repo.tripIds();
      if (ids.length != _hashToTrip.length || ids.any((id) => !_hashToTrip.containsValue(id))) {
        await _subscribe();
      }
      final list = (await repo.unsent(limit: 200)).where((e) => !_inFlight.contains(e.id)).toList();
      if (list.isEmpty) return;
      final out = <Map<String, Object?>>[];
      var bytes = 0;
      final tooBig = <String>[];
      void flushOut() {
        if (out.isEmpty) return;
        _send({'k': 'put', 'e': List.of(out)});
        out.clear();
        bytes = 0;
      }

      for (final e in list) {
        final b = await _encrypt(e);
        if (b.length > _maxBlob) {
          // сервер такое не примет (предел 64 КБ на запись): не шлём и не держим в очереди; рядом и в копии запись останется
          tooBig.add(e.id);
          continue;
        }
        // пакет не больше ~1 МБ (сервер режет кадры больше 4 МБ, и тот же пакет повторялся бы при каждом входе)
        if (bytes + b.length > _maxPut) flushOut();
        bytes += b.length;
        out.add({
          't': NearbySync.tripHash(e.tripId),
          'id': e.id,
          'b': b,
          if (e.device == repo.deviceId) 'o': 1, // своя запись (не пересланная от соседа) — для «удалить данные» в админке
          // подсказка серверу для push «входящий звонок» (сам звонок зашифрован)
          if (e.type == 'call' || e.type == 'sos') 'n': 'call', // тревога пробивает «без звука», как звонок
          if (e.type == 'call.end') 'n': 'callend', // сервер пришлёт «звонок закончился» — у остальных замолчит рингтон
          if (const {'rcpt', 'ident', 'react', 'vote', 'msg.edit', 'msg.del', 'avatar', 'member', 'wallet', 'pin.del', 'media.del', 'plan.done', 'plan.del', 'expense.del', 'dm', 'invite.no', 'member.del'}
              .contains(e.type))
            'n': 'quiet', // без push
          if (e.type == 'msg' && e.data['at'] is List) 'at': e.data['at'], // упомянутые телефоны
        });
        _inFlight.add(e.id);
      }
      flushOut();
      if (tooBig.isNotEmpty) {
        debugPrint('server: записи больше предела не отправлены: ${tooBig.length}');
        await repo.markSent(tooBig);
      }
    } catch (e) {
      debugPrint('server: отправка: $e');
    } finally {
      _flushing = false;
    }
  }

  // ---------------- шифрование ----------------

  SecretKey _key(String tripId) =>
      _keys[tripId] ??= SecretKey(hash.sha256.convert(utf8.encode('roamly-key:$tripId')).bytes);

  Future<String> _encrypt(SyncEvent e) async {
    final box = await _aes.encrypt(utf8.encode(jsonEncode(e.toWire())), secretKey: _key(e.tripId));
    return base64Encode(box.concatenation());
  }

  Future<SyncEvent?> _decrypt(String tripId, String b64) async {
    try {
      final box = SecretBox.fromConcatenation(base64Decode(b64), nonceLength: 12, macLength: 16);
      final clear = await _aes.decrypt(box, secretKey: _key(tripId));
      return SyncEvent.fromWire((jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>());
    } catch (e) {
      debugPrint('server: не удалось расшифровать запись: $e');
      return null;
    }
  }

  void _set(ServerState s) {
    state = s;
    notifyListeners();
  }
}
