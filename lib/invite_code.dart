// Код приглашения: вся поездка (без чата и трат) в одной ссылке roamly://join?d=...
// Так присоединиться можно без интернета — достаточно отсканировать QR.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'data.dart';

const inviteScheme = 'roamly';

class InvitePayload {
  final Trip trip;
  final List<Wallet> wallets;
  final List<Member> members; // isMe везде false
  final bool asChild;
  InvitePayload(this.trip, this.wallets, this.members, this.asChild);
}

String buildInviteLink(TripBundle b, {bool asChild = false}) {
  final t = b.trip;
  final walletIdx = {for (var i = 0; i < b.wallets.length; i++) b.wallets[i].id: i};
  final data = {
    'v': 1,
    'c': asChild ? 1 : 0,
    't': [t.id, t.name, t.type.index, t.start.millisecondsSinceEpoch, t.end.millisecondsSinceEpoch, t.currency, t.childPercent],
    'w': [for (final w in b.wallets) [w.id, w.name]],
    'm': [for (final m in b.members) [m.id, m.name, m.isChild ? 1 : 0, walletIdx[m.walletId] ?? 0]],
    if (t.meetingText != null) 'p': [t.meetingText, t.meetingTime, t.meetingLat, t.meetingLng, t.meetingUntil],
    if (t.kind != 0) 'k': t.kind,
  };
  final d = base64Url.encode(utf8.encode(jsonEncode(data))).replaceAll('=', '');
  return '$inviteScheme://join?d=$d';
}

/// Адрес страницы-приглашения: её можно отправить в любом мессенджере (roamly:// там не нажимается).
/// Код — после «#», на сервер он не уходит.
const inviteWebBase = 'https://88-218-76-167.sslip.io/j#';

/// Ссылка-приглашение для отправки в мессенджере/SMS.
String buildInviteWebLink(TripBundle b, {bool asChild = false}) => webLinkFor(buildInviteLink(b, asChild: asChild));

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
    return InvitePayload(trip, wallets, members, j['c'] == 1);
  } catch (_) {
    return null;
  }
}


/// Приглашение, найденное до ввода имени (вставили на первом экране) — main.dart откроет его после онбординга.
final pendingInvite = ValueNotifier<InvitePayload?>(null);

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
