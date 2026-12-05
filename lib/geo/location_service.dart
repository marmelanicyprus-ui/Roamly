// Где сейчас участники. Своё место телефон рассылает своим:
//   • рядом — через Nearby (сообщение loc, без интернета);
//   • через сервер — WebSocket loc, зашифровано ключом поездки; сервер держит только последнюю точку в памяти.
// В журнал поездки места не пишутся (их слишком много), только «на месте» у точки сбора (запись arrived).
import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../data.dart';
import '../i18n.dart';

/// Последнее известное место участника.
class MemberPos {
  final double lat;
  final double lng;
  final double acc;
  final int ts;
  final int? battery;
  const MemberPos(this.lat, this.lng, this.acc, this.ts, this.battery);

  Map<String, Object?> toJson() => {'la': lat, 'lo': lng, 'a': acc, 't': ts, if (battery != null) 'b': battery};
  static MemberPos? fromJson(Map m) {
    final la = m['la'], lo = m['lo'];
    if (la is! num || lo is! num) return null;
    return MemberPos(la.toDouble(), lo.toDouble(), (m['a'] as num?)?.toDouble() ?? 0, (m['t'] as num?)?.toInt() ?? 0,
        (m['b'] as num?)?.toInt());
  }

  Duration get age => DateTime.now().difference(DateTime.fromMillisecondsSinceEpoch(ts));
}

/// Расстояние в метрах.
double distanceM(double lat1, double lng1, double lat2, double lng2) =>
    Geolocator.distanceBetween(lat1, lng1, lat2, lng2);

/// Направление словами: «на север», «на юго-запад»…
String directionWord(double lat1, double lng1, double lat2, double lng2) {
  final b = Geolocator.bearingBetween(lat1, lng1, lat2, lng2);
  const names = ['на север', 'на северо-восток', 'на восток', 'на юго-восток', 'на юг', 'на юго-запад', 'на запад', 'на северо-запад'];
  final i = (((b + 360) % 360 + 22.5) ~/ 45) % 8;
  return names[i];
}

String distanceText(double m) => m < 1000 ? '${m.round()} м' : '${(m / 1000).toStringAsFixed(m < 10000 ? 1 : 0)} км';

String ageText(Duration d) {
  if (d.inMinutes < 1) return 'только что';
  if (d.inMinutes < 60) return '${d.inMinutes} мин назад';
  if (d.inHours < 24) return '${d.inHours} ч назад';
  return '${d.inDays} дн назад';
}

class LocationService extends ChangeNotifier {
  LocationService(this.repo, {required this.isRoaming, required this.isEconomy}) {
    repo.addListener(() => _bundles = null);
  }
  final bool Function() isEconomy;

  final Repo repo;
  final bool Function() isRoaming;

  /// Отправить своё место соседям (tripId, данные) — задаётся в AppState.
  void Function(String tripId, Map<String, Object?> data)? sendNearby;
  void Function(String tripId, Map<String, Object?> data)? sendServer;

  /// Своё место изменилось (для подкачки карты вокруг).
  void Function(double lat, double lng)? onMoved;

  final Map<String, Map<String, MemberPos>> _pos = {}; // tripId → memberId → место
  Position? me;
  bool permission = false;
  StreamSubscription<Position>? _sub;
  Timer? _beat;
  DateTime _lastSent = DateTime.fromMillisecondsSinceEpoch(0);
  Position? _lastSentPos;
  int? _battery;
  final _bat = Battery();
  bool _restored = false;

  Map<String, MemberPos> positions(String tripId) => _pos[tripId] ?? const {};

  // ---------------- тревога SOS: досылка места, пока тревога активна ----------------

  /// Поездки, где поднята МОЯ тревога и место досылается (не зависит от того, открыт ли экран SOS).
  final sosActive = ValueNotifier<Set<String>>(<String>{});
  final Map<String, Timer> _sosTimers = {};
  final Map<String, Position> _sosSent = {};

  /// Что-то отправилось в журнал — разбудить сервер (задаётся в AppState).
  void Function()? onSosSent;

  /// Начать (или продолжить) досылку места по моей тревоге в [tripId]. [sent] — место, уже ушедшее в тревоге.
  void followSos(String tripId, {Position? sent}) {
    if (sent != null) _sosSent[tripId] = sent;
    _sosTimers[tripId]?.cancel();
    sosActive.value = {...sosActive.value, tripId};
    unawaited(_sosTick(tripId));
    _sosTimers[tripId] = Timer.periodic(const Duration(seconds: 30), (_) => _sosTick(tripId));
    // свёрнутое приложение (звонок 112 уводит его в фон) тоже должно досылать место — нужна фоновая служба
    unawaited(_restartIfNeeded());
  }

  void stopSosFollow(String tripId) {
    _sosTimers.remove(tripId)?.cancel();
    _sosSent.remove(tripId);
    if (sosActive.value.contains(tripId)) {
      sosActive.value = {...sosActive.value}..remove(tripId);
      unawaited(_restartIfNeeded());
    }
  }

  /// Можно ли сейчас получить место: null — да; 'off' — геолокация на телефоне выключена;
  /// 'denied' — нет разрешения. Спрашивает разрешение, если его ещё не спрашивали.
  Future<String?> locationProblem() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return 'off';
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
      if (perm != LocationPermission.always && perm != LocationPermission.whileInUse) return 'denied';
      permission = true;
      if (_sub == null) unawaited(start()); // слежение не шло (геолокацию включили или разрешение дали только что)
      return null;
    } catch (_) {
      return 'off';
    }
  }

  /// После запуска: своя тревога ещё не снята — продолжить досылку места.
  Future<void> resumeSos() async {
    try {
      for (final x in await repo.activeSos()) {
        if (x['device'] == repo.deviceId) followSos(x['trip_id'] as String);
      }
    } catch (e) {
      debugPrint('sos resume: $e');
    }
  }

  Future<void> _sosTick(String tripId) async {
    try {
      final mine = (await repo.activeSos(tripId: tripId)).where((x) => x['device'] == repo.deviceId).firstOrNull;
      if (mine == null) {
        stopSosFollow(tripId); // тревогу сняли (здесь или на другом экране)
        return;
      }
      // свежее место из потока слежения (в фоне его даёт служба с уведомлением); нет — спрашиваем сами
      var p = me;
      if (p == null || DateTime.now().difference(p.timestamp) > const Duration(seconds: 45)) {
        if (_sub == null) unawaited(_restartIfNeeded()); // разрешение дали или геолокацию включили уже после тревоги
        p = await Geolocator.getCurrentPosition(locationSettings: const LocationSettings(accuracy: LocationAccuracy.high))
            .timeout(const Duration(seconds: 20));
        me = p;
        notifyListeners();
      }
      // пока искали место, тревогу могли снять — в снятую ничего не дописываем
      if (!sosActive.value.contains(tripId)) return;
      final old = _sosSent[tripId];
      if (old == null || Geolocator.distanceBetween(old.latitude, old.longitude, p.latitude, p.longitude) > 30) {
        _sosSent[tripId] = p;
        int? bat;
        try {
          bat = await _bat.batteryLevel;
        } catch (_) {}
        if (!sosActive.value.contains(tripId)) return;
        await repo.updateSosLoc(tripId, mine['id'] as String, lat: p.latitude, lng: p.longitude, acc: p.accuracy, battery: bat);
        onSosSent?.call();
      }
    } catch (_) {}
  }

  // ---------------- видимость ----------------

  /// Режим показа места в беседе (ТЗ 6.2): always — всегда, ask — по запросу «Где ты?», off — выключено.
  Future<String> mode(String tripId) async {
    final m = await repo.getSetting('loc_mode:$tripId');
    if (m == 'always' || m == 'ask' || m == 'off') return m!;
    return (await repo.getSetting('loc_share:$tripId')) == '0' ? 'off' : 'always';
  }

  Future<bool> sharing(String tripId) async => await mode(tripId) == 'always';

  Future<void> setMode(String tripId, String m) async {
    await repo.setSetting('loc_mode:$tripId', m);
    notifyListeners();
    if (m == 'always') _broadcast(force: true);
    _restartIfNeeded();
  }

  Future<void> setSharing(String tripId, bool on) => setMode(tripId, on ? 'always' : 'off');

  /// Ответ на «Где ты?»: отправить своё место в эту беседу один раз (даже в режиме «по запросу»).
  /// Нет сохранённого места — запрашивает его сейчас (до 15 с). false — места получить не удалось
  /// (нет разрешения, GPS выключен): об этом надо сказать человеку, а не молчать.
  Future<bool> sendOnce(String tripId, {String? toName}) async {
    var p = me;
    if (p == null || DateTime.now().difference(p.timestamp) > const Duration(minutes: 5)) {
      try {
        if (await Geolocator.isLocationServiceEnabled()) {
          var perm = await Geolocator.checkPermission();
          if (perm == LocationPermission.denied) perm = await Geolocator.requestPermission();
          if (perm == LocationPermission.always || perm == LocationPermission.whileInUse) {
            p = await Geolocator.getCurrentPosition(locationSettings: const LocationSettings(accuracy: LocationAccuracy.high))
                .timeout(const Duration(seconds: 15));
            me = p;
            notifyListeners();
          }
        }
      } catch (_) {}
    }
    final b = await repo.bundle(tripId);
    if (p == null || b.me == null) return false;
    final pos = MemberPos(p.latitude, p.longitude, p.accuracy, DateTime.now().millisecondsSinceEpoch, _battery);
    (_pos[tripId] ??= {})[b.me!.id] = pos;
    final data = {'m': b.me!.id, ...pos.toJson()};
    sendNearby?.call(tripId, data);
    sendServer?.call(tripId, data);
    await repo.emitEvent(tripId, 'loc.ans', {'name': b.me!.name, 'ok': true});
    return true;
  }

  /// Отказался показывать место на «Где ты?» — спросивший увидит строку в чате.
  Future<void> refuseOnce(String tripId) async {
    final b = await repo.bundle(tripId);
    if (b.me == null) return;
    await repo.emitEvent(tripId, 'loc.ans', {'name': b.me!.name, 'ok': false});
  }

  /// Пришёл вопрос «Где ты?» для меня: беседа и кто спрашивает (показывает main.dart).
  final asked = ValueNotifier<(String, String)?>(null);

  /// Невидимка до этого времени (null — видно).
  Future<DateTime?> hiddenUntil() async {
    final v = int.tryParse(await repo.getSetting('loc_hide_until') ?? '');
    if (v == null || v < DateTime.now().millisecondsSinceEpoch) return null;
    return DateTime.fromMillisecondsSinceEpoch(v);
  }

  Future<void> hideFor(Duration? d) async {
    await repo.setSetting('loc_hide_until', d == null ? '0' : '${DateTime.now().add(d).millisecondsSinceEpoch}');
    notifyListeners();
    if (d == null) _broadcast(force: true);
    _restartIfNeeded();
  }

  /// Невидимка до определённого времени (до утра, своё время).
  Future<void> hideUntil(DateTime t) => hideFor(t.difference(DateTime.now()));

  // ---------------- запуск ----------------

  Future<void> start() async {
    if (_sub != null) return;
    unawaited(resumeSos());
    await _restore();
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return;
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied && _fg) perm = await Geolocator.requestPermission();
      permission = perm == LocationPermission.always || perm == LocationPermission.whileInUse;
      notifyListeners();
      if (!permission) return;
      final prof = await _profile();
      _profileKey = prof?.$4 ?? '';
      if (prof == null) return; // в фоне место никому не нужно — GPS не держим (аккумулятор)
      _background = !_fg;
      final (acc, dist, interval, _) = prof;
      _sub = Geolocator.getPositionStream(
        // в фоне — только если есть поездка, где место видно всегда, с постоянным уведомлением (ТЗ 6.9)
        locationSettings: defaultTargetPlatform == TargetPlatform.iOS
            ? AppleSettings(
                accuracy: acc,
                distanceFilter: dist,
                activityType: ActivityType.otherNavigation,
                pauseLocationUpdatesAutomatically: true,
                allowBackgroundLocationUpdates: _background,
                showBackgroundLocationIndicator: _background,
              )
            : _background
            ? AndroidSettings(
                accuracy: acc,
                distanceFilter: dist,
                intervalDuration: interval,
                foregroundNotificationConfig: sosActive.value.isNotEmpty
                    ? ForegroundNotificationConfig(
                        notificationTitle: tr('Тревога SOS: Roamly передаёт ваше место'),
                        notificationText: tr('Группа видит, где вы. Снимите тревогу, когда всё в порядке'),
                        notificationChannelName: 'Место для поездки',
                        setOngoing: true,
                      )
                    : const ForegroundNotificationConfig(
                        notificationTitle: 'Roamly делится местом',
                        notificationText: 'Его видят только участники поездки. Выключить — на карте поездки',
                        notificationChannelName: 'Место для поездки',
                        setOngoing: true,
                      ),
              )
            : AndroidSettings(accuracy: acc, distanceFilter: dist, intervalDuration: interval),
      ).listen(_onPosition, onError: (e) => debugPrint('loc: $e'));
      // «я здесь», чтобы у остальных не устаревало время: на экране — раз в минуту, в фоне — раз в 5 минут
      _beat = Timer.periodic(Duration(minutes: _fg ? 1 : 5), (_) => _broadcast());
      _bat.batteryLevel.then((v) => _battery = v).catchError((_) => -1);
    } catch (e) {
      debugPrint('loc: старт: $e');
    }
  }

  void stop() {
    _sub?.cancel();
    _sub = null;
    _beat?.cancel();
  }

  bool _background = false;
  bool _fg = true;

  /// Место отслеживается в фоне (нужна связь с сервером).
  bool get backgroundActive => _background && _sub != null;
  String _profileKey = '';

  /// Приложение на экране или свёрнуто — меняется частота и точность GPS.
  Future<void> setForeground(bool fg) async {
    if (_fg == fg) return;
    _fg = fg;
    await _restartIfNeeded();
  }

  /// Как следить за местом (аккумулятор): на экране — точно и часто; в фоне — только если место
  /// видно всегда, и точно — лишь пока ждём у точки сбора «я на месте»; иначе реже и экономнее.
  /// null — не следить.
  Future<(LocationAccuracy, int, Duration, String)?> _profile() async {
    if (_fg) return (LocationAccuracy.high, 15, const Duration(seconds: 10), 'fg');
    if (!await _needBackground()) return null;
    if (sosActive.value.isNotEmpty) return (LocationAccuracy.high, 15, const Duration(seconds: 15), 'bg-sos');
    if (await _meetingPending()) return (LocationAccuracy.high, 15, const Duration(seconds: 20), 'bg-meet');
    return (LocationAccuracy.medium, 50, const Duration(minutes: 1), 'bg');
  }

  /// Нужна ли работа в фоне: поднята моя тревога SOS или идёт поездка (не завершена) и место в ней видно всегда.
  Future<bool> _needBackground() async {
    if (sosActive.value.isNotEmpty) return true; // моя тревога: место досылается и в свёрнутом приложении
    for (final t in await repo.trips()) {
      if (!t.isTrip || t.phase != 'active' || await repo.isFinished(t.id)) continue;
      if (await mode(t.id) == 'always' && await hiddenUntil() == null) return true;
    }
    return false;
  }

  /// Есть точка сбора, у которой я ещё не отметился.
  Future<bool> _meetingPending() async {
    for (final t in await repo.trips()) {
      if (!t.isTrip || t.meetingLat == null || await repo.isFinished(t.id)) continue;
      final b = await repo.bundle(t.id);
      if (b.me == null) continue;
      final here = await repo.arrivals(t.id, meetingKey(t));
      if (!here.contains(b.me!.id)) return true;
    }
    return false;
  }

  /// Режим или состояние поменялись — при необходимости перезапустить слежение с другими настройками.
  Future<void> _restartIfNeeded() async {
    final key = (await _profile())?.$4 ?? '';
    if (key == _profileKey && (_sub != null || key.isEmpty)) return;
    stop();
    await start();
  }

  /// Вернулись в приложение — проверить, нужен ли ещё фон.
  Future<void> recheck() => _restartIfNeeded();

  Future<void> _restore() async {
    if (_restored) return;
    _restored = true;
    for (final id in await repo.tripIds()) {
      final raw = await repo.getSetting('loc_last:$id');
      if (raw == null) continue;
      try {
        final m = jsonDecode(raw) as Map;
        _pos[id] = {
          for (final e in m.entries)
            if (MemberPos.fromJson(e.value as Map) != null) e.key as String: MemberPos.fromJson(e.value as Map)!,
        };
      } catch (_) {}
    }
  }

  void _onPosition(Position p) {
    me = p;
    notifyListeners();
    onMoved?.call(p.latitude, p.longitude);
    _broadcast();
    _checkArrival(p);
  }

  // ---------------- рассылка ----------------

  // Беседы — не читать базу на каждое новое место (аккумулятор): кеш на 30 с.
  List<TripBundle>? _bundles;
  DateTime _bundlesAt = DateTime(2000);
  Future<List<TripBundle>> _activeBundles() async {
    if (_bundles != null && DateTime.now().difference(_bundlesAt) < const Duration(seconds: 30)) return _bundles!;
    final out = <TripBundle>[];
    for (final t in await repo.trips()) {
      if (t.archived || (!t.isTrip && t.kind != 2 && !t.isDirect)) continue;
      out.add(await repo.bundle(t.id));
    }
    _bundles = out;
    _bundlesAt = DateTime.now();
    return out;
  }

  Future<void> _broadcast({bool force = false}) async {
    final p = me;
    if (p == null) return;
    final now = DateTime.now();
    final minGap = isRoaming() ? const Duration(minutes: 5) : (isEconomy() ? const Duration(minutes: 2) : const Duration(seconds: 30));
    final moved = _lastSentPos == null
        ? double.infinity
        : distanceM(_lastSentPos!.latitude, _lastSentPos!.longitude, p.latitude, p.longitude);
    if (!force && now.difference(_lastSent) < minGap && moved < 50) return;
    if (await hiddenUntil() != null) return;
    _lastSent = now;
    _lastSentPos = p;
    try {
      _battery = await _bat.batteryLevel;
    } catch (_) {}
    for (final b in await _activeBundles()) {
      final id = b.trip.id;
      final mine = b.me;
      if (mine == null || b.trip.phase == 'archive' || b.trip.phase == 'past') continue;
      if (!await sharing(id)) continue;
      if (await repo.isFinished(id)) continue; // поездка завершена — место больше не показываем
      final pos = MemberPos(p.latitude, p.longitude, p.accuracy, now.millisecondsSinceEpoch, _battery);
      (_pos[id] ??= {})[mine.id] = pos;
      final data = {'m': mine.id, ...pos.toJson()};
      sendNearby?.call(id, data);
      sendServer?.call(id, data);
    }
    notifyListeners();
  }

  /// Пришло место участника (рядом или через сервер).
  void receive(String tripId, Map data) {
    final m = data['m'];
    final pos = MemberPos.fromJson(data);
    if (m is! String || pos == null) return;
    final old = _pos[tripId]?[m];
    if (old != null && old.ts >= pos.ts) return;
    (_pos[tripId] ??= {})[m] = pos;
    notifyListeners();
    _save(tripId);
  }

  final Map<String, Timer> _saveTimers = {};
  void _save(String tripId) {
    _saveTimers[tripId]?.cancel();
    _saveTimers[tripId] = Timer(const Duration(seconds: 20), () {
      final all = _pos[tripId];
      if (all == null) return;
      repo.setSetting('loc_last:$tripId', jsonEncode({for (final e in all.entries) e.key: e.value.toJson()}));
    });
  }

  // ---------------- «я на месте» ----------------

  static String meetingKey(Trip t) => '${t.meetingLat},${t.meetingLng},${t.meetingTime}';

  Future<void> _checkArrival(Position p) async {
    for (final b in await _activeBundles()) {
      final t = b.trip;
      final mine = b.me;
      if (mine == null || t.meetingLat == null || t.meetingLng == null) continue;
      final d = distanceM(p.latitude, p.longitude, t.meetingLat!, t.meetingLng!);
      // 10 м по ТЗ + погрешность GPS (не больше 15 м), чтобы отметка не мигала
      if (d > 10 + min(p.accuracy, 15)) continue;
      await markArrived(b);
    }
  }

  /// Отметить «я на месте» у текущей точки сбора (сам или кнопкой).
  Future<void> markArrived(TripBundle b) async {
    final mine = b.me;
    if (mine == null || b.trip.meetingLat == null) return;
    final key = meetingKey(b.trip);
    if ((await repo.getSetting('arrived:${b.trip.id}')) == key) return;
    await repo.setSetting('arrived:${b.trip.id}', key);
    await repo.emitEvent(b.trip.id, 'arrived', {'member': mine.id, 'key': key, 'name': mine.name});
  }

  @override
  void dispose() {
    stop();
    super.dispose();
  }
}
