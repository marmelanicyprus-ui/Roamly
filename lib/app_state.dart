import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/date_symbol_data_local.dart' show initializeDateFormatting;

import 'calls/call_service.dart';
import 'data.dart';
import 'i18n.dart';
import 'features.dart';
import 'rates.dart';
import 'package:roamly_net/roamly_net.dart';
import 'trip_end/trip_end.dart' show tripEndAutopilot;
import 'geo/location_service.dart';
import 'geo/offline_maps.dart';
import 'docs/docs_service.dart';
import 'org/org.dart';
import 'media/auto_photos.dart';
import 'media/media_service.dart';
import 'update/updater.dart';
import 'sync/nearby_sync.dart';
import 'sync/direct.dart';
import 'sync/server_sync.dart';

/// Режимы трафика (ТЗ 6Б): три вместо четырёх.
enum TrafficMode { normal, economy, offline }

extension TrafficModeX on TrafficMode {
  String get label => switch (this) {
        TrafficMode.normal => tr('Обычный'),
        TrafficMode.economy => tr('Экономный'),
        TrafficMode.offline => tr('Без интернета'),
      };
}

/// Счётчик трафика Roamly за день (сервер-«почта» и вложения; карта и звонки — отдельно).
class TrafficMeter {
  static Repo? _repo;
  static int today = 0;
  static String _day = '';
  static Timer? _save;

  static String _key() => DateTime.now().toIso8601String().substring(0, 10);

  static Future<void> init(Repo r) async {
    _repo = r;
    _day = _key();
    today = int.tryParse(await r.getSetting('traffic_day:$_day') ?? '') ?? 0;
  }

  static void add(int bytes) {
    final d = _key();
    if (d != _day) {
      _day = d;
      today = 0;
    }
    today += bytes;
    _save ??= Timer(const Duration(seconds: 10), () {
      _save = null;
      _repo?.setSetting('traffic_day:$_day', '$today');
    });
  }
}

/// Глобальные настройки и доступ к хранилищу.
class AppState extends ChangeNotifier {
  AppState(this.repo)
      : sync = NearbySync(repo),
        server = ServerSync(repo),
        calls = CallService(repo),
        direct = DirectService(repo),
        features = Features(repo),
        rates = Rates(repo) {
    media = MediaService(repo,
        isRoaming: () => traffic == TrafficMode.offline, isEconomy: () => economyNow, serverOn: () => server.state == ServerState.online);
    media.nearby = sync;
    docs = DocsService(repo, direct, serverOn: () => server.state == ServerState.online);
    org = OrgService(repo, direct,
        serverOn: () => server.state == ServerState.online && traffic != TrafficMode.offline, isEconomy: () => economyNow);
    autoPhotos = AutoPhotos(repo, media);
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
    // ключ телефона потерян — слой данных выдал новый id: один раз объяснить (main.dart показывает окно)
    var idSeen = repo.deviceId;
    repo.addListener(() {
      if (repo.deviceId != idSeen) {
        idSeen = repo.deviceId;
        identityChanged.value = true;
      }
    });
    // «Где ты?» мне — показать вопрос (main.dart)
    repo.ingestListeners.add((events) async {
      for (final e in events) {
        if (e.type != 'loc.ask') continue;
        final b = await repo.bundle(e.tripId);
        if (b.me != null && e.data['to'] == b.me!.id && DateTime.now().millisecondsSinceEpoch - e.ts < 3600000) {
          location.asked.value = (e.tripId, '${e.data['name'] ?? ''}');
        }
      }
    });
    location = LocationService(repo, isRoaming: () => traffic == TrafficMode.offline, isEconomy: () => economyNow);
    org.myPlace = () => location.me == null ? null : (location.me!.latitude, location.me!.longitude);
    offlineMaps = OfflineMaps(canDownload: () => server.state == ServerState.online && traffic != TrafficMode.offline && !economyNow);
    location.sendNearby = sync.sendLoc;
    location.sendServer = server.sendLoc;
    location.onSosSent = server.poke;
    server.keepInBackground = () => location.backgroundActive;
    location.onMoved = (lat, lng) => offlineMaps.around(lat, lng);
    sync.onLoc = location.receive;
    server.onLoc = location.receive;
    updater = Updater(isRoaming: () => traffic == TrafficMode.offline || economyNow);
  }
  final Repo repo;

  /// Телефон получил новый id (прежний ключ потерян) — главное окно показывает объяснение один раз.
  final identityChanged = ValueNotifier<bool>(false);

  /// Вложения: фото, видео, кружки, голосовые, файлы.
  late final MediaService media;

  /// Документы: свои (только на телефоне) и присланные гиду.
  late final DocsService docs;

  /// Организация поездки (1.1): роли, распределение, анкеты, запись, билеты, сборы, погода.
  late final OrgService org;

  /// Фото за даты поездки — сами в общий альбом (по галочке).
  late final AutoPhotos autoPhotos;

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

  /// Курсы валют (последние известные — без интернета).
  final Rates rates;

  /// Запуск связи после ввода имени: рядом — всегда, сервер — если не режим «Роуминг».
  void startSync() {
    direct.myName = myName;
    if (myName.isEmpty) return;
    direct.ensureIdent().catchError((_) => 0);
    sync.start();
    server.setEnabled(traffic != TrafficMode.offline);
    _watchNet();
    if (traffic != TrafficMode.offline) rates.refresh();
    location.start();
    features.start(online: () => traffic != TrafficMode.offline);
    if (_tripEnd == null) autoPhotos.start();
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
    // язык: выбранный в меню, иначе язык телефона (если он есть в Roamly), иначе английский
    final sys = WidgetsBinding.instance.platformDispatcher.locale.languageCode;
    setLanguage(await repo.getSetting('lang') ?? (languages.containsKey(sys) ? sys : 'en'));
    themeMode = ThemeMode.values[int.tryParse(await repo.getSetting('theme') ?? '') ?? 0];
    // с 0.17 три режима; старые «Экономия» и «Только важное» → Экономный, «Роуминг» → Без интернета
    final t3 = int.tryParse(await repo.getSetting('traffic3') ?? '');
    if (t3 != null) {
      traffic = TrafficMode.values[t3.clamp(0, 2)];
    } else {
      final old = int.tryParse(await repo.getSetting('traffic') ?? '') ?? 0;
      traffic = old == 0 ? TrafficMode.normal : (old == 3 ? TrafficMode.offline : TrafficMode.economy);
    }
    saveOnMetered = await repo.getSetting('save_metered') != '0';
    meteredSsids = {for (final x in (await repo.getJson('metered_ssids') as List? ?? const [])) '$x'};
    await TrafficMeter.init(repo);
    await rates.load();
    await features.load();
  }

  /// Сменить язык интерфейса (ТЗ 11).
  Future<void> setLang(String code) async {
    await initializeDateFormatting(code); // формат дат нового языка готов до смены
    setLanguage(code);
    await repo.setSetting('lang', code);
    notifyListeners();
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
    await repo.setSetting('traffic3', m.index.toString());
    notifyListeners();
    server.setEnabled(myName.isNotEmpty && m != TrafficMode.offline);
  }

  // ---------------- сеть: платная ли (раздача с телефона, мобильная), роуминг ----------------

  NetState net = NetState.unknown;
  bool saveOnMetered = true; // «Обычный» сам экономит в платной сети
  Set<String> meteredSsids = {}; // Wi‑Fi, помеченные вручную как раздача с телефона
  Timer? _netTimer;

  /// Платная сеть: мобильная, раздача с телефона (Android помечает сам) или помеченная вручную.
  bool get meteredNow => net.metered || (net.ssid != null && meteredSsids.contains(net.ssid));

  /// Сейчас экономим: выбран «Экономный» или «Обычный» в платной сети.
  bool get economyNow => traffic == TrafficMode.economy || (traffic == TrafficMode.normal && saveOnMetered && meteredNow);

  /// Что показать рядом с режимом: «Экономный · раздача с телефона».
  String get trafficLabel {
    if (traffic != TrafficMode.normal || !economyNow) return traffic.label;
    return '${TrafficMode.economy.label} · $economyWhy';
  }

  /// Почему «Обычный» сейчас экономит: роуминг, раздача с телефона или мобильная сеть.
  String get economyWhy => net.roaming ? tr('роуминг') : (net.wifi ? tr('раздача с телефона') : tr('мобильная сеть'));

  void _watchNet() {
    _netTimer ??= Timer.periodic(const Duration(seconds: 60), (_) => refreshNet());
    refreshNet();
  }

  /// Свёрнуто — сеть не опрашиваем (аккумулятор), вернулись — сразу проверить.
  void setNetForeground(bool fg) {
    _netTimer?.cancel();
    _netTimer = null;
    if (fg && myName.isNotEmpty) _watchNet();
  }

  Future<void> refreshNet() async {
    final n = await RoamlyNet.state();
    final changed = n.metered != net.metered || n.roaming != net.roaming || n.ssid != net.ssid || n.hotspot != net.hotspot || n.wifi != net.wifi;
    net = n;
    if (changed) notifyListeners();
  }

  Future<void> setSaveOnMetered(bool v) async {
    saveOnMetered = v;
    await repo.setSetting('save_metered', v ? '1' : '0');
    notifyListeners();
  }

  /// Пометить текущий Wi‑Fi как раздачу с телефона (или снять пометку).
  Future<void> markSsid(String ssid, bool metered) async {
    metered ? meteredSsids.add(ssid) : meteredSsids.remove(ssid);
    await repo.setJson('metered_ssids', meteredSsids.toList());
    notifyListeners();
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
