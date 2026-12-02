// Локальное хранилище Roamly Rest: всё лежит на телефоне (SQLite).
// Каждое изменение — запись в журнале (таблица events). Телефоны обмениваются записями,
// которых нет у другого (sync/nearby_sync.dart), и применяют их через Repo._apply.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random;

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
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

  /// Аватарка чата (JPEG base64): общая от создателя или своя «только для меня» (kv my_trip_avatar:<id>).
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
/// Тот же расчёт — на сервере (server/index.mjs: devFromPk).
String deviceIdFromKey(String pkB64) {
  final h = hash.sha256.convert(utf8.encode('roamly-dev:$pkB64')).toString();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20, 32)}';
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
  Roles(this.guide, this.assistants, {this.orgDevice, this.devOf = const {}});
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
  final String deviceId;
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
      version: 17,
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
      },
    );
    // ключ подписи записей: создаётся один раз; новый телефон получает id из ключа
    var seed = (await db.query('kv', where: 'k = ?', whereArgs: ['ed25519_seed'])).firstOrNull?['v'] as String?;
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
    await repo._reapplyAfterUpdate();
    return repo;
  }

  static final _rnd = Random.secure();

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

  /// Создаёт запись на этом телефоне и применяет её.
  Future<SyncEvent> _emit(DatabaseExecutor tx, String tripId, String type, Map<String, dynamic> data) async {
    _seq++;
    final e = SyncEvent(newId(), tripId, deviceId, _seq, DateTime.now().millisecondsSinceEpoch, type, data);
    await tx.insert('events', e.toRow());
    await _apply(tx, e);
    return e;
  }

  void _published(List<SyncEvent> list) {
    notifyListeners();
    for (final l in List.of(localEventListeners)) {
      l(list);
    }
  }

  /// Записи, пришедшие с другого телефона. Возвращает те, которых здесь ещё не было.
  Future<List<SyncEvent>> ingest(List<SyncEvent> events, {bool fromServer = false}) async {
    final fresh = <SyncEvent>[];
    final known = (await tripIds()).toSet();
    await _db.transaction((tx) async {
      for (final e in events) {
        if (!known.contains(e.tripId)) continue;
        final row = e.toRow();
        if (fromServer) row['sent'] = 1;
        final n = await tx.insert('events', row, conflictAlgorithm: ConflictAlgorithm.ignore);
        if (n == 0) {
          if (fromServer) await tx.update('events', {'sent': 1}, where: 'id = ?', whereArgs: [e.id]);
          continue; // уже есть
        }
        try {
          await _apply(tx, e);
        } catch (err) {
          debugPrint('sync: не удалось применить ${e.type}: $err');
        }
        fresh.add(e);
      }
    });
    if (fresh.isNotEmpty) {
      notifyListeners();
      for (final l in List.of(ingestListeners)) {
        l(fresh);
      }
    }
    return fresh;
  }

  /// Записи, которых ещё нет на сервере (свои и полученные от соседей рядом).
  Future<List<SyncEvent>> unsent({int limit = 200}) async {
    final r = await _db.query('events', where: 'sent = 0 OR sent IS NULL', orderBy: 'ts ASC', limit: limit);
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

  /// Записи поездки, которых нет у соседа с вектором [have].
  Future<List<SyncEvent>> missingFor(String tripId, Map<String, int> have) async {
    final r = await _db.query('events', where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'ts ASC');
    return [
      for (final row in r)
        if ((row['seq'] as int) > (have[row['device']] ?? 0)) SyncEvent.fromRow(row),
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
    final rows = await tx.query('events', where: 'trip_id = ? AND type = ?', whereArgs: [tripId, type], orderBy: 'ts ASC');
    for (final r in rows) {
      final ev = SyncEvent.fromRow(r);
      if (match(ev.data)) await _apply(tx, ev);
    }
  }

  /// Применение записи к таблицам. Результат одинаков при любом порядке и повторах.
  Future<void> _apply(DatabaseExecutor tx, SyncEvent e) async {
    final d = e.data;
    const ignore = ConflictAlgorithm.ignore;
    switch (e.type) {
      case 'msg':
        final m = _cols(d, ['id', 'trip_id', 'author_id', 'kind', 'text', 'ref_id', 'created', 'channel', 'reply_to']);
        if (!await _isDeleted(tx, m['id'] as String) && await tx.insert('messages', m, conflictAlgorithm: ignore) > 0) {
          // правка могла прийти раньше самого сообщения — применить её сейчас
          await _replay(tx, e.tripId, 'msg.edit', (x) => x['id'] == m['id']);
        }
        // Кто пишет текст, тот и владелец телефона: так узнаём телефон участника даже без «ident».
        if (d['author_id'] != null && d['kind'] == MsgKind.text.index) {
          await tx.rawUpdate('UPDATE members SET device = ? WHERE id = ? AND trip_id = ? AND device IS NULL',
              [e.device, d['author_id'], e.tripId]);
        }
      case 'wallet':
        await tx.insert('wallets', _cols(d, ['id', 'trip_id', 'name']), conflictAlgorithm: ignore);
      case 'member':
        final m = _cols(d, ['id', 'trip_id', 'name', 'is_child', 'wallet_id', 'device', 'pub'])..['is_me'] = 0;
        if (await _isDeleted(tx, m['id'] as String)) return;
        if (await tx.insert('members', m, conflictAlgorithm: ignore) > 0) {
          await _replay(tx, e.tripId, 'ident', (x) => x['member'] == m['id']); // телефон и новое имя могли прийти раньше
        }
      case 'ident':
        // какой телефон (и ключ) у участника; с 0.11 — ещё имя и кошелёк: участник появится, даже если
        // его запись «member» где-то потерялась, а новое имя заменит старое везде
        final w = d['wallet'];
        if (w is Map && w['id'] is String) {
          await tx.insert('wallets', {'id': w['id'], 'trip_id': e.tripId, 'name': w['name'] ?? ''}, conflictAlgorithm: ignore);
        }
        final name = d['name'] as String?;
        if (name != null && name.isNotEmpty && w is Map && w['id'] is String) {
          await tx.insert(
              'members',
              {
                'id': d['member'],
                'trip_id': e.tripId,
                'name': name,
                'is_child': d['child'] == true ? 1 : 0,
                'wallet_id': w['id'],
                'is_me': 0,
                'device': d['device'],
                'pub': d['pub'],
                'name_ts': e.ts,
              },
              conflictAlgorithm: ignore);
        }
        await tx.update('members', {'device': d['device'], 'pub': d['pub']},
            where: 'id = ? AND trip_id = ?', whereArgs: [d['member'], e.tripId]);
        if (name != null && name.isNotEmpty) {
          await tx.rawUpdate('UPDATE members SET name = ?, name_ts = ? WHERE id = ? AND trip_id = ? AND (name_ts IS NULL OR name_ts < ?)',
              [name, e.ts, d['member'], e.tripId, e.ts]);
          // тот же телефон в других беседах — тоже новое имя
          if (d['device'] is String) {
            await tx.rawUpdate('UPDATE members SET name = ?, name_ts = ? WHERE device = ? AND (name_ts IS NULL OR name_ts < ?)',
                [name, e.ts, d['device'], e.ts]);
          }
        }
      case 'avatar':
        final old = await tx.query('avatars', columns: ['ts'], where: 'device = ?', whereArgs: [e.device]);
        if (old.isNotEmpty && ((old.first['ts'] as int?) ?? 0) >= e.ts) return;
        await tx.insert('avatars', {'device': e.device, 'img': d['img'], 'ts': e.ts}, conflictAlgorithm: ConflictAlgorithm.replace);
        Avatars.put(e.device, d['img'] as String?);
      case 'pin':
        final id = d['id'] as String;
        if (await _isDeleted(tx, id)) return;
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
        // убрать метку может любой участник (пока нет ролей, ТЗ 6.11); в «Важном» видно, кто убрал
        final id = d['id'] as String;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        final had = await tx.query('pins', columns: ['text'], where: 'id = ?', whereArgs: [id]);
        await tx.delete('pins', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'ref_id = ?', whereArgs: ['pin:$id']);
        if (d['by'] != null) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-${e.id}',
              tripId: e.tripId,
              kind: MsgKind.system,
              text: '📌 ${d['by']} убрал(а) метку${had.isEmpty ? '' : ' «${had.first['text']}»'}',
              created: DateTime.fromMillisecondsSinceEpoch(e.ts),
              channel: 1,
            ).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'rcpt':
        await tx.insert('receipts', {'trip_id': e.tripId, 'device': e.device, 'member_id': d['member']},
            conflictAlgorithm: ignore);
        await tx.rawUpdate(
          'UPDATE receipts SET member_id = ?, delivered = MAX(delivered, ?), read = MAX(read, ?) WHERE trip_id = ? AND device = ?',
          [d['member'], (d['d'] as num?)?.toInt() ?? 0, (d['r'] as num?)?.toInt() ?? 0, e.tripId, e.device],
        );
      case 'loc.ask':
        break; // «Где ты?» показывает приложение получателя (LocationService.asked)
      case 'dm':
      case 'invite.no':
        break; // приглашения и отказы обрабатывает DirectService
      case 'meeting':
        // побеждает самая поздняя точка сбора; «снять» — та же запись с clear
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
          },
          where: 'id = ? AND (meeting_ts IS NULL OR meeting_ts < ?)',
          whereArgs: [e.tripId, e.ts],
        );
        if (clear) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-${e.id}',
              tripId: e.tripId,
              kind: MsgKind.system,
              text: '📍 ${d['name'] ?? ''} снял(а) точку сбора',
              created: DateTime.fromMillisecondsSinceEpoch(e.ts),
              channel: 1,
            ).toMap(),
            conflictAlgorithm: ignore,
          );
          return;
        }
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
          'id', 'trip_id', 'title', 'category', 'amount_cents', 'currency', //
          'rate', 'trip_cents', 'payer_id', 'mode', 'created',
        ]);
        final id = ex['id'] as String;
        if (await _isDeleted(tx, id)) return;
        final n = await tx.insert('expenses', ex, conflictAlgorithm: ignore);
        if (n == 0) return;
        for (final entry in (d['p'] as Map).entries) {
          await tx.insert('expense_parts', {'expense_id': id, 'wallet_id': entry.key, 'cents': entry.value});
        }
        await _replay(tx, e.tripId, 'expense.edit', (x) => x['id'] == id);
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
      case 'expense.edit':
        final id = d['id'] as String;
        final row = (await tx.query('expenses', columns: ['edit_ts'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null || e.ts <= ((row['edit_ts'] as int?) ?? 0)) break;
        await tx.update(
            'expenses',
            {
              'edit_ts': e.ts,
              if (d['trip_cents'] != null) 'trip_cents': d['trip_cents'],
              if (d['amount_cents'] != null) 'amount_cents': d['amount_cents'],
              if (d['rate'] != null) 'rate': d['rate'],
              if (d['mode'] != null) 'mode': d['mode'],
            },
            where: 'id = ?',
            whereArgs: [id]);
        await tx.delete('expense_parts', where: 'expense_id = ?', whereArgs: [id]);
        for (final entry in (d['p'] as Map).entries) {
          await tx.insert('expense_parts', {'expense_id': id, 'wallet_id': entry.key, 'cents': entry.value});
        }
      case 'expense.del':
        final id = d['id'] as String;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('expense_parts', where: 'expense_id = ?', whereArgs: [id]);
        await tx.delete('expenses', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'ref_id = ?', whereArgs: [id]);
      case 'transfer':
        final t = _cols((d['t'] as Map).cast<String, dynamic>(),
            ['id', 'trip_id', 'from_wallet', 'to_wallet', 'cents', 'created']);
        final n = await tx.insert('transfers', t, conflictAlgorithm: ignore);
        final text = d['text'] as String?;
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
      case 'plan':
        final i = _cols((d['i'] as Map).cast<String, dynamic>(), ['id', 'trip_id', 'day', 'time', 'title', 'done', 'lat', 'lng', 'at', 'note', 'link', 'files']);
        if (!await _isDeleted(tx, i['id'] as String) && await tx.insert('plan_items', {...i, 'done_ts': 0}, conflictAlgorithm: ignore) > 0) {
          await _replay(tx, e.tripId, 'plan.done', (x) => x['id'] == i['id']); // галочка могла прийти раньше пункта
          await _replay(tx, e.tripId, 'plan.edit', (x) => x['id'] == i['id']); // и правка тоже
        }
      case 'plan.edit':
        // правит любой участник; побеждает последняя правка
        final upd = <String, Object?>{'edit_ts': e.ts};
        for (final k in ['day', 'time', 'title', 'lat', 'lng', 'at', 'note', 'link']) {
          if (d.containsKey(k)) upd[k] = d[k];
        }
        if (d.containsKey('files')) upd['files'] = jsonEncode(d['files']);
        await tx.update('plan_items', upd, where: 'id = ? AND (edit_ts IS NULL OR edit_ts < ?)', whereArgs: [d['id'], e.ts]);
      case 'plan.done':
        // побеждает последняя отметка
        await tx.update('plan_items', {'done': d['done'] == true ? 1 : 0, 'done_ts': e.ts},
            where: 'id = ? AND (done_ts IS NULL OR done_ts < ?)', whereArgs: [d['id'], e.ts]);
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
        // общая аватарка чата: последняя смена побеждает
        await tx.rawUpdate('UPDATE trips SET avatar = ?, avatar_ts = ? WHERE id = ? AND (avatar_ts IS NULL OR avatar_ts < ?)',
            [(d['img'] as String?)?.isEmpty ?? true ? null : d['img'], e.ts, e.tripId, e.ts]);
        await tx.insert(
          'messages',
          Message(
            id: 'm-${e.id}',
            tripId: e.tripId,
            kind: MsgKind.system,
            text: '🖼 ${d['name'] ?? ''} ${(d['img'] as String?)?.isEmpty ?? true ? 'убрал(а)' : 'сменил(а)'} фото чата',
            created: DateTime.fromMillisecondsSinceEpoch(e.ts),
          ).toMap(),
          conflictAlgorithm: ignore,
        );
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
        await tx.insert(
          'messages',
          Message(
            id: 'm-${e.id}',
            tripId: e.tripId,
            authorId: d['member'] as String?,
            kind: MsgKind.system,
            text: '🆘 ${d['name'] ?? ''}: SOS!${d['lat'] != null ? ' · на карте' : ''}',
            refId: 'sos:${d['id']}',
            created: DateTime.fromMillisecondsSinceEpoch(e.ts),
            channel: 1,
          ).toMap(),
          conflictAlgorithm: ignore,
        );
        await _replay(tx, e.tripId, 'sos.end', (x) => x['id'] == d['id']);
      case 'sos.end':
        final n = await tx.update('sos', {'ended': e.ts}, where: 'id = ? AND (ended IS NULL OR ended = 0)', whereArgs: [d['id']]);
        if (n > 0) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-${e.id}',
              tripId: e.tripId,
              kind: MsgKind.system,
              text: '✅ ${d['name'] ?? ''}: тревога снята — всё в порядке',
              created: DateTime.fromMillisecondsSinceEpoch(e.ts),
              channel: 1,
            ).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'member.del':
        // приглашённый отказался (и ещё ни в чём не участвовал) — убрать из списка
        final mid = d['member'] as String?;
        if (mid == null) return;
        final used = await tx.rawQuery('SELECT 1 FROM expenses WHERE trip_id = ? AND payer_id = ? LIMIT 1', [e.tripId, mid]);
        if (used.isNotEmpty) return;
        await tx.insert('deleted', {'id': mid, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('members', where: 'id = ? AND trip_id = ? AND is_me = 0', whereArgs: [mid, e.tripId]);
        if (d['text'] != null) {
          await tx.insert(
            'messages',
            Message(id: 'm-${e.id}', tripId: e.tripId, kind: MsgKind.system, text: d['text'] as String, created: DateTime.fromMillisecondsSinceEpoch(e.ts)).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'trip.finish':
        // организатор завершил поездку у всех: побеждает самое раннее завершение
        await tx.rawUpdate('UPDATE trips SET finished_at = ?, finished_by = ? WHERE id = ? AND (finished_at IS NULL OR finished_at = 0 OR finished_at > ?)',
            [e.ts, d['name'], e.tripId, e.ts]);
        await tx.insert(
          'messages',
          Message(
            id: 'm-${e.id}',
            tripId: e.tripId,
            kind: MsgKind.system,
            text: '🏁 ${d['name'] ?? ''} завершил(а) поездку. День на фото — потом фотокнига',
            created: DateTime.fromMillisecondsSinceEpoch(e.ts),
            channel: 1,
          ).toMap(),
          conflictAlgorithm: ignore,
        );
      case 'call.end':
        // звонок закончился: строка в чате «Пропущенный звонок · перезвонить» вместо «войти»
        final room = d['room'] as String?;
        if (room == null) return;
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
          await tx.update('messages', {'ref_id': 'callx:$room:${video ? 1 : 0}', 'text': text}, where: 'id = ?', whereArgs: [r['id']]);
        }
      case 'pack.add':
        if (await _isDeleted(tx, d['id'] as String)) return;
        await tx.insert('pack_items', {'id': d['id'], 'trip_id': e.tripId, 'text': d['text'], 'each': d['each'] == false ? 0 : 1,
          'author_id': d['author'], 'created': e.ts}, conflictAlgorithm: ignore);
      case 'pack.del':
        await tx.insert('deleted', {'id': d['id'], 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('pack_items', where: 'id = ?', whereArgs: [d['id']]);
        await tx.delete('pack_checks', where: 'item_id = ?', whereArgs: [d['id']]);
      case 'pack.check':
        // галочка участника: последняя по времени побеждает; может прийти раньше самой вещи
        final old = await tx.query('pack_checks', where: 'item_id = ? AND member_id = ?', whereArgs: [d['item'], d['member']]);
        if (old.isNotEmpty && (old.first['ts'] as int) > e.ts) return;
        await tx.insert('pack_checks', {'item_id': d['item'], 'member_id': d['member'], 'trip_id': e.tripId, 'done': d['done'] == true ? 1 : 0, 'ts': e.ts},
            conflictAlgorithm: ConflictAlgorithm.replace);
      case 'booking':
        if (await _isDeleted(tx, d['id'] as String)) return;
        final old = await tx.query('bookings', columns: ['ts'], where: 'id = ?', whereArgs: [d['id']]);
        if (old.isNotEmpty && (old.first['ts'] as int) > e.ts) return;
        await tx.insert('bookings', {...Booking.fromJson(d).toRow(), 'trip_id': e.tripId, 'ts': e.ts}, conflictAlgorithm: ConflictAlgorithm.replace);
      case 'booking.del':
        await tx.insert('deleted', {'id': d['id'], 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('bookings', where: 'id = ?', whereArgs: [d['id']]);
      case 'doc.share' || 'doc.unshare' || 'doc.seen':
        break; // документы для гида: обрабатывает docs/docs_service.dart
      case 'plan.del':
        await tx.insert('deleted', {'id': d['id'], 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('plan_items', where: 'id = ?', whereArgs: [d['id']]);
      case 'media':
        final m = Media.fromMap({...d, 'trip_id': e.tripId});
        if (await _isDeleted(tx, m.id)) return;
        final n = await tx.insert('media', m.toMap(), conflictAlgorithm: ignore);
        if (n == 0) return;
        if (m.channel == mediaAlbumOnly) return; // фото, добавленное само из галереи, — только в альбом, без строки в чате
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
          ).toMap(),
          conflictAlgorithm: ignore,
        );
      case 'msg.edit':
        // правит только автор; побеждает последняя правка
        await tx.update('messages', {'text': d['text'], 'edited': e.ts},
            where: 'id = ? AND author_id = ? AND (edited IS NULL OR edited < ?)', whereArgs: [d['id'], d['author'], e.ts]);
      case 'msg.del':
        final id = d['id'] as String;
        final own = await tx.query('messages', columns: ['author_id'], where: 'id = ?', whereArgs: [id]);
        if (own.isNotEmpty && own.first['author_id'] != d['author']) return;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        await tx.delete('messages', where: 'id = ?', whereArgs: [id]);
        await tx.delete('reactions', where: 'msg_id = ?', whereArgs: [id]);
      case 'react':
        final emoji = (d['e'] as String?) ?? '';
        final old = await tx.query('reactions', columns: ['ts'], where: 'msg_id = ? AND member_id = ?', whereArgs: [d['msg'], d['member']]);
        if (old.isNotEmpty && ((old.first['ts'] as int?) ?? 0) > e.ts) return;
        if (emoji.isEmpty) {
          await tx.delete('reactions', where: 'msg_id = ? AND member_id = ?', whereArgs: [d['msg'], d['member']]);
        } else {
          await tx.insert('reactions', {'msg_id': d['msg'], 'trip_id': e.tripId, 'member_id': d['member'], 'emoji': emoji, 'ts': e.ts},
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
      case 'poll':
        final id = d['id'] as String;
        if (await _isDeleted(tx, id)) return;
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
        if (n == 0) return;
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
          ).toMap(),
          conflictAlgorithm: ignore,
        );
      case 'vote':
        final old = await tx.query('votes', columns: ['ts'], where: 'poll_id = ? AND member_id = ?', whereArgs: [d['poll'], d['member']]);
        if (old.isNotEmpty && ((old.first['ts'] as int?) ?? 0) > e.ts) return;
        await tx.insert('votes', {'poll_id': d['poll'], 'trip_id': e.tripId, 'member_id': d['member'], 'choices': jsonEncode(d['c'] ?? []), 'ts': e.ts},
            conflictAlgorithm: ConflictAlgorithm.replace);
      case 'arrived':
        final n = await tx.insert('arrivals', {'trip_id': e.tripId, 'member_id': d['member'], 'mkey': d['key'], 'ts': e.ts},
            conflictAlgorithm: ignore);
        if (n > 0) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-${e.id}',
              tripId: e.tripId,
              kind: MsgKind.system,
              text: '📍 ${d['name'] ?? ''} на месте',
              created: DateTime.fromMillisecondsSinceEpoch(e.ts),
              channel: 1,
            ).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'media.del':
        final id = d['id'] as String;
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
      case 'expense.edit2':
        // полная правка траты (описание, сумма, валюта, кто платил, доли); последняя побеждает по ts
        final id = d['id'] as String;
        final row = (await tx.query('expenses', columns: ['edit_ts'], where: 'id = ?', whereArgs: [id])).firstOrNull;
        if (row == null || e.ts <= ((row['edit_ts'] as int?) ?? 0)) break;
        await tx.update(
            'expenses',
            {
              'edit_ts': e.ts,
              for (final k in const ['title', 'category', 'amount_cents', 'currency', 'rate', 'trip_cents', 'payer_id', 'mode'])
                if (d[k] != null) k: d[k],
            },
            where: 'id = ?',
            whereArgs: [id]);
        if (d['p'] is Map) {
          await tx.delete('expense_parts', where: 'expense_id = ?', whereArgs: [id]);
          for (final entry in (d['p'] as Map).entries) {
            await tx.insert('expense_parts', {'expense_id': id, 'wallet_id': entry.key, 'cents': entry.value});
          }
        }
        await tx.update('messages', {if (d['title'] != null) 'text': d['title'], if (d['payer_id'] != null) 'author_id': d['payer_id']},
            where: 'ref_id = ? AND trip_id = ?', whereArgs: [id, e.tripId]);
      case 'transfer.del':
        // отмена возврата: перевод исчезает из балансов, в чате — строка, кто отменил
        final id = d['id'] as String;
        await tx.insert('deleted', {'id': id, 'trip_id': e.tripId}, conflictAlgorithm: ignore);
        final n = await tx.delete('transfers', where: 'id = ?', whereArgs: [id]);
        await tx.delete('messages', where: 'id = ?', whereArgs: ['m-$id']);
        final text = d['text'] as String?;
        if (n > 0 && text != null && text.isNotEmpty) {
          await tx.insert(
            'messages',
            Message(id: 'm-${e.id}', tripId: e.tripId, kind: MsgKind.system, text: text, created: DateTime.fromMillisecondsSinceEpoch(e.ts)).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      case 'trip.unfinish':
        // гид вернул поездку: отменяет завершение, сделанное раньше этой записи
        final n = await tx.rawUpdate('UPDATE trips SET finished_at = 0, finished_by = NULL WHERE id = ? AND finished_at > 0 AND finished_at <= ?', [e.tripId, e.ts]);
        if (n > 0) {
          await tx.insert(
            'messages',
            Message(
              id: 'm-${e.id}',
              tripId: e.tripId,
              kind: MsgKind.system,
              text: '↩️ ${d['name'] ?? ''} вернул(а) поездку — она снова идёт',
              created: DateTime.fromMillisecondsSinceEpoch(e.ts),
              channel: 1,
            ).toMap(),
            conflictAlgorithm: ignore,
          );
        }
      default:
        debugPrint('sync: неизвестный тип записи ${e.type} — пропускаем (новая версия у соседа)');
    }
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
        batch.rawUpdate('UPDATE members SET device = ? WHERE id = ? AND trip_id = ? AND device IS NULL',
            [row['device'], d['author_id'], row['trip_id']]);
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

  /// Удаляет поездку только с этого телефона.
  Future<void> deleteTrip(String tripId) async {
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
      for (final t in ['expenses', 'messages', 'members', 'wallets', 'transfers', 'plan_items', 'events', 'deleted', 'media', 'reactions', 'polls', 'votes', 'arrivals', 'pins', 'sos']) {
        await tx.delete(t, where: 'trip_id = ?', whereArgs: [tripId]);
      }
      await tx.delete('trips', where: 'id = ?', whereArgs: [tripId]);
    });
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
  Future<void> setMeeting(Trip trip, String text, String time, String? authorId, {double? lat, double? lng, int until = 0}) async {
    trip.meetingText = text;
    trip.meetingTime = time;
    trip.meetingLat = lat;
    trip.meetingLng = lng;
    trip.meetingUntil = until;
    await _one(trip.id, 'meeting', {'text': text, 'time': time, 'lat': lat, 'lng': lng, 'author': authorId, if (until > 0) 'until': until});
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

  Future<void> addExpense(Expense e, String? authorId) => _one(e.tripId, 'expense', {'e': e.toMap(), 'p': e.parts});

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
    for (final r in await _db.query('reactions', where: 'trip_id = ?', whereArgs: [tripId])) {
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
    final r = await _db.query('events', where: 'trip_id = ? AND type = ?', whereArgs: [tripId, type], orderBy: 'ts ASC');
    return r.map(SyncEvent.fromRow).toList();
  }

  /// Фото с местом съёмки — точки на карте.
  Future<List<Media>> geoPhotos(String tripId) async {
    final r = await _db.query('media', where: 'trip_id = ? AND lat IS NOT NULL AND kind = ?', whereArgs: [tripId, MediaKind.photo.index]);
    return r.map(Media.fromMap).toList();
  }

  // ---------- завершение поездки и фотокнига (ТЗ 6.12) ----------

  /// Телефон организатора — того, кто создал поездку (первая запись в журнале).
  Future<String?> organizerDevice(String tripId) async {
    final r = await _db.query('events', columns: ['device'], where: 'trip_id = ?', whereArgs: [tripId], orderBy: 'ts ASC, seq ASC', limit: 1);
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

  /// Роли в поездке. Гид — организатор (создатель), пока роль не передана. Запись о роли принимается,
  /// только если её сделал телефон гида или помощника на тот момент — участник сам себя не повысит.
  Future<Roles> roles(String tripId) async {
    final members = await _db.query('members', columns: ['id', 'device'], where: 'trip_id = ?', whereArgs: [tripId]);
    final devOf = {for (final m in members) m['id'] as String: m['device'] as String?};
    final org = await organizerDevice(tripId);
    String? guide = devOf.entries.where((e) => e.value != null && e.value == org).firstOrNull?.key;
    final assistants = <String>{};
    bool can(String device) =>
        device == org && guide == null ||
        (guide != null && devOf[guide] == device) ||
        assistants.any((a) => devOf[a] == device);
    for (final e in await eventsOfType(tripId, 'role')) {
      if (!can(e.device)) continue;
      final m = e.data['member'] as String?;
      if (m == null) continue;
      switch (e.data['role']) {
        case 'guide':
          if (guide != null && guide != m) assistants.add(guide);
          guide = m;
          assistants.remove(m);
        case 'assistant':
          if (m != guide) assistants.add(m);
        default:
          assistants.remove(m);
      }
    }
    return Roles(guide, assistants, orgDevice: org, devOf: devOf);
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
}
