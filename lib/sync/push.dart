// Push через Firebase Cloud Messaging: будит телефон, когда пришло новое, а приложение свёрнуто или закрыто.
//
// С 0.12 сервер кладёт в push саму запись — зашифрованную ключом беседы (сервер её прочитать не может).
// Телефон расшифровывает её у себя и показывает уведомление «Иван: где встречаемся?».
// Не получилось (запись большая, беседа неизвестна) — просто «Новое в поездке».
// Сами записи приложение потом всё равно забирает с сервера обычным путём.
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show DartPluginRegistrant, PlatformDispatcher;

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../i18n.dart';

/// Настройки проекта Firebase «Roamly offline» (старое название) (не секрет: они есть в любом APK).
const firebaseOptions = FirebaseOptions(
  apiKey: 'AIzaSyCWkVcZ43CbgNozuW608Nb2kAa5nXPtehQ',
  appId: '1:66013988677:android:5f923bd27f375c9a2aa02c',
  messagingSenderId: '66013988677',
  projectId: 'roamly-offline',
);

final _local = FlutterLocalNotificationsPlugin();

AndroidNotificationChannel get _msgChannel => AndroidNotificationChannel('messages', tr('Сообщения'),
    description: tr('Новые сообщения в поездках, группах и личных чатах'), importance: Importance.high);
// Канал звонков с рингтоном (у канала нельзя поменять звук после создания — поэтому новый id «ring»).
const _ringtone = UriAndroidNotificationSound('content://settings/system/ringtone');
AndroidNotificationChannel get _callChannel => AndroidNotificationChannel('ring', tr('Входящие звонки'),
    description: tr('Звонит как телефон: рингтон, вибрация, экран включается сам'),
    importance: Importance.max,
    sound: _ringtone,
    audioAttributesUsage: AudioAttributesUsage.notificationRingtone);

/// Один звонящий звонок на беседу: id уведомления — по хешу беседы.
int callNotificationId(String tripHash) => 'call$tripHash'.hashCode & 0x7fffffff;

/// Нажали на звонок (или он сам открыл экран поверх блокировки): данные звонка и что нажато.
class CallTap {
  final String tripId;
  final String room;
  final bool video;
  final String name;
  final String? device;
  final int ts;
  final String? action; // 'answer' | 'decline' | null — просто открыли
  CallTap(this.tripId, this.room, this.video, this.name, this.device, this.ts, this.action);

  static CallTap? parse(String? payload, String? action) {
    if (payload == null || !payload.startsWith('call|')) return null;
    final p = payload.split('|');
    if (p.length < 7) return null;
    return CallTap(p[1], p[2], p[3] == '1', p[4], p[5].isEmpty ? null : p[5], int.tryParse(p[6]) ?? 0, action);
  }
}

/// Входящий звонок как в телефоне: рингтон повторяется, пока не ответили (до 45 с),
/// экран включается сам и показывает звонок поверх блокировки.
Future<void> showCallNotification({
  required String tripId,
  required String room,
  required bool video,
  required String name,
  String? device,
  required String where,
  int? ts,
}) async {
  final when = ts ?? DateTime.now().millisecondsSinceEpoch;
  final payload = 'call|$tripId|$room|${video ? 1 : 0}|${name.replaceAll('|', ' ')}|${device ?? ''}|$when';
  await _local.show(
    id: callNotificationId(_tripHash(tripId)),
    title: name.isEmpty ? tr('Входящий звонок') : name,
    body: '${video ? tr('Видеозвонок') : tr('Звонок')} · $where',
    payload: payload,
    notificationDetails: NotificationDetails(
      android: AndroidNotificationDetails(
        _callChannel.id,
        _callChannel.name,
        channelDescription: _callChannel.description,
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.call,
        fullScreenIntent: true, // экран включается и показывает звонок поверх блокировки
        sound: _ringtone,
        audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
        additionalFlags: Int32List.fromList([4]), // FLAG_INSISTENT: рингтон повторяется, пока не ответили
        vibrationPattern: Int64List.fromList([0, 900, 700, 900, 700, 900, 700, 900]),
        enableVibration: true,
        ongoing: true,
        autoCancel: false,
        visibility: NotificationVisibility.public,
        timeoutAfter: 45000, // не ответили за 45 с — звонок пропущен
        actions: [
          AndroidNotificationAction('decline', tr('Отклонить'), cancelNotification: true),
          AndroidNotificationAction('answer', tr('Ответить'), showsUserInterface: true, cancelNotification: true),
        ],
      ),
    ),
  );
}

/// Чужая тревога SOS: звонит как звонок (рингтон, экран поверх блокировки), в данных — где человек.
Future<void> showSosNotification({required String tripId, required String sosId, required String name, double? lat, double? lng, int? battery, int? ts}) async {
  final payload = 'sos|$tripId|$sosId|${name.replaceAll('|', ' ')}|${lat ?? ''}|${lng ?? ''}|${battery ?? ''}|${ts ?? DateTime.now().millisecondsSinceEpoch}';
  await _local.show(
    id: 'sos$sosId'.hashCode & 0x7fffffff,
    title: '🆘 SOS: $name',
    body: lat == null ? tr('Тревога в группе — откройте Roamly') : tr('Тревога в группе — нажмите, чтобы увидеть, где он и как добраться'),
    payload: payload,
    notificationDetails: NotificationDetails(
      android: AndroidNotificationDetails(
        _callChannel.id,
        _callChannel.name,
        channelDescription: _callChannel.description,
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.alarm,
        fullScreenIntent: true,
        sound: _ringtone,
        audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
        additionalFlags: Int32List.fromList([4]),
        vibrationPattern: Int64List.fromList([0, 500, 300, 500, 300, 500, 300, 500, 300, 500]),
        enableVibration: true,
        visibility: NotificationVisibility.public,
        timeoutAfter: 60000,
      ),
    ),
  );
}

/// Простое уведомление о поездке (например, «Вы в списке на каяки»); нажатие открывает беседу.
Future<void> showTripNotice({required String tripId, required String title, required String body}) async {
  try {
    await _local.show(
      id: '$tripId$title'.hashCode & 0x7fffffff,
      title: title,
      body: body,
      payload: tripId,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(_msgChannel.id, _msgChannel.name, channelDescription: _msgChannel.description, importance: Importance.high, priority: Priority.high),
      ),
    );
  } catch (_) {}
}

Future<void> cancelSosNotification(String sosId) => _local.cancel(id: 'sos$sosId'.hashCode & 0x7fffffff);

/// Нажали на тревогу: данные из уведомления.
class SosTap {
  final String tripId, sosId, name;
  final double? lat, lng;
  final int? battery;
  final int ts;
  SosTap(this.tripId, this.sosId, this.name, this.lat, this.lng, this.battery, this.ts);
  static SosTap? parse(String? p) {
    if (p == null || !p.startsWith('sos|')) return null;
    final x = p.split('|');
    if (x.length < 8) return null;
    return SosTap(x[1], x[2], x[3], double.tryParse(x[4]), double.tryParse(x[5]), int.tryParse(x[6]), int.tryParse(x[7]) ?? 0);
  }

  Map<String, Object?> toRow() => {'id': sosId, 'name': name, 'lat': lat, 'lng': lng, 'battery': battery, 'ts': ts};
}

/// Звонок закончился или на него ответили — рингтон замолкает.
Future<void> cancelCallNotification(String tripId) => _local.cancel(id: callNotificationId(_tripHash(tripId)));
Future<void> _cancelCallByHash(String h) => _local.cancel(id: callNotificationId(h));

/// Отклонили звонок кнопкой на уведомлении, когда приложение закрыто (отдельный поток):
/// уведомление уже убрано, рингтон замолчал; у звонящего звонок закончится сам через 45 с.
@pragma('vm:entry-point')
void onCallActionBackground(NotificationResponse r) {}

void Function(SosTap sos)? _onSos;

Future<void> _initLocal({void Function(String tripId)? onTap, void Function(CallTap call)? onCall}) async {
  await _local.initialize(
    settings: const InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher')),
    onDidReceiveNotificationResponse: (r) {
      final sos = SosTap.parse(r.payload);
      if (sos != null) {
        _onSos?.call(sos);
        return;
      }
      final call = CallTap.parse(r.payload, r.actionId);
      if (call != null) {
        onCall?.call(call);
        return;
      }
      final t = r.payload;
      if (t != null && t.isNotEmpty) onTap?.call(t);
    },
    onDidReceiveBackgroundNotificationResponse: onCallActionBackground,
  );
  final android = _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  await android?.createNotificationChannel(_msgChannel);
  await android?.createNotificationChannel(_callChannel);
}

/// Push в фоне (приложение свёрнуто или закрыто): расшифровать и показать уведомление.
@pragma('vm:entry-point')
Future<void> _onBackground(RemoteMessage m) async {
  DartPluginRegistrant.ensureInitialized();
  try {
    // в фоне приложение не запущено — язык берём из базы (kv lang), иначе язык телефона
    await _loadLang();
    await _initLocal();
    await showPushNotification(m.data);
  } catch (e) {
    debugPrint('push: фон: $e');
  }
}

Future<void> _loadLang() async {
  try {
    final db = await openDatabase(p.join(await getDatabasesPath(), 'roamly.db'), readOnly: true, singleInstance: false);
    try {
      final v = (await db.query('kv', where: 'k = ?', whereArgs: ['lang'])).firstOrNull?['v'] as String?;
      final sys = PlatformDispatcher.instance.locale.languageCode;
      setLanguage(v ?? (languages.containsKey(sys) ? sys : 'en'));
    } finally {
      await db.close();
    }
  } catch (_) {}
}

String _tripHash(String tripId) => hash.sha256.convert(utf8.encode('roamly-trip:$tripId')).toString().substring(0, 24);

/// Показать уведомление по данным push: {t: хеш беседы, call: '1'|'0', b?: зашифрованная запись}.
Future<void> showPushNotification(Map<String, dynamic> data) async {
  final h = data['t'] as String?;
  if (h == null) return;
  // звонок закончился (звонящий положил трубку) — рингтон замолкает
  if (data['end'] == '1') {
    await _cancelCallByHash(h);
    return;
  }
  final isCall = data['call'] == '1';
  final db = await openDatabase(p.join(await getDatabasesPath(), 'roamly.db'), readOnly: true, singleInstance: false);
  try {
    // какая это беседа: хеш считается из id
    String? tripId;
    String tripName = 'Roamly Rest';
    var kind = 0;
    for (final t in await db.query('trips', columns: ['id', 'name', 'kind'])) {
      if (_tripHash(t['id'] as String) == h) {
        tripId = t['id'] as String;
        tripName = t['name'] as String? ?? tripName;
        kind = (t['kind'] as int?) ?? 0;
        break;
      }
    }
    if (tripId == null) return; // чужая или удалённая беседа
    final muted = (await db.query('kv', where: 'k = ?', whereArgs: ['mute:$tripId'])).firstOrNull?['v'] == '1';
    String? author;
    String? text;
    var mention = data['m'] == '1';
    var channel = 0; // 1 — «Важное»: «Без звука» его не глушит
    var alwaysShow = false; // сбор, «где ты?», SOS — всегда
    final b = data['b'] as String?;
    if (b != null && b.isNotEmpty) {
      try {
        final key = SecretKey(hash.sha256.convert(utf8.encode('roamly-key:$tripId')).bytes);
        final box = SecretBox.fromConcatenation(base64Decode(b), nonceLength: 12, macLength: 16);
        final clear = await AesGcm.with256bits().decrypt(box, secretKey: key);
        final e = (jsonDecode(utf8.decode(clear)) as Map).cast<String, dynamic>();
        final x = (e['x'] as Map).cast<String, dynamic>();
        final who = (x['author_id'] ?? x['author'] ?? x['by']) as String?;
        if (who != null) {
          author = (await db.query('members', columns: ['name'], where: 'id = ? AND trip_id = ?', whereArgs: [who, tripId])).firstOrNull?['name'] as String?;
        }
        author ??= x['name'] as String?;
        // от заблокированного — без уведомления
        final dev = e['d'] as String?;
        final blocked = (await db.query('kv', where: 'k = ?', whereArgs: ['blocked_devices'])).firstOrNull?['v'] as String?;
        if (dev != null && blocked != null && blocked.contains(dev)) return;
        if (e['y'] == 'sos') {
          await showSosNotification(
            tripId: tripId,
            sosId: x['id'] as String,
            name: (x['name'] as String?) ?? author ?? '',
            lat: (x['lat'] as num?)?.toDouble(),
            lng: (x['lng'] as num?)?.toDouble(),
            battery: (x['battery'] as num?)?.toInt(),
            ts: (e['ts'] as num?)?.toInt(),
          );
          return;
        }
        if (e['y'] == 'call') {
          final age = DateTime.now().millisecondsSinceEpoch - ((e['ts'] as num?)?.toInt() ?? 0);
          if (age > 60000) return; // старый звонок — не звоним
          await showCallNotification(
            tripId: tripId,
            room: x['room'] as String,
            video: x['video'] == true,
            name: author ?? '',
            device: dev,
            where: kind == 1 ? tr('личный звонок') : tripName,
            ts: (e['ts'] as num?)?.toInt(),
          );
          return;
        }
        channel = (x['channel'] as num?)?.toInt() ?? 0;
        alwaysShow = const {'meeting', 'loc.ask', 'sos', 'pin'}.contains(e['y']);
        text = switch (e['y']) {
          'msg' => x['text'] as String?,
          'media' => switch ((x['kind'] as num?)?.toInt()) { 0 => tr('📷 Фото'), 1 => tr('🎬 Видео'), 2 => tr('⏺ Видеосообщение'), 3 => tr('🎤 Голосовое'), _ => tr('📎 Файл') },
          'expense' => '💶 ${tr('Трата')}: ${(x['e'] as Map?)?['title'] ?? ''}',
          'meeting' => '📍 ${tr('Точка сбора')}: ${x['text'] ?? ''}',
          'poll' => '📊 ${x['q'] ?? ''}',
          'pin' => '📌 ${x['text'] ?? ''}',
          'loc.ask' => tr('📍 спрашивает, где вы — откройте, чтобы показать место'),
          'sos' => '🆘 SOS',
          'call' => x['video'] == true ? tr('Видеозвонок') : tr('Звонок'),
          _ => null,
        };
      } catch (_) {}
    }
    // «Без звука» глушит только «Чат»; «Важное», точка сбора, «где ты?», SOS и звонки — всегда
    if (muted && !isCall && !mention && !alwaysShow && channel != 1) return;
    final title = isCall
        ? '${author ?? tr('Звонок')} · ${kind == 1 ? tr('личный звонок') : tripName}'
        : kind == 1
            ? (author ?? tripName)
            : tripName;
    final body = isCall
        ? tr('Вам звонят — откройте приложение')
        : text == null
            ? (mention ? tr('Вас упомянули') : tr('Новое сообщение'))
            : (kind == 1 || author == null ? text : '$author: $text');
    final ch = isCall ? _callChannel : _msgChannel;
    final nid = (isCall ? 'call$h' : h).hashCode & 0x7fffffff;
    // несколько сообщений подряд — одно уведомление со списком последних строк (InboxStyle)
    var lines = <String>[body];
    if (!isCall) {
      try {
        for (final a in await _local.getActiveNotifications()) {
          final pl = a.payload;
          if (a.id == nid && pl != null && pl.split('\u0001').length > 2) {
            lines = [...pl.split('\u0001')[2].split('\u0002').where((x) => x.isNotEmpty), body];
          }
        }
      } catch (_) {}
      if (lines.length > 6) lines = lines.sublist(lines.length - 6);
    }
    await _local.show(
      id: nid,
      title: title,
      body: body,
      // «беседа \u0001 канал \u0001 последние строки»: нажатие открывает нужную вкладку
      payload: isCall ? tripId : '$tripId\u0001$channel\u0001${lines.join('\u0002')}',
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          ch.id,
          ch.name,
          channelDescription: ch.description,
          importance: ch.importance,
          priority: isCall ? Priority.max : Priority.high,
          category: isCall ? AndroidNotificationCategory.call : AndroidNotificationCategory.message,
          styleInformation: isCall || lines.length < 2
              ? BigTextStyleInformation(body)
              : InboxStyleInformation(lines, contentTitle: title, summaryText: trf('Сообщений: {0}', [lines.length])),
          timeoutAfter: isCall ? 60000 : null,
        ),
      ),
    );
  } finally {
    await db.close();
  }
}

class Push {
  /// Запуск: разрешение на уведомления и токен этого телефона (null — push недоступен).
  /// [onOpen] — нажали на уведомление: id беседы или её хеш (открыть её).
  static Future<String?> init(
      {required VoidCallback onMessage, void Function(String tripIdOrHash)? onOpen, void Function(CallTap call)? onCall, void Function(SosTap sos)? onSos}) async {
    _onSos = onSos;
    if (defaultTargetPlatform != TargetPlatform.android) return null; // iPhone — позже
    try {
      await Firebase.initializeApp(options: firebaseOptions);
      FirebaseMessaging.onBackgroundMessage(_onBackground);
      await _initLocal(onTap: onOpen, onCall: onCall);
      final launch = await _local.getNotificationAppLaunchDetails();
      final lt = launch?.notificationResponse?.payload;
      if (launch?.didNotificationLaunchApp == true && lt != null) {
        final sos = SosTap.parse(lt);
        if (sos != null) {
          Future.delayed(const Duration(seconds: 2), () => onSos?.call(sos));
          return await FirebaseMessaging.instance.getToken();
        }
        final call = CallTap.parse(lt, launch?.notificationResponse?.actionId);
        Future.delayed(const Duration(seconds: 2), () => call != null ? onCall?.call(call) : onOpen?.call(lt));
      }

      await FirebaseMessaging.instance.requestPermission();
      FirebaseMessaging.onMessage.listen((_) => onMessage()); // приложение на экране — уведомление не нужно
      FirebaseMessaging.onMessageOpenedApp.listen((m) {
        onMessage();
        final t = m.data['t'];
        if (t is String) onOpen?.call(t);
      });
      final first = await FirebaseMessaging.instance.getInitialMessage();
      final t0 = first?.data['t'];
      if (t0 is String) Future.delayed(const Duration(seconds: 2), () => onOpen?.call(t0));
      return await FirebaseMessaging.instance.getToken();
    } catch (e) {
      debugPrint('push: недоступен: $e');
      return null;
    }
  }

  /// Android 14+: разрешение показывать звонок поверх блокировки. Если его нет — откроются настройки
  /// (спрашиваем один раз, см. main.dart).
  static Future<void> requestCallScreen() async {
    try {
      await _local.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()?.requestFullScreenIntentPermission();
    } catch (_) {}
  }

  static void onTokenRefresh(void Function(String) cb) {
    try {
      // ignore: deprecated_member_use
      FirebaseMessaging.instance.onTokenRefresh.listen(cb);
    } catch (_) {}
  }
}
