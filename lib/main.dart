import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter/material.dart';

import 'backup/backup.dart' show applyPendingRestore;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/date_symbol_data_local.dart';

import 'app_state.dart';
import 'i18n.dart';
import 'calls/call_screen.dart';
import 'data.dart';
import 'invite_code.dart';
import 'share/share_in.dart';
import 'sync/push.dart';
import 'screens/home.dart';
import 'screens/join.dart';
import 'screens/onboarding.dart';
import 'screens/trip.dart';
import 'screens/sos.dart' show SosAlertScreen;
import 'theme.dart';

final navigatorKey = GlobalKey<NavigatorState>();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await applyPendingRestore(); // восстановление из копии / перенос с другого телефона
  final repo = await Repo.open();
  final state = AppState(repo);
  await state.load();
  // форматы дат до первого кадра — только для выбранного языка (и русского: он зашит в системных строках), остальные — после
  await initializeDateFormatting(lang);
  if (lang != 'ru') await initializeDateFormatting('ru');
  unawaited(() async {
    for (final l in languages.keys) {
      if (l != lang && l != 'ru') await initializeDateFormatting(l);
    }
  }());
  runApp(App(state: state, child: const RoamlyApp()));
}

class RoamlyApp extends StatefulWidget {
  const RoamlyApp({super.key});
  @override
  State<RoamlyApp> createState() => _RoamlyAppState();
}

class _RoamlyAppState extends State<RoamlyApp> with WidgetsBindingObserver {
  StreamSubscription<Uri>? _links;
  InvitePayload? _pending; // ссылка пришла до ввода имени
  StreamSubscription? _shareIn;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Связь запускаем после первого кадра: системе нужен экран для запроса разрешений.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final s = App.read(context);
      PackageInfo.fromPlatform().then((p) {
        s.server.appVersion = '${p.version}+${p.buildNumber}';
        s.appBuild = int.tryParse(p.buildNumber) ?? 0;
      }).whenComplete(s.startSync);
      Future.delayed(const Duration(seconds: 5), s.updater.check);
      s.calls.incoming.addListener(_showIncoming);
      s.calls.incomingSos.addListener(_showSos);
      s.location.asked.addListener(_showAsk);
      s.identityChanged.addListener(_showIdentity);
      Push.init(onMessage: s.server.poke, onOpen: _openByHash, onCall: _onCallTap, onSos: (t) => _openSos(t.tripId, t.toRow())).then((token) async {
        if (token != null) s.server.setPushToken(token);
        // один раз: разрешить показывать звонок поверх блокировки (Android 14+ открывает настройки, если нельзя)
        if (await s.repo.getSetting('fsi_asked') != '1') {
          await s.repo.setSetting('fsi_asked', '1');
          await Push.requestCallScreen();
        }
      });
      Push.onTokenRefresh(s.server.setPushToken);
    });
    // Ссылка roamly://join?... из камеры телефона или мессенджера открывает экран присоединения.
    pendingInvite.addListener(() {
      final p = pendingInvite.value;
      if (p == null) return;
      pendingInvite.value = null;
      _pending = p;
      _openPending();
    });
    // «Поделиться → Roamly Rest» из почты, браузера, приложений авиакомпаний
    _shareIn = listenShareIn((sh) {
      if (App.read(context).myName.isEmpty) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => ShareInScreen(shared: sh)));
      });
    });
    _links = AppLinks().uriLinkStream.listen((uri) {
      final p = parseInvite(uri.toString());
      if (p == null) return;
      _pending = p;
      if (App.read(context).myName.isEmpty) waitingInvite.value = p; // первый экран покажет карточку «Вас приглашают»
      _openPending();
    });
  }

  /// Нажали на уведомление — открыть беседу.
  Future<void> _openByHash(String payload) async {
    // из уведомления: «беседа» или «беседа\u0001канал» (1 — «Важное»)
    final parts = payload.split('\u0001');
    final idOrHash = parts.first;
    final channel = parts.length > 1 ? int.tryParse(parts[1]) : null;
    final s = App.read(context);
    final id = await s.repo.hasTrip(idOrHash) ? idOrHash : s.server.tripByHash(idOrHash);
    if (id == null) return;
    navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => TripScreen(tripId: id, channel: channel)));
  }

  void _openPending() {
    final p = _pending;
    if (p == null) return;
    final s = App.read(context);
    if (s.myName.isEmpty) return; // откроем после онбординга
    _pending = null;
    waitingInvite.value = null;
    if (JoinScreen.open.contains(p.trip.id)) return; // этот экран уже открыт — второй не нужен
    WidgetsBinding.instance.addPostFrameCallback((_) {
      navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => JoinScreen(payload: p)));
    });
  }

  /// Вернулись в приложение — сразу забрать новое с сервера.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final s0 = App.read(context);
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      s0.setForeground(false);
      s0.server.setForeground(false);
      s0.location.setForeground(false);
      s0.sync.setForeground(false);
      s0.setNetForeground(false);
    }
    if (state == AppLifecycleState.resumed) {
      s0.setForeground(true);
      s0.server.setForeground(true);
      s0.location.setForeground(true);
      s0.sync.setForeground(true);
      s0.setNetForeground(true);
      s0.features.refresh();
      s0.location.recheck();
      final s = App.read(context);
      s.server.poke();
      s.direct.ensureIdent().catchError((_) => 0);
      s.updater.check();
    }
  }

  /// Прежний ключ телефона не нашёлся, создан новый: человек должен понимать, почему так.
  Future<void> _showIdentity() async {
    final s = App.read(context);
    if (!s.identityChanged.value) return;
    s.identityChanged.value = false;
    final ctx = navigatorKey.currentContext;
    if (ctx == null) return;
    await showDialog<void>(
      context: ctx,
      builder: (c) => AlertDialog(
        title: Text(tr('Телефон получил новый ключ')),
        content: Text(tr('Прежний ключ этого телефона не нашёлся (например, после переустановки без резервной копии), и Roamly создал новый. Ваши записи сохранены. Если вы были гидом или помощником и права пропали — попросите гида назначить вас заново.')),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('Понятно')))],
      ),
    );
  }

  /// «Где ты?» от участника: показать место один раз или нет.
  Future<void> _showAsk() async {
    final s = App.read(context);
    final v = s.location.asked.value;
    if (v == null) return;
    s.location.asked.value = null;
    final ctx = navigatorKey.currentContext;
    if (ctx == null) return;
    final ok = await showDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        title: Text(trf('{0} спрашивает, где вы', [v.$2])),
        content: Text(tr('Показать ваше место один раз? Его увидят только участники этой беседы.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('Нет'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('Показать'))),
        ],
      ),
    );
    if (ok == true) {
      final sent = await s.location.sendOnce(v.$1);
      final c2 = navigatorKey.currentContext;
      if (!sent && c2 != null && c2.mounted) {
        ScaffoldMessenger.of(c2).showSnackBar(SnackBar(content: Text(tr('Не удалось определить место: включите геопозицию и разрешите её Roamly'))));
      }
    } else if (ok == false) {
      await s.location.refuseOnce(v.$1);
    }
  }

  String? _shownSos;

  void _showSos() {
    final v = App.read(context).calls.incomingSos.value;
    if (v == null) return;
    App.read(context).calls.incomingSos.value = null;
    _openSos(v.$1, v.$2);
  }

  void _openSos(String tripId, Map<String, Object?> sos) {
    if (_shownSos == sos['id']) return;
    _shownSos = sos['id'] as String?;
    cancelSosNotification(sos['id'] as String? ?? '').catchError((_) {});
    navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => SosAlertScreen(tripId: tripId, sos: sos)));
  }

  String? _shownRoom; // экран этого входящего уже открыт — не открывать второй

  Future<void> _showIncoming() async {
    final s = App.read(context);
    final c = s.calls.incoming.value;
    if (c == null) return;
    s.calls.incoming.value = null;
    await _openIncoming(c.tripId, c.room, c.name, c.video, c.device);
  }

  Future<void> _openIncoming(String tripId, String room, String name, bool video, String? device, {bool answer = false}) async {
    final s = App.read(context);
    if (s.calls.activeRoom == room) return; // уже в этом звонке
    if (await s.repo.callEnded(tripId, room)) {
      s.calls.stopRinging(tripId);
      return;
    }
    String tripName = '';
    var direct = false;
    try {
      final b = await s.repo.bundle(tripId);
      direct = b.trip.isDirect;
      tripName = direct ? tr('личный звонок') : b.trip.name;
    } catch (_) {}
    if (answer) {
      s.calls.stopRinging(tripId);
      navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => CallScreen(tripId: tripId, room: room, video: false, title: direct ? name : tripName)));
      return;
    }
    if (_shownRoom == room) return;
    _shownRoom = room;
    await navigatorKey.currentState?.push(MaterialPageRoute(
      builder: (_) => IncomingCallScreen(tripId: tripId, tripName: tripName, room: room, name: name, video: video, device: device, direct: direct),
    ));
    if (_shownRoom == room) _shownRoom = null;
  }

  /// Звонок из уведомления: экран поверх блокировки, кнопка «Ответить» или нажатие на звонок.
  void _onCallTap(CallTap c) {
    if (DateTime.now().millisecondsSinceEpoch - c.ts > 60000) return; // давно — звонок уже закончился
    if (c.action == 'decline') {
      final s = App.read(context);
      s.calls.stopRinging(c.tripId);
      s.repo.bundle(c.tripId).then((b) {
        if (b.trip.isDirect) s.calls.end(c.tripId, c.room, declined: true);
      }).catchError((_) {});
      return;
    }
    _openIncoming(c.tripId, c.room, c.name, c.video, c.device, answer: c.action == 'answer');
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _links?.cancel();
    _shareIn?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    if (s.myName.isNotEmpty && _pending != null) _openPending();
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'Roamly Rest',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(Brightness.light),
      darkTheme: buildTheme(Brightness.dark),
      themeMode: s.themeMode,
      locale: Locale(lang),
      supportedLocales: [for (final l in languages.keys) Locale(l)],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: s.appBuild > 0 && s.features.minBuild > s.appBuild
          ? const _UpdateRequired()
          : s.myName.isEmpty
              ? const OnboardingScreen()
              : const HomeScreen(),
    );
  }
}

/// Версия старее минимальной из админки: работать нельзя, только обновиться.
class _UpdateRequired extends StatelessWidget {
  const _UpdateRequired();
  @override
  Widget build(BuildContext context) {
    final s = App.of(context);
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: ListenableBuilder(
            listenable: s.updater,
            builder: (context, _) {
              final u = s.updater;
              final p = u.progress;
              return Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                Icon(Icons.system_update, size: 64, color: cs.primary),
                const SizedBox(height: 16),
                Text(tr('Нужно обновить Roamly'), style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700), textAlign: TextAlign.center),
                const SizedBox(height: 8),
                Text(tr('Эта версия больше не поддерживается. Данные на телефоне сохранятся.'),
                    textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
                const SizedBox(height: 24),
                if (p != null) ...[
                  LinearProgressIndicator(value: p == 0 ? null : p),
                  const SizedBox(height: 8),
                  Text(trf('Скачивается {0}%', [(p * 100).round()])),
                ] else
                  FilledButton.icon(
                    style: FilledButton.styleFrom(minimumSize: const Size(240, 50)),
                    onPressed: () async {
                      if (await u.check(force: true)) u.install();
                    },
                    icon: const Icon(Icons.download),
                    label: Text(tr('Обновить')),
                  ),
                if (u.error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(u.error!, style: TextStyle(color: cs.error))),
              ]);
            },
          ),
        ),
      ),
    );
  }
}
