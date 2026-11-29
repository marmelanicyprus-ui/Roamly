import 'dart:async';

import 'package:flutter/material.dart';

import 'calls/call_service.dart';
import 'data.dart';
import 'features.dart';
import 'trip_end/trip_end.dart' show tripEndAutopilot;
import 'geo/location_service.dart';
import 'geo/offline_maps.dart';
import 'media/media_service.dart';
import 'update/updater.dart';
import 'sync/nearby_sync.dart';
import 'sync/direct.dart';
import 'sync/server_sync.dart';

enum TrafficMode { normal, economy, essential, roaming }

extension TrafficModeX on TrafficMode {
  String get label => switch (this) {
        TrafficMode.normal => 'Обычный',
        TrafficMode.economy => 'Экономия',
        TrafficMode.essential => 'Только важное',
        TrafficMode.roaming => 'Роуминг',
      };
}

/// Глобальные настройки и доступ к хранилищу.
class AppState extends ChangeNotifier {
  AppState(this.repo)
      : sync = NearbySync(repo),
        server = ServerSync(repo),
        calls = CallService(repo),
        direct = DirectService(repo),
        features = Features(repo) {
    media = MediaService(repo,
        isRoaming: () => traffic == TrafficMode.roaming, serverOn: () => server.state == ServerState.online);
    media.nearby = sync;
    sync.onFile = media.accept;
    sync.localFile = repo.mediaPath;
    sync.onPeer = media.schedule;
    var wasBlocked = false;
    server.addListener(() {
      if (server.state == ServerState.online) media.schedule();
      if (server.blocked != wasBlocked) {
        wasBlocked = server.blocked;
        notifyListeners();
      }
    });
    features.addListener(notifyListeners);
    location = LocationService(repo, isRoaming: () => traffic == TrafficMode.roaming);
    offlineMaps = OfflineMaps(canDownload: () => server.state == ServerState.online && traffic != TrafficMode.roaming);
    location.sendNearby = sync.sendLoc;
    location.sendServer = server.sendLoc;
    location.onMoved = (lat, lng) => offlineMaps.around(lat, lng);
    sync.onLoc = location.receive;
    server.onLoc = location.receive;
    updater = Updater(isRoaming: () => traffic == TrafficMode.roaming);
  }
  final Repo repo;

  /// Вложения: фото, видео, кружки, голосовые, файлы.
  late final MediaService media;

  /// Где сейчас участники, «я на месте».
  late final LocationService location;

  /// Карта без интернета (квадраты ±10 км).
  late final OfflineMaps offlineMaps;

  /// Новая версия приложения: проверка и установка.
  late final Updater updater;

  /// Автоматический обмен с телефонами группы рядом.
  final NearbySync sync;

  /// Обмен через сервер-«почту», когда телефоны не рядом.
  final ServerSync server;

  /// Звонки (LiveKit).
  final CallService calls;

  /// Личные чаты, ключ телефона, отметки «доставлено/прочитано».
  final DirectService direct;

  /// Какие функции доступны (галки Premium в админке).
  final Features features;

  /// Запуск связи после ввода имени: рядом — всегда, сервер — если не режим «Роуминг».
  void startSync() {
    direct.myName = myName;
    if (myName.isEmpty) return;
    direct.ensureIdent().catchError((_) => 0);
    sync.start();
    server.setEnabled(traffic != TrafficMode.roaming);
    location.start();
    features.start(online: () => traffic != TrafficMode.roaming);
    _tripEnd ??= Timer.periodic(const Duration(minutes: 30), (_) => tripEndAutopilot(this).catchError((_) {}));
    Future.delayed(const Duration(seconds: 20), () => tripEndAutopilot(this).catchError((_) {}));
  }

  Timer? _tripEnd;

  String myName = '';

  /// Приложение на экране: только тогда сообщения отмечаются прочитанными.
  bool foreground = true;
  void setForeground(bool v) {
    if (foreground == v) return;
    foreground = v;
    if (v) repo.touch(); // открытый чат перечитается и отметит прочитанное
  }

  /// Номер сборки (после «+» в версии): сравнивается с минимальной из админки.
  int appBuild = 0;
  ThemeMode themeMode = ThemeMode.system;
  TrafficMode traffic = TrafficMode.normal;

  Future<void> load() async {
    myName = await repo.getSetting('my_name') ?? '';
    themeMode = ThemeMode.values[int.tryParse(await repo.getSetting('theme') ?? '') ?? 0];
    traffic = TrafficMode.values[int.tryParse(await repo.getSetting('traffic') ?? '') ?? 0];
    await features.load();
  }

  /// Новое имя уходит во все беседы (запись ident), старое больше нигде не остаётся отдельным контактом.
  Future<void> setName(String v) async {
    final old = myName;
    myName = v.trim();
    if (old.isNotEmpty && old != myName) await repo.rememberOldName(old);
    await repo.setSetting('my_name', myName);
    notifyListeners();
    startSync();
  }

  /// Своя аватарка (JPEG base64, null — убрать): сохраняется и уходит во все беседы.
  Future<void> setAvatar(String? b64) async {
    await repo.setSetting('my_avatar', b64 ?? '');
    await repo.publishAvatar(b64 ?? '');
    notifyListeners();
  }

  Future<void> setTheme(ThemeMode m) async {
    themeMode = m;
    await repo.setSetting('theme', m.index.toString());
    notifyListeners();
  }

  Future<void> setTraffic(TrafficMode m) async {
    traffic = m;
    await repo.setSetting('traffic', m.index.toString());
    notifyListeners();
    server.setEnabled(myName.isNotEmpty && m != TrafficMode.roaming);
  }
}

/// Даёт доступ к AppState из любого экрана: App.of(context).
class App extends InheritedNotifier<AppState> {
  const App({super.key, required AppState state, required super.child}) : super(notifier: state);

  static AppState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<App>()!.notifier!;

  static AppState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<App>()!.notifier!;
}
