// Звонки (Premium по ТЗ; на этапе теста — для всех).
//
// Любой звонок — «комната» в LiveKit, привязанная к поездке. Начать — значит создать запись
// «звонок» в журнале поездки: она дойдёт до остальных (рядом или через сервер), у них появится
// входящий звонок и строка в чате «присоединиться». Вдвоём или всей группой — одно и то же:
// любой участник может войти в ту же комнату в любой момент.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:permission_handler/permission_handler.dart';

import '../i18n.dart';

import '../data.dart';
import '../sync/nearby_sync.dart' show NearbySync;
import '../sync/push.dart' show showCallNotification, cancelCallNotification, showSosNotification, cancelSosNotification;
import '../sync/server_sync.dart' show serverHost, ServerAuth;

class IncomingCall {
  IncomingCall({required this.tripId, required this.room, required this.name, required this.video, this.device});
  final String? device;
  final String tripId;
  final String room;
  final String name;
  final bool video;
}

class CallService extends ChangeNotifier {
  CallService(this.repo) {
    repo.ingestListeners.add(_onIngested);
    repo.ingestListeners.add(_onEnded);
    repo.ingestListeners.add(_onSos);
  }

  final Repo repo;

  /// Входящий звонок, который ещё не показан (экран забирает и обнуляет).
  final incoming = ValueNotifier<IncomingCall?>(null);

  /// Комната, в которой сейчас идёт наш звонок.
  String? activeRoom;

  /// Закончившиеся звонки (комнаты): экран входящего закрывается, звонящий видит «не ответили».
  final ended = ValueNotifier<Map<String, String>>({}); // room → 'missed' | 'declined' | 'ended'

  void _markEnded(String room, String how) {
    ended.value = {...ended.value, room: how};
  }

  Future<void> _onIngested(List<SyncEvent> events) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final e in events) {
      if (e.type != 'call' || e.device == repo.deviceId) continue;
      // заблокированный и непринятый «запрос» — не звонят
      if ((await repo.blockedDevices()).contains(e.device) || await repo.isRequest(e.tripId)) continue;
      if (await repo.callEnded(e.tripId, e.data['room'] as String? ?? '')) continue; // уже закончился
      if (now - e.ts > 90 * 1000) continue; // старый звонок — только строка в чате
      final room = e.data['room'] as String?;
      if (room == null || room == activeRoom) continue;
      final call = IncomingCall(
        tripId: e.tripId,
        room: room,
        name: e.data['name'] as String? ?? '',
        video: e.data['video'] == true,
        device: e.device,
      );
      // звонит как телефон: рингтон и экран поверх блокировки (и когда приложение открыто — ради звука)
      String where = '';
      try {
        final b = await repo.bundle(e.tripId);
        where = b.trip.isDirect ? tr('личный звонок') : b.trip.name;
      } catch (_) {}
      showCallNotification(
        tripId: e.tripId,
        room: room,
        video: call.video,
        name: call.name,
        device: e.device,
        where: where,
        ts: e.ts,
      ).catchError((_) {});
      incoming.value = call;
    }
  }

  void _onEnded(List<SyncEvent> events) {
    for (final e in events) {
      if (e.type != 'call.end') continue;
      final room = e.data['room'] as String?;
      if (room == null) continue;
      cancelCallNotification(e.tripId).catchError((_) {});
      if (incoming.value?.room == room) incoming.value = null;
      _markEnded(room, e.data['declined'] == true ? 'declined' : e.data['missed'] == true ? 'missed' : 'ended');
    }
  }

  /// Чужая тревога SOS (экран показывает main.dart).
  final incomingSos = ValueNotifier<(String, Map<String, Object?>)?>(null);

  Future<void> _onSos(List<SyncEvent> events) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final e in events) {
      if (e.type == 'sos.end') {
        cancelSosNotification(e.data['id'] as String? ?? '').catchError((_) {});
        continue;
      }
      if (e.type != 'sos' || e.device == repo.deviceId || now - e.ts > 3600000) continue;
      if ((await repo.blockedDevices()).contains(e.device)) continue;
      final active = await repo.activeSos(tripId: e.tripId);
      final row = active.where((x) => x['id'] == e.data['id']).firstOrNull;
      if (row == null) continue; // уже снята
      showSosNotification(
        tripId: e.tripId,
        sosId: row['id'] as String,
        name: row['name'] as String? ?? '',
        lat: (row['lat'] as num?)?.toDouble(),
        lng: (row['lng'] as num?)?.toDouble(),
        battery: (row['battery'] as num?)?.toInt(),
        ts: e.ts,
      ).catchError((_) {});
      incomingSos.value = (e.tripId, row);
    }
  }

  /// Ответили или отклонили — рингтон замолкает.
  void stopRinging(String tripId) => cancelCallNotification(tripId).catchError((_) {});

  /// Закончить звонок для всех (записью в журнале).
  Future<void> end(String tripId, String room, {bool missed = false, bool declined = false}) async {
    _markEnded(room, declined ? 'declined' : missed ? 'missed' : 'ended');
    await repo.endCall(tripId, room, missed: missed, declined: declined);
  }

  /// Есть ли кто-то в комнате звонка прямо сейчас (спрашиваем сервер звонков). null — не удалось узнать.
  Future<bool?> isActive(String tripId, String room) async {
    try {
      final r = await http
          .post(Uri.https(serverHost, '/call-active'),
              headers: {'content-type': 'application/json'}, body: jsonEncode({'t': NearbySync.tripHash(tripId), 'room': room}))
          .timeout(const Duration(seconds: 6));
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body) as Map;
      return j['active'] as bool?;
    } catch (_) {
      return null;
    }
  }

  /// Начать звонок в поездке: сначала микрофон и пропуск от сервера — и только потом запись в журнал
  /// (иначе у всех зазвонит, а у нас звонок не получится). Ошибка — строкой, её показывает вызывающий.
  Future<String> start(TripBundle b, {required bool video, required String myName}) async {
    final mic = await Permission.microphone.request();
    if (!mic.isGranted) throw tr('Нужно разрешение на микрофон');
    final room = newId().substring(0, 13);
    try {
      await token(b.trip.id, room, b.me?.name ?? myName);
    } catch (e) {
      throw trf('Звонок не получился: {0}', [e]);
    }
    await repo.startCall(b.trip.id, room: room, memberId: b.me?.id, name: b.me?.name ?? myName, video: video);
    return room;
  }

  /// Пропуск в комнату от сервера: (url LiveKit, token).
  Future<(String, String)> token(String tripId, String room, String name) async {
    final r = await http
        .post(
          Uri.https(serverHost, '/call-token'),
          headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/call-token')},
          body: jsonEncode({'t': NearbySync.tripHash(tripId), 'room': room, 'id': repo.deviceId, 'name': name}),
        )
        .timeout(const Duration(seconds: 15));
    if (r.statusCode != 200) throw trf('Сервер звонков ответил {0}', [r.statusCode]);
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    return (j['url'] as String, j['token'] as String);
  }
}
