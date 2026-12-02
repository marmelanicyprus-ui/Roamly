// Функции и Premium [Решено, ТЗ 7.2]: у каждой функции постоянный ключ; в админке у ключа есть
// галка «Добавить в Premium» и «Аварийно выключить». Пока галки нет — функция бесплатна для всех.
// Приложение спрашивает сервер при запуске и раз в час; без интернета — последний ответ (kv `features`).
// Доступ проверяется в одном месте: features.isOn(key).
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'data.dart';
import 'sync/server_sync.dart' show serverHost;

/// Все ключи функций приложения → название (новые сами появляются в админке).
const featureKeys = {
  'chat.hide_photos': 'Чат: скрыть фото в ленте',
  'chat.forward': 'Чат: переслать / поделиться',
  'chat.important': 'Чат: писать во «Важное»',
  'chat.polls': 'Чат: опросы',
  'chat.voice': 'Чат: голосовые',
  'media.video': 'Видео и кружки',
  'calls.audio': 'Звонки',
  'calls.video': 'Видеозвонки',
  'map.live': 'Карта: места участников',
  'map.pins': 'Карта: метки с комментарием',
  'map.offline': 'Карта без интернета (±10 км)',
  'notes': 'Мои заметки',
  'avatar': 'Аватарка',
  'home.folders': 'Главная: свои папки',
  'home.favorites': 'Главная: избранное и закреп',
  'groups': 'Постоянные группы',
  'direct': 'Личные чаты',
  'trip.finish': 'Завершение поездки',
  'photos.collect': 'Сбор фото после поездки',
  'photobook': 'Фотокнига (PDF)',
  'photos.download_all': 'Скачать все фото поездки',
  'calls.ring': 'Звонок как в телефоне (рингтон, экран поверх блокировки)',
  'trip.avatar': 'Фото чата (общее и своё)',
  'sos.group': 'Тревога SOS группе',
  'chat.typing': 'Чат: «печатает…» и «в сети»',
  'chat.my_place': 'Чат: «Моё место» одним сообщением',
  'chat.drafts': 'Чат: черновики',
  'home.search': 'Главная: поиск',
  'invites.confirm': 'Приглашения с подтверждением',
  'traffic.economy': 'Режим «Экономный» и экономия на раздаче с телефона',
  'rates.auto': 'Курсы валют (ЕЦБ) автоматически',
  'loc.ask': 'Место «по запросу» и «Где ты?»',
  'loc.background': 'Место в фоне',
  'map.plan_points': 'Точки плана на карте',
  'map.corridor': 'Карта вдоль маршрута без интернета',
  'map.find': '«Найти своего» — стрелка-компас',
  'docs': 'Мои документы',
  'docs.guide': 'Документы для гида',
  'pack.list': 'Список вещей',
  'bookings': 'Брони и билеты с распознаванием',
  'photos.auto': 'Фото за даты поездки — сами в альбом',
  'map.photos': 'Фото на карте',
  'backup': 'Резервная копия в файл',
};

class Features extends ChangeNotifier {
  Features(this.repo);
  final Repo repo;

  Set<String> premium = {};
  Set<String> off = {};
  bool mePremium = false;
  bool blocked = false;
  int minBuild = 0;
  String notice = '';
  int freePhones = 4, premiumPhones = 10;
  Timer? _timer;

  /// Сколько телефонов можно в поездке организатора с этим тарифом (ТЗ 7).
  int get phoneLimit => mePremium ? premiumPhones : freePhones;

  /// Доступна ли функция этому телефону.
  bool isOn(String key) => !off.contains(key) && (!premium.contains(key) || mePremium);

  Future<void> load() async {
    final j = await repo.getJson('features');
    if (j is Map) _set(j);
  }

  void start({required bool Function() online}) {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(hours: 1), (_) {
      if (online()) refresh();
    });
    if (online()) refresh();
  }

  Future<void> refresh() async {
    try {
      final r = await http
          .post(Uri.https(serverHost, '/features'),
              headers: {'content-type': 'application/json'}, body: jsonEncode({'dev': repo.deviceId, 'keys': featureKeys}))
          .timeout(const Duration(seconds: 15));
      if (r.statusCode != 200) return;
      final j = jsonDecode(r.body) as Map;
      await repo.setJson('features', j);
      _set(j);
    } catch (_) {}
  }

  void _set(Map j) {
    premium = {for (final k in (j['premium'] as List? ?? const [])) '$k'};
    off = {for (final k in (j['off'] as List? ?? const [])) '$k'};
    final me = j['me'] as Map? ?? const {};
    mePremium = me['premium'] == true;
    blocked = me['blocked'] == true;
    minBuild = (j['minBuild'] as num?)?.toInt() ?? 0;
    notice = j['notice'] as String? ?? '';
    final lim = j['limits'] as Map? ?? const {};
    freePhones = (lim['freePhones'] as num?)?.toInt() ?? 4;
    premiumPhones = (lim['premiumPhones'] as num?)?.toInt() ?? 10;
    notifyListeners();
  }

  /// Проверка перед действием: true — можно; иначе показывает, почему нельзя.
  bool check(BuildContext context, String key) {
    if (isOn(key)) return true;
    final name = featureKeys[key] ?? key;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(off.contains(key) ? '«$name» временно выключено' : '«$name» — в Premium'),
    ));
    return false;
  }
}

/// Жалоба на сообщение: уходит в админку (текст присылает тот, кто жалуется).
Future<void> sendReport({required String dev, required String tripHash, required String reason, required String text, required String author, String? authorDev}) async {
  final r = await http
      .post(Uri.https(serverHost, '/report'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({'dev': dev, 't': tripHash, 'reason': reason, 'text': text, 'author': author, 'authorDev': authorDev}))
      .timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) throw 'Сервер ответил ${r.statusCode}';
}
