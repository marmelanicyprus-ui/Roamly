// Push через Firebase Cloud Messaging: будит телефон, когда пришло новое, а приложение свёрнуто или закрыто.
//
// С 0.12 сервер кладёт в push саму запись — зашифрованную ключом беседы (сервер её прочитать не может).
// Телефон расшифровывает её у себя и показывает уведомление «Иван: где встречаемся?».
// Не получилось (запись большая, беседа неизвестна) — просто «Новое в поездке».
// Сами записи приложение потом всё равно забирает с сервера обычным путём.
import 'dart:convert';
import 'dart:ui' show DartPluginRegistrant;

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

/// Настройки проекта Firebase «Roamly offline» (не секрет: они есть в любом APK).
const firebaseOptions = FirebaseOptions(
  apiKey: 'AIzaSyCWkVcZ43CbgNozuW608Nb2kAa5nXPtehQ',
  appId: '1:66013988677:android:5f923bd27f375c9a2aa02c',
  messagingSenderId: '66013988677',
  projectId: 'roamly-offline',
);

final _local = FlutterLocalNotificationsPlugin();

const _msgChannel = AndroidNotificationChannel('messages', 'Сообщения',
    description: 'Новые сообщения в поездках, группах и личных чатах', importance: Importance.high);
const _callChannel = AndroidNotificationChannel('calls', 'Звонки',
    description: 'Входящие звонки', importance: Importance.max, audioAttributesUsage: AudioAttributesUsage.notificationRingtone);

Future<void> _initLocal({void Function(String tripId)? onTap}) async {
  await _local.initialize(
    settings: const InitializationSettings(android: AndroidInitializationSettings('@mipmap/ic_launcher')),
    onDidReceiveNotificationResponse: (r) {
      final t = r.payload;
      if (t != null && t.isNotEmpty) onTap?.call(t);
    },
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
    await _initLocal();
    await showPushNotification(m.data);
  } catch (e) {
    debugPrint('push: фон: $e');
  }
}

String _tripHash(String tripId) => hash.sha256.convert(utf8.encode('roamly-trip:$tripId')).toString().substring(0, 24);

/// Показать уведомление по данным push: {t: хеш беседы, call: '1'|'0', b?: зашифрованная запись}.
Future<void> showPushNotification(Map<String, dynamic> data) async {
  final h = data['t'] as String?;
  if (h == null) return;
  final isCall = data['call'] == '1';
  final db = await openDatabase(p.join(await getDatabasesPath(), 'roamly.db'), readOnly: true, singleInstance: false);
  try {
    // какая это беседа: хеш считается из id
    String? tripId;
    String tripName = 'Roamly offline';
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
        text = switch (e['y']) {
          'msg' => x['text'] as String?,
          'media' => switch ((x['kind'] as num?)?.toInt()) { 0 => '📷 Фото', 1 => '🎬 Видео', 2 => '⏺ Видеосообщение', 3 => '🎤 Голосовое', _ => '📎 Файл' },
          'expense' => '💶 Трата: ${(x['e'] as Map?)?['title'] ?? ''}',
          'meeting' => '📍 Точка сбора: ${x['text'] ?? ''}',
          'poll' => '📊 ${x['q'] ?? ''}',
          'pin' => '📌 ${x['text'] ?? ''}',
          'call' => x['video'] == true ? 'Видеозвонок' : 'Звонок',
          _ => null,
        };
      } catch (_) {}
    }
    if (muted && !isCall && !mention) return;
    final title = isCall
        ? '${author ?? 'Звонок'} · ${kind == 1 ? 'личный звонок' : tripName}'
        : kind == 1
            ? (author ?? tripName)
            : tripName;
    final body = isCall
        ? 'Вам звонят — откройте приложение'
        : text == null
            ? (mention ? 'Вас упомянули' : 'Новое сообщение')
            : (kind == 1 || author == null ? text : '$author: $text');
    final ch = isCall ? _callChannel : _msgChannel;
    await _local.show(
      id: (isCall ? 'call$h' : h).hashCode & 0x7fffffff,
      title: title,
      body: body,
      payload: tripId,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          ch.id,
          ch.name,
          channelDescription: ch.description,
          importance: ch.importance,
          priority: isCall ? Priority.max : Priority.high,
          category: isCall ? AndroidNotificationCategory.call : AndroidNotificationCategory.message,
          styleInformation: BigTextStyleInformation(body),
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
  static Future<String?> init({required VoidCallback onMessage, void Function(String tripIdOrHash)? onOpen}) async {
    if (defaultTargetPlatform != TargetPlatform.android) return null; // iPhone — позже
    try {
      await Firebase.initializeApp(options: firebaseOptions);
      FirebaseMessaging.onBackgroundMessage(_onBackground);
      await _initLocal(onTap: onOpen);
      final launch = await _local.getNotificationAppLaunchDetails();
      final lt = launch?.notificationResponse?.payload;
      if (launch?.didNotificationLaunchApp == true && lt != null) Future.delayed(const Duration(seconds: 2), () => onOpen?.call(lt));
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

  static void onTokenRefresh(void Function(String) cb) {
    try {
      // ignore: deprecated_member_use
      FirebaseMessaging.instance.onTokenRefresh.listen(cb);
    } catch (_) {}
  }
}
