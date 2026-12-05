import 'dart:async';

import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:proximity_screen_lock/proximity_screen_lock.dart';

import '../app_state.dart';
import '../theme.dart';

/// Экран звонка: участники плиткой, микрофон, камера, завершить.
class CallScreen extends StatefulWidget {
  const CallScreen({super.key, required this.tripId, required this.room, required this.video, required this.title, this.outgoing = false, this.check = false});
  final String tripId;

  /// Мы звоним (а не отвечаем): ждём 45 с, никто не ответил — звонок пропущен у всех.
  final bool outgoing;

  /// Вход в звонок из чата: сначала проверить, что в нём ещё кто-то есть.
  final bool check;
  final String room;
  final bool video;
  final String title;

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  late final AppState _s;
  Room? _room;
  String? _error;
  bool _connecting = true;
  bool _mic = true;
  bool _cam = false;
  bool _everRemote = false; // кто-то ответил
  bool _closing = false;
  String? _endedHow; // звонок закончился у собеседника: 'declined' | 'missed' | 'ended'
  Timer? _noAnswer;

  @override
  void initState() {
    super.initState();
    _s = App.read(context);
    _s.calls.ended.addListener(_onEnded);
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  /// Собеседник отклонил или звонок закончился — показать и закрыть.
  void _onEnded() {
    final how = _s.calls.ended.value[widget.room];
    if (how == null || _closing || !mounted) return;
    if ((_room?.remoteParticipants.isNotEmpty ?? false)) return; // ещё кто-то в звонке
    setState(() => _endedHow = how);
    _closing = true;
    Future.delayed(const Duration(milliseconds: 1500), () {
      if (mounted) Navigator.pop(context);
    });
  }

  Future<void> _start() async {
    final s = _s;
    s.calls.activeRoom = widget.room;
    s.calls.stopRinging(widget.tripId);
    if (widget.check) {
      // звонок из чата: в комнате уже никого — не ждать впустую
      final active = await s.calls.isActive(widget.tripId, widget.room);
      if (active == false || await s.repo.callEnded(widget.tripId, widget.room)) {
        if (mounted) setState(() {
          _connecting = false;
          _endedHow = 'over';
        });
        return;
      }
    }
    if (!mounted) return;
    Room? room;
    try {
      final perms = [Permission.microphone, if (widget.video) Permission.camera];
      final res = await perms.request();
      if (res[Permission.microphone]?.isGranted != true) throw tr('Нужно разрешение на микрофон');
      if (!mounted) return;
      final (url, token) = await s.calls.token(widget.tripId, widget.room, s.myName);
      if (!mounted) return; // ушли «назад», пока получали пропуск, — не подключаемся
      room = Room();
      room.addListener(_onRoom);
      await room.connect(url, token);
      if (!mounted) {
        // ушли «назад» во время «Подключаюсь…»: экрана уже нет — комнату закрыть, микрофон не включать
        await _dropRoom(room);
        return;
      }
      _room = room;
      await room.localParticipant?.setMicrophoneEnabled(true);
      if (!mounted) {
        await _dropRoom(room);
        return;
      }
      if (widget.video && res[Permission.camera]?.isGranted == true) {
        await room.localParticipant?.setCameraEnabled(true);
        _cam = true;
      }
      if (!mounted) {
        await _dropRoom(room);
        return;
      }
      // «45 с без ответа» считаем с момента, когда мы уже в комнате (а не с вопроса о разрешениях)
      if (room.remoteParticipants.isNotEmpty) _everRemote = true;
      if (widget.outgoing && !_everRemote) {
        _noAnswer = Timer(const Duration(seconds: 45), () {
          if (!_everRemote && mounted) {
            setState(() => _endedHow = 'noanswer');
            _hangUp();
          }
        });
      }
      // видеозвонок — громкая связь, голосовой — в трубку (экран гаснет у уха)
      try {
        await Hardware.instance.setSpeakerphoneOn(_speaker);
      } catch (_) {}
      _proximity();
    } catch (e) {
      _error = trf('Не удалось подключиться: {0}', [e]);
      if (room != null && !mounted) await _dropRoom(room);
    }
    if (mounted) setState(() => _connecting = false);
  }

  /// Закрыть комнату, которая достроилась уже после ухода с экрана (dispose её не видел или уже отработал).
  Future<void> _dropRoom(Room room) async {
    room.removeListener(_onRoom);
    try {
      await room.localParticipant?.setMicrophoneEnabled(false);
    } catch (_) {}
    try {
      await room.disconnect();
    } catch (_) {}
    try {
      await room.dispose();
    } catch (_) {}
  }

  void _onRoom() {
    if (!mounted) return;
    if (_room?.remoteParticipants.isNotEmpty ?? false) {
      _everRemote = true;
      _noAnswer?.cancel();
    }
    setState(() {});
    if (_controls && _hideTimer == null) _autoHide();
  }

  Future<void> _toggleMic() async {
    _mic = !_mic;
    await _room?.localParticipant?.setMicrophoneEnabled(_mic);
    if (mounted) setState(() {});
  }

  Future<void> _toggleCam() async {
    if (!_cam && !(await Permission.camera.request()).isGranted) return;
    if (!mounted) return;
    _cam = !_cam;
    await _room?.localParticipant?.setCameraEnabled(_cam);
    // включили камеру — удобнее громкая связь
    if (_cam && !_speaker) {
      _speaker = true;
      try {
        await Hardware.instance.setSpeakerphoneOn(true);
      } catch (_) {}
    }
    _proximity();
    if (mounted) setState(() {});
  }

  Future<void> _hangUp() async {
    await _finish();
    await _room?.disconnect();
    if (mounted) Navigator.pop(context);
  }

  bool _finished = false;

  /// Уходим из звонка: никто не ответил — «пропущенный» у всех; ушёл последний — «завершён».
  Future<void> _finish() async {
    if (_finished) return;
    if (_endedHow != null && _endedHow != 'noanswer') return; // уже закончен (отклонили, пропущен, «уже закончился»)
    _finished = true;
    final alone = _room?.remoteParticipants.isEmpty ?? true;
    if (widget.outgoing && !_everRemote) {
      await _s.calls.end(widget.tripId, widget.room, missed: true);
    } else if (alone && _endedHow == null) {
      await _s.calls.end(widget.tripId, widget.room);
    }
  }

  @override
  void dispose() {
    _finish(); // ушли «назад» без кнопки — тоже закончить
    _noAnswer?.cancel();
    _s.calls.ended.removeListener(_onEnded);
    _hideTimer?.cancel();
    ProximityScreenLock.setActive(false).catchError((_) {});
    if (_s.calls.activeRoom == widget.room) _s.calls.activeRoom = null;
    _room?.removeListener(_onRoom);
    _room?.disconnect();
    _room?.dispose();
    super.dispose();
  }

  // ---------------- вид как в мессенджерах ----------------
  bool _controls = true; // кнопки видны; нажатие на экран прячет/показывает
  Timer? _hideTimer;
  bool _swapped = false; // вдвоём: нажатие на маленькое окно меняет местами
  Offset? _pip; // где маленькое окно (перетаскивается)
  late bool _speaker = widget.video; // видео — громкая связь, голос — в трубку
  bool _front = true;

  void _tapScreen() {
    setState(() => _controls = !_controls);
    _autoHide();
  }

  void _autoHide() {
    _hideTimer?.cancel();
    if (!_controls || !_anyVideo) return;
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _controls = false);
    });
  }

  bool get _anyVideo {
    final r = _room;
    if (r == null) return false;
    return <Participant>[if (r.localParticipant != null) r.localParticipant!, ...r.remoteParticipants.values].any((p) => _videoOf(p) != null);
  }

  VideoTrack? _videoOf(Participant p) =>
      p.videoTrackPublications.where((t) => !t.muted).map((t) => t.track).whereType<VideoTrack>().firstOrNull;

  Future<void> _toggleSpeaker() async {
    _speaker = !_speaker;
    try {
      await Hardware.instance.setSpeakerphoneOn(_speaker);
    } catch (_) {}
    _proximity();
    if (mounted) setState(() {});
  }

  /// Экран гаснет у уха: только в трубку и без своей камеры.
  void _proximity() {
    ProximityScreenLock.setActive(!_speaker && !_cam).catchError((_) {});
  }

  Future<void> _flipCamera() async {
    final t = _room?.localParticipant?.videoTrackPublications.map((p) => p.track).whereType<LocalVideoTrack>().firstOrNull;
    if (t == null) return;
    _front = !_front;
    try {
      await t.setCameraPosition(_front ? CameraPosition.front : CameraPosition.back);
    } catch (_) {}
    if (mounted) setState(() {});
  }

  String _nameOf(Participant p) => p is LocalParticipant ? tr('Вы') : (p.name.isNotEmpty ? p.name : tr('Участник'));

  /// Плитка участника: видео или аватарка; говорящий подсвечен.
  Widget _view(Participant p, {bool small = false, bool label = true}) {
    final video = _videoOf(p);
    final name = _nameOf(p);
    final avatarName = p is LocalParticipant ? _s.myName : name;
    return Container(
      decoration: BoxDecoration(
        color: const Color(0xFF1E2A27),
        borderRadius: BorderRadius.circular(small ? 14 : 0),
        border: p.isSpeaking ? Border.all(color: const Color(0xFF2BB3A3), width: 3) : null,
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(fit: StackFit.expand, children: [
        if (video != null)
          VideoTrackRenderer(video, fit: VideoViewFit.cover)
        else
          Center(
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: p.isSpeaking ? [const BoxShadow(color: Color(0xFF2BB3A3), blurRadius: 18, spreadRadius: 4)] : null,
              ),
              child: Avatar(avatarName, size: small ? 48 : 96, device: p.identity),
            ),
          ),
        if (label && !small)
          Positioned(
            left: 10,
            bottom: 10,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(8)),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (!p.isMicrophoneEnabled()) const Padding(padding: EdgeInsets.only(right: 4), child: Icon(Icons.mic_off, size: 14, color: Colors.white)),
                Text(name, style: const TextStyle(color: Colors.white, fontSize: 13)),
              ]),
            ),
          ),
      ]),
    );
  }

  /// Голосовой звонок: аватарки, говорящий подсвечен.
  Widget _audioGrid(List<Participant> all) => Center(
        child: Wrap(spacing: 24, runSpacing: 24, alignment: WrapAlignment.center, children: [
          for (final p in all)
            Column(mainAxisSize: MainAxisSize.min, children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: p.isSpeaking ? const Color(0xFF2BB3A3) : Colors.transparent, width: 3),
                ),
                child: Avatar(p is LocalParticipant ? _s.myName : _nameOf(p), size: all.length <= 2 ? 110 : 76, device: p.identity),
              ),
              const SizedBox(height: 8),
              Row(mainAxisSize: MainAxisSize.min, children: [
                if (!p.isMicrophoneEnabled()) const Icon(Icons.mic_off, size: 14, color: Colors.white70),
                Text(' ${_nameOf(p)}', style: const TextStyle(color: Colors.white)),
              ]),
            ]),
        ]),
      );

  /// Вошли в звонок из чата, а в нём уже никого: предложить перезвонить.
  Widget _overScreen() => Scaffold(
        backgroundColor: const Color(0xFF101816),
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.phone_missed, color: Colors.white70, size: 56),
                const SizedBox(height: 16),
                Text(tr('Звонок уже закончился'), style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w600)),
                const SizedBox(height: 24),
                FilledButton.icon(
                  style: FilledButton.styleFrom(backgroundColor: const Color(0xFF16A34A), minimumSize: const Size(220, 50)),
                  icon: Icon(widget.video ? Icons.videocam : Icons.call),
                  label: Text(tr('Перезвонить')),
                  onPressed: () async {
                    final nav = Navigator.of(context);
                    final b = await _s.repo.bundle(widget.tripId);
                    final room = await _s.calls.start(b, video: widget.video, myName: _s.myName);
                    nav.pushReplacement(MaterialPageRoute(
                        builder: (_) => CallScreen(tripId: widget.tripId, room: room, video: widget.video, title: widget.title, outgoing: true)));
                  },
                ),
                TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Закрыть'), style: TextStyle(color: Colors.white70))),
              ]),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (_endedHow == 'over') return _overScreen();
    final room = _room;
    final me = room?.localParticipant;
    final remotes = room?.remoteParticipants.values.toList() ?? <RemoteParticipant>[];
    final all = <Participant>[if (me != null) me, ...remotes];
    final size = MediaQuery.of(context).size;
    final status = _error ??
        switch (_endedHow) {
          'declined' => tr('Звонок отклонён'),
          'noanswer' || 'missed' => tr('Не отвечает'),
          'ended' => tr('Звонок завершён'),
          'over' => tr('Звонок уже закончился'),
          _ => null,
        } ??
        (_connecting
            ? tr('Подключаюсь…')
            : remotes.isEmpty
                ? (widget.outgoing && !_everRemote ? tr('Звоним…') : tr('Ждём остальных…'))
                : remotes.length == 1
                    ? (_anyVideo ? '' : tr('Идёт звонок'))
                    : trf('В звонке: {0}', [remotes.length + 1]));

    Widget stage;
    if (!_anyVideo || me == null) {
      stage = _audioGrid(all);
    } else if (remotes.length <= 1) {
      // вдвоём: собеседник на весь экран, я — маленьким окошком (нажатие меняет местами)
      final Participant big = remotes.isEmpty ? me : (_swapped ? me : remotes.first);
      final Participant? small = remotes.isEmpty ? null : (_swapped ? remotes.first : me);
      stage = Stack(children: [
        Positioned.fill(child: _view(big, label: remotes.isNotEmpty)),
        if (small != null) _pipWindow(small, size),
      ]);
    } else {
      // группа: сетка собеседников, я — маленьким окошком
      final cols = remotes.length <= 2 ? 1 : 2;
      stage = Stack(children: [
        Positioned.fill(
          child: GridView.count(
            crossAxisCount: cols,
            padding: EdgeInsets.zero,
            mainAxisSpacing: 2,
            crossAxisSpacing: 2,
            childAspectRatio: cols == 1 ? size.width / ((size.height - 1) / remotes.length) : (size.width / 2) / (size.height / ((remotes.length + 1) ~/ 2)),
            children: [for (final p in remotes) _view(p)],
          ),
        ),
        _pipWindow(me, size),
      ]);
    }

    return Scaffold(
      backgroundColor: const Color(0xFF101816),
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _tapScreen,
        child: Stack(children: [
          Positioned.fill(child: stage),
          // шапка
          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            top: _controls ? 0 : -140,
            left: 0,
            right: 0,
            child: Container(
              padding: EdgeInsets.fromLTRB(16, MediaQuery.of(context).padding.top + 12, 16, 16),
              decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Colors.black54, Colors.transparent])),
              child: Column(children: [
                Text(widget.title, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600), textAlign: TextAlign.center),
                if (status.isNotEmpty) Text(status, style: const TextStyle(color: Colors.white70), textAlign: TextAlign.center),
              ]),
            ),
          ),
          // кнопки
          AnimatedPositioned(
            duration: const Duration(milliseconds: 200),
            bottom: _controls ? 0 : -160,
            left: 0,
            right: 0,
            child: Container(
              padding: EdgeInsets.fromLTRB(12, 24, 12, MediaQuery.of(context).padding.bottom + 20),
              decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [Colors.black54, Colors.transparent])),
              child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _round(_mic ? Icons.mic : Icons.mic_off, _mic ? tr('Выключить микрофон') : tr('Включить микрофон'), _toggleMic, on: _mic),
                _round(_cam ? Icons.videocam : Icons.videocam_off, _cam ? tr('Выключить камеру') : tr('Включить камеру'), _toggleCam, on: _cam),
                if (_cam) _round(Icons.cameraswitch_outlined, tr('Переключить камеру'), _flipCamera),
                _round(_speaker ? Icons.volume_up : Icons.hearing, _speaker ? tr('Динамик') : tr('Телефон у уха'), _toggleSpeaker, on: _speaker),
                _round(Icons.call_end, tr('Завершить'), _hangUp, color: sosColor(context)),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  /// Маленькое окно: перетаскивается пальцем, нажатие — поменять местами (вдвоём).
  Widget _pipWindow(Participant p, Size size) {
    const w = 108.0, h = 160.0;
    final pos = _pip ?? Offset(size.width - w - 14, MediaQuery.of(context).padding.top + 70);
    return Positioned(
      left: pos.dx.clamp(8, size.width - w - 8),
      top: pos.dy.clamp(8, size.height - h - 8),
      child: GestureDetector(
        onTap: () => setState(() => _swapped = !_swapped),
        onPanUpdate: (d) => setState(() => _pip = (_pip ?? pos) + d.delta),
        child: SizedBox(
          width: w,
          height: h,
          child: DecoratedBox(
            decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 8)]),
            child: _view(p, small: true),
          ),
        ),
      ),
    );
  }

  Widget _round(IconData icon, String tip, VoidCallback onTap, {Color? color, bool on = true}) => IconButton.filled(
        iconSize: 26,
        style: IconButton.styleFrom(
          backgroundColor: color ?? (on ? Colors.white24 : Colors.white),
          foregroundColor: color != null ? Colors.white : (on ? Colors.white : Colors.black87),
          minimumSize: const Size(56, 56),
        ),
        tooltip: tip,
        icon: Icon(icon),
        onPressed: () {
          onTap();
          _autoHide();
        },
      );
}

/// Входящий звонок: ответить (без видео или с видео) или отклонить.
/// Закрывается сам, если звонящий положил трубку, или через 45 с (звонок пропущен).
class IncomingCallScreen extends StatefulWidget {
  const IncomingCallScreen({super.key, required this.tripId, required this.tripName, required this.room, required this.name, required this.video, this.device, this.direct = false});
  final String? device;
  final String tripId;
  final String tripName;
  final String room;
  final String name;
  final bool video;

  /// Личный звонок: «Отклонить» заканчивает звонок и у звонящего.
  final bool direct;

  @override
  State<IncomingCallScreen> createState() => _IncomingCallScreenState();
}

class _IncomingCallScreenState extends State<IncomingCallScreen> {
  late final AppState _s;
  Timer? _timeout;
  String? _ended;

  @override
  void initState() {
    super.initState();
    _s = App.read(context);
    _s.calls.ended.addListener(_onEnded);
    _timeout = Timer(const Duration(seconds: 45), _close);
    WidgetsBinding.instance.addPostFrameCallback((_) => _onEnded());
  }

  void _onEnded() {
    final how = _s.calls.ended.value[widget.room];
    if (how == null || !mounted) return;
    setState(() => _ended = how);
    Future.delayed(const Duration(milliseconds: 1200), _close);
  }

  void _close() {
    _s.calls.stopRinging(widget.tripId);
    if (mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _s.calls.ended.removeListener(_onEnded);
    _s.calls.stopRinging(widget.tripId);
    super.dispose();
  }

  void _answer(bool withVideo) {
    _s.calls.stopRinging(widget.tripId);
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => CallScreen(tripId: widget.tripId, room: widget.room, video: withVideo, title: widget.tripName)),
    );
  }

  Future<void> _decline() async {
    _s.calls.stopRinging(widget.tripId);
    if (widget.direct) await _s.calls.end(widget.tripId, widget.room, declined: true);
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.name;
    return Scaffold(
      backgroundColor: const Color(0xFF101816),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(children: [
            const Spacer(),
            Avatar(name, size: 96, device: widget.device),
            const SizedBox(height: 16),
            Text(name, style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            Text(
              _ended != null ? tr('Звонок завершён') : '${widget.video ? 'Видеозвонок' : 'Звонок'} · ${widget.tripName}',
              style: const TextStyle(color: Colors.white70),
            ),
            const Spacer(),
            if (_ended == null)
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                _btn(context, Icons.call_end, tr('Отклонить'), sosColor(context), _decline),
                _btn(context, Icons.call, tr('Ответить'), const Color(0xFF16A34A), () => _answer(false)),
                if (widget.video) _btn(context, Icons.videocam, tr('С видео'), const Color(0xFF16A34A), () => _answer(true)),
              ]),
            const SizedBox(height: 24),
          ]),
        ),
      ),
    );
  }

  Widget _btn(BuildContext context, IconData icon, String label, Color color, VoidCallback onTap) => Column(children: [
        IconButton.filled(
          iconSize: 32,
          style: IconButton.styleFrom(backgroundColor: color, foregroundColor: Colors.white, minimumSize: const Size(72, 72)),
          icon: Icon(icon),
          onPressed: onTap,
        ),
        const SizedBox(height: 8),
        Text(label, style: const TextStyle(color: Colors.white)),
      ]);
}
