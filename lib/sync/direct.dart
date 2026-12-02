// Личные чаты и отметки доставки.
//
// Ключ телефона: пара X25519. Открытый ключ участник публикует в каждой своей беседе
// записью «ident». Личный чат — отдельная беседа на двоих (Trip.kind = 1) со своим id и ключом;
// приглашение в него отправляется через общую беседу записью «dm», зашифрованной открытым
// ключом получателя, — остальные участники общей беседы прочитать его не могут.
//
// Отметки: получив сообщения, телефон пишет в беседу «rcpt» {d: время}; открыв чат — {r: время}.
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';

import '../data.dart';
import '../i18n.dart';
import '../invite_code.dart';

class DirectService {
  DirectService(this.repo) {
    repo.ingestListeners.add(_onIngested);
    // Новая беседа (создали, вступили по QR или по ссылке) — опубликовать в ней свой ключ.
    repo.addListener(() {
      _identTimer?.cancel();
      _identTimer = Timer(const Duration(seconds: 4), () => ensureIdent().catchError((_) => 0));
    });
  }
  Timer? _identTimer;

  final Repo repo;
  final _x = X25519();
  final _aes = AesGcm.with256bits();
  SimpleKeyPair? _kp;
  String? _pub;
  String myName = '';

  final Map<String, Timer> _deliveredTimers = {};
  final Map<String, int> _readSent = {};

  /// Открытый ключ этого телефона (base64).
  Future<String> publicKey() async {
    await _ensureKeys();
    return _pub!;
  }

  Future<void> _ensureKeys() async {
    if (_kp != null) return;
    final saved = await repo.getSetting('x25519_seed');
    if (saved != null) {
      _kp = await _x.newKeyPairFromSeed(base64Decode(saved));
    } else {
      final kp = await _x.newKeyPair();
      await repo.setSetting('x25519_seed', base64Encode(await kp.extractPrivateKeyBytes()));
      _kp = kp;
    }
    _pub = base64Encode((await _kp!.extractPublicKey()).bytes);
  }

  /// Последняя ошибка ключа/публикации (показывается в «Контактах»), null — всё в порядке.
  String? lastError;
  bool _learned = false;

  /// Опубликовать свой телефон и ключ во всех беседах, где их ещё не знают.
  /// [force] — отправить заново во все беседы (кнопка «Обновить» в контактах).
  Future<int> ensureIdent({bool force = false}) async {
    var sent = 0;
    try {
      if (!_learned) {
        _learned = true;
        await repo.learnDevices();
      }
      await _ensureKeys();
      for (final id in await repo.tripIds()) {
        final b = await repo.bundle(id);
        final me = b.me;
        if (me == null) continue;
        // Участники, о которых в журнале нет записи, — разослать (проверяем, когда их число меняется).
        final count = '${b.members.length}/${b.wallets.length}';
        if (force || await repo.getSetting('roster_ok:$id') != count) {
          final (ms, ws) = await repo.rosterGaps(id);
          await repo.publishRoster(id, ms, ws);
          await repo.setSetting('roster_ok:$id', count);
        }
        final name = myName.isNotEmpty ? myName : me.name;
        final v2 = await repo.getSetting('ident2:$id') == name;
        if (!force && v2 && me.device == repo.deviceId && me.pub == _pub) continue;
        final w = b.wallet(me.walletId);
        await repo.emitEvent(id, 'ident', {
          'member': me.id,
          'device': repo.deviceId,
          'pub': _pub,
          'name': name,
          'child': me.isChild,
          if (w != null) 'wallet': {'id': w.id, 'name': w.name},
        });
        await repo.setSetting('ident2:$id', name);
        sent++;
      }
      // своя аватарка — в беседы, где её ещё нет
      final av = await repo.getSetting('my_avatar');
      if (av != null && av.isNotEmpty) {
        final missing = await repo.tripsWithoutMyAvatar();
        if (missing.isNotEmpty) await repo.publishAvatar(av, only: missing);
      }
      lastError = null;
    } catch (e) {
      lastError = tr('Не получилось обновить ключ телефона. Проверьте интернет и попробуйте ещё раз.'); // человеку — без технических подробностей
      debugPrint('direct: ключ: $e');
      rethrow;
    }
    return sent;
  }

  // ---------------- входящее ----------------

  void _onIngested(List<SyncEvent> events) {
    for (final e in events) {
      if (e.type == 'dm') _openInvite(e);
      if (e.type == 'invite.no') _onDeclined(e);
      if (const {'msg', 'expense', 'meeting', 'transfer', 'call', 'media', 'poll'}.contains(e.type) && e.device != repo.deviceId) {
        _scheduleDelivered(e.tripId);
      }
    }
  }

  void _scheduleDelivered(String tripId) {
    _deliveredTimers[tripId]?.cancel();
    _deliveredTimers[tripId] = Timer(const Duration(seconds: 3), () async {
      _deliveredTimers.remove(tripId);
      try {
        if (!await repo.hasTrip(tripId)) return; // беседу успели удалить
        final b = await repo.bundle(tripId);
        await repo.emitEvent(tripId, 'rcpt', {'member': b.me?.id, 'd': DateTime.now().millisecondsSinceEpoch});
      } catch (e) {
        debugPrint('direct: отметка «доставлено»: $e');
      }
    });
  }

  /// Открыли чат беседы: отметить «прочитано», если есть новое чужое.
  Future<void> markRead(TripBundle b) async {
    final last = await repo.lastForeignMessage(b.trip.id);
    if (last == 0 || last <= (_readSent[b.trip.id] ?? 0)) return;
    final mine = (await repo.receipts(b.trip.id)).where((r) => r.device == repo.deviceId).firstOrNull;
    if (mine != null && mine.read >= last) {
      _readSent[b.trip.id] = last;
      return;
    }
    _readSent[b.trip.id] = last;
    final now = DateTime.now().millisecondsSinceEpoch;
    await repo.emitEvent(b.trip.id, 'rcpt', {'member': b.me?.id, 'd': now, 'r': now});
  }

  Future<void> _openInvite(SyncEvent e) async {
    try {
      final b = await repo.bundle(e.tripId);
      final me = b.me;
      if (me == null || e.data['to'] != me.id) return;
      await _ensureKeys();
      final eph = SimplePublicKey(base64Decode(e.data['eph'] as String), type: KeyPairType.x25519);
      final key = await _boxKey(_kp!, eph);
      final box = SecretBox.fromConcatenation(base64Decode(e.data['box'] as String), nonceLength: 12, macLength: 16);
      final j = jsonDecode(utf8.decode(await _aes.decrypt(box, secretKey: key))) as Map<String, dynamic>;
      final p = parseInvite(j['link'] as String);
      if (p == null || await repo.hasTrip(p.trip.id)) return;
      final you = j['you'] as String;
      // от заблокированного — не принимаем
      if (e.device.isNotEmpty && (await repo.blockedDevices()).contains(e.device)) return;
      // группа или поездка — сначала спросить (ТЗ 13А): приглашение ждёт во вкладке «Запросы»
      if (!p.trip.isDirect) {
        final from = b.members.where((m) => m.device == e.device).firstOrNull?.name ?? '';
        await repo.savePendingInvite(p.trip.id, {
          'link': j['link'],
          'you': you,
          'via': e.tripId,
          'from': from,
          'name': p.trip.name,
          'kind': p.trip.kind,
          'count': p.members.length,
          'ts': e.ts,
        });
        return;
      }
      await joinInvite(repo, p, myName: myName, meId: you, myDevice: repo.deviceId, myPub: _pub, announce: p.trip.kind != 1);
      // личный чат начал другой человек — сначала в «Запросы» (принять / отклонить / заблокировать)
      if (p.trip.isDirect) await repo.setRequest(p.trip.id, true);
      await ensureIdent();
    } catch (err) {
      debugPrint('direct: приглашение не открылось: $err');
    }
  }

  /// Принять приглашение в группу или поездку.
  Future<String?> acceptInvite(String tripId) async {
    final inv = (await repo.pendingInvites())[tripId];
    if (inv == null) return null;
    final p = parseInvite(inv['link'] as String);
    if (p == null) return null;
    // уже вступили сами (по QR или ссылке) — приглашение просто убрать
    if (await repo.hasTrip(tripId)) {
      await repo.dropPendingInvite(tripId);
      return tripId;
    }
    await _ensureKeys();
    final you = inv['you'] as String?;
    await joinInvite(repo, p, myName: myName, meId: p.members.any((m) => m.id == you) ? you : null, myDevice: repo.deviceId, myPub: _pub);
    await ensureIdent();
    return tripId;
  }

  /// Отклонить: пригласившим уходит «отказался(ась)» через общую беседу (без ключа новой беседы — только её хеш).
  Future<void> declineInvite(String tripId) async {
    final inv = (await repo.pendingInvites())[tripId];
    await repo.dropPendingInvite(tripId);
    if (inv == null) return;
    if (await repo.hasTrip(tripId)) return; // уже вступили другим путём — отказ не отправляем
    final via = inv['via'] as String?;
    if (via == null || !await repo.hasTrip(via)) return;
    await repo.emitEvent(via, 'invite.no', {'t': _hash(tripId), 'member': inv['you'], 'name': myName});
  }

  String _hash(String tripId) => hash.sha256.convert(utf8.encode('roamly-trip:$tripId')).toString().substring(0, 24);

  /// Кто-то отказался от приглашения в беседу, которая есть у нас, — убрать его из участников.
  Future<void> _onDeclined(SyncEvent e) async {
    final h = e.data['t'] as String?;
    if (h == null) return;
    for (final id in await repo.tripIds()) {
      if (_hash(id) != h) continue;
      final b = await repo.bundle(id);
      final m = b.member(e.data['member'] as String?);
      if (m == null || m.isMe) return;
      // убирает один телефон — тот, кто приглашал (добавил участника), иначе гид; остальные увидят его запись
      final adder = await repo.memberAddedBy(id, m.id);
      if (adder != repo.deviceId && !(adder == null && await repo.isPrivileged(id))) return;
      await repo.removeMember(id, m.id, '${e.data['name'] ?? m.name} отказался(ась) от приглашения');
      return;
    }
  }

  Future<SecretKey> _boxKey(SimpleKeyPair mine, SimplePublicKey other) async {
    final shared = await _x.sharedSecretKey(keyPair: mine, remotePublicKey: other);
    final bytes = await shared.extractBytes();
    return SecretKey(hash.sha256.convert([...bytes, ...utf8.encode('roamly-dm')]).bytes);
  }

  /// Зашифровать для одного телефона (его открытым ключом): {eph, box}. Читает только он.
  Future<Map<String, String>> sealFor(String pubB64, List<int> plain) async {
    final eph = await _x.newKeyPair();
    final key = await _boxKey(eph, SimplePublicKey(base64Decode(pubB64), type: KeyPairType.x25519));
    final box = await _aes.encrypt(plain, secretKey: key);
    return {'eph': base64Encode((await eph.extractPublicKey()).bytes), 'box': base64Encode(box.concatenation())};
  }

  /// Открыть то, что зашифровали для этого телефона ([sealFor]).
  Future<List<int>> openSealed(String ephB64, String boxB64) async {
    await _ensureKeys();
    final key = await _boxKey(_kp!, SimplePublicKey(base64Decode(ephB64), type: KeyPairType.x25519));
    return _aes.decrypt(SecretBox.fromConcatenation(base64Decode(boxB64), nonceLength: 12, macLength: 16), secretKey: key);
  }

  // ---------------- создание личного чата ----------------

  /// Личный чат с участником общей беседы. Возвращает id беседы.
  Future<String> openWith({required String viaTripId, required String peerMemberId}) async {
    final via = await repo.bundle(viaTripId);
    final peer = via.member(peerMemberId)!;
    final existing = peer.device == null ? null : await repo.directWith(peer.device!);
    if (existing != null) return existing;
    if (peer.pub == null) {
      throw trf('Ключ телефона {0} ещё не пришёл. Он придёт сам, когда {0} откроет Roamly рядом с вами или в интернете.', [peer.name]);
    }
    await _ensureKeys();
    final (dm, peerDmId) = await _createDirect(name: peer.name, currency: via.trip.currency, peerDevice: peer.device, peerPub: peer.pub);
    // Приглашение — только получателю: шифруем его открытым ключом.
    final link = buildInviteLink(dm, organizer: repo.deviceId);
    final eph = await _x.newKeyPair();
    final key = await _boxKey(eph, SimplePublicKey(base64Decode(peer.pub!), type: KeyPairType.x25519));
    final box = await _aes.encrypt(utf8.encode(jsonEncode({'link': link, 'you': peerDmId})), secretKey: key);
    await repo.emitEvent(viaTripId, 'dm', {
      'to': peer.id,
      'eph': base64Encode((await eph.extractPublicKey()).bytes),
      'box': base64Encode(box.concatenation()),
    });
    return dm.trip.id;
  }

  /// Пригласить человека в беседу [target] (группу или поездку): зашифрованное приглашение
  /// уходит через беседу [viaTripId], где он участник [viaMemberId]; [you] — его id в [target].
  Future<void> inviteInto(TripBundle target, {required String viaTripId, required String viaMemberId, required String you}) async {
    final via = await repo.bundle(viaTripId);
    final peer = via.member(viaMemberId);
    if (peer?.pub == null) throw trf('Ключ телефона {0} ещё не пришёл. Он придёт сам, когда {0} откроет Roamly рядом с вами или в интернете.', [peer?.name ?? '']);
    await _ensureKeys();
    final link = buildInviteLink(target, organizer: target.trip.organizer ?? await repo.organizerDevice(target.trip.id));
    final eph = await _x.newKeyPair();
    final key = await _boxKey(eph, SimplePublicKey(base64Decode(peer!.pub!), type: KeyPairType.x25519));
    final box = await _aes.encrypt(utf8.encode(jsonEncode({'link': link, 'you': you})), secretKey: key);
    await repo.emitEvent(viaTripId, 'dm', {
      'to': peer.id,
      'eph': base64Encode((await eph.extractPublicKey()).bytes),
      'box': base64Encode(box.concatenation()),
    });
  }

  /// Личный чат с человеком, которого ещё нет в Roamly: ссылка-приглашение для SMS/мессенджера.
  /// [name] — как подписан приглашённый (в данных по-русски: «Новый контакт»). Беседа уходит в «ждём»,
  /// пока приглашение не примут; отменить — [cancelInviteLink].
  Future<String> inviteLink(String name, String currency) async {
    await _ensureKeys();
    final (dm, _) = await _createDirect(name: name, currency: currency);
    final link = buildInviteLink(dm, organizer: repo.deviceId);
    await repo.addPendingDm(dm.trip.id, link); // пока никто не вступил — чата на главной нет
    return link;
  }

  /// Приглашение так и не отправили (закрыли «Поделиться») — убрать «ждём» и пустую беседу.
  Future<void> cancelInviteLink(String link) async {
    final id = parseInvite(link)?.trip.id;
    if (id == null) return;
    await repo.dropPendingDm(id);
    if (await repo.hasTrip(id)) await repo.deleteTrip(id);
  }

  Future<(TripBundle, String)> _createDirect({required String name, required String currency, String? peerDevice, String? peerPub}) async {
    final id = newId();
    final now = DateTime.now();
    final trip = Trip(
      id: id,
      name: name,
      type: TripType.hike,
      start: now,
      end: now.add(const Duration(days: 3650)),
      currency: currency,
      created: now,
      kind: 1,
      organizer: repo.deviceId,
    );
    final w1 = Wallet(id: newId(), tripId: id, name: myName);
    final w2 = Wallet(id: newId(), tripId: id, name: name);
    final me = Member(id: newId(), tripId: id, name: myName, isChild: false, walletId: w1.id, isMe: true, device: repo.deviceId, pub: _pub);
    final peer = Member(id: newId(), tripId: id, name: name, isChild: false, walletId: w2.id, device: peerDevice, pub: peerPub);
    await repo.createTrip(trip, [w1, w2], [me, peer], systemText: 'Личный чат');
    await repo.emitEvent(id, 'ident', {'member': me.id, 'device': repo.deviceId, 'pub': _pub});
    return (TripBundle(trip, [w1, w2], [me, peer]), peer.id);
  }
}
