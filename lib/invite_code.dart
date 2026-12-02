// Код приглашения: вся поездка (без чата и трат) в одной ссылке roamly://join?d=...
// Так присоединиться можно без интернета — достаточно отсканировать QR.
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'data.dart';

const inviteScheme = 'roamly';

class InvitePayload {
  final Trip trip;
  final List<Wallet> wallets;
  final List<Member> members; // isMe везде false
  final bool asChild;

  /// Телефон организатора (кто создал беседу) — чтобы вступивший без интернета не считал организатором себя.
  final String? organizer;

  /// Участники, у которых уже есть телефон в Roamly: их место занято, выбрать нельзя.
  final Set<String> withPhone;

  /// Лимит телефонов в беседе по тарифу пригласившего (0 — без лимита / старая ссылка).
  final int limit;
  InvitePayload(this.trip, this.wallets, this.members, this.asChild, {this.organizer, this.withPhone = const {}, this.limit = 0});

  /// Сколько телефонов уже в беседе (по данным приглашения).
  int get phones => withPhone.length;

  /// Кто пригласил в личный чат (первый участник — создатель).
  String get inviterName => members.isEmpty ? '' : members.first.name;
}

/// [organizer] — телефон организатора; [limit] — лимит телефонов (0 — без лимита).
String buildInviteLink(TripBundle b, {bool asChild = false, String? organizer, int limit = 0}) {
  final t = b.trip;
  final walletIdx = {for (var i = 0; i < b.wallets.length; i++) b.wallets[i].id: i};
  final data = {
    'v': 1,
    'c': asChild ? 1 : 0,
    't': [t.id, t.name, t.type.index, t.start.millisecondsSinceEpoch, t.end.millisecondsSinceEpoch, t.currency, t.childPercent],
    'w': [for (final w in b.wallets) [w.id, w.name]],
    'm': [for (final m in b.members) [m.id, m.name, m.isChild ? 1 : 0, walletIdx[m.walletId] ?? 0, if (m.device != null || m.isMe) 1]],
    if (t.meetingText != null) 'p': [t.meetingText, t.meetingTime, t.meetingLat, t.meetingLng, t.meetingUntil],
    if (t.kind != 0) 'k': t.kind,
    if (organizer != null && organizer.isNotEmpty) 'o': organizer,
    if (limit > 0) 'l': limit,
  };
  final d = base64Url.encode(utf8.encode(jsonEncode(data))).replaceAll('=', '');
  return '$inviteScheme://join?d=$d';
}

/// Адрес страницы-приглашения: её можно отправить в любом мессенджере (roamly:// там не нажимается).
/// Код — после «#», на сервер он не уходит.
const inviteWebBase = 'https://roamly.rest/j#';

/// Ссылка-приглашение для отправки в мессенджере/SMS.
/// Её же кладём в QR: системная камера без Roamly откроет страницу с установкой, с Roamly — сразу приложение.
String buildInviteWebLink(TripBundle b, {bool asChild = false, String? organizer, int limit = 0}) =>
    webLinkFor(buildInviteLink(b, asChild: asChild, organizer: organizer, limit: limit));

String webLinkFor(String roamlyLink) {
  final d = Uri.parse(roamlyLink).queryParameters['d'] ?? '';
  return '$inviteWebBase$d';
}

/// Принимает ссылку roamly://join?d=... (или просто строку из QR). null — не наш код.
InvitePayload? parseInvite(String raw) {
  try {
    // ссылка может прийти внутри текста приглашения — берём саму ссылку
    final m = RegExp(r'(roamly://join\?d=[A-Za-z0-9_\-]+|https?://\S+/j#[A-Za-z0-9_\-]+)').firstMatch(raw);
    final link = m?.group(0) ?? raw.trim();
    final uri = Uri.tryParse(link);
    if (uri == null) return null;
    String? d;
    if (uri.scheme == inviteScheme && uri.host == 'join') {
      d = uri.queryParameters['d'];
    } else if ((uri.scheme == 'https' || uri.scheme == 'http') && uri.path == '/j') {
      d = uri.fragment;
    } else {
      return null;
    }
    if (d == null || d.isEmpty) return null;
    while (d!.length % 4 != 0) {
      d += '=';
    }
    final j = jsonDecode(utf8.decode(base64Url.decode(d))) as Map<String, dynamic>;
    if (j['v'] != 1) return null;
    final t = j['t'] as List;
    final org = j['o'] as String?;
    final trip = Trip(
      id: t[0] as String,
      name: t[1] as String,
      type: TripType.values[(t[2] as int).clamp(0, TripType.values.length - 1)],
      start: DateTime.fromMillisecondsSinceEpoch(t[3] as int),
      end: DateTime.fromMillisecondsSinceEpoch(t[4] as int),
      currency: t[5] as String,
      childPercent: t[6] as int,
      created: DateTime.now(),
      kind: (j['k'] as int?) ?? 0,
      organizer: org,
    );
    final p = j['p'] as List?;
    if (p != null) {
      trip.meetingText = p[0] as String?;
      trip.meetingTime = p[1] as String?;
      trip.meetingLat = (p[2] as num?)?.toDouble();
      trip.meetingLng = (p[3] as num?)?.toDouble();
      trip.meetingUntil = p.length > 4 ? ((p[4] as num?)?.toInt() ?? 0) : 0;
    }
    final wallets = [
      for (final w in j['w'] as List) Wallet(id: (w as List)[0] as String, tripId: trip.id, name: w[1] as String),
    ];
    final withPhone = <String>{};
    final members = [
      for (final m in j['m'] as List)
        Member(
          id: (m as List)[0] as String,
          tripId: trip.id,
          name: m[1] as String,
          isChild: m[2] == 1,
          walletId: wallets[(m[3] as int).clamp(0, wallets.length - 1)].id,
        ),
    ];
    for (final m in j['m'] as List) {
      if ((m as List).length > 4 && m[4] == 1) withPhone.add(m[0] as String);
    }
    return InvitePayload(trip, wallets, members, j['c'] == 1,
        organizer: org, withPhone: withPhone, limit: (j['l'] as num?)?.toInt() ?? 0);
  } catch (_) {
    return null;
  }
}


/// Приглашение, найденное до ввода имени (вставили на первом экране) — main.dart откроет его после онбординга.
final pendingInvite = ValueNotifier<InvitePayload?>(null);

/// Приглашение, пришедшее ссылкой до ввода имени: первый экран показывает карточку «Вас приглашают…».
final waitingInvite = ValueNotifier<InvitePayload?>(null);

/// Приглашение из буфера обмена (скопировали ссылку из мессенджера). null — нет.
Future<InvitePayload?> inviteFromClipboard() async {
  try {
    final t = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    return t == null ? null : parseInvite(t);
  } catch (_) {
    return null;
  }
}

/// Что за приглашение — для подписи.
String inviteKindRu(InvitePayload p) => p.trip.kind == 2 ? 'группу' : (p.trip.kind == 1 ? 'чат' : 'поездку');

/// Вступить по приглашению: копия беседы на этом телефоне.
/// [meId] — кем вы были в списке (null — новый участник со своим кошельком).
/// Старые служебные отметки от прежней копии (удалили и вступили снова) сбрасываются,
/// чтобы история пришла с сервера заново. Ожидающее приглашение в эту беседу убирается.
Future<void> joinInvite(Repo repo, InvitePayload p,
    {required String myName, String? meId, String? myDevice, String? myPub, bool announce = true}) async {
  final members = [
    for (final m in p.members) Member(id: m.id, tripId: m.tripId, name: m.name, isChild: m.isChild, walletId: m.walletId),
  ];
  final wallets = [...p.wallets];
  Wallet? newWallet;
  Member? newMember;
  if (meId != null) {
    final me = members.firstWhere((m) => m.id == meId);
    me.isMe = true;
    if (myDevice != null) me.device = myDevice;
    if (myPub != null) me.pub = myPub;
    if (myName.isNotEmpty) me.name = myName;
  } else {
    newWallet = Wallet(id: newId(), tripId: p.trip.id, name: 'Кошелёк: $myName'); // уходит другим — по-русски
    newMember = Member(id: newId(), tripId: p.trip.id, name: myName, isChild: p.asChild, walletId: newWallet.id, isMe: true);
    wallets.add(newWallet);
    members.add(newMember);
  }
  final id = p.trip.id;
  final h = sha256.convert(utf8.encode('roamly-trip:$id')).toString().substring(0, 24);
  for (final k in ['srv_cur:$h', 'roster_ok:$id', 'ident2:$id']) {
    if (await repo.getSetting(k) != null) await repo.setSetting(k, '');
  }
  await repo.joinTrip(p.trip, wallets, members, myName, newWallet: newWallet, newMember: newMember, announce: false);
  await repo.dropPendingInvite(id);
  if (announce) {
    final where = p.trip.isGroup ? 'к группе' : 'к поездке';
    await repo.emitEvent(id, 'msg', Message(
      id: newId(),
      tripId: id,
      authorId: members.where((m) => m.isMe).firstOrNull?.id,
      kind: MsgKind.system,
      text: '$myName присоединился(ась) $where',
      created: DateTime.now(),
    ).toMap());
  }
}

/// Можно ли вступить ещё одним телефоном: null — можно, иначе текст для человека.
/// Место участника, у которого уже есть телефон, занять нельзя; новый телефон сверх лимита — тоже.
String? inviteJoinBlock(InvitePayload p, String? meId) {
  if (meId != null && p.withPhone.contains(meId)) return 'taken';
  // Предел тарифа закрывает только «Меня нет в списке» (новый телефон). Тот, кого организатор уже вписал
  // (взрослый без телефона, ребёнок с телефоном), вступает всегда — иначе список «по имени» нельзя было бы позвать.
  if (meId == null && p.limit > 0 && !p.trip.isDirect && p.phones + 1 > p.limit) return 'limit';
  return null;
}
