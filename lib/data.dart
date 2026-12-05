// Локальное хранилище Roamly Rest: всё лежит на телефоне (SQLite).
// Каждое изменение — запись в журнале (таблица events). Телефоны обмениваются записями,
// которых нет у другого (sync/nearby_sync.dart), и применяют их через Repo._apply.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

const _uuid = Uuid();
String newId() => _uuid.v4();

enum TripType { hike, car, yacht, city } // новые — только в конец: индекс хранится в базе и в приглашениях

extension TripTypeX on TripType {
  String get label => switch (this) {
        TripType.hike => 'Пешком',
        TripType.car => 'На машинах',
        TripType.yacht => 'Яхта',
        TripType.city => 'Город',
      };
}

class Trip {
  final String id;
  String name;
  TripType type;
  DateTime start;
  DateTime end;
  String currency;
  int childPercent;
  bool archived;
  String? meetingText;
  String? meetingTime;
  double? meetingLat;
  double? meetingLng;

  /// До какого времени живёт точка сбора (мс; 0 — без срока, для старых записей).
  int meetingUntil;

  /// Когда точку сбора поставили (мс) — для старых точек без срока.
  final int meetingTs;

  /// Организатор завершил поездку у всех (мс; 0 — нет) и кто.
  final int finishedAt;
  final String? finishedBy;

  /// Аватарка чата (JPEG base64): общая от создателя или своя «только для меня» (kv `my_trip_avatar:<id>`).
  String? avatar;
  final DateTime created;

  /// 0 — поездка, 1 — личный чат на двоих, 2 — постоянная группа, 3 — «Мои заметки».
  final int kind;

  /// Телефон организатора (кто создал беседу). null — неизвестен (старая беседа: считается по журналу),
  /// '' — вступили, а организатора не сказали (себя организатором не считаем).
  String? organizer;
  bool get isDirect => kind == 1;
  bool get isGroup => kind == 2;
  bool get isNotes => kind == 3;

  /// Поездка (даты, маршрут, карта, траты), а не просто беседа.
  bool get isTrip => kind == 0;

  Trip({
    required this.id,
    required this.name,
    required this.type,
    required this.start,
    required this.end,
    this.currency = 'EUR',
    this.childPercent = 50,
    this.archived = false,
    this.meetingText,
    this.meetingTime,
    this.meetingLat,
    this.meetingLng,
    this.meetingUntil = 0,
    this.meetingTs = 0,
    this.finishedAt = 0,
    this.finishedBy,
    this.avatar,
    required this.created,
    this.kind = 0,
    this.organizer,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'name': name,
        'type': type.index,
        'start_ms': start.millisecondsSinceEpoch,
        'end_ms': end.millisecondsSinceEpoch,
        'currency': currency,
        'child_percent': childPercent,
        'archived': archived ? 1 : 0,
        'meeting_text': meetingText,
        'meeting_time': meetingTime,
        'meeting_lat': meetingLat,
        'meeting_lng': meetingLng,
        'meeting_until': meetingUntil,
        'created': created.millisecondsSinceEpoch,
        'kind': kind,
        'organizer': organizer,
      };

  static Trip fromMap(Map<String, Object?> m) => Trip(
        id: m['id'] as String,
        name: m['name'] as String,
        type: TripType.values[m['type'] as int],
        start: DateTime.fromMillisecondsSinceEpoch(m['start_ms'] as int),
        end: DateTime.fromMillisecondsSinceEpoch(m['end_ms'] as int),
        currency: m['currency'] as String,
        childPercent: m['child_percent'] as int,
        archived: (m['archived'] as int) == 1,
        meetingText: m['meeting_text'] as String?,
        meetingTime: m['meeting_time'] as String?,
        meetingLat: (m['meeting_lat'] as num?)?.toDouble(),
        meetingLng: (m['meeting_lng'] as num?)?.toDouble(),
        meetingUntil: (m['meeting_until'] as num?)?.toInt() ?? 0,
        meetingTs: (m['meeting_ts'] as num?)?.toInt() ?? 0,
        finishedAt: (m['finished_at'] as num?)?.toInt() ?? 0,
        finishedBy: m['finished_by'] as String?,
        avatar: m['avatar'] as String?,
        created: DateTime.fromMillisecondsSinceEpoch(m['created'] as int),
        kind: (m['kind'] as int?) ?? 0,
        organizer: m['organizer'] as String?,
      );

  /// active / upcoming / past
  String get phase {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    if (archived) return 'archive';
    if (!isTrip) return 'active';
    if (end.isBefore(today)) return 'past';
    if (start.isAfter(today)) return 'upcoming';
    return 'active';
  }
}

class Wallet {
  final String id;
  final String tripId;
  String name;
  Wallet({required this.id, required this.tripId, required this.name});
  Map<String, Object?> toMap() => {'id': id, 'trip_id': tripId, 'name': name};
  static Wallet fromMap(Map<String, Object?> m) =>
      Wallet(id: m['id'] as String, tripId: m['trip_id'] as String, name: m['name'] as String);
}

class Member {
  final String id;
  final String tripId;
  String name;
  bool isChild;
  String walletId;
  bool isMe;

  /// Телефон участника (его ключ) и открытый ключ X25519 для личных сообщений — когда известны.
  String? device;
  String? pub;

  /// Время последней смены имени (побеждает самое позднее).
  int nameTs;
  Member({
    required this.id,
    required this.tripId,
    required this.name,
    required this.isChild,
    required this.walletId,
    this.isMe = false,
    this.device,
    this.pub,
    this.nameTs = 0,
  });
  Map<String, Object?> toMap() => {
        'id': id,
        'trip_id': tripId,
        'name': name,
        'is_child': isChild ? 1 : 0,
        'wallet_id': walletId,
        'is_me': isMe ? 1 : 0,
        'device': device,
        'pub': pub,
      };
  static Member fromMap(Map<String, Object?> m) => Member(
        id: m['id'] as String,
        tripId: m['trip_id'] as String,
        name: m['name'] as String,
        isChild: (m['is_child'] as int) == 1,
        walletId: m['wallet_id'] as String,
        isMe: (m['is_me'] as int) == 1,
        device: m['device'] as String?,
        pub: m['pub'] as String?,
        nameTs: (m['name_ts'] as int?) ?? 0,
      );
}

/// Завершена ли поездка и сроки (ТЗ 6.12): день на фото → фотокнига → 7 дней → вложения удаляются с сервера.
/// Канал вложений «только альбом» (автодобавление фото): строки в чате нет.
const mediaAlbumOnly = 2;

/// Вещь в списке поездки (ТЗ 6.6).
class PackItem {
  final String id, tripId, text;
  final bool each; // каждому своё (у всех своя галочка) или одна на группу (кто-то берёт)
  final String? authorId;
  final Map<String, bool> checks; // участник → взял / положил
  PackItem(this.id, this.tripId, this.text, this.each, this.authorId, this.checks);
  bool doneBy(String? member) => member != null && checks[member] == true;
  List<String> get takers => [for (final e in checks.entries) if (e.value) e.key];
}

enum BookingKind { flight, train, bus, ferry, hotel, car, event, other }

const bookingKindNames = {
  BookingKind.flight: 'Самолёт',
  BookingKind.train: 'Поезд',
  BookingKind.bus: 'Автобус',
  BookingKind.ferry: 'Паром',
  BookingKind.hotel: 'Жильё',
  BookingKind.car: 'Машина',
  BookingKind.event: 'Билет / экскурсия',
  BookingKind.other: 'Другое',
};

/// Бронь или билет: данные (распознаются на телефоне) и файл-вложение в «Важном».
class Booking {
  final String id;
  final String tripId;
  final BookingKind kind;
  final String title;
  final DateTime? start, end;
  final String place, code, note;
  final String? mediaId, authorId;
  Booking({
    required this.id,
    this.tripId = '',
    required this.kind,
    required this.title,
    this.start,
    this.end,
    this.place = '',
    this.code = '',
    this.note = '',
    this.mediaId,
    this.authorId,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind.index,
        'title': title,
        if (start != null) 'start': start!.millisecondsSinceEpoch,
        if (end != null) 'end': end!.millisecondsSinceEpoch,
        'place': place,
        'code': code,
        'note': note,
        'media': mediaId,
        'author': authorId,
      };

  static Booking fromJson(Map d) {
    final k = (d['kind'] as num?)?.toInt() ?? BookingKind.other.index;
    DateTime? t(Object? v) => v is num && v > 0 ? DateTime.fromMillisecondsSinceEpoch(v.toInt()) : null;
    return Booking(
      id: d['id'] as String,
      kind: k < BookingKind.values.length ? BookingKind.values[k] : BookingKind.other,
      title: '${d['title'] ?? ''}',
      start: t(d['start']),
      end: t(d['end']),
      place: '${d['place'] ?? ''}',
      code: '${d['code'] ?? ''}',
      note: '${d['note'] ?? ''}',
      mediaId: d['media'] as String?,
      authorId: d['author'] as String?,
    );
  }

  Map<String, Object?> toRow() => {
        'id': id,
        'kind': kind.index,
        'title': title,
        'start_ms': start?.millisecondsSinceEpoch ?? 0,
        'end_ms': end?.millisecondsSinceEpoch ?? 0,
        'place': place,
        'code': code,
        'note': note,
        'media_id': mediaId,
        'author_id': authorId,
      };

  static Booking fromRow(Map<String, Object?> r) => fromJson({
        'id': r['id'],
        'kind': r['kind'],
        'title': r['title'],
        'start': r['start_ms'],
        'end': r['end_ms'],
        'place': r['place'],
        'code': r['code'],
        'note': r['note'],
        'media': r['media_id'],
        'author': r['author_id'],
      }).withTrip(r['trip_id'] as String? ?? '');

  Booking withTrip(String t) => Booking(
      id: id, tripId: t, kind: kind, title: title, start: start, end: end, place: place, code: code, note: note, mediaId: mediaId, authorId: authorId);
}


class FinishState {
  final int at; // мс; 0 — не завершена
  final bool forAll; // у всех (организатор или само), а не только у меня
  final String? by;
  final bool auto;
  const FinishState(this.at, this.forAll, {this.by, this.auto = false});
  bool get finished => at > 0;
  DateTime get photobookAt => DateTime.fromMillisecondsSinceEpoch(at).add(const Duration(days: 1));
  DateTime get deleteAt => DateTime.fromMillisecondsSinceEpoch(at).add(const Duration(days: 8));
}

/// Строка главной (см. Repo.homeRows).
class HomeRow {
  final Trip trip;
  final Message? last;
  final int members;
  final String? peer; // личный чат — имя собеседника
  final String? peerDevice;
  final int unread;
  HomeRow(this.trip, this.last, this.members, this.peer, this.peerDevice, this.unread);
}

/// Метка на карте с комментарием («сбор здесь», «иду сюда»). Видна всем участникам.
class MapPin {
  final String id;
  final String tripId;
  final String? authorId;
  final double lat;
  final double lng;
  final String text;
  final DateTime created;
  final int until; // мс, когда исчезнет (0 — без срока)
  MapPin(this.id, this.tripId, this.authorId, this.lat, this.lng, this.text, this.created, [this.until = 0]);
  static MapPin fromMap(Map<String, Object?> m) => MapPin(
        m['id'] as String,
        m['trip_id'] as String,
        m['author_id'] as String?,
        (m['lat'] as num).toDouble(),
        (m['lng'] as num).toDouble(),
        (m['text'] as String?) ?? '',
        DateTime.fromMillisecondsSinceEpoch((m['created'] as num).toInt()),
        (m['until'] as num?)?.toInt() ?? 0,
      );
}

/// Аватарки по телефонам (в памяти; заполняет Repo). Виджет Avatar берёт картинку отсюда.
class Avatars {
  static final Map<String, Uint8List> _m = {};
  static Uint8List? of(String? device) => device == null ? null : _m[device];
  static void put(String device, String? b64) {
    if (b64 == null || b64.isEmpty) {
      _m.remove(device);
      return;
    }
    try {
      _m[device] = base64Decode(b64);
    } catch (_) {}
  }
}

enum MsgKind { text, expense, meeting, system }

class Message {
  final String id;
  final String tripId;
  final String? authorId;
  final MsgKind kind;
  final String text;
  final String? refId;
  final DateTime created;

  /// 0 — «Чат» (общий), 1 — «Важное».
  final int channel;

  /// Ответ на сообщение (id) и время последней правки (0 — не правили).
  final String? replyTo;
  final int edited;

  /// Телефон, с которого записано (для прав на правку и удаление). null — старая запись.
  final String? device;
  Message({
    required this.id,
    required this.tripId,
    this.authorId,
    required this.kind,
    required this.text,
    this.refId,
    required this.created,
    this.channel = 0,
    this.replyTo,
    this.edited = 0,
    this.device,
  });
  Map<String, Object?> toMap() => {
        'id': id,
        'trip_id': tripId,
        'author_id': authorId,
        'kind': kind.index,
        'text': text,
        'ref_id': refId,
        'created': created.millisecondsSinceEpoch,
        'channel': channel,
        if (replyTo != null) 'reply_to': replyTo,
      };
  static Message fromMap(Map<String, Object?> m) => Message(
        id: m['id'] as String,
        tripId: m['trip_id'] as String,
        authorId: m['author_id'] as String?,
        kind: MsgKind.values[m['kind'] as int],
        text: m['text'] as String,
        refId: m['ref_id'] as String?,
        created: DateTime.fromMillisecondsSinceEpoch(m['created'] as int),
        channel: (m['channel'] as int?) ?? 0,
        replyTo: m['reply_to'] as String?,
        edited: (m['edited'] as int?) ?? 0,
        device: m['device'] as String?,
      );
}

/// Опрос в чате.
class Poll {
  final String id;
  final String tripId;
  final String? authorId;
  final String question;
  final List<String> options;
  final bool multi;
  final DateTime created;
  Poll(this.id, this.tripId, this.authorId, this.question, this.options, this.multi, this.created);
}

/// Отметка «получено / прочитано» от одного телефона в беседе.
class Receipt {
  final String device;
  final String? memberId;
  final int delivered;
  final int read;
  Receipt(this.device, this.memberId, this.delivered, this.read);
}

/// Человек, которому можно написать лично (известен по общим беседам).
class Contact {
  final String? device; // null — телефон этого человека ещё не известен
  final String name;
  final String? pub;
  final String? viaTripId; // беседа, через которую можно отправить приглашение в личный чат
  final String? viaMemberId;
  final String? directTripId; // уже есть личный чат
  final String? viaDirectMemberId; // этот человек в личном чате (для приглашений в группы и поездки)
  Contact(this.device, this.name, this.pub, this.viaTripId, this.viaMemberId, this.directTripId, {this.viaDirectMemberId});

  /// Беседа и участник в ней, через которые можно прислать зашифрованное приглашение.
  String? get inviteTrip => directTripId ?? viaTripId;
  String? get inviteMember => directTripId != null ? viaDirectMemberId : viaMemberId;
}

enum SplitMode { rules, equal, manual }

class Expense {
  final String id;
  final String tripId;
  String title;
  String category;
  int amountCents; // в валюте оплаты
  String currency;
  double rate; // 1 единица валюты оплаты = rate валюты поездки
  int tripCents; // в валюте поездки
  String payerId;
  SplitMode mode;
  final DateTime created;
  Map<String, int> parts; // walletId -> доля в центах валюты поездки

  /// Кто записал трату (участник) и с какого телефона — не путать с плательщиком [payerId].
  final String? authorId;
  final String? device;

  Expense({
    required this.id,
    required this.tripId,
    required this.title,
    required this.category,
    required this.amountCents,
    required this.currency,
    required this.rate,
    required this.tripCents,
    required this.payerId,
    required this.mode,
    required this.created,
    required this.parts,
    this.authorId,
    this.device,
  });

  Map<String, Object?> toMap() => {
        'id': id,
        'trip_id': tripId,
        'title': title,
        'category': category,
        'amount_cents': amountCents,
        'currency': currency,
        'rate': rate,
        'trip_cents': tripCents,
        'payer_id': payerId,
        'mode': mode.index,
        'created': created.millisecondsSinceEpoch,
      };

  static Expense fromMap(Map<String, Object?> m, Map<String, int> parts) => Expense(
        id: m['id'] as String,
        tripId: m['trip_id'] as String,
        title: m['title'] as String,
        category: m['category'] as String,
        amountCents: m['amount_cents'] as int,
        currency: m['currency'] as String,
        rate: (m['rate'] as num).toDouble(),
        tripCents: m['trip_cents'] as int,
        payerId: m['payer_id'] as String,
        mode: SplitMode.values[m['mode'] as int],
        created: DateTime.fromMillisecondsSinceEpoch(m['created'] as int),
        parts: parts,
        authorId: m['author_id'] as String?,
        device: m['device'] as String?,
      );
}

class Transfer {
  final String id;
  final String tripId;
  final String fromWallet;
  final String toWallet;
  final int cents;
  final DateTime created;
  Transfer({
    required this.id,
    required this.tripId,
    required this.fromWallet,
    required this.toWallet,
    required this.cents,
    required this.created,
  });
  Map<String, Object?> toMap() => {
        'id': id,
        'trip_id': tripId,
        'from_wallet': fromWallet,
        'to_wallet': toWallet,
        'cents': cents,
        'created': created.millisecondsSinceEpoch,
      };
  static Transfer fromMap(Map<String, Object?> m) => Transfer(
        id: m['id'] as String,
        tripId: m['trip_id'] as String,
        fromWallet: m['from_wallet'] as String,
        toWallet: m['to_wallet'] as String,
        cents: m['cents'] as int,
        created: DateTime.fromMillisecondsSinceEpoch(m['created'] as int),
      );
}

class PlanItem {
  final String id;
  final String tripId;
  final DateTime day;
  final String time;
  final String title;
  bool done;
  final double? lat; // место на карте (точка плана; по ним — коридор офлайн-карты)
  final double? lng;
  /// Точное время (мс от эпохи) — показывается в часовом поясе телефона, где бы он ни был. 0 — старый пункт.
  final int at;
  final String note; // описание, памятка
  final String link; // ссылка (сайт экскурсии, бронь, карта)
  final List<String> files; // вложения (id в media): описание похода, билеты
  PlanItem({
    required this.id,
    required this.tripId,
    required this.day,
    required this.time,
    required this.title,
    this.done = false,
    this.lat,
    this.lng,
    this.at = 0,
    this.note = '',
    this.link = '',
    this.files = const [],
  });

  /// Когда — по часам этого телефона (часовой пояс там, где вы сейчас).
  DateTime get when {
    if (at > 0) return DateTime.fromMillisecondsSinceEpoch(at);
    final p = time.split(':');
    return DateTime(day.year, day.month, day.day, int.tryParse(p.first) ?? 0, p.length > 1 ? int.tryParse(p[1]) ?? 0 : 0);
  }

  DateTime get localDay => DateTime(when.year, when.month, when.day);
  String get hm => '${when.hour.toString().padLeft(2, '0')}:${when.minute.toString().padLeft(2, '0')}';

  Map<String, Object?> toMap() => {
        'id': id,
        'trip_id': tripId,
        'day': day.millisecondsSinceEpoch,
        'time': time,
        'title': title,
        'done': done ? 1 : 0,
        if (lat != null) 'lat': lat,
        if (lng != null) 'lng': lng,
        if (at > 0) 'at': at,
        if (note.isNotEmpty) 'note': note,
        if (link.isNotEmpty) 'link': link,
        if (files.isNotEmpty) 'files': jsonEncode(files),
      };
  static PlanItem fromMap(Map<String, Object?> m) {
    final f = m['files'];
    final files = f is String && f.isNotEmpty ? [for (final x in jsonDecode(f) as List) '$x'] : (f is List ? [for (final x in f) '$x'] : <String>[]);
    return PlanItem(
      id: m['id'] as String,
      tripId: m['trip_id'] as String,
      day: DateTime.fromMillisecondsSinceEpoch(m['day'] as int),
      time: m['time'] as String,
      title: m['title'] as String,
      done: (m['done'] as int? ?? 0) == 1,
      lat: (m['lat'] as num?)?.toDouble(),
      lng: (m['lng'] as num?)?.toDouble(),
      at: (m['at'] as num?)?.toInt() ?? 0,
      note: m['note'] as String? ?? '',
      link: m['link'] as String? ?? '',
      files: files,
    );
  }

  PlanItem copyWith({DateTime? day, String? time, String? title, double? lat, double? lng, bool clearPlace = false, int? at, String? note, String? link, List<String>? files}) => PlanItem(
        id: id,
        tripId: tripId,
        day: day ?? this.day,
        time: time ?? this.time,
        title: title ?? this.title,
        done: done,
        lat: clearPlace ? null : (lat ?? this.lat),
        lng: clearPlace ? null : (lng ?? this.lng),
        at: at ?? this.at,
        note: note ?? this.note,
        link: link ?? this.link,
        files: files ?? this.files,
      );
}

/// Точное время пункта плана из дня и «ЧЧ:ММ» по часам этого телефона.
int planAt(DateTime day, String hm) {
  final p = hm.split(':');
  return DateTime(day.year, day.month, day.day, int.tryParse(p.first) ?? 0, p.length > 1 ? int.tryParse(p[1]) ?? 0 : 0).millisecondsSinceEpoch;
}

/// Всё о поездке разом — удобно для экранов.
class TripBundle {
  final Trip trip;
  final List<Wallet> wallets;
  final List<Member> members;
  TripBundle(this.trip, this.wallets, this.members);

  Member? get me => members.where((m) => m.isMe).firstOrNull;
  Member? member(String? id) => members.where((m) => m.id == id).firstOrNull;
  Wallet? wallet(String? id) => wallets.where((w) => w.id == id).firstOrNull;
  List<Member> membersOf(String walletId) => members.where((m) => m.walletId == walletId).toList();
  int get adults => members.where((m) => !m.isChild).length;
  int get children => members.where((m) => m.isChild).length;
}

// ---------- вложения (0.6) ----------

enum MediaKind { photo, video, note, voice, file }

/// Часть вложения: p — просмотр фото, o — оригинал фото, v — видео/кружок, a — голосовое, f — файл.
class MediaPart {
  final int size;
  final String hash; // sha256 содержимого
  const MediaPart(this.size, this.hash);
  Map<String, Object?> toJson() => {'s': size, 'h': hash};
  static MediaPart fromJson(Map m) => MediaPart((m['s'] as num).toInt(), m['h'] as String);
}

/// Вложение: фото, видео, кружок, голосовое или файл. Миниатюра едет в журнале,
/// сами части — отдельно (рядом по Wi‑Fi или через сервер), см. media/media_service.dart.
class Media {
  final String id;
  final String tripId;
  final String? authorId;
  final MediaKind kind;
  final DateTime created;
  final String? name;
  final String? mime;
  final int w;
  final int h;
  final int durMs;
  final String? thumb; // base64 JPEG, ~5–10 КБ
  final Map<String, MediaPart> parts;
  final int channel;
  final String? caption;
  final double? lat, lng; // где снято фото (EXIF)

  Media({
    required this.id,
    required this.tripId,
    this.authorId,
    required this.kind,
    required this.created,
    this.name,
    this.mime,
    this.w = 0,
    this.h = 0,
    this.durMs = 0,
    this.thumb,
    required this.parts,
    this.channel = 0,
    this.caption,
    this.lat,
    this.lng,
  });

  /// Главная часть — то, что показываем/играем.
  String get main => switch (kind) {
        MediaKind.photo => 'p',
        MediaKind.video || MediaKind.note => 'v',
        MediaKind.voice => 'a',
        MediaKind.file => 'f',
      };

  int get mainSize => parts[main]?.size ?? 0;

  String get label => switch (kind) {
        MediaKind.photo => '📷 Фото',
        MediaKind.video => '🎬 Видео',
        MediaKind.note => '⏺ Видеосообщение',
        MediaKind.voice => '🎤 Голосовое',
        MediaKind.file => '📎 ${name ?? 'Файл'}',
      };

  Map<String, Object?> toMap() => {
        'id': id,
        'trip_id': tripId,
        'author_id': authorId,
        'kind': kind.index,
        'created': created.millisecondsSinceEpoch,
        'name': name,
        'mime': mime,
        'w': w,
        'h': h,
        'dur': durMs,
        'thumb': thumb,
        'parts': jsonEncode({for (final e in parts.entries) e.key: e.value.toJson()}),
        'channel': channel,
        'caption': caption,
        if (lat != null) 'lat': lat,
        if (lng != null) 'lng': lng,
      };

  static Media fromMap(Map<String, Object?> m) {
    final raw = m['parts'];
    final pm = raw is String ? (jsonDecode(raw) as Map) : (raw as Map? ?? {});
    final k = (m['kind'] as num).toInt();
    return Media(
      id: m['id'] as String,
      tripId: m['trip_id'] as String,
      authorId: m['author_id'] as String?,
      kind: k < MediaKind.values.length ? MediaKind.values[k] : MediaKind.file,
      created: DateTime.fromMillisecondsSinceEpoch((m['created'] as num).toInt()),
      name: m['name'] as String?,
      mime: m['mime'] as String?,
      w: (m['w'] as num?)?.toInt() ?? 0,
      h: (m['h'] as num?)?.toInt() ?? 0,
      durMs: (m['dur'] as num?)?.toInt() ?? 0,
      thumb: m['thumb'] as String?,
      parts: {for (final e in pm.entries) e.key as String: MediaPart.fromJson(e.value as Map)},
      channel: (m['channel'] as num?)?.toInt() ?? 0,
      caption: m['caption'] as String?,
      lat: (m['lat'] as num?)?.toDouble(),
      lng: (m['lng'] as num?)?.toDouble(),
    );
  }
}

/// Запись журнала изменений. Неизменяема; правка — новая запись.
///
/// С 1.2 каждая запись подписана ключом телефона-автора (Ed25519): подпись и открытый ключ лежат
/// внутри данных (поля `_g` и `_k`) — так их сохраняют и пересылают дальше даже телефоны старых версий,
/// которые о подписи ничего не знают. Подписывается всё, кроме самих `_g`/`_k`.
class SyncEvent {
  final String id;
  final String tripId;
  final String device; // кто создал
  final int seq; // порядковый номер у этого устройства
  final int ts; // время создания, мс
  final String type;
  final Map<String, dynamic> data;
  SyncEvent(this.id, this.tripId, this.device, this.seq, this.ts, this.type, this.data);

  /// Подпись (base64) и открытый ключ телефона-автора (base64). null — запись телефона старой версии.
  String? get sig => data['_g'] as String?;
  String? get pk => data['_k'] as String?;

  Map<String, Object?> toRow() => {
        'id': id,
        'trip_id': tripId,
        'device': device,
        'seq': seq,
        'ts': ts,
        'type': type,
        'data': jsonEncode(data),
      };

  static SyncEvent fromRow(Map<String, Object?> r) => SyncEvent(
        r['id'] as String,
        r['trip_id'] as String,
        r['device'] as String,
        r['seq'] as int,
        r['ts'] as int,
        r['type'] as String,
        (jsonDecode(r['data'] as String) as Map).cast<String, dynamic>(),
      );

  /// Что подписывается: всё содержимое записи, кроме самой подписи.
  List<int> signedBytes() {
    final d = Map<String, dynamic>.of(data)
      ..remove('_g')
      ..remove('_k');
    return utf8.encode('roamly-ev1\n$id\n$tripId\n$device\n$seq\n$ts\n$type\n${jsonEncode(d)}');
  }

  // Компактный вид для передачи между телефонами.
  Map<String, Object?> toWire() => {'i': id, 't': tripId, 'd': device, 's': seq, 'ts': ts, 'y': type, 'x': data};
  static SyncEvent fromWire(Map<String, dynamic> m) => SyncEvent(
        m['i'] as String,
        m['t'] as String,
        m['d'] as String,
        (m['s'] as num).toInt(),
        (m['ts'] as num).toInt(),
        m['y'] as String,
        (m['x'] as Map).cast<String, dynamic>(),
      );
}

/// Id телефона, выведенный из его ключа подписи (телефоны с 1.2): чужой id со своим ключом не подделать.
/// Вид как у UUID, но третья группа начинается с «e» (у UUID v4 старых телефонов там «4») — так их отличают.
/// Тот же расчёт — на сервере (server/index.mjs: devFromPk).
String deviceIdFromKey(String pkB64) {
  final h = hash.sha256.convert(utf8.encode('roamly-dev:$pkB64')).toString();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-e${h.substring(13, 16)}-${h.substring(16, 20)}-${h.substring(20, 32)}';
}

/// Id телефона выведен из ключа (телефон 1.2+): такой телефон всегда подписывает свои записи.
bool isKeyDerivedId(String device) => device.length == 36 && device[14] == 'e' && device[8] == '-';

/// Запись не применилась (ошибка) — пачка повторяется по одной записи.
class _ApplyFailed implements Exception {
  _ApplyFailed(this.err);
  final Object err;
}

/// Проверка подписей пачки (в фоновом потоке): [id, байты, подпись, ключ] → id → верна ли.
Future<Map<String, bool>> _verifyBatch(List<List<Object>> jobs) async {
  final ed = Ed25519();
  final out = <String, bool>{};
  for (final j in jobs) {
    try {
      out[j[0] as String] = await ed.verify(j[1] as List<int>,
          signature: Signature(j[2] as List<int>, publicKey: SimplePublicKey(j[3] as List<int>, type: KeyPairType.ed25519)));
    } catch (_) {
      out[j[0] as String] = false;
    }
  }
  return out;
}

/// Долгоживущий поток для проверки подписей: пачки не занимают поток интерфейса и не создают изолят каждый раз.
class _Verifier {
  static SendPort? _port;
  static Future<SendPort?>? _starting;

  static Future<SendPort?> _start() async {
    final ready = ReceivePort();
    try {
      await Isolate.spawn(_main, ready.sendPort, errorsAreFatal: false);
      return await ready.first.timeout(const Duration(seconds: 10)) as SendPort;
    } catch (_) {
      return null;
    } finally {
      ready.close();
    }
  }

  static void _main(SendPort boot) {
    final rx = ReceivePort();
    boot.send(rx.sendPort);
    rx.listen((m) async {
      final msg = m as List;
      final reply = msg[1] as SendPort;
      try {
        reply.send(await _verifyBatch((msg[0] as List).cast<List<Object>>()));
      } catch (e) {
        reply.send(null);
      }
    });
  }

  /// null — поток недоступен (проверять на месте).
  static Future<Map<String, bool>?> run(List<List<Object>> jobs) async {
    try {
      _port ??= await (_starting ??= _start());
      _starting = null;
      final port = _port;
      if (port == null) return null;
      final back = ReceivePort();
      port.send([jobs, back.sendPort]);
      var dead = false;
      final r = await back.first.timeout(const Duration(seconds: 60), onTimeout: () {
        dead = true;
        return null;
      });
      back.close();
      // поток не ответил (убит системой) — забыть его: следующая пачка запустит новый, а не будет ждать ещё 60 с
      if (dead && identical(_port, port)) {
        _port = null;
        _starting = null;
      }
      return (r as Map?)?.cast<String, bool>();
    } catch (_) {
      _port = null;
      _starting = null;
      return null;
    }
  }
}

/// Хеш поездки (так её знают сервер и соседи рядом) — тот же, что NearbySync.tripHash.
String tripHashOf(String tripId) => hash.sha256.convert(utf8.encode('roamly-trip:$tripId')).toString().substring(0, 24);

/// Состояние записи журнала (events.st).
abstract final class EvSt {
  static const applied = 0;
  static const pending = 1; // нет прав на момент записи или ещё нет объекта — повторяется, когда придёт недостающее
  static const unknown = 2; // тип записи этой версии неизвестен — повторится после обновления приложения
  static const failed = 3; // ошибка при применении — повторится после обновления приложения
  static const rejected = 4; // подделка (чужой телефон в ident и т.п.) — не применяется никогда
  static const future = 5; // время записи больше чем на сутки впереди часов телефона — применится, когда время подойдёт
  static const overflow = 6; // отложена сверх предела на телефон — пересматривается, когда автор получает права или приходит её объект
}

/// Общий объект поездки (1.1): распределение, анкета, ответ, запись, сбор, памятка, день плана…
class Obj {
  final String id, tripId, kind, device;
  final Map<String, dynamic> data;
  final int ts;
  Obj(this.id, this.tripId, this.kind, this.data, this.ts, this.device);
  static Obj fromRow(Map<String, Object?> r) => Obj(r['id'] as String, r['trip_id'] as String, r['kind'] as String,
      Map<String, dynamic>.from(jsonDecode(r['data'] as String? ?? '{}') as Map), r['ts'] as int, r['device'] as String? ?? '');
}

/// Роли в поездке: гид (один) и помощники. Остальные — участники и дети.
class Roles {
  final String? guide; // id участника
  final Set<String> assistants;
  final String? orgDevice;
  final Map<String, String?> devOf;
  /// Телефоны, которые когда-либо были гидом или помощником (и телефон организатора): слой данных принимает
  /// их записи «штаба» всегда — помощник доверенное лицо гида, отката его правок нет [Решено 05.12.2026].
  final Set<String> everDevices;
  Roles(this.guide, this.assistants, {this.orgDevice, this.devOf = const {}, this.everDevices = const {}});
  bool everDevice(String device) => device == orgDevice || everDevices.contains(device);
  bool isGuide(String? memberId) => memberId != null && memberId == guide;
  bool isAssistant(String? memberId) => memberId != null && assistants.contains(memberId);
  bool privileged(String? memberId) => isGuide(memberId) || isAssistant(memberId);
  bool privilegedDevice(String device) =>
      (guide == null && device == orgDevice) || [guide, ...assistants].any((m) => m != null && devOf[m] == device);
  /// Гид и помощники — кто получает приватные ответы и документы.
  List<String> get staff => [if (guide != null) guide!, ...assistants];
}

class Repo extends ChangeNotifier {
  Repo._(this._db, this.deviceId, this._seq, this._signKp, this.signPub);
  final Database _db;

  /// Id этого телефона (с 1.2 у нового телефона — выведен из ключа подписи, см. [deviceIdFromKey]).
  String deviceId; // меняется один раз, если ключ потерян (см. [_adoptNewIdentity])
  int _seq;

  /// Ключ подписи записей этого телефона (Ed25519) и его открытая часть (base64).
  final SimpleKeyPair _signKp;
  final String signPub;
  static final _ed = Ed25519();

  /// Подписать байты ключом телефона (base64) — записи журнала и запросы к серверу.
  Future<String> sign(List<int> bytes) async => base64Encode((await _ed.sign(bytes, keyPair: _signKp)).bytes);

  /// Перечитать экраны (например, вернулись в приложение).
  void touch() => notifyListeners();

  /// Подписчики на новые записи, созданные на этом телефоне (рассылка соседям, сервер).
  final localEventListeners = <void Function(List<SyncEvent> events)>[];

  /// Подписчики на записи, пришедшие с других телефонов (входящие звонки и т.п.).
  final ingestListeners = <void Function(List<SyncEvent> events)>[];

  /// У участника появился (или сменился) открытый ключ X25519: (беседа, участник).
  /// Нужен, чтобы дослать ему то, что ждало ключа (приватные ответы анкет, документы).
  final memberKeyListeners = <void Function(String tripId, String memberId)>[];
  final List<(String, String)> _keyEvents = [];

  void _fireKeyEvents() {
    if (_keyEvents.isEmpty) return;
    final list = List.of(_keyEvents);
    _keyEvents.clear();
    for (final (t, m) in list) {
      for (final l in List.of(memberKeyListeners)) {
        try {
          l(t, m);
        } catch (e) {
          debugPrint('repo: memberKeyListener: $e');
        }
      }
    }
  }

  /// [path] — другой файл базы (для тестов: несколько «телефонов» в одном процессе).
  static Future<Repo> open({String? path}) async {
    final dir = path == null ? await getDatabasesPath() : '';
    final dbPath = path ?? p.join(dir, 'roamly.db');
    var upgradedFrom = 0;
    final db = await openDatabase(
      dbPath,
      version: 19,
      onUpgrade: (db, from, to) async {
        upgradedFrom = from;
        if (from < 2) {
          await db.execute('ALTER TABLE trips ADD COLUMN meeting_lat REAL');
          await db.execute('ALTER TABLE trips ADD COLUMN meeting_lng REAL');
        }
        if (from < 3) {
          await db.execute('ALTER TABLE trips ADD COLUMN meeting_ts INTEGER DEFAULT 0');
          await db.execute('ALTER TABLE plan_items ADD COLUMN done_ts INTEGER DEFAULT 0');
          await _createSyncTables(db);
          await _backfill(db);
        } else if (from < 4) {
          await db.execute('ALTER TABLE events ADD COLUMN sent INTEGER DEFAULT 0');
        }
        if (from < 5) {
          await db.execute('ALTER TABLE trips ADD COLUMN kind INTEGER DEFAULT 0');
          await db.execute('ALTER TABLE members ADD COLUMN device TEXT');
          await db.execute('ALTER TABLE members ADD COLUMN pub TEXT');
          await db.execute('ALTER TABLE messages ADD COLUMN channel INTEGER DEFAULT 0');
          await db.execute('UPDATE messages SET channel = 1 WHERE kind = ${MsgKind.meeting.index}');
          await _createV5Tables(db);
        }
        if (from < 6) await _createV6Tables(db);
        if (from < 7) {
          await db.execute('ALTER TABLE messages ADD COLUMN reply_to TEXT');
          await db.execute('ALTER TABLE messages ADD COLUMN edited INTEGER DEFAULT 0');
          await _createV7Tables(db);
        }
        if (from < 8) await _createV8Tables(db);
        if (from < 9) {
          await db.execute('ALTER TABLE members ADD COLUMN name_ts INTEGER DEFAULT 0');
          await _createV9Tables(db);
        }
        if (from < 10) {
          await db.execute('ALTER TABLE trips ADD COLUMN meeting_until INTEGER DEFAULT 0');
          await db.execute('ALTER TABLE pins ADD COLUMN until INTEGER DEFAULT 0');
        }
        if (from < 11) {
          await db.execute('ALTER TABLE trips ADD COLUMN finished_at INTEGER DEFAULT 0');
          await db.execute('ALTER TABLE trips ADD COLUMN finished_by TEXT');
        }
        if (from < 13) {
          await db.execute('ALTER TABLE plan_items ADD COLUMN lat REAL');
          await db.execute('ALTER TABLE plan_items ADD COLUMN lng REAL');
        }
        if (from < 12) {
          await db.execute('ALTER TABLE trips ADD COLUMN avatar TEXT');
          await db.execute('ALTER TABLE trips ADD COLUMN avatar_ts INTEGER DEFAULT 0');
          await _createV12Tables(db);
        }
        if (from < 14) await _createV14Tables(db);
        if (from < 15) await _createV15Columns(db);
        if (from < 16) await _createV16Tables(db);
        if (from < 17) await _createV17Tables(db);
        if (from < 18) await _createV18(db);
        if (from < 19) await _createV19(db);
      },
      onCreate: (db, v) async {
        await db.execute('CREATE TABLE kv (k TEXT PRIMARY KEY, v TEXT)');
        await db.execute('''CREATE TABLE trips (id TEXT PRIMARY KEY, name TEXT, type INTEGER,
          start_ms INTEGER, end_ms INTEGER, currency TEXT, child_percent INTEGER, archived INTEGER,
          meeting_text TEXT, meeting_time TEXT, created INTEGER, meeting_lat REAL, meeting_lng REAL,
          meeting_ts INTEGER DEFAULT 0, kind INTEGER DEFAULT 0, meeting_until INTEGER DEFAULT 0,
          finished_at INTEGER DEFAULT 0, finished_by TEXT, avatar TEXT, avatar_ts INTEGER DEFAULT 0)''');
        await db.execute('CREATE TABLE wallets (id TEXT PRIMARY KEY, trip_id TEXT, name TEXT)');
        await db.execute('''CREATE TABLE members (id TEXT PRIMARY KEY, trip_id TEXT, name TEXT,
          is_child INTEGER, wallet_id TEXT, is_me INTEGER, device TEXT, pub TEXT, name_ts INTEGER DEFAULT 0)''');
        await db.execute('''CREATE TABLE messages (id TEXT PRIMARY KEY, trip_id TEXT, author_id TEXT,
          kind INTEGER, text TEXT, ref_id TEXT, created INTEGER, channel INTEGER DEFAULT 0,
          reply_to TEXT, edited INTEGER DEFAULT 0)''');
        await db.execute('''CREATE TABLE expenses (id TEXT PRIMARY KEY, trip_id TEXT, title TEXT,
          category TEXT, amount_cents INTEGER, currency TEXT, rate REAL, trip_cents INTEGER,
          payer_id TEXT, mode INTEGER, created INTEGER)''');
        await db.execute('CREATE TABLE expense_parts (expense_id TEXT, wallet_id TEXT, cents INTEGER)');
        await db.execute('''CREATE TABLE transfers (id TEXT PRIMARY KEY, trip_id TEXT, from_wallet TEXT,
          to_wallet TEXT, cents INTEGER, created INTEGER)''');
        await db.execute('''CREATE TABLE plan_items (id TEXT PRIMARY KEY, trip_id TEXT, day INTEGER,
          time TEXT, title TEXT, done INTEGER, done_ts INTEGER DEFAULT 0, lat REAL, lng REAL)''');
        await _createSyncTables(db);
        await _createV5Tables(db);
        await _createV6Tables(db);
        await _createV7Tables(db);
        await _createV8Tables(db);
        await _createV9Tables(db);
        await _createV12Tables(db);
        await _createV14Tables(db);
        await _createV15Columns(db);
        await _createV16Tables(db);
        await _createV17Tables(db);
        await _createV18(db);
        await _createV19(db);
      },
    );
    // ключ подписи записей: создаётся один раз; новый телефон получает id из ключа
    var seed = (await db.query('kv', where: 'k = ?', whereArgs: ['ed25519_seed'])).firstOrNull?['v'] as String?;
    final seedWasMissing = seed == null;
    if (seed == null) {
      seed = base64Encode(List<int>.generate(32, (_) => _rnd.nextInt(256)));
      await db.insert('kv', {'k': 'ed25519_seed', 'v': seed}, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    final kp = await _ed.newKeyPairFromSeed(base64Decode(seed));
    final pub = base64Encode((await kp.extractPublicKey()).bytes);
    var dev = (await db.query('kv', where: 'k = ?', whereArgs: ['device_id'])).firstOrNull?['v'] as String?;
    if (dev == null) {
      dev = deviceIdFromKey(pub);
      await db.insert('kv', {'k': 'device_id', 'v': dev}, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    final r = await db.rawQuery('SELECT MAX(seq) AS m FROM events WHERE device = ?', [dev]);
    var seq = (r.first['m'] as int?) ?? 0;
    // Восстановили копию: часть своих записей (сделанных после копии) уже есть у других с теми же номерами.
    // Номера — вперёд, за время в мс (больше любого прежнего, и при повторном восстановлении той же копии тоже),
    // курсоры сервера — сбросить, чтобы свои записи после копии вернулись с сервера.
    final restored = File('$dbPath.restored');
    // Копия 1.1 (нет ключа подписи) восстановлена на телефон, чей старый id мог уже подписывать записи в 1.2 другим
    // ключом: если другие потом пришлют наши записи с чужим ключом — телефон перейдёт на новый id (_adoptNewIdentity).
    if (restored.existsSync() && seedWasMissing && !isKeyDerivedId(dev) && seq > 0) {
      await db.insert('kv', {'k': 'key_lost_watch', 'v': '1'}, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if (restored.existsSync()) {
      seq = seq + 1 > DateTime.now().millisecondsSinceEpoch ? seq + 1 : DateTime.now().millisecondsSinceEpoch;
      await db.delete('kv', where: "k LIKE 'srv_cur:%'");
      try {
        restored.deleteSync();
      } catch (_) {}
    }
    // свой ключ закреплён за своим id; записи с номером от since подписаны (раньше — нет)
    await db.insert('dev_keys', {'device': dev, 'pk': pub, 'since': seq + 1}, conflictAlgorithm: ConflictAlgorithm.ignore);
    // быстрые выборки для главной и чата
    await db.execute('CREATE INDEX IF NOT EXISTS messages_trip ON messages (trip_id, created)');
    await db.execute('CREATE INDEX IF NOT EXISTS members_trip ON members (trip_id)');
    for (final a in await db.query('avatars')) {
      Avatars.put(a['device'] as String, a['img'] as String?);
    }
    final repo = Repo._(db, dev, seq, kp, pub);
    if (upgradedFrom > 0 && upgradedFrom < 17) await repo._afterUpgrade17();
    if (upgradedFrom > 0 && upgradedFrom < 19) await repo._afterUpgrade19();
    await repo._reapplyAfterUpdate();
    await repo._fixWrongOrganizer();
    await repo._releaseFuture();
    return repo;
  }

  /// Схема 19: у траты отдельная отметка для правки «описания» (название, категория, плательщик, валюта) —
  /// правка долей (expense.edit) больше не затирает её при другом порядке прихода.
  static Future<void> _createV19(Database db) async {
    for (final c in const ['edit2_ts INTEGER DEFAULT 0', 'edit2_dev TEXT']) {
      try {
        await db.execute('ALTER TABLE expenses ADD COLUMN $c');
      } catch (_) {} // колонка уже есть
    }
  }

  /// После перехода на схему 19: правки трат целиком, которые прежняя версия отбросила из-за общей отметки
  /// (пришли после более новой правки долей), применяются заново — названия и плательщики сходятся у всех.
  Future<void> _afterUpgrade19() async {
    await _db.transaction((tx) async {
      for (final r in await tx.query('events',
          where: "type = 'expense.edit2' AND (st IS NULL OR st = ${EvSt.applied})", orderBy: 'ts ASC, id ASC')) {
        try {
          await _apply(tx, SyncEvent.fromRow(r));
        } catch (_) {}
      }
    });
  }

  static final _rnd = Random.secure();

  /// Папка файлов приложения (в тестах подменяется).
  static Future<Directory> Function() docsDir = getApplicationDocumentsDirectory;

  /// Схема 18: частичные индексы — «не отправлено на сервер» и «отложено» (чтобы не перебирать весь журнал).
  static Future<void> _createV18(Database db) async {
    await db.execute('UPDATE events SET sent = 0 WHERE sent IS NULL');
    await db.execute('CREATE INDEX IF NOT EXISTS events_unsent ON events (ts) WHERE sent = 0 OR sent IS NULL');
    await db.execute('CREATE INDEX IF NOT EXISTS events_pending ON events (trip_id, ts) WHERE st = ${EvSt.pending}');
  }

  static Future<void> _createV17Tables(Database db) async {
    // 1.2: организатор беседы, состояние записей (отложена / неизвестна / ошибка), телефон автора у объектов
    // (права на правку и удаление), id записи последней правки (ничья по времени решается одинаково везде).
    Future<void> col(String t, String c) async {
      try {
        await db.execute('ALTER TABLE $t ADD COLUMN $c');
      } catch (_) {} // колонка уже есть
    }

    await col('trips', 'organizer TEXT');
    await col('trips', 'meeting_dev TEXT');
    await col('trips', 'avatar_dev TEXT');
    await col('events', 'st INTEGER DEFAULT 0');
    await col('members', 'dev_ts INTEGER DEFAULT 0');
    await col('messages', 'device TEXT');
    await col('media', 'device TEXT');
    await col('expenses', 'device TEXT');
    await col('expenses', 'author_id TEXT');
    await col('expenses', 'edit_dev TEXT');
    await col('transfers', 'device TEXT');
    await col('plan_items', 'edit_f TEXT');
    await col('plan_items', 'done_dev TEXT');
    await col('pins', 'device TEXT');
    await col('bookings', 'device TEXT');
    await col('bookings', 'ev TEXT');
    await col('pack_items', 'device TEXT');
    await col('pack_checks', 'dev TEXT');
    await col('reactions', 'dev TEXT');
    await col('votes', 'dev TEXT');
    // ключи подписи телефонов: первый увиденный закрепляется; since — с какого номера записи телефон подписывает
    await db.execute('CREATE TABLE IF NOT EXISTS dev_keys (device TEXT PRIMARY KEY, pk TEXT, since INTEGER)');
    await db.execute('CREATE INDEX IF NOT EXISTS events_type ON events (trip_id, type, ts)');
    await db.execute('CREATE INDEX IF NOT EXISTS events_st ON events (st)');
  }

  static Future<void> _createV16Tables(Database db) async {
    // 1.1: общие объекты поездки (распределение, анкеты, запись, сборы, памятки, дни плана…).
    // Каждый — запись «obj» {id, kind, data, del?}; побеждает самая поздняя (ts, затем телефон).
    await db.execute('''CREATE TABLE objs (id TEXT PRIMARY KEY, trip_id TEXT, kind TEXT, data TEXT, ts INTEGER,
      device TEXT, del INTEGER DEFAULT 0)''');
    await db.execute('CREATE INDEX objs_trip ON objs (trip_id, kind)');
    // правка траты (пересчёт долей при выбывании, обновление траты за запись): последняя побеждает
    await db.execute('ALTER TABLE expenses ADD COLUMN edit_ts INTEGER DEFAULT 0');
  }

  static Future<void> _createV15Columns(Database db) async {
    // план: точное время (часовой пояс телефона), описание, ссылка, вложения, время последней правки
    await db.execute('ALTER TABLE plan_items ADD COLUMN at INTEGER DEFAULT 0');
    await db.execute('ALTER TABLE plan_items ADD COLUMN note TEXT');
    await db.execute('ALTER TABLE plan_items ADD COLUMN link TEXT');
    await db.execute('ALTER TABLE plan_items ADD COLUMN files TEXT');
    await db.execute('ALTER TABLE plan_items ADD COLUMN edit_ts INTEGER DEFAULT 0');
  }

  static Future<void> _createV14Tables(Database db) async {
    // место съёмки фото (EXIF) — точки на карте (ТЗ 6.4)
    await db.execute('ALTER TABLE media ADD COLUMN lat REAL');
    await db.execute('ALTER TABLE media ADD COLUMN lng REAL');
    // список вещей (ТЗ 6.6): each = 1 — «каждому своё», 0 — одна вещь на группу (кто-то берёт)
    await db.execute('''CREATE TABLE pack_items (id TEXT PRIMARY KEY, trip_id TEXT, text TEXT, each INTEGER DEFAULT 1,
      author_id TEXT, created INTEGER)''');
    await db.execute('''CREATE TABLE pack_checks (item_id TEXT, member_id TEXT, trip_id TEXT, done INTEGER, ts INTEGER,
      PRIMARY KEY (item_id, member_id))''');
    // брони и билеты: правка — та же запись с новым ts (последняя побеждает)
    await db.execute('''CREATE TABLE bookings (id TEXT PRIMARY KEY, trip_id TEXT, kind INTEGER, title TEXT, start_ms INTEGER,
      end_ms INTEGER, place TEXT, code TEXT, note TEXT, media_id TEXT, author_id TEXT, ts INTEGER)''');
  }

  static Future<void> _createV12Tables(Database db) async {
    // тревога SOS: кто, где, когда; ended — снята
    await db.execute('''CREATE TABLE sos (id TEXT PRIMARY KEY, trip_id TEXT, member_id TEXT, device TEXT, name TEXT,
      lat REAL, lng REAL, acc REAL, battery INTEGER, ts INTEGER, ended INTEGER DEFAULT 0)''');
  }

  static Future<void> _createV9Tables(Database db) async {
    // аватарки по телефонам: последняя побеждает
    await db.execute('CREATE TABLE avatars (device TEXT PRIMARY KEY, img TEXT, ts INTEGER)');
    // метки на карте
    await db.execute('''CREATE TABLE pins (id TEXT PRIMARY KEY, trip_id TEXT, author_id TEXT, lat REAL, lng REAL,
      text TEXT, created INTEGER, until INTEGER DEFAULT 0)''');
  }

  static Future<void> _createSyncTables(Database db) async {
    // sent = 1 — запись уже есть на сервере-«почте».
    await db.execute('''CREATE TABLE events (id TEXT PRIMARY KEY, trip_id TEXT, device TEXT,
      seq INTEGER, ts INTEGER, type TEXT, data TEXT, sent INTEGER DEFAULT 0)''');
    await db.execute('CREATE INDEX events_trip ON events (trip_id, device, seq)');
    // Удалённые объекты: чтобы запоздавшая запись «добавить» не вернула их обратно.
    await db.execute('CREATE TABLE deleted (id TEXT PRIMARY KEY, trip_id TEXT)');
  }

  static Future<void> _createV8Tables(Database db) async {
    // «на месте» у точки сбора: mkey — какая точка (координаты + время)
    await db.execute('''CREATE TABLE arrivals (trip_id TEXT, member_id TEXT, mkey TEXT, ts INTEGER,
      PRIMARY KEY (trip_id, member_id, mkey))''');
  }

  static Future<void> _createV7Tables(Database db) async {
    await db.execute('''CREATE TABLE reactions (msg_id TEXT, trip_id TEXT, member_id TEXT, emoji TEXT, ts INTEGER,
      PRIMARY KEY (msg_id, member_id))''');
    await db.execute('''CREATE TABLE polls (id TEXT PRIMARY KEY, trip_id TEXT, author_id TEXT, question TEXT,
      options TEXT, multi INTEGER, created INTEGER)''');
    await db.execute('''CREATE TABLE votes (poll_id TEXT, trip_id TEXT, member_id TEXT, choices TEXT, ts INTEGER,
      PRIMARY KEY (poll_id, member_id))''');
  }

  static Future<void> _createV6Tables(Database db) async {
    await db.execute('''CREATE TABLE media (id TEXT PRIMARY KEY, trip_id TEXT, author_id TEXT, kind INTEGER,
      created INTEGER, name TEXT, mime TEXT, w INTEGER, h INTEGER, dur INTEGER, thumb TEXT, parts TEXT,
      channel INTEGER DEFAULT 0, caption TEXT)''');
    // Части вложений, которые есть на этом телефоне; up = 1 — уже на сервере (или не нужно загружать).
    await db.execute('''CREATE TABLE media_files (media_id TEXT, part TEXT, path TEXT, up INTEGER DEFAULT 1,
      PRIMARY KEY (media_id, part))''');
  }

  static Future<void> _createV5Tables(Database db) async {
    await db.execute('''CREATE TABLE receipts (trip_id TEXT, device TEXT, member_id TEXT,
      delivered INTEGER DEFAULT 0, read INTEGER DEFAULT 0, PRIMARY KEY (trip_id, device))''');
  }

  /// Переход с 0.1.x: уже накопленные данные превращаются в записи журнала,
  /// чтобы ими тоже обменяться с остальными телефонами.
  static Future<void> _backfill(Database db) async {
    final dev = newId();
    await db.insert('kv', {'k': 'device_id', 'v': dev}, conflictAlgorithm: ConflictAlgorithm.replace);
    var seq = 0;
    Future<void> add(String tripId, int ts, String type, Map<String, dynamic> data) async {
      seq++;
      await db.insert('events', SyncEvent(newId(), tripId, dev, seq, ts, type, data).toRow());
    }

    for (final m in await db.query('messages', orderBy: 'created ASC')) {
      if (m['kind'] == MsgKind.expense.index) continue; // появятся из записей о тратах
      await add(m['trip_id'] as String, m['created'] as int, 'msg', Map<String, dynamic>.from(m));
    }
    for (final e in await db.query('expenses')) {
      final parts = await db.query('expense_parts', where: 'expense_id = ?', whereArgs: [e['id']]);
      await add(e['trip_id'] as String, e['created'] as int, 'expense', {
        'e': Map<String, dynamic>.from(e),
        'p': {for (final r in parts) r['wallet_id'] as String: r['cents'] as int},
      });
    }
    for (final t in await db.query('transfers')) {
      // текст перевода уже есть в чате как системное сообщение
      await add(t['trip_id'] as String, t['created'] as int, 'transfer', {'t': Map<String, dynamic>.from(t)});
    }
    for (final i in await db.query('plan_items')) {
      final m = Map<String, dynamic>.from(i)..remove('done_ts');
      await add(i['trip_id'] as String, i['day'] as int, 'plan', {'i': m});
    }
  }

  // ---------- журнал ----------

  /// Создаёт запись на этом телефоне (подписанную) и применяет её.
  Future<SyncEvent> _emit(DatabaseExecutor tx, String tripId, String type, Map<String, dynamic> data) async {
    _seq++;
    final d = Map<String, dynamic>.of(data)
      ..remove('_g')
      ..remove('_k');
    final ts = DateTime.now().millisecondsSinceEpoch;
    final id = newId();
    final unsigned = SyncEvent(id, tripId, deviceId, _seq, ts, type, d);
    d['_g'] = await sign(unsigned.signedBytes());
    d['_k'] = signPub;
    final e = SyncEvent(id, tripId, deviceId, _seq, ts, type, d);
    await tx.insert('events', e.toRow());
    await _applyMark(tx, e);
    await _afterApplied(tx, [e]);
    return e;
  }

  void _published(List<SyncEvent> list) {
    notifyListeners();
    for (final l in List.of(localEventListeners)) {
      l(list);
    }
    _fireKeyEvents();
  }

  /// Записи, пришедшие с другого телефона. Возвращает те, которых здесь ещё не было.
  ///
  /// Подписанные записи проверяются (ключ телефона закрепляется при первой встрече; у телефонов с 1.2 id выведен
  /// из ключа). Неподписанные (телефоны 1.0–1.1) принимаются по старым правилам, пока телефон-автор сам не начал
  /// подписывать. Каждая запись применяется целиком или не применяется вовсе: при ошибке пачка повторяется
  /// по одной записи, а сломанная запись сохраняется с пометкой «ошибка» (повторится после обновления).
  Future<List<SyncEvent>> ingest(List<SyncEvent> events, {bool fromServer = false}) async {
    await _releaseFuture();
    final known = (await tripIds()).toSet();
    final cand = <SyncEvent>[];
    final seen = <String>{};
    for (final e in events) {
      if (known.contains(e.tripId) && seen.add(e.id)) cand.add(e);
    }
    if (cand.isEmpty) return const [];
    // уже есть — только отметить «на сервере»
    final have = <String>{};
    for (var i = 0; i < cand.length; i += 400) {
      final ids = [for (final e in cand.skip(i).take(400)) e.id];
      final r = await _db.query('events', columns: ['id'], where: 'id IN (${List.filled(ids.length, '?').join(',')})', whereArgs: ids);
      have.addAll(r.map((x) => x['id'] as String));
    }
    if (fromServer && have.isNotEmpty) await markSent(have.toList());
    final todo = cand.where((e) => !have.contains(e.id)).toList();
    if (todo.isEmpty) return const [];
    final valid = await _verifyAll(todo);
    final fresh = <SyncEvent>[];
    final horizon = trustedNow() + futureSlackMs;
    try {
      await _db.transaction((tx) async {
        final okEv = <SyncEvent>[];
        for (final e in todo) {
          if (await _ingestOne(tx, e, valid[e.id], fromServer, strict: true, horizon: horizon) && e.ts <= horizon) {
            fresh.add(e);
            okEv.add(e);
          }
        }
        await _afterApplied(tx, okEv);
      });
    } on _ApplyFailed {
      // одна из записей не применилась — по одной, чтобы остальные не пострадали
      fresh.clear();
      _keyEvents.clear();
      for (final e in todo) {
        try {
          final ok = await _db.transaction((tx) async {
            final ok = await _ingestOne(tx, e, valid[e.id], fromServer, strict: true, horizon: horizon) && e.ts <= horizon;
            if (ok) await _afterApplied(tx, [e]);
            return ok;
          });
          if (ok) fresh.add(e);
        } on _ApplyFailed catch (f) {
          debugPrint('sync: не удалось применить ${e.type}: ${f.err}');
          // сохранить без применения: не просить её снова, повторить после обновления
          await _db.insert('events', {...e.toRow(), 'st': EvSt.failed, if (fromServer) 'sent': 1}, conflictAlgorithm: ConflictAlgorithm.ignore);
          fresh.add(e);
        }
      }
    }
    if (_keyLostSeen) await _adoptNewIdentity();
    if (fresh.isNotEmpty) {
      notifyListeners();
      for (final l in List.of(ingestListeners)) {
        l(fresh);
      }
    }
    _fireKeyEvents();
    return fresh;
  }

  /// Принять одну чужую запись: проверка подписи/ключа, вставка в журнал, применение. false — отвергнута.
  Future<bool> _ingestOne(DatabaseExecutor tx, SyncEvent e, bool? valid, bool fromServer, {required bool strict, int? horizon}) async {
    if (!await _acceptKey(tx, e, valid)) {
      debugPrint('sync: отвергнута запись ${e.type} от ${e.device} (подпись)');
      return false;
    }
    final row = e.toRow();
    if (fromServer) row['sent'] = 1;
    if (horizon != null && e.ts > horizon) {
      // время записи больше чем на сутки впереди: хранится (и пересылается дальше), но не применяется, пока время
      // не подойдёт, — иначе она «побеждала» бы все правки до своей даты. У честного телефона с неверными часами
      // запись не теряется: применится сама (см. [_releaseFuture]).
      row['st'] = EvSt.future;
      if (await tx.insert('events', row, conflictAlgorithm: ConflictAlgorithm.ignore) > 0) _hasFuture = true;
      debugPrint('sync: запись ${e.type} от ${e.device} из будущего — отложена до её времени');
      return true;
    }
    if (await tx.insert('events', row, conflictAlgorithm: ConflictAlgorithm.ignore) == 0) return false;
    try {
      await _applyMark(tx, e);
    } catch (err) {
      if (strict) throw _ApplyFailed(err);
      rethrow;
    }
    return true;
  }

  /// Подписи пачки: id → true (верна), false (неверна), null (не подписана). Много записей — в фоновом потоке.
  Future<Map<String, bool?>> _verifyAll(List<SyncEvent> list) async {
    final jobs = <List<Object>>[];
    final out = <String, bool?>{};
    for (final e in list) {
      final s = e.sig, k = e.pk;
      if (s == null || k == null) {
        out[e.id] = null;
        continue;
      }
      try {
        jobs.add([e.id, e.signedBytes(), base64Decode(s), base64Decode(k)]);
      } catch (_) {
        out[e.id] = false;
      }
    }
    if (jobs.isEmpty) return out;
    // одна-две записи — на месте (быстрее, чем гонять через поток), пачки — в долгоживущем потоке
    final res = (jobs.length > 2 ? await _Verifier.run(jobs) : null) ?? await _verifyBatch(jobs);
    out.addAll(res);
    return out;
  }

  /// Ключ телефона-автора: подписанная запись закрепляет ключ (первый увиденный; у телефонов 1.2 id = хеш ключа);
  /// неподписанная принимается, только пока телефон сам не подписывает (номер записи меньше since).
  Future<bool> _acceptKey(DatabaseExecutor tx, SyncEvent e, bool? valid) async {
    if (valid == false) return false;
    final pinned = (await tx.query('dev_keys', where: 'device = ?', whereArgs: [e.device])).firstOrNull;
    if (valid == true) {
      final pk = e.pk!;
      if (pinned != null) {
        if (pinned['pk'] != pk) {
          if (e.device == deviceId) _keyLostSeen = true; // свои записи другим ключом: ключ потерян при восстановлении копии 1.1
          return false; // другой ключ под тем же id — подделка
        }
        if (e.seq < ((pinned['since'] as int?) ?? 0)) {
          await tx.update('dev_keys', {'since': e.seq}, where: 'device = ?', whereArgs: [e.device]);
        }
        return true;
      }
      // у телефона 1.2+ id выведен из ключа — чужой ключ под ним не пройдёт; старый (случайный) id — первый ключ закрепляется
      if (isKeyDerivedId(e.device) && deviceIdFromKey(pk) != e.device) return false;
      await tx.insert('dev_keys', {'device': e.device, 'pk': pk, 'since': e.seq}, conflictAlgorithm: ConflictAlgorithm.ignore);
      return true;
    }
    // неподписанная
    if (e.device == deviceId) return false; // свои записи всегда подписаны (до 1.2 — уже в журнале)
    if (pinned == null) return !isKeyDerivedId(e.device); // телефон 1.2+ всегда подписывает
    if (e.seq >= ((pinned['since'] as int?) ?? 0)) return false;
    // номер уже занят другой записью этого телефона — подделка
    final dup = await tx.query('events', columns: ['id'], where: 'device = ? AND seq = ?', whereArgs: [e.device, e.seq], limit: 1);
    return dup.isEmpty;
  }

  /// Допуск на «время записи впереди часов телефона»: сутки (ручная установка времени вместо пояса даёт до ±14 ч).
  static const futureSlackMs = 24 * 3600000;

  /// Поправка часов телефона по времени сервера (мс; сервер − телефон): её ставит обмен с сервером. 0 — неизвестна.
  static int clockSkewMs = 0;

  /// «Сейчас» с поправкой по серверу, если она известна.
  static int trustedNow() => DateTime.now().millisecondsSinceEpoch + clockSkewMs;

  bool? _hasFuture; // есть ли записи «из будущего» (null — ещё не смотрели)

  /// Записи «из будущего», чьё время подошло (часы телефона ушли вперёд или были исправлены), — применить.
  /// Вызывается при запуске и перед каждым приёмом записей; пока таких записей нет — ничего не читает.
  Future<void> _releaseFuture() async {
    if (_hasFuture == false) return;
    final horizon = trustedNow() + futureSlackMs;
    final rows = await _db.query('events', where: 'st = ${EvSt.future}', orderBy: 'ts ASC, id ASC');
    _hasFuture = rows.any((r) => (r['ts'] as int) > horizon);
    final due = [for (final r in rows) if ((r['ts'] as int) <= horizon) SyncEvent.fromRow(r)];
    if (due.isEmpty) return;
    final done = <SyncEvent>[];
    for (final e in due) {
      try {
        await _db.transaction((tx) async {
          final st = await _apply(tx, e);
          await tx.update('events', {'st': st}, where: 'id = ?', whereArgs: [e.id]);
          await _afterApplied(tx, [e]);
        });
        done.add(e);
      } catch (err) {
        debugPrint('sync: запись из будущего ${e.type}: $err');
        await _db.update('events', {'st': EvSt.failed}, where: 'id = ?', whereArgs: [e.id]);
      }
    }
    if (done.isEmpty) return;
    notifyListeners();
    for (final l in List.of(ingestListeners)) {
      l(done);
    }
    _fireKeyEvents();
  }

  bool _keyLostSeen = false;

  /// Ключ подписи утерян (копия 1.1 восстановлена после работы в 1.2): прежний id закреплён у других за старым ключом,
  /// и все наши записи под ним отвергаются. Телефон получает новый id из нового ключа; свои строки участников
  /// переезжают на него, прежний id освобождается для старых записей. Роль организатора прежнего id не переходит:
  /// её можно передать другому участнику или «взять», если гид молчит сутки.
  Future<void> _adoptNewIdentity() async {
    _keyLostSeen = false;
    if (await getSetting('key_lost_watch') != '1') return;
    final nd = deviceIdFromKey(signPub);
    if (nd == deviceId) return;
    final old = deviceId;
    await _db.transaction((tx) async {
      await tx.insert('kv', {'k': 'device_id', 'v': nd}, conflictAlgorithm: ConflictAlgorithm.replace);
      await tx.delete('dev_keys', where: 'device = ?', whereArgs: [old]);
      await tx.insert('dev_keys', {'device': nd, 'pk': signPub, 'since': 1}, conflictAlgorithm: ConflictAlgorithm.ignore);
      await tx.update('members', {'device': nd}, where: 'device = ?', whereArgs: [old]);
      await tx.delete('kv', where: "k = 'key_lost_watch' OR k LIKE 'srv_cur:%'");
      await tx.insert('kv', {'k': 'old_device_id', 'v': old}, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    deviceId = nd;
    _seq = 0;
    notifyListeners();
  }

  /// Применить запись и запомнить её состояние (отложена, неизвестна…).
  Future<int> _applyMark(DatabaseExecutor tx, SyncEvent e) async {
    final st = await _apply(tx, e);
    if (st != EvSt.applied) await tx.update('events', {'st': st}, where: 'id = ?', whereArgs: [e.id]);
    return st;
  }

  /// Повторить отложенные записи беседы (пришла роль, участник, сам объект…) — по времени.
  /// [ids] — только записи, в которых упомянуты эти id (появился или удалён объект, которого они ждали); без [ids] —
  /// все (изменились права или участники). Пока отложенных нет — ничего не читается.
  /// Записи «сверх предела» ([EvSt.overflow]) тоже пересматриваются: по [ids] — те, что ждали этот объект, при смене
  /// прав — записи телефонов, которые стали доверенными (гид, помощники).
  Future<void> _rerunPending(DatabaseExecutor tx, String tripId, {Set<String>? ids, Set<String>? types}) async {
    if ((await tx.rawQuery('SELECT 1 FROM events WHERE trip_id = ? AND st IN (${EvSt.pending}, ${EvSt.overflow}) LIMIT 1', [tripId])).isEmpty) return;
    if (ids != null && ids.isEmpty) return;
    var again = true;
    var guard = 0;
    var usedChanged = false;
    var scope = ids;
    const page = 500;
    while (again && guard++ < 5) {
      again = false;
      if (scope == null && types == null) await _reviveOverflow(tx, tripId);
      final typeSql = types == null ? '' : ' AND type IN (${List.filled(types.length, '?').join(',')})';
      // постранично по (время, id): неразрешимые записи в начале очереди не закрывают путь остальным
      var curTs = -1 << 62, curId = '';
      while (true) {
        final passScope = scope;
        final rows = passScope == null
            ? await tx.query('events',
                where: 'trip_id = ? AND st = ${EvSt.pending}$typeSql AND (ts > ? OR (ts = ? AND id > ?))',
                whereArgs: [tripId, if (types != null) ...types, curTs, curTs, curId],
                orderBy: 'ts ASC, id ASC',
                limit: page)
            : await tx.query('events',
                where: 'trip_id = ? AND st IN (${EvSt.pending}, ${EvSt.overflow})$typeSql AND (ts > ? OR (ts = ? AND id > ?)) '
                    'AND (${List.filled(passScope.length, 'data LIKE ?').join(' OR ')})',
                whereArgs: [tripId, if (types != null) ...types, curTs, curTs, curId, for (final i in passScope) '%$i%'],
                orderBy: 'ts ASC, id ASC',
                limit: page);
        for (final r in rows) {
          final e = SyncEvent.fromRow(r);
          curTs = e.ts;
          curId = e.id;
          int st;
          try {
            st = await _apply(tx, e);
          } catch (err) {
            debugPrint('sync: отложенная ${e.type}: $err');
            st = EvSt.failed;
          }
          if (st != EvSt.pending) {
            await tx.update('events', {'st': st}, where: 'id = ?', whereArgs: [e.id]);
            if (st == EvSt.applied) {
              if (_changesUse(e.type)) usedChanged = true;
              // применилась запись, от которой зависят другие: роль, участник — пересмотреть все; объект — те, что его ждали
              if (_changesRights(e.type)) {
                again = true;
                scope = null;
              } else {
                // появился или удалён объект: его могли ждать записи, уже просмотренные в этом проходе
                final c = _createdIds(e);
                if (c.isNotEmpty) {
                  again = true;
                  if (scope != null) scope = {...scope, ...c};
                }
              }
            }
          }
        }
        if (rows.length < page) break;
      }
    }
    // изменились траты или переводы — отложенный «выход участника» мог перестать упираться в «он в деле»
    if (usedChanged && types == null) await _rerunPending(tx, tripId, types: const {'member.del'});
    await _capPending(tx, tripId);
  }

  /// Записи «сверх предела» от телефонов гида и помощников (в том числе только что назначенных) — снова в очередь:
  /// законные записи не теряются, даже если пришли раньше записи о роли и их было больше предела.
  Future<void> _reviveOverflow(DatabaseExecutor tx, String tripId) async {
    if ((await tx.rawQuery('SELECT 1 FROM events WHERE trip_id = ? AND st = ${EvSt.overflow} LIMIT 1', [tripId])).isEmpty) return;
    final r = await _rolesTx(tx, tripId);
    final devs = {...r.everDevices, if (r.orgDevice != null) r.orgDevice!}.toList();
    for (var i = 0; i < devs.length; i += 200) {
      final part = devs.skip(i).take(200).toList();
      await tx.rawUpdate(
          'UPDATE events SET st = ${EvSt.pending} WHERE trip_id = ? AND st = ${EvSt.overflow} AND device IN (${List.filled(part.length, '?').join(',')})',
          [tripId, ...part]);
    }
  }

  /// Записи, меняющие, «в деле» ли участник (платил, есть доля, перевод): от них зависит отложенный member.del.
  static bool _changesUse(String type) =>
      const {'expense', 'transfer', 'expense.edit', 'expense.edit2', 'expense.del', 'transfer.del'}.contains(type);

  /// После применения новых записей: пересмотреть отложенные только там, где это могло помочь, а при смене ролей —
  /// пересмотреть все отложенные.
  Future<void> _afterApplied(DatabaseExecutor tx, List<SyncEvent> evs) async {
    final byTrip = <String, List<SyncEvent>>{};
    for (final e in evs) {
      (byTrip[e.tripId] ??= []).add(e);
    }
    for (final entry in byTrip.entries) {
      final t = entry.key, list = entry.value;
      if (list.any((e) => _changesRights(e.type))) {
        await _rerunPending(tx, t);
        continue;
      }
      final ids = <String>{for (final e in list) ..._createdIds(e)};
      if (ids.isNotEmpty) await _rerunPending(tx, t, ids: ids);
      if (list.any((e) => _changesUse(e.type))) {
        await _rerunPending(tx, t, types: const {'member.del'});
      }
    }
  }

  /// Записи, от которых зависят права и участники: после них пересматриваются все отложенные.
  static bool _changesRights(String type) => const {'role', 'member', 'ident', 'trip.finish', 'member.del'}.contains(type);

  /// Предел отложенных записей одного телефона в беседе: лишние (старейшие) переходят в «сверх предела»
  /// ([EvSt.overflow]) — участник не может заморозить беседу потоком записей без прав. Они не теряются: пересмотр —
  /// когда приходит их объект или когда их автор становится гидом/помощником (см. [_rerunPending]).
  static const _pendingCap = 300;

  Future<void> _capPending(DatabaseExecutor tx, String tripId) async {
    final over = await tx.rawQuery(
        'SELECT device, COUNT(*) AS n FROM events WHERE trip_id = ? AND st = ${EvSt.pending} GROUP BY device HAVING n > $_pendingCap', [tripId]);
    for (final o in over) {
      final extra = (o['n'] as int) - _pendingCap;
      await tx.rawUpdate(
          'UPDATE events SET st = ${EvSt.overflow} WHERE id IN (SELECT id FROM events WHERE trip_id = ? AND device = ? AND st = ${EvSt.pending} ORDER BY ts ASC LIMIT ?)',
          [tripId, o['device'], extra]);
    }
  }

  /// id объектов, которые создаёт или удаляет запись [e]: их могли ждать правки и удаления (правка удалённого объекта
  /// больше не ждёт — перестаёт числиться отложенной).
  static Set<String> _createdIds(SyncEvent e) {
    final d = e.data;
    String? id;
    switch (e.type) {
      case 'expense':
        id = (d['e'] as Map?)?['id'] as String?;
      case 'transfer':
        id = (d['t'] as Map?)?['id'] as String?;
      case 'plan':
        id = (d['i'] as Map?)?['id'] as String?;
      case 'call':
        id = d['room'] as String?;
      case 'msg' || 'media' || 'pin' || 'booking' || 'pack.add' || 'obj' || 'sos':
        id = d['id'] is String ? d['id'] as String : null;
      case 'expense.del' || 'transfer.del' || 'plan.del' || 'pin.del' || 'pack.del' || 'booking.del' || 'media.del' || 'msg.del':
        id = d['id'] is String ? d['id'] as String : null;
    }
    return {if (id != null && id.isNotEmpty) id};
  }

  /// Версия правил применения: поднимать, когда _apply узнаёт новые типы записей или правила меняются.
  static const _applyVer = 18;

  /// После обновления приложения: записи, которые прежняя версия не знала или не смогла применить, — применить,
  /// а отложенные (в том числе по прежним правилам прав) — пересмотреть во всех беседах, где они есть.
  Future<void> _reapplyAfterUpdate() async {
    if (await getSetting('apply_ver') == '$_applyVer') return;
    await _db.transaction((tx) async {
      final rows = await tx.query('events', where: 'st IN (?, ?)', whereArgs: [EvSt.unknown, EvSt.failed], orderBy: 'ts ASC, id ASC');
      final trips = <String>{
        for (final r in await tx.rawQuery('SELECT DISTINCT trip_id FROM events WHERE st IN (${EvSt.pending}, ${EvSt.overflow})')) r['trip_id'] as String,
      };
      for (final r in rows) {
        final e = SyncEvent.fromRow(r);
        int st;
        try {
          st = await _apply(tx, e);
        } catch (err) {
          st = EvSt.failed;
        }
        await tx.update('events', {'st': st}, where: 'id = ?', whereArgs: [e.id]);
        trips.add(e.tripId);
      }
      for (final t in trips) {
        await _rerunPending(tx, t);
      }
    });
    await setSetting('apply_ver', '$_applyVer');
  }

  /// Беседу создал этот телефон: в журнале есть его первая системная строка создания («Поездка создана…», «Личный чат»,
  /// «Группа «…» создана»). Запись о других участниках — не признак: вступивший по QR в 1.1 тоже публикует состав.
  Future<bool> _createdByMe(DatabaseExecutor tx, String tripId) async {
    for (final r in await tx.query('events', columns: ['data'], where: "trip_id = ? AND device = ? AND type = 'msg'", whereArgs: [tripId, deviceId])) {
      try {
        final d = jsonDecode(r['data'] as String) as Map;
        final text = '${d['text']}';
        if (d['kind'] == MsgKind.system.index &&
            (text.startsWith('Поездка создана') || text == 'Личный чат' || (text.startsWith('Группа «') && text.endsWith('» создана')))) {
          return true;
        }
      } catch (_) {}
    }
    return false;
  }

  /// Исправление для телефонов, которым обновление 1.1→1.2 записало организатором себя, хотя они вступили чужую
  /// беседу: организатор снимается (дальше считается по самой ранней чужой записи), отложенные записи повторяются.
  /// Выполняется один раз (kv `org_fix18`).
  Future<void> _fixWrongOrganizer() async {
    if (await getSetting('org_fix18') == '1') return;
    await _db.transaction((tx) async {
      for (final t in await tx.query('trips', columns: ['id', 'kind'], where: 'organizer = ?', whereArgs: [deviceId])) {
        if (t['kind'] == 3) continue;
        final id = t['id'] as String;
        if (await _createdByMe(tx, id)) continue;
        // другие телефоны в журнале есть — значит, создавал не я
        final others = await tx.query('events', columns: ['id'], where: 'trip_id = ? AND device != ?', whereArgs: [id, deviceId], limit: 1);
        if (others.isEmpty) continue;
        await tx.update('trips', {'organizer': null}, where: 'id = ?', whereArgs: [id]);
        await _rerunPending(tx, id);
      }
    });
    await setSetting('org_fix18', '1');
  }

  /// Переход на схему 17 (1.2): организатор старых бесед, телефоны авторов у объектов и повтор записей,
  /// которые версии до 1.1 пропускали как неизвестные (obj, правки трат и плана, брони, вещи…).
  Future<void> _afterUpgrade17() async {
    await _db.transaction((tx) async {
      // организатор: только если это точно я (создавал беседу); иначе — считается по журналу без себя
      for (final t in await tx.query('trips', columns: ['id', 'kind', 'organizer'])) {
        final id = t['id'] as String;
        if ((t['organizer'] as String? ?? '').isNotEmpty) continue;
        final first = (await tx.query('events', columns: ['device'], where: 'trip_id = ?', whereArgs: [id], orderBy: 'ts ASC, device ASC, seq ASC', limit: 1)).firstOrNull;
        if (first == null || first['device'] != deviceId) continue;
        final creator = t['kind'] == 3 || await _createdByMe(tx, id);
        if (creator) await tx.update('trips', {'organizer': deviceId}, where: 'id = ?', whereArgs: [id]);
      }
      // телефоны авторов (права на правку и удаление)
      Future<void> fill(String type, String table, String Function(Map d) idOf) async {
        for (final r in await tx.query('events', columns: ['device', 'data'], where: 'type = ?', whereArgs: [type])) {
          try {
            final d = jsonDecode(r['data'] as String) as Map;
            await tx.rawUpdate('UPDATE $table SET device = ? WHERE id = ? AND device IS NULL', [r['device'], idOf(d)]);
          } catch (_) {}
        }
      }

      await fill('msg', 'messages', (d) => '${d['id']}');
      await fill('media', 'media', (d) => '${d['id']}');
      await fill('pin', 'pins', (d) => '${d['id']}');
      await fill('booking', 'bookings', (d) => '${d['id']}');
      await fill('pack.add', 'pack_items', (d) => '${d['id']}');
      await fill('expense', 'expenses', (d) => '${(d['e'] as Map)['id']}');
      await fill('transfer', 'transfers', (d) => '${(d['t'] as Map)['id']}');
      // записи новых типов, которые старая версия пропустила
      final rows = await tx.query('events',
          where: "type IN ('plan.edit', 'obj', 'expense.edit', 'booking', 'booking.del', 'pack.add', 'pack.del', 'pack.check', "
              "'expense.edit2', 'transfer.del', 'trip.unfinish', 'trip.finish', 'member.del')",
          orderBy: 'ts ASC, id ASC');
      for (final r in rows) {
        final e = SyncEvent.fromRow(r);
        int st;
        try {
          st = await _apply(tx, e);
        } catch (_) {
          st = EvSt.failed;
        }
        if (st != EvSt.applied) await tx.update('events', {'st': st}, where: 'id = ?', whereArgs: [e.id]);
      }
    });
  }

  /// Записи, которых ещё нет на сервере (свои и полученные от соседей рядом).
  Future<List<SyncEvent>> unsent({int limit = 200}) async {
    final r = await _db.query('events', where: '(sent = 0 OR sent IS NULL) AND (st IS NULL OR st != ${EvSt.rejected})', orderBy: 'ts ASC', limit: limit);
    return r.map(SyncEvent.fromRow).toList();
  }

  Future<void> markSent(List<String> ids) async {
    if (ids.isEmpty) return;
    final batch = _db.batch();
    for (final id in ids) {
      batch.update('events', {'sent': 1}, where: 'id = ?', whereArgs: [id]);
    }
    await batch.commit(noResult: true);
  }

  /// Создать запись «звонок» (видна всем участникам; по ней присоединяются к комнате).
  Future<SyncEvent> startCall(String tripId, {required String room, required String? memberId, required String name, required bool video}) async {
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async => evs.add(await _emit(tx, tripId, 'call', {'room': room, 'by': memberId, 'name': name, 'video': video})));
    _published(evs);
    return evs.first;
  }

  /// Звонок закончился: [missed] — никто не ответил, [declined] — собеседник отклонил (личный звонок).
  Future<void> endCall(String tripId, String room, {bool missed = false, bool declined = false}) =>
      _one(tripId, 'call.end', {'room': room, if (missed) 'missed': true, if (declined) 'declined': true});

  /// Закончился ли уже звонок в комнате [room] (пришла запись «звонок завершён»).
  Future<bool> callEnded(String tripId, String room) async {
    final r = await _db.query('messages', columns: ['id'], where: 'trip_id = ? AND ref_id LIKE ?', whereArgs: [tripId, 'callx:$room:%'], limit: 1);
    return r.isNotEmpty;
  }

  /// Сколько записей от каждого телефона уже есть по поездке: {device: maxSeq}.
  Future<Map<String, int>> vector(String tripId) async {
    final r = await _db.rawQuery(
        'SELECT device, MAX(seq) AS m FROM events WHERE trip_id = ? GROUP BY device', [tripId]);
    return {for (final row in r) row['device'] as String: row['m'] as int};
  }

  /// Записи поездки, которых нет у соседа с вектором [have] (отвергнутые подделки не пересылаются).
  /// Отбор — в SQL: телефоны из вектора — только записи новее его номера, остальные — все.
  Future<List<SyncEvent>> missingFor(String tripId, Map<String, int> have) async {
    final mine = await vector(tripId);
    final cond = <String>[], args = <Object?>[tripId, EvSt.rejected];
    final known = <String>[];
    for (final d in mine.entries) {
      final h = have[d.key] ?? 0;
      if (d.value <= h) continue; // у соседа уже всё от этого телефона
      if (h > 0) {
        cond.add('(device = ? AND seq > ?)');
        args..add(d.key)..add(h);
      } else {
        known.add(d.key);
      }
    }
    if (known.isNotEmpty) {
      cond.add('device IN (${List.filled(known.length, '?').join(',')})');
      args.addAll(known);
    }
    if (cond.isEmpty) return const [];
    final r = await _db.query('events',
        where: 'trip_id = ? AND (st IS NULL OR st != ?) AND (${cond.join(' OR ')})', whereArgs: args, orderBy: 'ts ASC, seq ASC');
    return _seqSafeOrder(r.map(SyncEvent.fromRow).toList());
  }

  /// Порядок отдачи: по времени, но записи одного телефона — строго по его номерам. Сосед знает о нас только
  /// «максимальный номер на телефон»: если передача оборвётся посередине, у него не останется дыры (запись с меньшим
  /// номером, но более поздним временем — часы автора переводили назад — иначе не была бы запрошена никогда).
  static List<SyncEvent> _seqSafeOrder(List<SyncEvent> list) {
    final byDev = <String, List<SyncEvent>>{};
    var sorted = true;
    final last = <String, int>{};
    for (final e in list) {
      if (e.seq < (last[e.device] ?? -1)) sorted = false;
      last[e.device] = e.seq;
      (byDev[e.device] ??= []).add(e);
    }
    if (sorted) return list;
    for (final l in byDev.values) {
      l.sort((a, b) => a.seq.compareTo(b.seq));
    }
    final next = <String, int>{};
    return [
      for (final e in list) byDev[e.device]![(next[e.device] = (next[e.device] ?? -1) + 1)],
    ];
  }

  Future<List<String>> tripIds() async =>
      [for (final t in await _db.query('trips', columns: ['id'])) t['id'] as String];

  Future<bool> _isDeleted(DatabaseExecutor tx, String id) async =>
      (await tx.query('deleted', where: 'id = ?', whereArgs: [id])).isNotEmpty;

  static Map<String, Object?> _cols(Map<String, dynamic> m, List<String> keep) => {
        for (final k in keep)
          if (m.containsKey(k)) k: m[k],
      };

  /// Повторно применить уже полученные записи [type], относящиеся к только что появившемуся объекту
  /// (запись-правка пришла раньше записи-создания).
  Future<void> _replay(DatabaseExecutor tx, String tripId, String type, bool Function(Map x) match) async {
    final rows = await tx.query('events',
        where: 'trip_id = ? AND type = ? AND (st IS NULL OR st != ${EvSt.future})', whereArgs: [tripId, type], orderBy: 'ts ASC, id ASC');
    for (final r in rows) {
      final ev = SyncEvent.fromRow(r);
      if (!match(ev.data)) continue;
      final st = await _apply(tx, ev);
      if (st != (r['st'] as int? ?? 0)) await tx.update('events', {'st': st}, where: 'id = ?', whereArgs: [ev.id]);
    }
  }

  // ---------- права (1.2): проверяются при применении, а не только в интерфейсе ----------

  Future<int> _kindOf(DatabaseExecutor tx, String tripId) async =>
      ((await tx.query('trips', columns: ['kind'], where: 'id = ?', whereArgs: [tripId])).firstOrNull?['kind'] as int?) ?? 0;

  /// Телефон [e.device] — гид или помощник (сейчас или когда-либо раньше/позже по журналу). Права в слое данных
  /// не истекают: помощник — доверенное лицо гида, его правки не откатываются, гид может их исправить, снять роль
  /// или убрать человека из поездки [Решено 05.12.2026]. Кнопки у снятого помощника прячет интерфейс (текущие роли).
  /// Правило зависит только от набора записей о ролях, а не от порядка прихода и не от часов телефонов.
  Future<bool> _privAt(DatabaseExecutor tx, SyncEvent e) async => (await _rolesTx(tx, e.tripId)).everDevice(e.device);

  /// Действие только для гида и помощников (в поездке; в группах и личных чатах — для всех).
  Future<bool> _staffOk(DatabaseExecutor tx, SyncEvent e) async => await _kindOf(tx, e.tripId) != 0 || await _privAt(tx, e);

  /// Телефон участника [memberId] (null — участник без телефона или неизвестен).
  Future<String?> _devOf(DatabaseExecutor tx, String tripId, Object? memberId) async {
    if (memberId is! String) return null;
    return (await tx.query('members', columns: ['device'], where: 'id = ? AND trip_id = ?', whereArgs: [memberId, tripId])).firstOrNull?['device']
        as String?;
  }

  /// Участник [memberId] — это сам телефон записи (или участник без телефона: ребёнок, ещё не вступивший).
  Future<bool> _ownMember(DatabaseExecutor tx, SyncEvent e, Object? memberId) async {
    final d = await _devOf(tx, e.tripId, memberId);
    return d == null || d == e.device;
  }

  /// Удаление/правка чужого объекта: автор [authorDevice], иначе гид или помощник.
  Future<bool> _authorOr(DatabaseExecutor tx, SyncEvent e, String? authorDevice) async =>
      authorDevice == e.device || await _privAt(tx, e);

  /// Ничья по времени решается id записи — одинаково на всех телефонах. true — запись [e] новее (ts, id).
  static bool _newer(SyncEvent e, int? oldTs, String? oldId) {
    final t = oldTs ?? 0;
    if (e.ts != t) return e.ts > t;
    return e.id.compareTo(oldId ?? '') > 0;
  }

  /// Вернуть участников, удалённых записью member.del, если на них появились траты или переводы
  /// (результат не зависит от того, что пришло раньше — удаление или трата).
  Future<void> _resurrect(DatabaseExecutor tx, String tripId, {Iterable<String?> members = const [], Iterable<String?> wallets = const []}) async {
    final ms = {for (final m in members) if (m != null) m};
    final ws = {for (final w in wallets) if (w != null) w};
    if (ms.isEmpty && ws.isEmpty) return;
    final dels = await tx.query('events', where: "trip_id = ? AND type = 'member.del' AND (st IS NULL OR st = 0)", whereArgs: [tripId]);
    for (final r in dels) {
      final ev = SyncEvent.fromRow(r);
      final mid = ev.data['member'] as String?;
      if (mid == null) continue;
      final w = await _walletOfMember(tx, tripId, mid);
      if (!ms.contains(mid) && !(w != null && ws.contains(w))) continue;
      if (!await _isDeleted(tx, mid)) continue;
      await tx.delete('deleted', where: 'id = ?', whereArgs: [mid]);
      await tx.update('events', {'st': EvSt.pending}, where: "trip_id = ? AND type = 'member.del' AND data LIKE ?", whereArgs: [tripId, '%$mid%']);
      await tx.delete('messages', where: 'id = ?', whereArgs: ['m-del-$mid']);
      await _replay(tx, tripId, 'member', (x) => x['id'] == mid);
      await _replay(tx, tripId, 'ident', (x) => x['member'] == mid);
    }
  }

  /// Запомнить телефон убранного участника (kv `gone_dev:<поездка>`): [replace] — телефон из строки участника на момент
  /// удаления (главнее), иначе — из записи, пришедшей после удаления (только если телефона ещё нет).
  Future<void> _noteGone(DatabaseExecutor tx, String tripId, String mid, String? device, {bool replace = false}) async {
    if (device == null) return;
    final k = 'gone_dev:$tripId';
    final raw = (await tx.query('kv', where: 'k = ?', whereArgs: [k])).firstOrNull?['v'] as String?;
    final g = raw == null ? <String, dynamic>{} : (jsonDecode(raw) as Map).cast<String, dynamic>();
    if (g[mid] == device || (!replace && g[mid] != null)) return;
    g[mid] = device;
    await tx.insert('kv', {'k': k, 'v': jsonEncode(g)}, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<String?> _walletOfMember(DatabaseExecutor tx, String tripId, String mid) async {
    final row = (await tx.query('members', columns: ['wallet_id'], where: 'id = ?', whereArgs: [mid])).firstOrNull;
    if (row != null) return row['wallet_id'] as String?;
    for (final r in await tx.query('events', columns: ['type', 'data'], where: "trip_id = ? AND type IN ('member', 'ident') AND data LIKE ?", whereArgs: [tripId, '%$mid%'])) {
      try {
        final d = jsonDecode(r['data'] as String) as Map;
        if (r['type'] == 'member' && d['id'] == mid) return d['wallet_id'] as String?;
        if (r['type'] == 'ident' && d['member'] == mid && d['wallet'] is Map) return (d['wallet'] as Map)['id'] as String?;
      } catch (_) {}
    }
    return null;
  }

  /// Участник «в деле»: платил, есть доля в трате или перевод — из участников его не убираем.
  Future<bool> _memberUsed(DatabaseExecutor tx, String tripId, String mid) async {
    if ((await tx.rawQuery('SELECT 1 FROM expenses WHERE trip_id = ? AND payer_id = ? LIMIT 1', [tripId, mid])).isNotEmpty) return true;
    final w = await _walletOfMember(tx, tripId, mid);
    if (w == null) return false;
    // общий кошелёк семьи: доли считаются на кошелёк — пока в нём есть другие, участник не «в деле» сам
    final others = await tx.rawQuery('SELECT 1 FROM members WHERE trip_id = ? AND wallet_id = ? AND id != ? LIMIT 1', [tripId, w, mid]);
    if (others.isNotEmpty) return false;
    if ((await tx.rawQuery(
            'SELECT 1 FROM expense_parts p JOIN expenses x ON x.id = p.expense_id WHERE x.trip_id = ? AND p.wallet_id = ? AND p.cents != 0 LIMIT 1', [tripId, w]))
        .isNotEmpty) {
      return true;
    }
    return (await tx.rawQuery('SELECT 1 FROM transfers WHERE trip_id = ? AND (from_wallet = ? OR to_wallet = ?) LIMIT 1', [tripId, w, w])).isNotEmpty;
  }

  /// Пересчитать завершение поездки по журналу: побеждает самое раннее завершение гида после последней отмены
  /// (отмена — гидом в течение суток после завершения). Не зависит от порядка прихода записей.
  Future<void> _recomputeFinish(DatabaseExecutor tx, String tripId) async {
    final fins = <SyncEvent>[], unf = <SyncEvent>[];
    for (final r in await tx.query('events', where: "trip_id = ? AND type IN ('trip.finish', 'trip.unfinish') AND (st IS NULL OR st != ${EvSt.future})", whereArgs: [tripId], orderBy: 'ts ASC, id ASC')) {
      final e = SyncEvent.fromRow(r);
      if (!await _staffOk(tx, e)) continue;
      (e.type == 'trip.finish' ? fins : unf).add(e);
    }
    var cut = -1;
    for (final u in unf) {
      if (fins.any((f) => f.ts <= u.ts && u.ts - f.ts <= 86400000)) cut = u.ts;
    }
    final win = fins.where((f) => f.ts > cut).firstOrNull;
    await tx.update('trips', {'finished_at': win?.ts ?? 0, 'finished_by': win?.data['name']}, where: 'id = ?', whereArgs: [tripId]);
  }

  /// Строка «возврат отменён»: одна на перевод (id `m-del-<перевод>`), при нескольких отменах — текст самой ранней
  /// (время, затем текст) — одинаково на всех телефонах при любом порядке прихода.
  Future<void> _transferDelLine(DatabaseExecutor tx, SyncEvent e, String transferId) async {
    final text = e.data['text'] as String?;
    if (text == null || text.isEmpty) return;
    final lid = 'm-del-$transferId';
    final old = (await tx.query('messages', columns: ['text', 'created'], where: 'id = ?', whereArgs: [lid])).firstOrNull;
    if (old == null) {
      await _sysLine(tx, lid, e, text);
      return;
    }
    final ots = (old['created'] as int?) ?? 0;
    if (e.ts < ots || (e.ts == ots && text.compareTo('${old['text']}') < 0)) {
      await tx.update('messages', {'text': text, 'created': e.ts}, where: 'id = ?', whereArgs: [lid]);
    }
  }

  Future<void> _sysLine(DatabaseExecutor tx, String id, SyncEvent e, String text, {int channel = 0, String? author, String? ref}) => tx.insert(
        'messages',
        Message(
          id: id,
          tripId: e.tripId,
          authorId: author,
          kind: MsgKind.system,
          text: text,
          refId: ref,
          created: DateTime.fromMillisecondsSinceEpoch(e.ts),
          channel: channel,
        ).toMap(),
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );

  /// Применение записи к таблицам. Результат одинаков при любом порядке и повторах.
  /// Возвращает состояние записи ([EvSt]): применена, отложена (нет прав или объекта — повторится), неизвестна…
  Future<int> _apply(DatabaseExecutor tx, SyncEvent e) async {
    final d = e.data;
    const ignore = ConflictAlgorithm.ignore;
    const ok = EvSt.applied, wait = EvSt.pending;
    switch (e.type) {
      case 'msg':
        final m = _cols(d, ['id', 'trip_id', 'author_id', 'kind', 'text', 'ref_id', 'created', 'channel', 'reply_to'])
          ..['trip_id'] = e.tripId
          ..['device'] = e.device;
        if (!await _isDeleted(tx, m['id'] as String) && await tx.insert('messages', m, conflictAlgorithm: ignore) > 0) {
          // правка могла прийти раньше самого сообщения — применить её сейчас
          await _replay(tx, e.tripId, 'msg.edit', (x) => x['id'] == m['id']);
        }
        // Телефон участника, о котором ещё ничего не известно, — по его тексту («слабая» привязка, dev_ts = -1):
        // настоящий владелец перебьёт её своей записью ident. Телефон, уже занятый другим участником, не привязывается.
        if (d['author_id'] != null && d['kind'] == MsgKind.text.index) {
          await tx.rawUpdate(
              'UPDATE members SET device = ?, dev_ts = -1 WHERE id = ? AND trip_id = ? AND device IS NULL AND is_me = 0 '
              'AND NOT EXISTS (SELECT 1 FROM members x WHERE x.trip_id = ? AND x.device = ?)',
              [e.device, d['author_id'], e.tripId, e.tripId, e.device]);
        }
      case 'wallet':
        await tx.insert('wallets', _cols(d, ['id', 'trip_id', 'name'])..['trip_id'] = e.tripId, conflictAlgorithm: ignore);
      case 'member':
        final m = _cols(d, ['id', 'trip_id', 'name', 'is_child', 'wallet_id', 'device', 'pub'])
          ..['is_me'] = 0
          ..['trip_id'] = e.tripId;
        // телефон в записи — только свой: чужим телефоном участника не занять (его укажет ident владельца)
        if (m['device'] != null && m['device'] != e.device) {
          m['device'] = null;
          m['pub'] = null;
        }
        if (await _isDeleted(tx, m['id'] as String)) {
          // участника уже убрали, а его телефон узнали только сейчас — запомнить (его прежние записи остаются в силе)
          await _noteGone(tx, e.tripId, m['id'] as String, m['device'] as String?);
          return ok;
        }
        if (await tx.insert('members', m, conflictAlgorithm: ignore) > 0) {
          await _replay(tx, e.tripId, 'ident', (x) => x['member'] == m['id']); // телефон и новое имя могли прийти раньше
        } else if (m['device'] != null && e.device == await _organizerTx(tx, e.tripId)) {
          // место организатора из приглашения было без телефона (в QR только «с телефоном») — его собственная запись
          // даёт телефон сразу, не дожидаясь ident: иначе гид у вступившего неизвестен и записи гида ждут
          await tx.update('members', {'device': m['device'], if (m['pub'] != null) 'pub': m['pub'], 'dev_ts': e.ts},
              where: 'id = ? AND trip_id = ? AND device IS NULL AND is_me = 0', whereArgs: [m['id'], e.tripId]);
        }
      case 'ident':
        // какой телефон (и ключ) у участника; с 0.11 — ещё имя и кошелёк: участник появится, даже если
        // его запись «member» где-то потерялась, а новое имя заменит старое везде.
        // С 1.2: только о себе (телефон в записи = телефон автора); телефон участника не перебивается чужим.
        if (d['device'] != null && d['device'] != e.device) return EvSt.rejected;
        final mid = d['member'] as String?;
        if (mid == null) return ok;
        if (await _isDeleted(tx, mid)) {
          // member.del пришёл раньше ident: телефон убранного участника всё равно запоминается — иначе его прежние
          // записи (он мог быть помощником) зависели бы от порядка прихода
          await _noteGone(tx, e.tripId, mid, e.device);
          return ok;
        }
        final w = d['wallet'];
        if (w is Map && w['id'] is String) {
          await tx.insert('wallets', {'id': w['id'], 'trip_id': e.tripId, 'name': w['name'] ?? ''}, conflictAlgorithm: ignore);
        }
        final name = d['name'] as String?;
        final before = (await tx.query('members', columns: ['device', 'pub', 'dev_ts', 'is_me'], where: 'id = ? AND trip_id = ?', whereArgs: [mid, e.tripId]))
            .firstOrNull;
        if (before == null) {
          if (name == null || name.isEmpty || w is! Map || w['id'] is! String) return ok; // участник появится своей записью
          await tx.insert(
              'members',
              {
                'id': mid,
                'trip_id': e.tripId,
                'name': name,
                'is_child': d['child'] == true ? 1 : 0,
                'wallet_id': w['id'],
                'is_me': 0,
                'device': e.device,
                'pub': d['pub'],
                'name_ts': e.ts,
                'dev_ts': e.ts,
              },
              conflictAlgorithm: ignore);
          if (d['pub'] != null) _keyEvents.add((e.tripId, mid));
        } else {
          final bDev = before['device'] as String?;
          // телефон участника закрепляется с первой записи; ключ меняет только он сам (последняя запись побеждает)
          final weak = ((before['dev_ts'] as int?) ?? 0) < 0; // привязан по тексту, а не по ident
          if (before['is_me'] == 1 && e.device != deviceId) return EvSt.rejected;
          // место занято другим телефоном: запись не действует, но и не отвергается навсегда — она хранится,
          // пересылается и пересматривается (человек сменил телефон без переноса: место освободится — привяжется)
          if (bDev != null && bDev != e.device && !weak) return wait;
          if (bDev == null || weak || e.ts >= ((before['dev_ts'] as int?) ?? 0)) {
            await tx.update('members', {'device': e.device, if (d['pub'] != null) 'pub': d['pub'], 'dev_ts': e.ts},
                where: 'id = ? AND trip_id = ?', whereArgs: [mid, e.tripId]);
            if (d['pub'] != null && d['pub'] != before['pub']) _keyEvents.add((e.tripId, mid));
          }
        }
        if (name != null && name.isNotEmpty) {
          await tx.rawUpdate('UPDATE members SET name = ?, name_ts = ? WHERE id = ? AND trip_id = ? AND (name_ts IS NULL OR name_ts < ?)',
              [name, e.ts, mid, e.tripId, e.ts]);
          // тот же телефон в других беседах — тоже новое имя
          await tx.rawUpdate('UPDATE members SET name = ?, name_ts = ? WHERE device = ? AND (name_ts IS NULL OR name_ts < ?)',
              [name, e.ts, e.device, e.ts]);
        }
      case 'avatar':
        final old = await tx.query('avatars', columns: ['ts'], where: 'device = ?', whereArgs: [e.device]);
        if (old.isNotEmpty && ((old.first['ts'] as int?) ?? 0) >= e.ts) return ok;
        await tx.insert('avatars', {'device': e.device, 'img': d['img'], 'ts': e.ts}, conflictAlgorithm: ConflictAlgorithm.replace);
        Avatars.put(e.device, d['img'] as String?);
      case 'pin':
        final id = d['id'] as String;
        if (await _isDeleted(tx, id)) return ok;
        final n = await tx.insert(
            'pins',
            {
              'id': id,
              'trip_id': e.tripId,
              'author_id': d['author'],
              'lat': d['lat'],
              'lng': d['lng'],
              'text': d['text'],
              'created': e.ts,
              'until': (d['until'] as num?)?.toInt() ?? 0,
              'device': e.device,
            },
            conflictAlgorithm: ignore);
        if (n > 0) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-$id',
              tripId: e.tripId,
              authorId: d['author'] as String?,
              kind: MsgKind.system,
              text: '📌 ${d['name'] ?? ''}: ${d['text'] ?? 'метка на карте'}',
              refId: 'pin:$id',
              created: DateTime.fromMillisecondsSinceEpoch(e.ts),
              channel: 1,
            ).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'pin.del':
        // убрать метку может её автор или гид/помощник; в «Важном» видно, кто убрал
        final id = d['id'] as String;
        final had = (await tx.query('pins', columns: ['text', 'device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (had == null) return await _isDeleted(tx, id) ? ok : wait;
        if (!await _authorOr(tx, e, had['device'] as String?)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('pins', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'ref_id = ?', whereArgs: ['pin:$id']);
        if (d['by'] != null) {
          await _sysLine(tx, 'm-${e.id}', e, '📌 ${d['by']} убрал(а) метку «${had['text']}»', channel: 1);
        }
      case 'rcpt':
        await tx.insert('receipts', {'trip_id': e.tripId, 'device': e.device, 'member_id': d['member']},
            conflictAlgorithm: ignore);
        await tx.rawUpdate(
          'UPDATE receipts SET member_id = ?, delivered = MAX(delivered, ?), read = MAX(read, ?) WHERE trip_id = ? AND device = ?',
          [d['member'], (d['d'] as num?)?.toInt() ?? 0, (d['r'] as num?)?.toInt() ?? 0, e.tripId, e.device],
        );
      case 'loc.ask' || 'dm' || 'invite.no' || 'doc.share' || 'doc.unshare' || 'doc.seen' || 'doc.lost':
        break; // обрабатывают сервисы (LocationService, DirectService, DocsService)
      case 'meeting':
        // точку сбора ставит гид или помощник; побеждает самая поздняя; «снять» — та же запись с clear
        if (!await _staffOk(tx, e)) return wait;
        final clear = d['clear'] == true;
        await tx.update(
          'trips',
          {
            'meeting_text': clear ? null : d['text'],
            'meeting_time': clear ? null : d['time'],
            'meeting_lat': clear ? null : d['lat'],
            'meeting_lng': clear ? null : d['lng'],
            'meeting_until': clear ? 0 : ((d['until'] as num?)?.toInt() ?? 0),
            'meeting_ts': e.ts,
            'meeting_dev': e.id,
          },
          where: 'id = ? AND (meeting_ts IS NULL OR meeting_ts < ? OR (meeting_ts = ? AND COALESCE(meeting_dev, \'\') < ?))',
          whereArgs: [e.tripId, e.ts, e.ts, e.id],
        );
        if (clear) {
          await _sysLine(tx, 'm-${e.id}', e, '📍 ${d['name'] ?? ''} снял(а) точку сбора', channel: 1);
          return ok;
        }
        if (d['quiet'] == true) return ok; // та же точка, только сдвинут срок (смена пояса) — без новой карточки
        await tx.insert(
          'messages',
          Message(
            id: 'm-${e.id}',
            tripId: e.tripId,
            authorId: d['author'] as String?,
            kind: MsgKind.meeting,
            text: '${d['text']} · ${d['time']}${d['lat'] != null ? ' · на карте' : ''}',
            created: DateTime.fromMillisecondsSinceEpoch(e.ts),
            channel: 1,
          ).toMap(),
          conflictAlgorithm: ignore,
        );
      case 'expense':
        final ex = _cols((d['e'] as Map).cast<String, dynamic>(), [
          'id', 'title', 'category', 'amount_cents', 'currency', //
          'rate', 'trip_cents', 'payer_id', 'mode', 'created',
        ])
          ..['trip_id'] = e.tripId
          ..['device'] = e.device;
        final id = ex['id'] as String;
        if (await _isDeleted(tx, id)) return ok;
        // кто записал трату (не путать с плательщиком): участник телефона-автора
        ex['author_id'] = d['author'] ??
            (await tx.query('members', columns: ['id'], where: 'trip_id = ? AND device = ?', whereArgs: [e.tripId, e.device], limit: 1)).firstOrNull?['id'];
        final n = await tx.insert('expenses', ex, conflictAlgorithm: ignore);
        if (n == 0) return ok;
        for (final entry in (d['p'] as Map).entries) {
          await tx.insert('expense_parts', {'expense_id': id, 'wallet_id': entry.key, 'cents': entry.value});
        }
        await _resurrect(tx, e.tripId, members: [ex['payer_id'] as String?], wallets: [for (final k in (d['p'] as Map).keys) '$k']);
        // строка чата — до правок, пришедших раньше траты: они обновят её название и плательщика
        await tx.insert(
          'messages',
          Message(
            id: 'm-$id',
            tripId: e.tripId,
            authorId: ex['payer_id'] as String?,
            kind: MsgKind.expense,
            text: ex['title'] as String,
            refId: id,
            created: DateTime.fromMillisecondsSinceEpoch(ex['created'] as int),
          ).toMap(),
          conflictAlgorithm: ignore,
        );
        await _replay(tx, e.tripId, 'expense.edit', (x) => x['id'] == id);
        await _replay(tx, e.tripId, 'expense.edit2', (x) => x['id'] == id);
      case 'expense.edit' || 'expense.edit2':
        // правка долей (выбывание, запись) или траты целиком: автор, плательщик, гид или помощник.
        // Две независимые отметки «последняя побеждает»: суммы и доли (edit_ts — обе записи) и «описание» —
        // название, категория, плательщик, валюта (edit2_ts — только правка целиком). Правка долей не затирает
        // более раннюю правку названия, в каком бы порядке они ни пришли.
        final id = d['id'] as String;
        final row = (await tx.query('expenses',
                columns: ['edit_ts', 'edit_dev', 'edit2_ts', 'edit2_dev', 'device', 'payer_id'], where: 'id = ?', whereArgs: [id]))
            .firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (row['device'] != e.device && await _devOf(tx, e.tripId, row['payer_id']) != e.device && !await _privAt(tx, e)) return wait;
        final full = e.type == 'expense.edit2';
        final upd = <String, Object?>{};
        if (full && _newer(e, row['edit2_ts'] as int?, row['edit2_dev'] as String?)) {
          upd['edit2_ts'] = e.ts;
          upd['edit2_dev'] = e.id;
          for (final k in const ['title', 'category', 'payer_id', 'currency']) {
            if (d[k] != null) upd[k] = d[k];
          }
          await tx.update('messages', {if (d['title'] != null) 'text': d['title'], if (d['payer_id'] != null) 'author_id': d['payer_id']},
              where: 'ref_id = ? AND trip_id = ?', whereArgs: [id, e.tripId]);
        }
        if (_newer(e, row['edit_ts'] as int?, row['edit_dev'] as String?)) {
          upd['edit_ts'] = e.ts;
          upd['edit_dev'] = e.id;
          for (final k in const ['trip_cents', 'amount_cents', 'rate', 'mode']) {
            if (d[k] != null) upd[k] = d[k];
          }
          if (d['p'] is Map) {
            await tx.delete('expense_parts', where: 'expense_id = ?', whereArgs: [id]);
            for (final entry in (d['p'] as Map).entries) {
              await tx.insert('expense_parts', {'expense_id': id, 'wallet_id': entry.key, 'cents': entry.value});
            }
          }
        }
        if (upd.isEmpty) return ok;
        await tx.update('expenses', upd, where: 'id = ?', whereArgs: [id]);
        await _resurrect(tx, e.tripId, members: [d['payer_id'] as String?], wallets: [if (d['p'] is Map) for (final k in (d['p'] as Map).keys) '$k']);
      case 'expense.del':
        final id = d['id'] as String;
        final row = (await tx.query('expenses', columns: ['device', 'payer_id'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (row['device'] != e.device && await _devOf(tx, e.tripId, row['payer_id']) != e.device && !await _privAt(tx, e)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('expense_parts', where: 'expense_id = ?', whereArgs: [id]);
        await tx.delete('expenses', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'ref_id = ?', whereArgs: [id]);
      case 'transfer':
        final t = _cols((d['t'] as Map).cast<String, dynamic>(), ['id', 'from_wallet', 'to_wallet', 'cents', 'created'])
          ..['trip_id'] = e.tripId
          ..['device'] = e.device;
        if (await _isDeleted(tx, t['id'] as String)) return ok;
        // «Вернул» записывает должник или получатель (телефон участника из кошелька перевода) либо гид/помощник
        if (await _kindOf(tx, e.tripId) == 0 && !await _privAt(tx, e)) {
          final side = await tx.rawQuery('SELECT 1 FROM members WHERE trip_id = ? AND device = ? AND wallet_id IN (?, ?) LIMIT 1',
              [e.tripId, e.device, t['from_wallet'], t['to_wallet']]);
          if (side.isEmpty) return wait;
        }
        final n = await tx.insert('transfers', t, conflictAlgorithm: ignore);
        final text = d['text'] as String?;
        if (n > 0) await _resurrect(tx, e.tripId, wallets: [t['from_wallet'] as String?, t['to_wallet'] as String?]);
        if (n > 0 && text != null) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-${t['id']}',
              tripId: e.tripId,
              kind: MsgKind.system,
              text: text,
              created: DateTime.fromMillisecondsSinceEpoch(t['created'] as int),
            ).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'transfer.del':
        // отмена возврата: автор, участник перевода (его кошелёк) или гид/помощник
        final id = d['id'] as String;
        final row = (await tx.query('transfers', where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) {
          if (!await _isDeleted(tx, id)) return wait;
          await _transferDelLine(tx, e, id); // вторая отмена того же перевода: строка одна, текст — самой ранней
          return ok;
        }
        final side = await tx.rawQuery('SELECT 1 FROM members WHERE trip_id = ? AND device = ? AND wallet_id IN (?, ?) LIMIT 1',
            [e.tripId, e.device, row['from_wallet'], row['to_wallet']]);
        if (row['device'] != e.device && side.isEmpty && !await _privAt(tx, e)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('transfers', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'id = ?', whereArgs: ['m-$id']);
        await _transferDelLine(tx, e, id);
      case 'plan':
        // план ведут гид и помощники
        if (!await _staffOk(tx, e)) return wait;
        final i = _cols((d['i'] as Map).cast<String, dynamic>(), ['id', 'day', 'time', 'title', 'done', 'lat', 'lng', 'at', 'note', 'link', 'files'])
          ..['trip_id'] = e.tripId;
        if (i['files'] is List) i['files'] = jsonEncode(i['files']);
        if (!await _isDeleted(tx, i['id'] as String) && await tx.insert('plan_items', {...i, 'done_ts': 0}, conflictAlgorithm: ignore) > 0) {
          await _replay(tx, e.tripId, 'plan.done', (x) => x['id'] == i['id']); // галочка могла прийти раньше пункта
          await _replay(tx, e.tripId, 'plan.edit', (x) => x['id'] == i['id']); // и правка тоже
        }
      case 'plan.edit':
        // правка пункта: по каждому полю побеждает последняя (правки разных полей не теряют друг друга)
        final id = d['id'] as String;
        final row = (await tx.query('plan_items', columns: ['edit_f', 'edit_ts'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (!await _staffOk(tx, e)) return wait;
        Map stamps;
        try {
          stamps = row['edit_f'] is String ? jsonDecode(row['edit_f'] as String) as Map : {};
        } catch (_) {
          stamps = {};
        }
        // отметок по полям нет — правка из 1.1 (одна отметка на весь пункт); иначе поле без отметки не правилось ни разу
        final legacyTs = row['edit_f'] is String ? 0 : ((row['edit_ts'] as int?) ?? 0);
        final upd = <String, Object?>{};
        for (final k in const ['day', 'time', 'title', 'lat', 'lng', 'at', 'note', 'link', 'files']) {
          if (!d.containsKey(k)) continue;
          final s = stamps[k];
          final oldTs = s is List ? (s[0] as num).toInt() : legacyTs;
          final oldId = s is List ? '${s[1]}' : '';
          if (!_newer(e, oldTs, oldId)) continue;
          upd[k] = k == 'files' ? (d[k] is String ? d[k] : jsonEncode(d[k] ?? const [])) : d[k];
          stamps[k] = [e.ts, e.id];
        }
        if (upd.isEmpty) return ok;
        upd['edit_f'] = jsonEncode(stamps);
        final prevTs = (row['edit_ts'] as int?) ?? 0;
        upd['edit_ts'] = e.ts > prevTs ? e.ts : prevTs;
        await tx.update('plan_items', upd, where: 'id = ?', whereArgs: [id]);
      case 'plan.done':
        // галочку ставят гид и помощники; побеждает последняя отметка
        final id = d['id'] as String;
        if (!await _staffOk(tx, e)) return wait;
        await tx.update('plan_items', {'done': d['done'] == true ? 1 : 0, 'done_ts': e.ts, 'done_dev': e.id},
            where: 'id = ? AND (done_ts IS NULL OR done_ts < ? OR (done_ts = ? AND COALESCE(done_dev, \'\') < ?))', whereArgs: [id, e.ts, e.ts, e.id]);
      case 'plan.del':
        if (!await _staffOk(tx, e)) return wait;
        await tx.insert('deleted', {'id': d['id'], 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('plan_items', where: 'id = ?', whereArgs: [d['id']]);
      case 'call':
        final callN = await tx.insert(
          'messages',
          Message(
            id: 'm-${e.id}',
            tripId: e.tripId,
            authorId: d['by'] as String?,
            kind: MsgKind.system,
            text: '📞 ${d['name'] ?? ''} ${d['video'] == true ? 'начал(а) видеозвонок' : 'начал(а) звонок'} · нажмите, чтобы присоединиться',
            refId: 'call:${d['room']}:${d['video'] == true ? 1 : 0}',
            created: DateTime.fromMillisecondsSinceEpoch(e.ts),
          ).toMap(),
          conflictAlgorithm: ignore,
        );
        // «звонок завершён» мог прийти раньше самого звонка
        if (callN > 0) await _replay(tx, e.tripId, 'call.end', (x) => x['room'] == d['room']);
      case 'trip.avatar':
        // общая аватарка чата (ставит создатель / гид; в личном чате — любой): последняя смена побеждает
        if (await _kindOf(tx, e.tripId) != 1 && !await _privAt(tx, e)) return wait;
        final img = (d['img'] as String?)?.isEmpty ?? true ? null : d['img'];
        await tx.rawUpdate(
            'UPDATE trips SET avatar = ?, avatar_ts = ?, avatar_dev = ? WHERE id = ? AND (avatar_ts IS NULL OR avatar_ts < ? OR (avatar_ts = ? AND COALESCE(avatar_dev, \'\') < ?))',
            [img, e.ts, e.id, e.tripId, e.ts, e.ts, e.id]);
        await _sysLine(tx, 'm-${e.id}', e, '🖼 ${d['name'] ?? ''} ${img == null ? 'убрал(а)' : 'сменил(а)'} фото чата');
      case 'sos':
        await tx.insert(
            'sos',
            {
              'id': d['id'],
              'trip_id': e.tripId,
              'member_id': d['member'],
              'device': e.device,
              'name': d['name'],
              'lat': d['lat'],
              'lng': d['lng'],
              'acc': d['acc'],
              'battery': d['battery'],
              'ts': e.ts,
            },
            conflictAlgorithm: ignore);
        await _sysLine(tx, 'm-${e.id}', e, '🆘 ${d['name'] ?? ''}: SOS!${d['lat'] != null ? ' · на карте' : ''}',
            channel: 1, author: d['member'] as String?, ref: 'sos:${d['id']}');
        await _replay(tx, e.tripId, 'sos.end', (x) => x['id'] == d['id']);
        await _replay(tx, e.tripId, 'sos.loc', (x) => x['id'] == d['id']);
      case 'sos.end':
        final n = await tx.update('sos', {'ended': e.ts}, where: 'id = ? AND (ended IS NULL OR ended = 0)', whereArgs: [d['id']]);
        if (n > 0) await _sysLine(tx, 'm-${e.id}', e, '✅ ${d['name'] ?? ''}: тревога снята — всё в порядке', channel: 1);
      case 'member.del':
        // убрать участника: сам (вышел), кто его добавил, гид или помощник. Платил, есть доля или перевод —
        // остаётся (решает весь журнал: трата, пришедшая позже, вернёт его — см. _resurrect).
        final mid = d['member'] as String?;
        if (mid == null) return ok;
        if (await _isDeleted(tx, mid)) return ok;
        final row = (await tx.query('members', columns: ['device', 'is_me'], where: 'id = ? AND trip_id = ?', whereArgs: [mid, e.tripId])).firstOrNull;
        if (row == null) return wait; // участника ещё нет — дождаться его записи
        final adder = (await tx.query('events', columns: ['device', 'data'], where: "trip_id = ? AND type = 'member' AND data LIKE ?", whereArgs: [e.tripId, '%$mid%']))
            .where((r) {
              try {
                return (jsonDecode(r['data'] as String) as Map)['id'] == mid;
              } catch (_) {
                return false;
              }
            })
            .map((r) => r['device'] as String)
            .toSet();
        if (row['device'] != e.device && !adder.contains(e.device) && !await _privAt(tx, e)) return wait;
        if (await _memberUsed(tx, e.tripId, mid)) return wait;
        await _noteGone(tx, e.tripId, mid, row['device'] as String?, replace: true);
        await tx.insert('deleted', {'id': mid, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('members', where: 'id = ? AND trip_id = ? AND is_me = 0', whereArgs: [mid, e.tripId]);
        // одна строка на участника, сколько бы телефонов ни прислали удаление (отказ видят все)
        if (d['text'] != null) await _sysLine(tx, 'm-del-$mid', e, d['text'] as String);
      case 'trip.finish' || 'trip.unfinish':
        // завершить у всех / вернуть (в течение суток) — гид или помощник
        if (!await _staffOk(tx, e)) return wait;
        await _recomputeFinish(tx, e.tripId);
        if (e.type == 'trip.finish') {
          await _sysLine(tx, 'm-${e.id}', e, '🏁 ${d['name'] ?? ''} завершил(а) поездку. День на фото — потом фотокнига', channel: 1);
        } else {
          await _sysLine(tx, 'm-${e.id}', e, '↩️ ${d['name'] ?? ''} вернул(а) поездку — она снова идёт', channel: 1);
        }
      case 'call.end':
        // звонок закончился: строка в чате «Пропущенный звонок · перезвонить» вместо «войти»
        final room = d['room'] as String?;
        if (room == null) return ok;
        final rows = await tx.query('messages', where: 'trip_id = ? AND ref_id LIKE ?', whereArgs: [e.tripId, 'call:$room:%']);
        for (final r in rows) {
          final parts = (r['ref_id'] as String).split(':');
          final video = parts.length > 2 && parts[2] == '1';
          final who = r['text'] as String;
          final name = who.replaceFirst('📞 ', '').split(' начал(а)').first.trim();
          final text = d['declined'] == true
              ? '📞 Звонок отклонён'
              : d['missed'] == true
                  ? '📞 Пропущенный ${video ? 'видеозвонок' : 'звонок'}${name.isEmpty ? '' : ' от $name'}'
                  : '📞 ${video ? 'Видеозвонок' : 'Звонок'} завершён';
          await tx.update('messages', {'ref_id': 'callx:$room:${video ? 1 : 0}${d['missed'] == true ? ':missed' : ''}', 'text': text}, where: 'id = ?', whereArgs: [r['id']]);
        }
      case 'pack.add':
        if (await _isDeleted(tx, d['id'] as String)) return ok;
        await tx.insert('pack_items', {'id': d['id'], 'trip_id': e.tripId, 'text': d['text'], 'each': d['each'] == false ? 0 : 1,
          'author_id': d['author'], 'created': e.ts, 'device': e.device}, conflictAlgorithm: ignore);
      case 'pack.del':
        final id = d['id'] as String;
        final row = (await tx.query('pack_items', columns: ['device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (!await _authorOr(tx, e, row['device'] as String?)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('pack_items', where: 'id = ?', whereArgs: [id]);
        await tx.delete('pack_checks', where: 'item_id = ?', whereArgs: [id]);
      case 'pack.check':
        // своя галочка (или за ребёнка без телефона): последняя по времени побеждает; может прийти раньше самой вещи
        if (!await _ownMember(tx, e, d['member']) && !await _privAt(tx, e)) return EvSt.rejected;
        final old = (await tx.query('pack_checks', where: 'item_id = ? AND member_id = ?', whereArgs: [d['item'], d['member']])).firstOrNull;
        if (old != null && !_newer(e, old['ts'] as int?, old['dev'] as String?)) return ok;
        await tx.insert('pack_checks',
            {'item_id': d['item'], 'member_id': d['member'], 'trip_id': e.tripId, 'done': d['done'] == true ? 1 : 0, 'ts': e.ts, 'dev': e.id},
            conflictAlgorithm: ConflictAlgorithm.replace);
      case 'booking':
        // бронь: создаёт любой, правит автор или гид/помощник; последняя правка побеждает
        final id = d['id'] as String;
        if (await _isDeleted(tx, id)) return ok;
        final old = (await tx.query('bookings', columns: ['ts', 'ev', 'device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (old != null) {
          if (old['device'] != null && old['device'] != e.device && !await _privAt(tx, e)) return wait;
          if (!_newer(e, old['ts'] as int?, old['ev'] as String?)) return ok;
        }
        await tx.insert('bookings', {...Booking.fromJson(d).toRow(), 'trip_id': e.tripId, 'ts': e.ts, 'ev': e.id, 'device': old?['device'] ?? e.device},
            conflictAlgorithm: ConflictAlgorithm.replace);
      case 'booking.del':
        final id = d['id'] as String;
        final row = (await tx.query('bookings', columns: ['device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (!await _authorOr(tx, e, row['device'] as String?)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('bookings', where: 'id = ?', whereArgs: [id]);
      case 'media':
        final m = Media.fromMap({...d, 'trip_id': e.tripId});
        if (await _isDeleted(tx, m.id)) return ok;
        final n = await tx.insert('media', {...m.toMap(), 'device': e.device}, conflictAlgorithm: ignore);
        if (n == 0) return ok;
        if (m.channel == mediaAlbumOnly) return ok; // фото, добавленное само из галереи, — только в альбом, без строки в чате
        await tx.insert(
          'messages',
          Message(
            id: 'm-${m.id}',
            tripId: e.tripId,
            authorId: m.authorId,
            kind: MsgKind.text,
            text: m.caption == null || m.caption!.isEmpty ? m.label : '${m.label} · ${m.caption}',
            refId: 'media:${m.id}',
            created: m.created,
            channel: m.channel,
          ).toMap()
            ..['device'] = e.device,
          conflictAlgorithm: ignore,
        );
      case 'msg.edit':
        // правит только автор (его телефон); побеждает последняя правка
        final row = (await tx.query('messages', columns: ['device', 'author_id'], where: 'id = ?', whereArgs: [d['id']])).firstOrNull;
        if (row == null) return await _isDeleted(tx, d['id'] as String) ? ok : wait;
        if ((row['device'] ?? e.device) != e.device || row['author_id'] != d['author']) return EvSt.rejected;
        await tx.update('messages', {'text': d['text'], 'edited': e.ts}, where: 'id = ? AND (edited IS NULL OR edited < ?)', whereArgs: [d['id'], e.ts]);
      case 'msg.del':
        // удаляет автор (его телефон) или гид/помощник; удаление раньше сообщения — ждёт его и проверяет автора
        final id = d['id'] as String;
        final row = (await tx.query('messages', columns: ['device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (!await _authorOr(tx, e, row['device'] as String?)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('messages', where: 'id = ?', whereArgs: [id]);
        await tx.delete('reactions', where: 'msg_id = ?', whereArgs: [id]);
      case 'react':
        if (!await _ownMember(tx, e, d['member'])) return EvSt.rejected;
        final emoji = (d['e'] as String?) ?? '';
        final old = (await tx.query('reactions', columns: ['ts', 'dev'], where: 'msg_id = ? AND member_id = ?', whereArgs: [d['msg'], d['member']])).firstOrNull;
        if (old != null && !_newer(e, old['ts'] as int?, old['dev'] as String?)) return ok;
        // пустая реакция — «убрали», но время остаётся (чтобы старая реакция не вернулась)
        await tx.insert('reactions', {'msg_id': d['msg'], 'trip_id': e.tripId, 'member_id': d['member'], 'emoji': emoji, 'ts': e.ts, 'dev': e.id},
            conflictAlgorithm: ConflictAlgorithm.replace);
      case 'poll':
        final id = d['id'] as String;
        if (await _isDeleted(tx, id)) return ok;
        final n = await tx.insert(
            'polls',
            {
              'id': id,
              'trip_id': e.tripId,
              'author_id': d['author'],
              'question': d['q'],
              'options': jsonEncode(d['o']),
              'multi': d['multi'] == true ? 1 : 0,
              'created': (d['created'] as num?)?.toInt() ?? e.ts,
            },
            conflictAlgorithm: ignore);
        if (n == 0) return ok;
        await tx.insert(
          'messages',
          Message(
            id: 'm-$id',
            tripId: e.tripId,
            authorId: d['author'] as String?,
            kind: MsgKind.text,
            text: '📊 ${d['q']}',
            refId: 'poll:$id',
            created: DateTime.fromMillisecondsSinceEpoch((d['created'] as num?)?.toInt() ?? e.ts),
            channel: (d['channel'] as num?)?.toInt() ?? 0,
          ).toMap()
            ..['device'] = e.device,
          conflictAlgorithm: ignore,
        );
      case 'vote':
        if (!await _ownMember(tx, e, d['member'])) return EvSt.rejected;
        final old = (await tx.query('votes', columns: ['ts', 'dev'], where: 'poll_id = ? AND member_id = ?', whereArgs: [d['poll'], d['member']])).firstOrNull;
        if (old != null && !_newer(e, old['ts'] as int?, old['dev'] as String?)) return ok;
        await tx.insert('votes', {'poll_id': d['poll'], 'trip_id': e.tripId, 'member_id': d['member'], 'choices': jsonEncode(d['c'] ?? []), 'ts': e.ts, 'dev': e.id},
            conflictAlgorithm: ConflictAlgorithm.replace);
      case 'arrived':
        if (!await _ownMember(tx, e, d['member'])) return EvSt.rejected;
        final n = await tx.insert('arrivals', {'trip_id': e.tripId, 'member_id': d['member'], 'mkey': d['key'], 'ts': e.ts},
            conflictAlgorithm: ignore);
        if (n > 0) await _sysLine(tx, 'm-${e.id}', e, '📍 ${d['name'] ?? ''} на месте', channel: 1);
      case 'media.del':
        final id = d['id'] as String;
        final row = (await tx.query('media', columns: ['device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null) return await _isDeleted(tx, id) ? ok : wait;
        if (!await _authorOr(tx, e, row['device'] as String?)) return wait;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        for (final f in await tx.query('media_files', where: 'media_id = ?', whereArgs: [id])) {
          try {
            File(f['path'] as String).deleteSync();
          } catch (_) {}
        }
        await tx.delete('media_files', where: 'media_id = ?', whereArgs: [id]);
        await tx.delete('media', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'ref_id = ?', whereArgs: ['media:$id']);
      case 'obj':
        if (!await _objAllowed(tx, e)) return wait;
        final id = d['id'] as String;
        final old = (await tx.query('objs', columns: ['ts', 'device'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        final newer = old == null ||
            e.ts > (old['ts'] as int) ||
            (e.ts == old['ts'] && e.device.compareTo(old['device'] as String? ?? '') > 0);
        if (newer) {
          await tx.insert(
              'objs',
              {
                'id': id,
                'trip_id': e.tripId,
                'kind': d['kind'],
                'data': jsonEncode(d['data'] ?? const {}),
                'ts': e.ts,
                'device': e.device,
                'del': d['del'] == true ? 1 : 0,
              },
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      case 'role':
        break; // роли считаются из журнала (roles()), чтобы чужая запись не перебила права гида
      case 'loc.ans':
        // ответ на «Где ты?»: показал или отказался — видно в чате
        await _sysLine(tx, 'm-${e.id}', e, d['ok'] == true ? '📍 ${d['name'] ?? ''} показал(а) своё место' : '📍 ${d['name'] ?? ''} не стал(а) показывать место', channel: 1);
      case 'sos.loc':
        // место того, кто поднял тревогу без GPS, пришло позже (или обновилось) — только от него самого
        final sr = await tx.query('sos', columns: ['device', 'ts'], where: 'id = ?', whereArgs: [d['id']]);
        if (sr.isEmpty) break; // тревога ещё не пришла — повторится вместе с ней (_replay)
        if (sr.first['device'] == e.device && d['lat'] is num && d['lng'] is num) {
          await tx.update('sos', {'lat': d['lat'], 'lng': d['lng'], 'acc': d['acc'], if (d['battery'] != null) 'battery': d['battery']},
              where: 'id = ?', whereArgs: [d['id']]);
        }
      default:
        debugPrint('sync: неизвестный тип записи ${e.type} — применится после обновления приложения');
        return EvSt.unknown;
    }
    return ok;
  }

  /// Общие объекты: что ведут гид и помощники (распределение, анкеты, запись, сборы, памятки, дни, треки, билеты…),
  /// а что — сам участник о себе (ответ, запись на активность, отметка «сдал», выбывание, «билет получил»).
  /// `mark` — строка гида и отметки старта/финиша (от них зависит пояс поездки) — тоже только штаб.
  static const _staffKinds = {'alloc', 'form', 'signup', 'fund', 'memo', 'day', 'tz', 'track', 'tkt', 'spay', 'mark'};

  Future<bool> _objAllowed(DatabaseExecutor tx, SyncEvent e) async {
    final d = e.data;
    final kind = d['kind'] as String? ?? '';
    if (await _kindOf(tx, e.tripId) != 0) return true;
    if (_staffKinds.contains(kind)) return _privAt(tx, e);
    if (await _privAt(tx, e)) return true;
    if (kind == 'tgot') {
      // «билет получен» — только телефон получателя этого билета (поле `to` билета); билета ещё нет — ждём его
      final tid = (d['data'] as Map?)?['t'] ?? ('${d['id']}'.startsWith('tg:') ? '${d['id']}'.substring(3) : null);
      if (tid is! String) return false;
      final t = (await tx.query('objs', columns: ['data', 'del'], where: 'id = ? AND trip_id = ?', whereArgs: [tid, e.tripId])).firstOrNull;
      if (t == null || t['del'] == 1) return false;
      try {
        final to = (jsonDecode(t['data'] as String) as Map)['to'];
        return to is String && await _devOf(tx, e.tripId, to) == e.device;
      } catch (_) {
        return false;
      }
    }
    // о себе: участник в данных (или в прежней версии объекта при удалении) — это сам телефон
    Object? member = (d['data'] as Map?)?['member'];
    if (member == null && d['del'] == true) {
      final old = (await tx.query('objs', columns: ['data'], where: 'id = ?', whereArgs: [d['id']])).firstOrNull;
      if (old == null) return false; // удалять ещё нечего — подождём сам объект
      try {
        member = (jsonDecode(old['data'] as String) as Map)['member'];
      } catch (_) {}
    }
    if (member == null) return true;
    return _ownMember(tx, e, member);
  }

  // ---------- личное: ключи, отметки, контакты ----------

  /// Записать в беседу событие от своего имени (служебные: ident, rcpt, dm).
  Future<SyncEvent> emitEvent(String tripId, String type, Map<String, dynamic> data) async {
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async => evs.add(await _emit(tx, tripId, type, data)));
    _published(evs);
    return evs.first;
  }

  Future<List<Receipt>> receipts(String tripId) async {
    final r = await _db.query('receipts', where: 'trip_id = ?', whereArgs: [tripId]);
    return [
      for (final x in r)
        Receipt(x['device'] as String, x['member_id'] as String?, (x['delivered'] as int?) ?? 0, (x['read'] as int?) ?? 0),
    ];
  }

  /// Время самой старой своей записи в беседе, которая ещё никуда не ушла (null — всё ушло).
  Future<int?> oldestUnsent(String tripId) async {
    final r = await _db.rawQuery(
        'SELECT MIN(ts) AS m FROM events WHERE trip_id = ? AND device = ? AND (sent = 0 OR sent IS NULL)', [tripId, deviceId]);
    return r.first['m'] as int?;
  }

  /// Время последнего чужого сообщения в канале (для «прочитано» и счётчика «Важного»).
  Future<int> lastForeignMessage(String tripId, {int? channel}) async {
    final me = (await _db.query('members', columns: ['id'], where: 'trip_id = ? AND is_me = 1', whereArgs: [tripId]))
        .firstOrNull?['id'] as String?;
    final r = await _db.rawQuery(
      'SELECT MAX(created) AS m FROM messages WHERE trip_id = ? AND kind != ${MsgKind.system.index} '
      'AND (author_id IS NULL OR author_id != ?)${channel == null ? '' : ' AND channel = $channel'}',
      [tripId, me ?? ''],
    );
    return (r.first['m'] as int?) ?? 0;
  }

  /// Сколько непрочитанных «Важных» от других.
  Future<int> unreadImportant(String tripId) async {
    final seen = int.tryParse(await getSetting('seen_imp:$tripId') ?? '') ?? 0;
    final me = (await _db.query('members', columns: ['id'], where: 'trip_id = ? AND is_me = 1', whereArgs: [tripId]))
        .firstOrNull?['id'] as String?;
    final r = await _db.rawQuery(
      'SELECT COUNT(*) AS c FROM messages WHERE trip_id = ? AND channel = 1 AND created > ? '
      'AND (author_id IS NULL OR author_id != ?)',
      [tripId, seen, me ?? ''],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> markImportantSeen(String tripId) async {
    final last = await lastForeignMessage(tripId, channel: 1);
    final seen = int.tryParse(await getSetting('seen_imp:$tripId') ?? '') ?? 0;
    if (last <= seen) return; // нечего отмечать — без лишних обновлений экрана
    await setSetting('seen_imp:$tripId', '$last');
    notifyListeners();
  }

  /// Все люди из общих бесед. Написать лично можно тем, чей телефон и ключ уже известны.
  /// Себя (этот телефон, свои прежние имена) в контактах нет; один телефон — один контакт с последним именем.
  Future<List<Contact>> contacts() async {
    final mine = {for (final n in await myNames()) n.trim().toLowerCase()};
    final rows = await _db.rawQuery('''
      SELECT m.device, m.name, m.pub, m.id AS member_id, m.trip_id, m.name_ts, t.kind
      FROM members m JOIN trips t ON t.id = m.trip_id
      WHERE m.is_me = 0 AND t.kind != 3 AND (m.device IS NULL OR m.device != ?)
      ORDER BY t.kind = 1 DESC, (m.pub IS NULL), t.created DESC''', [deviceId]);
    final byKey = <String, Contact>{};
    final nameTs = <String, int>{};
    final pending = (await pendingInvites2()).keys.toSet();
    for (final r in rows) {
      final dev = r['device'] as String?;
      final name = r['name'] as String;
      if (dev == null && pending.contains(r['trip_id'])) continue; // приглашение ещё не приняли — строка «ждём» отдельно
      if (dev == null && mine.contains(name.trim().toLowerCase())) continue; // это я под старым именем
      final key = dev ?? 'name:${name.trim().toLowerCase()}';
      final old = byKey[key];
      final isDirect = r['kind'] == 1;
      final ts = (r['name_ts'] as int?) ?? 0;
      final newer = old == null || ts > (nameTs[key] ?? 0);
      if (newer) nameTs[key] = ts;
      byKey[key] = Contact(
        dev,
        newer ? name : old.name,
        old?.pub ?? r['pub'] as String?,
        old?.viaTripId ?? (isDirect ? null : r['trip_id'] as String),
        old?.viaMemberId ?? (isDirect ? null : r['member_id'] as String),
        old?.directTripId ?? (isDirect ? r['trip_id'] as String : null),
        viaDirectMemberId: old?.viaDirectMemberId ?? (isDirect ? r['member_id'] as String : null),
      );
    }
    // Тот же человек без известного телефона — не показывать дважды.
    final named = {for (final c in byKey.values) if (c.device != null) c.name.trim().toLowerCase()};
    byKey.removeWhere((k, c) => c.device == null && named.contains(c.name.trim().toLowerCase()));
    return byKey.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  /// Моё имя сейчас и прежние (чтобы не показывать себя в контактах).
  Future<List<String>> myNames() async {
    final cur = await getSetting('my_name') ?? '';
    final old = await getJson('my_old_names') as List? ?? const [];
    return [if (cur.isNotEmpty) cur, for (final n in old) '$n'];
  }

  Future<void> rememberOldName(String name) async {
    if (name.trim().isEmpty) return;
    final old = [for (final n in (await getJson('my_old_names') as List? ?? const [])) '$n'];
    if (!old.contains(name)) await setJson('my_old_names', [...old, name]);
  }

  /// Для записей, пришедших до 0.5.1: узнать телефоны участников по их сообщениям.
  Future<void> learnDevices() async {
    final r = await _db.query('events', columns: ['trip_id', 'device', 'data'], where: "type = 'msg'");
    final batch = _db.batch();
    for (final row in r) {
      try {
        final d = jsonDecode(row['data'] as String) as Map;
        if (d['author_id'] == null || d['kind'] != MsgKind.text.index) continue;
        batch.rawUpdate(
            'UPDATE members SET device = ?, dev_ts = -1 WHERE id = ? AND trip_id = ? AND device IS NULL AND is_me = 0 '
            'AND NOT EXISTS (SELECT 1 FROM members x WHERE x.trip_id = ? AND x.device = ?)',
            [row['device'], d['author_id'], row['trip_id'], row['trip_id'], row['device']]);
      } catch (_) {}
    }
    await batch.commit(noResult: true);
  }

  /// Личный чат с этим телефоном, если уже есть.
  Future<String?> directWith(String device) async {
    final r = await _db.rawQuery(
        'SELECT t.id FROM trips t JOIN members m ON m.trip_id = t.id WHERE t.kind = 1 AND m.device = ? LIMIT 1', [device]);
    return r.firstOrNull?['id'] as String?;
  }

  // ---------- настройки ----------
  Future<String?> getSetting(String k) async {
    final r = await _db.query('kv', where: 'k = ?', whereArgs: [k]);
    return r.isEmpty ? null : r.first['v'] as String?;
  }

  Future<void> setSetting(String k, String v) async {
    await _db.insert('kv', {'k': k, 'v': v}, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<Object?> getJson(String k) async {
    final v = await getSetting(k);
    if (v == null) return null;
    try {
      return jsonDecode(v);
    } catch (_) {
      return null;
    }
  }

  Future<void> setJson(String k, Object? v, {bool notify = false}) async {
    await setSetting(k, jsonEncode(v));
    if (notify) notifyListeners();
  }

  // ---------- поездки ----------
  Future<List<Trip>> trips() async {
    final r = await _db.query('trips', orderBy: 'start_ms ASC');
    return r.map(Trip.fromMap).toList();
  }

  Future<TripBundle> bundle(String tripId) async {
    final t = await _db.query('trips', where: 'id = ?', whereArgs: [tripId]);
    final w = await _db.query('wallets', where: 'trip_id = ?', whereArgs: [tripId]);
    final m = await _db.query('members', where: 'trip_id = ?', whereArgs: [tripId]);
    final trip = await _withMyAvatar(Trip.fromMap(t.first));
    final members = m.map(Member.fromMap).toList();
    await _expireMeeting(trip, members);
    return TripBundle(trip, w.map(Wallet.fromMap).toList(), members);
  }

  /// Точка сбора живёт до «время сбора + N часов» или пока все не на месте — потом пропадает
  /// у всех одинаково (каждый телефон считает сам, записи не нужны).
  Future<void> _expireMeeting(Trip trip, List<Member> members) async {
    if (trip.meetingText == null) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    if ((await finishState(trip)).finished) {
      // поездка завершена — точки сбора больше нет
      trip.meetingText = null;
      trip.meetingTime = null;
      trip.meetingLat = null;
      trip.meetingLng = null;
      return;
    }
    // старые точки (до 0.14.0, без срока) — через сутки после того, как поставили
    final until = trip.meetingUntil > 0 ? trip.meetingUntil : (trip.meetingTs > 0 ? trip.meetingTs + 86400000 : 0);
    var gone = until > 0 && now >= until;
    if (!gone && trip.meetingLat != null) {
      // все, у кого есть телефон, на месте
      final withPhone = {for (final x in members) if (x.device != null) x.id};
      if (withPhone.length > 1) {
        final key = '${trip.meetingLat},${trip.meetingLng},${trip.meetingTime}';
        final here = await arrivals(trip.id, key);
        gone = withPhone.every(here.contains);
      }
    }
    if (gone) {
      trip.meetingText = null;
      trip.meetingTime = null;
      trip.meetingLat = null;
      trip.meetingLng = null;
    } else if (until > now) {
      _wakeAt(until);
    }
  }

  Future<void> createTrip(Trip trip, List<Wallet> wallets, List<Member> members, {String? systemText}) async {
    // создатель — организатор (гид по умолчанию); так его знают и вступившие без связи (поле 'o' в приглашении)
    if ((trip.organizer ?? '').isEmpty) trip.organizer = deviceId;
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async {
      await tx.insert('trips', trip.toMap());
      for (final w in wallets) {
        await tx.insert('wallets', w.toMap());
      }
      for (final m in members) {
        await tx.insert('members', m.toMap());
      }
      // участники и кошельки — записями журнала, чтобы гарантированно дошли до всех телефонов
      for (final w in wallets) {
        evs.add(await _emit(tx, trip.id, 'wallet', w.toMap()));
      }
      for (final m in members) {
        evs.add(await _emit(tx, trip.id, 'member', m.toMap()..remove('is_me')));
      }
      evs.add(await _emit(
        tx,
        trip.id,
        'msg',
        Message(
          id: newId(),
          tripId: trip.id,
          kind: MsgKind.system,
          text: systemText ?? 'Поездка создана · ${members.length} участников',
          created: DateTime.now(),
        ).toMap(),
      ));
    });
    _published(evs);
  }

  Future<bool> hasTrip(String id) async {
    final r = await _db.query('trips', columns: ['id'], where: 'id = ?', whereArgs: [id]);
    return r.isNotEmpty;
  }

  /// Присоединение по приглашению: копия поездки на этом телефоне.
  /// Новый участник и его кошелёк уходят остальным через журнал.
  Future<void> joinTrip(Trip trip, List<Wallet> wallets, List<Member> members, String myName,
      {Wallet? newWallet, Member? newMember, bool announce = true}) async {
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async {
      await tx.insert('trips', trip.toMap());
      for (final w in wallets) {
        if (w.id != newWallet?.id) await tx.insert('wallets', w.toMap());
      }
      for (final m in members) {
        if (m.id != newMember?.id) await tx.insert('members', m.toMap());
      }
      if (newWallet != null) evs.add(await _emit(tx, trip.id, 'wallet', newWallet.toMap()));
      if (newMember != null) {
        evs.add(await _emit(tx, trip.id, 'member', newMember.toMap()));
        await tx.update('members', {'is_me': 1}, where: 'id = ?', whereArgs: [newMember.id]);
      }
      if (announce) {
        evs.add(await _emit(
        tx,
        trip.id,
        'msg',
        Message(
          id: newId(),
          tripId: trip.id,
          authorId: members.where((m) => m.isMe).firstOrNull?.id,
          kind: MsgKind.system,
          text: '$myName присоединился(ась) к поездке',
          created: DateTime.now(),
        ).toMap(),
      ));
      }
    });
    _published(evs);
  }

  /// Только локальные поля (архив) — другим телефонам не передаётся.
  Future<void> updateTrip(Trip trip) async {
    await _db.update('trips', {'archived': trip.archived ? 1 : 0}, where: 'id = ?', whereArgs: [trip.id]);
    notifyListeners();
  }

  /// Удаляет поездку только с этого телефона — со всем, что о ней хранится (таблицы, отметки, файлы).
  /// Вступив снова, телефон получит историю с сервера и от соседей заново.
  Future<void> deleteTrip(String tripId) async {
    final objIds = [for (final r in await _db.query('objs', columns: ['id'], where: 'trip_id = ?', whereArgs: [tripId])) r['id'] as String];
    final forms = [for (final r in await _db.query('objs', columns: ['id'], where: "trip_id = ? AND kind = 'form'", whereArgs: [tripId])) r['id'] as String];
    final isNotes = await getSetting('notes_trip') == tripId;
    await _db.transaction((tx) async {
      final ex = await tx.query('expenses', columns: ['id'], where: 'trip_id = ?', whereArgs: [tripId]);
      for (final e in ex) {
        await tx.delete('expense_parts', where: 'expense_id = ?', whereArgs: [e['id']]);
      }
      final files = await tx.rawQuery(
          'SELECT f.path FROM media_files f JOIN media m ON m.id = f.media_id WHERE m.trip_id = ?', [tripId]);
      for (final f in files) {
        try {
          File(f['path'] as String).deleteSync();
        } catch (_) {}
      }
      await tx.rawDelete('DELETE FROM media_files WHERE media_id IN (SELECT id FROM media WHERE trip_id = ?)', [tripId]);
      for (final t in [
        'expenses', 'messages', 'members', 'wallets', 'transfers', 'plan_items', 'events', 'deleted', 'media', 'reactions', 'polls', //
        'votes', 'arrivals', 'pins', 'sos', 'objs', 'pack_items', 'pack_checks', 'bookings', 'receipts',
      ]) {
        await tx.delete(t, where: 'trip_id = ?', whereArgs: [tripId]);
      }
      await tx.delete('trips', where: 'id = ?', whereArgs: [tripId]);
      // отметки на телефоне: <ключ>:<беседа>[:…], курсор сервера (по хешу), свои ответы анкет, билеты
      await tx.delete('kv', where: "k LIKE ? OR k LIKE ? OR k = ?", whereArgs: ['%:$tripId', '%:$tripId:%', 'srv_cur:${tripHashOf(tripId)}']);
      for (final f in forms) {
        await tx.delete('kv', where: 'k LIKE ?', whereArgs: ['my_ans:$f:%']);
      }
      for (final o in objIds) {
        await tx.delete('kv', where: 'k = ? OR k = ?', whereArgs: ['tkt:$o', 'tkt_src:$o']);
      }
      if (isNotes) await tx.delete('kv', where: 'k = ?', whereArgs: ['notes_trip']);
    });
    // папки документов гида и организации (ответы-файлы, билеты)
    try {
      final docs = await docsDir();
      for (final sub in ['guide', 'org']) {
        final d = Directory(p.join(docs.path, sub, tripId));
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<Message?> lastMessage(String tripId) async {
    final r = await _db.query('messages',
        where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'created DESC', limit: 1);
    return r.isEmpty ? null : Message.fromMap(r.first);
  }

  // ---------- чат ----------
  Future<List<Message>> messages(String tripId) async {
    final r = await _db.query('messages', where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'created ASC');
    return r.map(Message.fromMap).toList();
  }

  Future<void> _one(String tripId, String type, Map<String, dynamic> data) async {
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async => evs.add(await _emit(tx, tripId, type, data)));
    _published(evs);
  }

  Future<void> addMessage(Message m) => _one(m.tripId, 'msg', m.toMap());

  /// Текст с упоминаниями: [at] — телефоны упомянутых (подсказка серверу для push без звука).
  Future<void> sendText(Message m, {List<String> at = const []}) async {
    if (await isRequest(m.tripId)) await setRequest(m.tripId, false); // ответили — запрос принят
    await _one(m.tripId, 'msg', {...m.toMap(), if (at.isNotEmpty) 'at': at});
  }

  /// [until] — до какого времени живёт точка (мс): время сбора + выбранное число часов.
  Future<void> setMeeting(Trip trip, String text, String time, String? authorId, {double? lat, double? lng, int until = 0, bool quiet = false}) async {
    trip.meetingText = text;
    trip.meetingTime = time;
    trip.meetingLat = lat;
    trip.meetingLng = lng;
    trip.meetingUntil = until;
    await _one(trip.id, 'meeting', {'text': text, 'time': time, 'lat': lat, 'lng': lng, 'author': authorId, if (until > 0) 'until': until, if (quiet) 'quiet': true});
  }

  /// Снять точку сбора у всех.
  Future<void> clearMeeting(Trip trip, String? authorId, String name) async {
    trip.meetingText = null;
    trip.meetingTime = null;
    trip.meetingLat = null;
    trip.meetingLng = null;
    trip.meetingUntil = 0;
    await _one(trip.id, 'meeting', {'clear': true, 'author': authorId, 'name': name});
  }

  // ---------- расходы ----------
  Future<List<Expense>> expenses(String tripId) async {
    final r = await _db.query('expenses', where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'created DESC');
    final out = <Expense>[];
    for (final e in r) {
      final parts = await _db.query('expense_parts', where: 'expense_id = ?', whereArgs: [e['id']]);
      out.add(Expense.fromMap(e, {for (final pRow in parts) pRow['wallet_id'] as String: pRow['cents'] as int}));
    }
    return out;
  }

  Future<Expense?> expense(String id) async {
    final r = await _db.query('expenses', where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return null;
    final parts = await _db.query('expense_parts', where: 'expense_id = ?', whereArgs: [id]);
    return Expense.fromMap(r.first, {for (final pRow in parts) pRow['wallet_id'] as String: pRow['cents'] as int});
  }

  Future<void> addExpense(Expense e, String? authorId) => _one(e.tripId, 'expense', {'e': e.toMap(), 'p': e.parts, if (authorId != null) 'author': authorId});

  /// Правка долей траты (выбывание, обновление траты за запись): у всех, последняя побеждает.
  Future<void> editExpense(Expense e) => _one(e.tripId, 'expense.edit', {
        'id': e.id,
        'p': e.parts,
        'trip_cents': e.tripCents,
        'amount_cents': e.amountCents,
        'rate': e.rate,
        'mode': e.mode.index,
      });

  Future<void> deleteExpense(String id) async {
    final r = await _db.query('expenses', columns: ['trip_id'], where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return;
    await _one(r.first['trip_id'] as String, 'expense.del', {'id': id});
  }

  Future<List<Transfer>> transfers(String tripId) async {
    final r = await _db.query('transfers', where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'created DESC');
    return r.map(Transfer.fromMap).toList();
  }

  Future<void> addTransfer(Transfer t, String text) => _one(t.tripId, 'transfer', {'t': t.toMap(), 'text': text});

  // ---------- план ----------
  Future<List<PlanItem>> plan(String tripId) async {
    final r = await _db.query('plan_items', where: 'trip_id = ?', whereArgs: [tripId]);
    return r.map(PlanItem.fromMap).toList()..sort((a, b) => a.when.compareTo(b.when));
  }

  Future<void> addPlanItem(PlanItem i) => _one(i.tripId, 'plan', {'i': i.toMap()});

  /// Изменить пункт плана (время, место, описание, ссылку, вложения) — у всех.
  Future<void> editPlanItem(PlanItem i) => _one(i.tripId, 'plan.edit', {
        'id': i.id,
        'day': i.day.millisecondsSinceEpoch,
        'time': i.time,
        'title': i.title,
        'lat': i.lat,
        'lng': i.lng,
        'at': i.at,
        'note': i.note,
        'link': i.link,
        'files': i.files,
      });

  /// Изменить только эти поля пункта плана (day — мс, at, time, title, lat, lng, note, link, files — список id) — у всех.
  /// Правки разных полей с разных телефонов не затирают друг друга.
  Future<void> editPlanFields(String tripId, String id, Map<String, Object?> fields) {
    const allowed = {'day', 'time', 'title', 'lat', 'lng', 'at', 'note', 'link', 'files'};
    final f = {
      for (final e in fields.entries)
        if (allowed.contains(e.key)) e.key: e.value is DateTime ? (e.value as DateTime).millisecondsSinceEpoch : e.value,
    };
    if (f.isEmpty) return Future.value();
    return _one(tripId, 'plan.edit', {'id': id, ...f});
  }

  Future<void> togglePlanItem(PlanItem i) async {
    i.done = !i.done;
    await _one(i.tripId, 'plan.done', {'id': i.id, 'done': i.done});
  }

  Future<void> deletePlanItem(String id) async {
    final r = await _db.query('plan_items', columns: ['trip_id'], where: 'id = ?', whereArgs: [id]);
    if (r.isEmpty) return;
    await _one(r.first['trip_id'] as String, 'plan.del', {'id': id});
  }

  // ---------- вложения ----------
  /// Новое вложение с этого телефона: [files] — части, которые лежат здесь (part → путь);
  /// все, кроме оригинала фото, помечаются «загрузить на сервер».
  Future<void> addMedia(Media m, Map<String, String> files) async {
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async {
      for (final f in files.entries) {
        await tx.insert('media_files', {'media_id': m.id, 'part': f.key, 'path': f.value, 'up': f.key == 'o' ? 1 : 0},
            conflictAlgorithm: ConflictAlgorithm.replace);
      }
      final data = m.toMap()..remove('trip_id');
      evs.add(await _emit(tx, m.tripId, 'media', data));
    });
    _published(evs);
  }

  Future<List<Media>> mediaList({String? tripId, Set<MediaKind>? kinds}) async {
    final r = tripId == null
        ? await _db.query('media', orderBy: 'created DESC')
        : await _db.query('media', where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'created DESC');
    final all = r.map(Media.fromMap);
    return (kinds == null ? all : all.where((m) => kinds.contains(m.kind))).toList();
  }

  Future<Media?> media(String id) async {
    final r = await _db.query('media', where: 'id = ?', whereArgs: [id]);
    return r.isEmpty ? null : Media.fromMap(r.first);
  }

  /// Части вложений на этом телефоне: mediaId → {part → путь}.
  Future<Map<String, Map<String, String>>> localMediaFiles() async {
    final out = <String, Map<String, String>>{};
    for (final r in await _db.query('media_files')) {
      (out[r['media_id'] as String] ??= {})[r['part'] as String] = r['path'] as String;
    }
    return out;
  }

  Future<String?> mediaPath(String mediaId, String part) async {
    final r = await _db.query('media_files', where: 'media_id = ? AND part = ?', whereArgs: [mediaId, part]);
    return r.isEmpty ? null : r.first['path'] as String;
  }

  /// Часть пришла с другого телефона или с сервера.
  Future<void> setMediaFile(String mediaId, String part, String path) async {
    await _db.insert('media_files', {'media_id': mediaId, 'part': part, 'path': path, 'up': 1},
        conflictAlgorithm: ConflictAlgorithm.replace);
    notifyListeners();
  }

  /// Свои части, которых ещё нет на сервере.
  Future<List<(Media, String, String)>> pendingUploads() async {
    final r = await _db.rawQuery(
        'SELECT m.*, f.part AS f_part, f.path AS f_path FROM media_files f JOIN media m ON m.id = f.media_id WHERE f.up = 0');
    return [for (final x in r) (Media.fromMap(x), x['f_part'] as String, x['f_path'] as String)];
  }

  Future<void> markUploaded(String mediaId, String part) =>
      _db.update('media_files', {'up': 1}, where: 'media_id = ? AND part = ?', whereArgs: [mediaId, part]);

  Future<void> deleteMedia(Media m) => _one(m.tripId, 'media.del', {'id': m.id});

  // ---------- сообщения: ответ, правка, удаление, реакции, опросы (0.7) ----------
  Future<void> editMessage(Message m, String text) =>
      _one(m.tripId, 'msg.edit', {'id': m.id, 'text': text, 'author': m.authorId});

  Future<void> deleteMessage(Message m) => _one(m.tripId, 'msg.del', {'id': m.id, 'author': m.authorId});

  /// Своя реакция на сообщение; пустая строка — убрать.
  Future<void> react(String tripId, String msgId, String? memberId, String emoji) =>
      _one(tripId, 'react', {'msg': msgId, 'member': memberId, 'e': emoji});

  /// Реакции беседы: msgId → {memberId → emoji}.
  Future<Map<String, Map<String, String>>> reactions(String tripId) async {
    final out = <String, Map<String, String>>{};
    for (final r in await _db.query('reactions', where: "trip_id = ? AND emoji != ''", whereArgs: [tripId])) {
      (out[r['msg_id'] as String] ??= {})[r['member_id'] as String? ?? ''] = r['emoji'] as String;
    }
    return out;
  }

  Future<void> addPoll(String tripId, String? authorId, String q, List<String> options, {bool multi = false, int channel = 0}) =>
      _one(tripId, 'poll', {
        'id': newId(),
        'author': authorId,
        'q': q,
        'o': options,
        'multi': multi,
        'created': DateTime.now().millisecondsSinceEpoch,
        'channel': channel,
      });

  Future<void> vote(String tripId, String pollId, String? memberId, List<int> choices) =>
      _one(tripId, 'vote', {'poll': pollId, 'member': memberId, 'c': choices});

  Future<Map<String, Poll>> polls(String tripId) async {
    final out = <String, Poll>{};
    for (final r in await _db.query('polls', where: 'trip_id = ?', whereArgs: [tripId])) {
      out[r['id'] as String] = Poll(
        r['id'] as String,
        tripId,
        r['author_id'] as String?,
        r['question'] as String,
        (jsonDecode(r['options'] as String) as List).cast<String>(),
        r['multi'] == 1,
        DateTime.fromMillisecondsSinceEpoch(r['created'] as int),
      );
    }
    return out;
  }

  /// Голоса: pollId → {memberId → номера вариантов}.
  Future<Map<String, Map<String, List<int>>>> votes(String tripId) async {
    final out = <String, Map<String, List<int>>>{};
    for (final r in await _db.query('votes', where: 'trip_id = ?', whereArgs: [tripId])) {
      (out[r['poll_id'] as String] ??= {})[r['member_id'] as String? ?? ''] =
          (jsonDecode(r['choices'] as String) as List).map((x) => (x as num).toInt()).toList();
    }
    return out;
  }

  // ---------- звук беседы ----------
  Future<bool> isMuted(String tripId) async => (await getSetting('mute:$tripId')) == '1';

  Future<void> setMuted(String tripId, bool on) async {
    await setSetting('mute:$tripId', on ? '1' : '0');
    notifyListeners();
  }

  Future<Set<String>> mutedTrips() async {
    final r = await _db.query('kv', where: "k LIKE 'mute:%' AND v = '1'");
    return {for (final x in r) (x['k'] as String).substring(5)};
  }

  // ---------- участники: недостающие записи (0.11) ----------

  /// Участники и кошельки беседы, о которых в журнале нет записи (созданы до 0.11 без записей,
  /// или запись потерялась). Возвращает (участники, кошельки) — их нужно разослать заново.
  Future<(List<Member>, List<Wallet>)> rosterGaps(String tripId) async {
    final haveM = <String>{}, haveW = <String>{};
    final r = await _db.query('events', columns: ['type', 'data'], where: "trip_id = ? AND type IN ('member', 'wallet', 'ident')", whereArgs: [tripId]);
    for (final row in r) {
      try {
        final d = jsonDecode(row['data'] as String) as Map;
        switch (row['type']) {
          case 'member':
            haveM.add('${d['id']}');
          case 'wallet':
            haveW.add('${d['id']}');
          case 'ident':
            if (d['name'] != null) haveM.add('${d['member']}');
            if (d['wallet'] is Map) haveW.add('${(d['wallet'] as Map)['id']}');
        }
      } catch (_) {}
    }
    final b = await bundle(tripId);
    return (
      b.members.where((m) => !haveM.contains(m.id)).toList(),
      b.wallets.where((w) => !haveW.contains(w.id)).toList(),
    );
  }

  /// Разослать недостающих участников и кошельки одной пачкой.
  Future<void> publishRoster(String tripId, List<Member> members, List<Wallet> wallets) async {
    if (members.isEmpty && wallets.isEmpty) return;
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async {
      for (final w in wallets) {
        evs.add(await _emit(tx, tripId, 'wallet', w.toMap()));
      }
      for (final m in members) {
        evs.add(await _emit(tx, tripId, 'member', m.toMap()..remove('is_me')));
      }
    });
    _published(evs);
  }

  // ---------- аватарка ----------

  /// Своя аватарка во все беседы (или только в [tripIds]). Пустая строка — убрать.
  Future<void> publishAvatar(String img, {Iterable<String>? only}) async {
    final ids = only ?? await tripIds();
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async {
      for (final id in ids) {
        evs.add(await _emit(tx, id, 'avatar', {'img': img}));
      }
    });
    if (evs.isEmpty) {
      Avatars.put(deviceId, img);
      notifyListeners();
      return;
    }
    _published(evs);
  }

  /// Беседы, в которые своя аватарка ещё не отправлялась.
  Future<List<String>> tripsWithoutMyAvatar() async {
    final r = await _db.rawQuery(
        "SELECT id FROM trips WHERE id NOT IN (SELECT trip_id FROM events WHERE type = 'avatar' AND device = ?)", [deviceId]);
    return [for (final x in r) x['id'] as String];
  }

  // ---------- метки на карте ----------
  /// Действующие метки (с истёкшим сроком на карте не показываются; строка в «Важном» остаётся).
  Future<List<MapPin>> pins(String tripId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final tr = await _db.query('trips', where: 'id = ?', whereArgs: [tripId]);
    if (tr.isNotEmpty && (await finishState(Trip.fromMap(tr.first))).finished) return []; // завершена — меток нет
    // старые метки (без срока) — сутки с момента, когда поставили
    final r = await _db.query('pins',
        where: 'trip_id = ? AND (until > ? OR ((until IS NULL OR until = 0) AND created > ?))',
        whereArgs: [tripId, now, now - 86400000],
        orderBy: 'created ASC');
    final list = r.map(MapPin.fromMap).toList();
    final next = [for (final x in r) (x['until'] as int?) ?? 0].where((u) => u > now);
    if (next.isNotEmpty) _wakeAt(next.reduce((a, b) => a < b ? a : b));
    return list;
  }

  /// [until] — когда метка исчезнет (мс).
  Future<void> addPin(String tripId,
          {required String? authorId, required String authorName, required double lat, required double lng, required String text, required int until}) =>
      _one(tripId, 'pin', {'id': newId(), 'author': authorId, 'name': authorName, 'lat': lat, 'lng': lng, 'text': text, 'until': until});

  Future<void> deletePin(MapPin p, {required String byName}) => _one(p.tripId, 'pin.del', {'id': p.id, 'author': p.authorId, 'by': byName});

  Timer? _wake;
  int _wakeTs = 0;

  /// Перерисовать экраны в момент, когда истекает точка сбора или метка.
  void _wakeAt(int ts) {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (ts <= now) return;
    if (_wake != null && _wakeTs > now && _wakeTs <= ts) return;
    _wake?.cancel();
    _wakeTs = ts;
    _wake = Timer(Duration(milliseconds: ts - now + 500), notifyListeners);
  }

  // ---------- непрочитанное ----------

  /// Сколько чужих сообщений после последнего открытия беседы.
  Future<int> unread(String tripId) async {
    final seen = int.tryParse(await getSetting('seen:$tripId') ?? '') ?? 0;
    final me = (await _db.query('members', columns: ['id'], where: 'trip_id = ? AND is_me = 1', whereArgs: [tripId]))
        .firstOrNull?['id'] as String?;
    final r = await _db.rawQuery(
      'SELECT COUNT(*) AS c FROM messages WHERE trip_id = ? AND created > ? AND kind != ${MsgKind.system.index} '
      'AND (author_id IS NULL OR author_id != ?)',
      [tripId, seen, me ?? ''],
    );
    return (r.first['c'] as int?) ?? 0;
  }

  Future<void> markSeen(String tripId) async {
    final r = await _db.rawQuery('SELECT MAX(created) AS m FROM messages WHERE trip_id = ?', [tripId]);
    final last = (r.first['m'] as int?) ?? 0;
    final seen = int.tryParse(await getSetting('seen:$tripId') ?? '') ?? 0;
    if (last <= seen) return;
    await setSetting('seen:$tripId', '$last');
    notifyListeners();
  }

  // ---------- группы, заметки, пересылка ----------

  /// «Мои заметки»: личная беседа только с собой (создаётся при первом открытии).
  Future<String> ensureNotes(String myName) async {
    final id = await getSetting('notes_trip');
    if (id != null && await hasTrip(id)) return id;
    final tid = newId();
    final now = DateTime.now();
    final w = Wallet(id: newId(), tripId: tid, name: myName);
    final me = Member(id: newId(), tripId: tid, name: myName, isChild: false, walletId: w.id, isMe: true, device: deviceId);
    await createTrip(
      Trip(id: tid, name: 'Мои заметки', type: TripType.hike, start: now, end: now.add(const Duration(days: 36500)), created: now, kind: 3),
      [w],
      [me],
      systemText: 'Здесь только вы: брони, билеты, документы, мысли. Любую заметку можно переслать в поездку или группу.',
    );
    await setSetting('notes_trip', tid);
    return tid;
  }

  /// Переслать сообщение (текст или вложение) в другую беседу от своего имени.
  Future<void> forward(Message m, Media? media, String toTrip, {int channel = 0, String? fromName}) async {
    final me = (await _db.query('members', columns: ['id'], where: 'trip_id = ? AND is_me = 1', whereArgs: [toTrip])).firstOrNull?['id'] as String?;
    if (media == null) {
      final text = fromName == null ? m.text : '↪ $fromName: ${m.text}';
      await addMessage(Message(id: newId(), tripId: toTrip, authorId: me, kind: MsgKind.text, text: text, created: DateTime.now(), channel: channel));
      return;
    }
    final local = (await localMediaFiles())[media.id] ?? const {};
    if (!local.containsKey(media.main)) throw 'Сначала откройте вложение, чтобы оно скачалось на телефон';
    final copy = Media(
      id: newId(),
      tripId: toTrip,
      authorId: me,
      kind: media.kind,
      created: DateTime.now(),
      name: media.name,
      mime: media.mime,
      w: media.w,
      h: media.h,
      durMs: media.durMs,
      thumb: media.thumb,
      parts: media.parts,
      channel: channel,
      caption: media.caption,
    );
    // свои копии файлов: удаление оригинала (или всей поездки) не должно задеть пересланное
    final files = <String, String>{};
    for (final f in local.entries) {
      final src = File(f.value);
      if (!await src.exists()) continue;
      final dir = Directory(p.join(p.dirname(p.dirname(f.value)), toTrip));
      await dir.create(recursive: true);
      final dst = p.join(dir.path, '${copy.id}.${f.key}${p.extension(f.value)}');
      await src.copy(dst);
      files[f.key] = dst;
    }
    if (!files.containsKey(media.main)) throw 'Файл вложения не найден на телефоне';
    await addMedia(copy, files);
  }

  // ---------- аватарка чата ----------

  /// Общая аватарка чата (у всех); пустая строка — убрать.
  Future<void> setTripAvatar(String tripId, String img, String byName) => _one(tripId, 'trip.avatar', {'img': img, 'name': byName});

  /// Своя аватарка чата — только на этом телефоне (null — убрать свою).
  Future<void> setMyTripAvatar(String tripId, String? img) async {
    await setSetting('my_trip_avatar:$tripId', img ?? '');
    notifyListeners();
  }

  Future<Trip> _withMyAvatar(Trip t) async {
    final mine = await getSetting('my_trip_avatar:${t.id}');
    if (mine != null && mine.isNotEmpty) t.avatar = mine;
    return t;
  }

  // ---------- тревога SOS (ТЗ 6В) ----------

  /// Поднять тревогу в беседе: уходит всем — рядом по цепочке и через сервер (пробивает «без звука»).
  Future<String> raiseSos(String tripId, {required String? memberId, required String name, double? lat, double? lng, double? acc, int? battery}) async {
    final id = newId();
    await _one(tripId, 'sos', {'id': id, 'member': memberId, 'name': name, 'lat': lat, 'lng': lng, 'acc': acc, 'battery': battery});
    return id;
  }

  Future<void> endSos(String tripId, String id, String name) => _one(tripId, 'sos.end', {'id': id, 'name': name});

  /// Тревога поднята без GPS или место уточнилось — досылаем его всем (запись sos.loc).
  Future<void> updateSosLoc(String tripId, String id, {required double lat, required double lng, double? acc, int? battery}) =>
      _one(tripId, 'sos.loc', {'id': id, 'lat': lat, 'lng': lng, 'acc': acc, 'battery': battery});

  /// Действующие тревоги (не снятые, за последние сутки).
  Future<List<Map<String, Object?>>> activeSos({String? tripId}) async {
    final since = DateTime.now().millisecondsSinceEpoch - 86400000;
    return _db.query('sos',
        where: '(ended IS NULL OR ended = 0) AND ts > ?${tripId == null ? '' : ' AND trip_id = ?'}',
        whereArgs: [since, if (tripId != null) tripId],
        orderBy: 'ts DESC');
  }

  // ---------- приглашения с подтверждением (13А) ----------

  /// Приглашения в группы и поездки, которые ждут ответа: id беседы → данные (ссылка, кто пригласил, через какую беседу).
  Future<Map<String, Map>> pendingInvites() async {
    final r = await _db.query('kv', where: "k LIKE 'invite:%'");
    final now = DateTime.now().millisecondsSinceEpoch;
    final out = <String, Map>{};
    for (final x in r) {
      try {
        final j = jsonDecode(x['v'] as String) as Map;
        if (now - ((j['ts'] as num?)?.toInt() ?? 0) > 7 * 86400000) continue; // приглашение живёт 7 дней
        out[(x['k'] as String).substring(7)] = j;
      } catch (_) {}
    }
    return out;
  }

  /// Отправленные приглашения в Roamly, которые ещё не приняли: беседа → {ts, link}.
  Future<Map<String, Map>> pendingInvites2() async {
    final j = await getJson('pending_dm');
    return j is Map ? {for (final e in j.entries) '${e.key}': e.value as Map} : {};
  }

  Future<void> addPendingDm(String tripId, String link) async {
    final m = await pendingInvites2();
    m[tripId] = {'ts': DateTime.now().millisecondsSinceEpoch, 'link': link};
    await setJson('pending_dm', m, notify: true);
  }

  Future<void> dropPendingDm(String tripId) async {
    final m = await pendingInvites2();
    if (m.remove(tripId) != null) await setJson('pending_dm', m);
  }

  Future<void> savePendingInvite(String tripId, Map data) async {
    await setSetting('invite:$tripId', jsonEncode(data));
    notifyListeners();
  }

  Future<void> dropPendingInvite(String tripId) async {
    await _db.delete('kv', where: 'k = ?', whereArgs: ['invite:$tripId']);
    notifyListeners();
  }

  /// Участник ещё не вступил: телефон известен (пригласили из контактов), но от него в беседе нет ни одной записи.
  Future<Set<String>> invitedMembers(String tripId) async {
    final r = await _db.rawQuery('''SELECT m.id FROM members m WHERE m.trip_id = ? AND m.is_me = 0 AND m.device IS NOT NULL
        AND NOT EXISTS (SELECT 1 FROM events e WHERE e.trip_id = m.trip_id AND e.device = m.device)''', [tripId]);
    return {for (final x in r) x['id'] as String};
  }

  /// «Где ты?»: попросить участника показать место один раз (для режима «по запросу»).
  Future<void> askWhere(String tripId, String toMemberId, String fromName) => _one(tripId, 'loc.ask', {'to': toMemberId, 'name': fromName});

  Future<void> removeMember(String tripId, String memberId, String text) => _one(tripId, 'member.del', {'member': memberId, 'text': text});

  // ---------- список вещей и брони (ТЗ 6.6) ----------

  Future<List<PackItem>> packItems(String tripId) async {
    final items = await _db.query('pack_items', where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'created ASC');
    final checks = await _db.query('pack_checks', where: 'trip_id = ?', whereArgs: [tripId]);
    final by = <String, Map<String, bool>>{};
    for (final c in checks) {
      (by[c['item_id'] as String] ??= {})[c['member_id'] as String] = c['done'] == 1;
    }
    return [
      for (final r in items)
        PackItem(r['id'] as String, tripId, r['text'] as String? ?? '', r['each'] != 0, r['author_id'] as String?, by[r['id']] ?? {}),
    ];
  }

  Future<void> addPackItems(String tripId, List<String> texts, {required bool each, String? authorId}) async {
    final evs = <SyncEvent>[];
    await _db.transaction((tx) async {
      for (final t in texts) {
        if (t.trim().isEmpty) continue;
        evs.add(await _emit(tx, tripId, 'pack.add', {'id': newId(), 'text': t.trim(), 'each': each, 'author': authorId}));
      }
    });
    _published(evs);
  }

  Future<void> checkPack(String tripId, String itemId, String memberId, bool done) =>
      _one(tripId, 'pack.check', {'item': itemId, 'member': memberId, 'done': done});

  Future<void> deletePack(String tripId, String itemId) => _one(tripId, 'pack.del', {'id': itemId});

  Future<List<Booking>> bookings(String tripId) async {
    final r = await _db.query('bookings', where: 'trip_id = ?', whereArgs: [tripId]);
    final list = r.map(Booking.fromRow).toList()
      ..sort((a, b) => (a.start ?? DateTime(9999)).compareTo(b.start ?? DateTime(9999)));
    return list;
  }

  Future<void> saveBooking(String tripId, Booking b) => _one(tripId, 'booking', b.toJson());

  Future<void> deleteBooking(String tripId, String id) => _one(tripId, 'booking.del', {'id': id});

  /// Перед копированием файла базы: всё из журнала WAL — в основной файл.
  Future<void> checkpoint() async {
    try {
      await _db.rawQuery('PRAGMA wal_checkpoint(FULL)');
    } catch (_) {}
  }

  Future<void> closeDb() => _db.close();

  /// Записи журнала одного типа (новые в конце) — для служебных журналов вроде «гид открыл документ».
  Future<List<SyncEvent>> eventsOfType(String tripId, String type) async {
    final r = await _db.query('events', where: 'trip_id = ? AND type = ?', whereArgs: [tripId, type], orderBy: 'ts ASC, id ASC');
    return r.map(SyncEvent.fromRow).toList();
  }

  /// Фото с местом съёмки — точки на карте.
  Future<List<Media>> geoPhotos(String tripId) async {
    final r = await _db.query('media', where: 'trip_id = ? AND lat IS NOT NULL AND kind = ?', whereArgs: [tripId, MediaKind.photo.index]);
    return r.map(Media.fromMap).toList();
  }

  // ---------- завершение поездки и фотокнига (ТЗ 6.12) ----------

  /// Телефон организатора — того, кто создал беседу (Trip.organizer; приходит в приглашении).
  /// Старая беседа или приглашение без организатора — самая ранняя запись другого телефона: себя организатором
  /// без явной отметки не считаем (вступивший без связи иначе стал бы гидом у себя).
  Future<String?> organizerDevice(String tripId) => _organizerTx(_db, tripId);

  Future<String?> _organizerTx(DatabaseExecutor tx, String tripId) async {
    final t = (await tx.query('trips', columns: ['organizer'], where: 'id = ?', whereArgs: [tripId])).firstOrNull;
    final o = t?['organizer'] as String?;
    if (o != null && o.isNotEmpty) return o;
    final r = await tx.query('events',
        columns: ['device'], where: 'trip_id = ? AND device != ?', whereArgs: [tripId, deviceId], orderBy: 'ts ASC, device ASC, seq ASC', limit: 1);
    return r.firstOrNull?['device'] as String?;
  }

  Future<bool> isOrganizer(String tripId) async => await organizerDevice(tripId) == deviceId;

  /// Состояние завершения: у всех (запись организатора), только у себя или само через 3 дня после окончания.
  Future<FinishState> finishState(Trip t) async {
    if (!t.isTrip) return const FinishState(0, false);
    if (t.finishedAt > 0) return FinishState(t.finishedAt, true, by: t.finishedBy);
    final mine = int.tryParse(await getSetting('finish_me:${t.id}') ?? '') ?? 0;
    if (mine > 0) return FinishState(mine, false);
    final auto = DateTime(t.end.year, t.end.month, t.end.day).add(const Duration(days: 4)).millisecondsSinceEpoch;
    if (DateTime.now().millisecondsSinceEpoch >= auto) return FinishState(auto, true, auto: true);
    return const FinishState(0, false);
  }

  Future<bool> isFinished(String tripId) async {
    final r = await _db.query('trips', where: 'id = ?', whereArgs: [tripId]);
    return r.isNotEmpty && (await finishState(Trip.fromMap(r.first))).finished;
  }

  /// Завершить: [forAll] — у всех (организатор), иначе только у себя.
  Future<void> finishTrip(Trip t, String byName, {required bool forAll}) async {
    if (forAll) {
      await _one(t.id, 'trip.finish', {'name': byName});
    } else {
      await setSetting('finish_me:${t.id}', '${DateTime.now().millisecondsSinceEpoch}');
      notifyListeners();
    }
  }

  /// Фотокнига этой поездки (последняя): вложение-файл и сколько фото в неё вошло.
  Future<(Media?, int)> photobook(String tripId) async {
    final id = await getSetting('photobook:$tripId');
    final count = int.tryParse(await getSetting('photobook_n:$tripId') ?? '') ?? 0;
    if (id != null) {
      final m = await media(id);
      if (m != null) return (m, count);
    }
    // фотокнига пришла от организатора — ищем файл с таким именем
    final r = await _db.query('media',
        where: "trip_id = ? AND kind = ? AND name LIKE 'Фотокнига%'", whereArgs: [tripId, MediaKind.file.index], orderBy: 'created DESC', limit: 1);
    return (r.isEmpty ? null : Media.fromMap(r.first), count);
  }

  Future<void> setPhotobook(String tripId, String mediaId, int photos) async {
    await setSetting('photobook:$tripId', mediaId);
    await setSetting('photobook_n:$tripId', '$photos');
    notifyListeners();
  }

  // ---------- главная: всё одним заходом ----------

  /// Строки главной: беседа, последнее сообщение, число участников, собеседник (личный чат), непрочитанные.
  /// Несколько сводных запросов вместо пяти на каждую беседу — главная не тормозит при десятках бесед.
  Future<List<HomeRow>> homeRows() async {
    final trips = [for (final r in await _db.query('trips')) await _withMyAvatar(Trip.fromMap(r))];
    final last = <String, Message>{};
    for (final r in await _db.rawQuery('''
        SELECT m.* FROM messages m JOIN (SELECT trip_id, MAX(created) AS mc FROM messages GROUP BY trip_id) x
        ON m.trip_id = x.trip_id AND m.created = x.mc''')) {
      last.putIfAbsent(r['trip_id'] as String, () => Message.fromMap(r));
    }
    final counts = {
      for (final r in await _db.rawQuery('SELECT trip_id, COUNT(*) AS c FROM members GROUP BY trip_id')) r['trip_id'] as String: r['c'] as int,
    };
    final peers = <String, (String, String?)>{};
    for (final r in await _db.rawQuery(
        'SELECT m.trip_id, m.name, m.device FROM members m JOIN trips t ON t.id = m.trip_id WHERE t.kind = 1 AND m.is_me = 0')) {
      peers.putIfAbsent(r['trip_id'] as String, () => (r['name'] as String, r['device'] as String?));
    }
    final unread = {
      for (final r in await _db.rawQuery('''
          SELECT m.trip_id, COUNT(*) AS c FROM messages m
          LEFT JOIN kv ON kv.k = 'seen:' || m.trip_id
          LEFT JOIN members me ON me.trip_id = m.trip_id AND me.is_me = 1
          WHERE m.kind != ${MsgKind.system.index} AND m.created > COALESCE(CAST(kv.v AS INTEGER), 0)
            AND (m.author_id IS NULL OR m.author_id != COALESCE(me.id, ''))
          GROUP BY m.trip_id'''))
        r['trip_id'] as String: r['c'] as int,
    };
    // приглашение в Roamly, которое ещё не приняли: чат не показываем (п. 2); старше 7 дней — удаляем
    final pending = await pendingInvites2();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final e in pending.entries) {
      if (peers[e.key]?.$2 != null) {
        await dropPendingDm(e.key); // человек вступил — обычный чат
      } else if (now - ((e.value['ts'] as num?)?.toInt() ?? now) > 7 * 86400000) {
        await dropPendingDm(e.key);
        await deleteTrip(e.key);
      }
    }
    return [
      for (final t in trips)
        if (!(pending.containsKey(t.id) && peers[t.id]?.$2 == null))
          HomeRow(t, last[t.id], counts[t.id] ?? 0, peers[t.id]?.$1, peers[t.id]?.$2, unread[t.id] ?? 0),
    ];
  }

  // ---------- блокировка и запросы ----------

  /// Заблокированные телефоны: их сообщения скрыты, звонки и уведомления от них не приходят.
  Future<Set<String>> blockedDevices() async => {for (final d in (await getJson('blocked_devices') as List? ?? const [])) '$d'};

  Future<void> setBlocked(String device, bool on) async {
    final set = await blockedDevices();
    on ? set.add(device) : set.remove(device);
    await setJson('blocked_devices', set.toList(), notify: true);
  }

  /// Личный чат, который начал другой человек и который ещё не принят («Запросы»).
  Future<bool> isRequest(String tripId) async => await getSetting('dm_request:$tripId') == '1';
  Future<Set<String>> requests() async {
    final r = await _db.query('kv', where: "k LIKE 'dm_request:%' AND v = '1'");
    return {for (final x in r) (x['k'] as String).substring(11)};
  }

  Future<void> setRequest(String tripId, bool on) async {
    await setSetting('dm_request:$tripId', on ? '1' : '0');
    notifyListeners();
  }

  /// Скрывать ли фото и видео в ленте чата (для каждой беседы своё).
  Future<bool> hideMedia(String tripId) async => (await getSetting('hide_media:$tripId')) == '1';
  Future<void> setHideMedia(String tripId, bool on) async {
    await setSetting('hide_media:$tripId', on ? '1' : '0');
    notifyListeners();
  }

  /// Кто уже на месте у точки сбора [key].
  // ---------- 1.1: общие объекты поездки ----------

  /// Записать объект (новая версия целиком; последняя побеждает).
  Future<void> putObj(String tripId, String kind, String id, Map<String, dynamic> data) =>
      _one(tripId, 'obj', {'id': id, 'kind': kind, 'data': data});

  Future<void> delObj(String tripId, String kind, String id) => _one(tripId, 'obj', {'id': id, 'kind': kind, 'del': true});

  /// Объекты вида [kind] (без удалённых), старые первыми.
  Future<List<Obj>> objs(String tripId, String kind) async {
    final r = await _db.query('objs', where: 'trip_id = ? AND kind = ? AND del = 0', whereArgs: [tripId, kind], orderBy: 'ts ASC');
    return r.map(Obj.fromRow).toList();
  }

  Future<Obj?> obj(String id) async {
    final r = await _db.query('objs', where: 'id = ? AND del = 0', whereArgs: [id]);
    return r.isEmpty ? null : Obj.fromRow(r.first);
  }

  // ---------- 1.1: роли (гид, помощник) ----------

  /// Назначить роль участнику: 'guide' (передать роль гида), 'assistant', 'member'.
  Future<void> setRole(String tripId, String memberId, String role) => _one(tripId, 'role', {'member': memberId, 'role': role});

  /// Роли в поездке. Гид — организатор (создатель), пока роль не передана. Запись о роли действует,
  /// только если её сделал доверенный телефон (см. [_rolesTx]) — участник сам себя не повысит.
  Future<Roles> roles(String tripId) => _rolesTx(_db, tripId);

  /// Роли по журналу. Правило зависит только от набора записей `role`, а не от порядка их прихода и не от часов
  /// телефонов:
  /// 1. Доверенные телефоны — телефон организатора и телефоны всех участников, которых хоть одна запись доверенного
  ///    телефона назначала гидом или помощником (замыкание: назначенный помощник сам может назначать), а также тех,
  ///    кто «взял роль гида» (take) записью со своего телефона. Время записей здесь не учитывается: помощник с
  ///    отстающими часами назначает роли так же, как остальные. Доверие не истекает [Решено 05.12.2026].
  /// 2. Текущие роли — по каждому участнику действует последняя запись доверенного телефона (время записи, затем
  ///    её id). Гид — тот, чья последняя запись «гид» самая поздняя; нет такого — организатор. Прежние гиды остаются
  ///    помощниками, пока их не сделают участниками. Запись take передаёт роль гида, только если на её момент нет
  ///    помощников, а гид сутки не писал (или гида нет вовсе).
  /// Записи «из будущего» (см. [EvSt.future]) не участвуют, пока не подойдёт их время.
  Future<Roles> _rolesTx(DatabaseExecutor tx, String tripId) async {
    final members = await tx.query('members', columns: ['id', 'device', 'is_child'], where: 'trip_id = ?', whereArgs: [tripId]);
    final devOf = {for (final m in members) m['id'] as String: m['device'] as String?};
    final children = {for (final m in members) if (m['is_child'] == 1) m['id'] as String};
    // телефоны убранных из поездки участников (их прежние записи остаются в силе при любом порядке прихода)
    final goneRaw = (await tx.query('kv', where: 'k = ?', whereArgs: ['gone_dev:$tripId'])).firstOrNull?['v'] as String?;
    final gone = goneRaw == null ? const <String, dynamic>{} : (jsonDecode(goneRaw) as Map).cast<String, dynamic>();
    String? devEver(String m) => devOf[m] ?? gone[m] as String?;
    final org = await _organizerTx(tx, tripId);
    String? guide = devOf.entries.where((e) => e.value != null && e.value == org).firstOrNull?.key;
    final evs = [
      for (final r in await tx.query('events',
          where: "trip_id = ? AND type = 'role' AND (st IS NULL OR st != ${EvSt.future})", whereArgs: [tripId], orderBy: 'ts ASC, id ASC'))
        SyncEvent.fromRow(r)
    ];
    // «взять роль гида» — запись о себе со своего телефона (взрослый)
    bool isTake(SyncEvent e) {
      final who = e.data['member'];
      return e.data['take'] == true && e.data['role'] == 'guide' && who is String && !children.contains(who) && devEver(who) == e.device;
    }

    // 1. доверенные: замыкание по всем записям, без учёта времени
    final ever = <String>{if (guide != null) guide}; // id участников, когда-либо бывших гидом или помощником
    final trusted = <String>{if (org != null) org, if (guide != null && devEver(guide) != null) devEver(guide)!};
    final grants = [
      for (final e in evs)
        if (e.data['member'] is String && (e.data['role'] == 'guide' || e.data['role'] == 'assistant')) e
    ];
    for (var changed = true; changed;) {
      changed = false;
      for (final e in grants) {
        final m = e.data['member'] as String;
        if (ever.contains(m)) continue;
        if (!trusted.contains(e.device) && !isTake(e)) continue;
        ever.add(m);
        final dv = devEver(m);
        if (dv != null) trusted.add(dv);
        changed = true;
      }
    }
    // 2. текущие роли: по каждому участнику действует последняя запись доверенного телефона (время, id)
    final orgMember = guide; // гид по умолчанию — организатор
    final last = <String, (String, int)>{}; // участник → (роль, порядковый номер записи)
    (String?, Set<String>) state() {
      String? g;
      var best = -1;
      for (final x in last.entries) {
        if (x.value.$1 == 'guide' && x.value.$2 > best) {
          best = x.value.$2;
          g = x.key;
        }
      }
      g ??= orgMember;
      return (
        g,
        {
          for (final x in last.entries)
            if (x.key != g && (x.value.$1 == 'guide' || x.value.$1 == 'assistant')) x.key, // прежний гид остаётся помощником
          if (orgMember != null && orgMember != g && !last.containsKey(orgMember)) orgMember,
        }
      );
    }

    for (var i = 0; i < evs.length; i++) {
      final e = evs[i];
      final m = e.data['member'];
      if (m is! String) continue;
      final role = e.data['role'] == 'guide' ? 'guide' : (e.data['role'] == 'assistant' ? 'assistant' : 'member');
      if (e.data['take'] == true) {
        // взять роль можно, только если помощников нет, а гид сутки не подавал признаков жизни (или гида нет)
        if (!isTake(e)) continue;
        final (g, helpers) = state();
        if (helpers.isNotEmpty || m == g) continue;
        if (g != null && !await _guideSilent(tx, tripId, devEver(g), e.ts)) continue;
      } else if (!trusted.contains(e.device)) {
        continue;
      }
      last[m] = (role, i);
    }
    final assistants = <String>{};
    (guide, _) = state();
    assistants.addAll(state().$2);
    return Roles(guide, assistants, orgDevice: org, devOf: devOf, everDevices: trusted);
  }

  /// Гид не писал в журнал за последние [hours] часов до момента [at] (нет телефона у гида — тоже «молчит»).
  Future<bool> _guideSilent(DatabaseExecutor tx, String tripId, String? guideDevice, int at, {int hours = 24}) async {
    if (guideDevice == null) return true;
    final r = await tx.rawQuery("SELECT COUNT(*) AS n FROM events WHERE trip_id = ? AND device = ? AND ts > ? AND ts <= ?",
        [tripId, guideDevice, at - hours * 3600000, at]);
    return ((r.first['n'] as int?) ?? 0) == 0;
  }

  /// Можно ли мне «взять роль гида»: я взрослый, помощников нет, гид молчит больше суток — или гида нет вовсе
  /// (организатор вышел из поездки). Нужна строка в «Важном» — её пишет интерфейс.
  Future<bool> canTakeGuide(String tripId) async {
    final r = await roles(tripId);
    final me = (await _db.query('members', where: 'trip_id = ? AND is_me = 1', whereArgs: [tripId])).firstOrNull;
    if (me == null || me['is_child'] == 1 || r.assistants.isNotEmpty || r.privilegedDevice(deviceId)) return false;
    if (me['device'] != null && me['device'] != deviceId) return false; // место привязано к другому телефону — запись не признают
    if (r.guide == null) {
      // «ничей» гид. Если организатором числится мой прежний id (ключ потерян) — у остальных моё место занято старым
      // телефоном, и мою запись они не признают: кнопку не показываем, чтобы не стать «гидом» только у себя
      return r.orgDevice != await getSetting('old_device_id');
    }
    return _guideSilent(_db, tripId, r.devOf[r.guide], DateTime.now().millisecondsSinceEpoch);
  }

  /// Взять роль гида на себя (см. [canTakeGuide]): запись role с признаком take и строка в «Важном».
  Future<void> takeGuideRole(String tripId) async {
    final me = (await _db.query('members', where: 'trip_id = ? AND is_me = 1', whereArgs: [tripId])).firstOrNull;
    if (me == null) return;
    final hadGuide = (await roles(tripId)).guide != null;
    await _one(tripId, 'role', {'member': me['id'], 'role': 'guide', 'take': true});
    await emitEvent(tripId, 'msg', Message(
      id: newId(),
      tripId: tripId,
      authorId: me['id'] as String,
      kind: MsgKind.system,
      text: hadGuide ? '${me['name']} взял(а) роль гида: прежний гид давно не был в сети' : '${me['name']} взял(а) роль гида: гида в поездке не было',
      created: DateTime.now(),
      channel: 1,
    ).toMap());
  }

  /// Я гид или помощник в этой поездке (или поездка ещё без участников — тогда организатор).
  Future<bool> isPrivileged(String tripId) async => (await roles(tripId)).privilegedDevice(deviceId);

  Future<Set<String>> arrivals(String tripId, String key) async {
    final r = await _db.query('arrivals', columns: ['member_id'], where: 'trip_id = ? AND mkey = ?', whereArgs: [tripId, key]);
    return {for (final x in r) x['member_id'] as String};
  }

  // ---------- 1.1.x: чат и деньги ----------

  /// Выбывшие участники: id → с какого момента (мс), объекты `leave`.
  Future<Map<String, int>> leftMembers(String tripId) async => {
        for (final o in await objs(tripId, 'leave')) '${o.data['member']}': (o.data['from'] as num?)?.toInt() ?? 0,
      };

  /// Кто записал трату (телефон), — не путать с плательщиком: id траты → телефон автора записи.
  Future<Map<String, String>> expenseAuthors(String tripId) async => {
        for (final e in await eventsOfType(tripId, 'expense'))
          if ((e.data['e'] as Map?)?['id'] is String) (e.data['e'] as Map)['id'] as String: e.device,
      };

  /// Правка траты целиком (описание, сумма, валюта, кто платил, доли) — у всех, последняя побеждает.
  Future<void> editExpenseFull(Expense e) => _one(e.tripId, 'expense.edit2', {
        ...e.toMap()..remove('created')..remove('trip_id'),
        'p': e.parts,
      });

  /// Отменить возврат (перевод). [text] — строка в чате, по-русски.
  Future<void> deleteTransfer(String tripId, String id, String text) => _one(tripId, 'transfer.del', {'id': id, 'text': text});

  /// Вернуть завершённую у всех поездку (гид или помощник).
  Future<void> unfinishTrip(Trip t, String byName) => _one(t.id, 'trip.unfinish', {'name': byName});

  /// Отменить своё «завершить у себя».
  Future<void> unfinishMine(String tripId) async {
    await setSetting('finish_me:$tripId', '');
    notifyListeners();
  }

  // ---------- выход из беседы (агент «приглашения») ----------

  /// Запись уже есть на сервере-«почте» (дошла до остальных).
  Future<bool> eventSent(String eventId) async {
    final r = await _db.query('events', columns: ['sent'], where: 'id = ?', whereArgs: [eventId]);
    return r.isNotEmpty && r.first['sent'] == 1;
  }

  /// Выйти из поездки или группы: строка «вышел(а)» и запись member.del от себя — у остальных человек пропадает
  /// из участников (если не платил). Возвращает id записи member.del. Сама беседа на телефоне остаётся.
  Future<String?> leaveTrip(String tripId) async {
    final me = (await _db.query('members', where: 'trip_id = ? AND is_me = 1', whereArgs: [tripId])).firstOrNull;
    if (me == null) return null;
    final t = (await _db.query('trips', columns: ['kind'], where: 'id = ?', whereArgs: [tripId])).firstOrNull;
    final where = t?['kind'] == 2 ? 'из группы' : 'из поездки';
    await emitEvent(tripId, 'msg', Message(
      id: newId(),
      tripId: tripId,
      authorId: me['id'] as String,
      kind: MsgKind.system,
      text: '${me['name']} вышел(а) $where',
      created: DateTime.now(),
    ).toMap());
    final e = await emitEvent(tripId, 'member.del', {'member': me['id']});
    return e.id;
  }

  // ---------- 1.2: фундамент ----------

  /// Кто добавил участника в беседу (телефон автора записи «member»): ему можно убрать участника.
  Future<String?> memberAddedBy(String tripId, String memberId) async {
    for (final e in await eventsOfType(tripId, 'member')) {
      if (e.data['id'] == memberId) return e.device;
    }
    return null;
  }

  /// Сколько телефонов в беседе (участники с известным телефоном, включая этот).
  Future<int> phonesInTrip(String tripId) async {
    final r = await _db.rawQuery('SELECT COUNT(DISTINCT device) AS n FROM members WHERE trip_id = ? AND device IS NOT NULL', [tripId]);
    return (r.first['n'] as int?) ?? 0;
  }

  /// Записи, отложенные или отвергнутые при применении (для диагностики): тип → сколько.
  Future<Map<String, int>> notAppliedStats(String tripId) async {
    final r = await _db.rawQuery('SELECT type, st, COUNT(*) AS n FROM events WHERE trip_id = ? AND st > 0 GROUP BY type, st', [tripId]);
    return {for (final x in r) '${x['type']}/${x['st']}': x['n'] as int};
  }

  /// Применённые записи о времени поездки в том порядке, в каком их получил ЭТОТ телефон: смены пояса,
  /// пункты плана и их правки, брони, точка сбора. Только чтение — для досчёта времени после чужой смены
  /// пояса (OrgService.fixTzLag).
  Future<List<SyncEvent>> timeLog(String tripId) async {
    final r = await _db.rawQuery(
        "SELECT * FROM events WHERE trip_id = ? AND st = ? AND (type IN ('plan', 'plan.edit', 'booking', 'meeting') "
        "OR (type = 'obj' AND data LIKE ?)) ORDER BY rowid",
        [tripId, EvSt.applied, '%"tz:$tripId"%']);
    return [for (final x in r) SyncEvent.fromRow(x)];
  }
}
