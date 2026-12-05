// 1.1 — организация поездки (ТЗ «Замечания после 1.0.9», пп. 3–14):
// роли, распределение людей, анкеты гида, прибытие/отъезд, запись на активности, билеты на каждого,
// дни плана, памятки, сборы денег и выбывание, погода, часовой пояс поездки.
//
// Всё общее — объекты «obj» в журнале (Repo.putObj, последняя версия побеждает).
// Приватное (ответы «только гиду», билеты конкретному человеку, файлы) шифруется открытым ключом
// телефона получателя (DirectService.sealFor) — остальные участники и сервер прочитать не могут.
// Файлы получателю — через сервер одноразово (/blob/<хеш>/doc-…, удаляется после первой доставки).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:timezone/data/latest_10y.dart' as tzdata;
import 'package:timezone/timezone.dart' as tzl;

import '../app_state.dart' show TrafficMeter;
import '../i18n.dart';
import '../data.dart';
import '../docs/docs_service.dart' show DocsService;
import '../media/media_service.dart' show MediaService;
import '../sync/direct.dart';
import '../sync/nearby_sync.dart';
import '../sync/push.dart' show showTripNotice;
import '../sync/server_sync.dart' show serverHost, ServerAuth;

// ---------------- виды объектов ----------------

const kAlloc = 'alloc', kForm = 'form', kAns = 'ans', kSignup = 'signup', kSign = 'sign';
const kFund = 'fund', kFpay = 'fpay', kLeave = 'leave', kMemo = 'memo', kDay = 'day';
const kTz = 'tz', kMark = 'mark', kTrack = 'track', kTicket = 'tkt';
const kSignPay = 'spay', kTicketGot = 'tgot';

String dayKey(DateTime d) => '${d.year}${d.month.toString().padLeft(2, '0')}${d.day.toString().padLeft(2, '0')}';

// ---------------- анкеты ----------------

/// Вид поля анкеты (название поля гид пишет сам).
enum FieldType { text, phone, date, number, yesno, choice, file, doc, place, arrive, depart }

const fieldTypeNames = {
  FieldType.text: 'Текст или примечание',
  FieldType.phone: 'Телефон',
  FieldType.date: 'Дата',
  FieldType.number: 'Число',
  FieldType.yesno: 'Да / нет',
  FieldType.choice: 'Выбор из вариантов',
  FieldType.file: 'Файл или фото',
  FieldType.doc: 'Документ из «Моих документов»',
  FieldType.place: 'Место на карте',
  FieldType.arrive: 'Путь туда (прибытие)',
  FieldType.depart: 'Путь обратно (отъезд)',
};

class QField {
  String id;
  String label;
  FieldType type;
  bool required;
  String hint;
  List<String> options;
  bool other; // «свой вариант»
  bool public; // ответ видят все участники (иначе — только гид и помощники)
  bool emergency; // экстренный контакт: виден гиду в карточке участника и при SOS
  QField({
    String? id,
    required this.label,
    this.type = FieldType.text,
    this.required = false,
    this.hint = '',
    List<String>? options,
    this.other = false,
    this.public = false,
    this.emergency = false,
  })  : id = id ?? newId().substring(0, 8),
        options = options ?? [];
  Map<String, dynamic> toJson() => {
        'id': id,
        'label': label,
        't': type.name,
        if (required) 'req': true,
        if (hint.isNotEmpty) 'hint': hint,
        if (options.isNotEmpty) 'opts': options,
        if (other) 'other': true,
        if (public && type != FieldType.doc) 'pub': true, // документы никогда не «видят все»
        if (emergency) 'em': true,
      };
  static QField fromJson(Map j) => QField(
        id: '${j['id']}',
        label: '${j['label'] ?? ''}',
        type: FieldType.values.where((t) => t.name == j['t']).firstOrNull ?? FieldType.text,
        required: j['req'] == true,
        hint: '${j['hint'] ?? ''}',
        options: [for (final o in (j['opts'] as List? ?? const [])) '$o'],
        other: j['other'] == true,
        public: j['pub'] == true && j['t'] != FieldType.doc.name,
        emergency: j['em'] == true,
      );
  /// Ответ видят все — кроме документов: они уходят только гиду и помощникам защищённой отправкой.
  bool get isPublic => public && type != FieldType.doc;
  QField copy() => QField.fromJson(toJson());
}

/// Кому адресован запрос: всем, выбранным или старшим в распределениях.
/// Гид и помощники — не адресаты своих запросов, если не стоит галочка «и мне тоже» ([staffToo]).
class FormDef {
  String id;
  String title;
  List<QField> fields;
  String to; // 'all' | 'leaders' | 'some'
  List<String> some;
  int due; // мс, 0 — без срока
  bool staffToo;
  FormDef({String? id, required this.title, List<QField>? fields, this.to = 'all', List<String>? some, this.due = 0, this.staffToo = false})
      : id = id ?? newId(),
        fields = fields ?? [],
        some = some ?? [];
  Map<String, dynamic> toJson() => {
        'title': title,
        'fields': [for (final f in fields) f.toJson()],
        'to': to,
        if (some.isNotEmpty) 'some': some,
        if (due > 0) 'due': due,
        if (staffToo) 'me': true,
      };
  static FormDef fromObj(Obj o) => fromJson(o.data, id: o.id);
  static FormDef fromJson(Map j, {String? id}) => FormDef(
        id: id,
        title: '${j['title'] ?? ''}',
        fields: [for (final f in (j['fields'] as List? ?? const [])) QField.fromJson(f as Map)],
        to: '${j['to'] ?? 'all'}',
        some: [for (final x in (j['some'] as List? ?? const [])) '$x'],
        due: (j['due'] as num?)?.toInt() ?? 0,
        staffToo: j['me'] == true,
      );

  /// Должен ли участник [memberId] ответить ([leaders] — старшие в распределениях, [staff] — гид и помощники).
  /// Выбранных поимённо ('some') спрашиваем всегда — гид сам их отметил.
  bool isFor(String memberId, Set<String> leaders, {Set<String> staff = const {}}) {
    if (to == 'some') return some.contains(memberId);
    if (!staffToo && staff.contains(memberId)) return false;
    return to == 'leaders' ? leaders.contains(memberId) : true;
  }
}

/// Готовые стартовые шаблоны анкет (можно менять и удалять — они копируются в «Мои шаблоны»).
List<FormDef> starterForms() => [
      FormDef(title: 'Экстренная связь', fields: [
        QField(label: 'Кому звонить, если с вами что-то случится', type: FieldType.text, required: true, hint: 'Имя и кем приходится'),
        QField(label: 'Телефон экстренного контакта', type: FieldType.phone, required: true, emergency: true),
        QField(label: 'Важное о здоровье', hint: 'Аллергии, лекарства, хронические болезни'),
      ]),
      FormDef(title: 'Паспортные данные', fields: [
        QField(label: 'Имя и фамилия латиницей, как в паспорте', required: true),
        QField(label: 'Номер паспорта', required: true),
        QField(label: 'Срок действия паспорта', type: FieldType.date),
        QField(label: 'Дата рождения', type: FieldType.date),
        QField(label: 'Гражданство'),
      ]),
      FormDef(title: 'Питание и аллергии', fields: [
        QField(label: 'Питание', type: FieldType.choice, options: ['Без ограничений', 'Вегетарианское', 'Веганское'], other: true, public: true),
        QField(label: 'Аллергии', public: true),
      ]),
      FormDef(title: 'Водитель', to: 'leaders', fields: [
        QField(label: 'Водительские права', type: FieldType.doc, required: true),
        QField(label: 'Стаж вождения, лет', type: FieldType.number),
      ]),
      FormDef(title: 'Прибытие и отъезд', fields: [
        QField(label: 'Путь туда', type: FieldType.arrive, required: true),
        QField(label: 'Путь обратно', type: FieldType.depart),
      ]),
    ];

/// Отрезок пути: как, откуда, куда, когда (мс), рейс/поезд, примечание.
class Leg {
  String how, from, to, no, note;
  int at;
  Leg({this.how = '', this.from = '', this.to = '', this.no = '', this.note = '', this.at = 0});
  Map<String, dynamic> toJson() => {'how': how, 'from': from, 'to': to, 'no': no, 'note': note, 'at': at};
  static Leg fromJson(Map j) => Leg(
        how: '${j['how'] ?? ''}',
        from: '${j['from'] ?? ''}',
        to: '${j['to'] ?? ''}',
        no: '${j['no'] ?? ''}',
        note: '${j['note'] ?? ''}',
        at: (j['at'] as num?)?.toInt() ?? 0,
      );
  static List<Leg> listOf(Object? v) => v is List ? [for (final x in v) if (x is Map) Leg.fromJson(x)] : [];
}

/// Ответ участника на анкету: открытые значения + расшифрованные (если они для меня).
class Answer {
  final String formId, memberId;
  final Map<String, dynamic> values;
  final int ts;
  final bool sealedForMe; // приватная часть была, и мне её открыли
  final bool hasPrivate;
  Answer(this.formId, this.memberId, this.values, this.ts, {this.sealedForMe = false, this.hasPrivate = false});
}

// ---------------- распределение ----------------

class Unit {
  String id, name, kind;
  int cap; // 0 — без ограничения
  String? leader;
  List<String> members;
  Map<String, String> fields;
  Unit({String? id, required this.name, this.kind = '', this.cap = 0, this.leader, List<String>? members, Map<String, String>? fields})
      : id = id ?? newId().substring(0, 8),
        members = members ?? [],
        fields = fields ?? {};
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        if (kind.isNotEmpty) 'kind': kind,
        if (cap > 0) 'cap': cap,
        if (leader != null) 'leader': leader,
        'members': members,
        if (fields.isNotEmpty) 'fields': fields,
      };
  static Unit fromJson(Map j) => Unit(
        id: '${j['id']}',
        name: '${j['name'] ?? ''}',
        kind: '${j['kind'] ?? ''}',
        cap: (j['cap'] as num?)?.toInt() ?? 0,
        leader: j['leader'] as String?,
        members: [for (final m in (j['members'] as List? ?? const [])) '$m'],
        fields: {for (final e in ((j['fields'] as Map?) ?? const {}).entries) '${e.key}': '${e.value}'},
      );
}

/// Распределение: «Во что делим людей» — машины, лодки, палатки, номера, команды…
class Alloc {
  String id, name, type, leaderLabel, period; // period: trip | days | nightly
  int from, to; // дни (мс) для period=days
  List<String> leaderDocs, fieldNames;
  List<Unit> units;
  Alloc({
    String? id,
    required this.name,
    this.type = '',
    this.leaderLabel = '',
    this.period = 'trip',
    this.from = 0,
    this.to = 0,
    List<String>? leaderDocs,
    List<String>? fieldNames,
    List<Unit>? units,
  })  : id = id ?? newId(),
        leaderDocs = leaderDocs ?? [],
        fieldNames = fieldNames ?? [],
        units = units ?? [];
  Map<String, dynamic> toJson() => {
        'name': name,
        'type': type,
        'leader': leaderLabel,
        'period': period,
        if (from > 0) 'from': from,
        if (to > 0) 'to': to,
        if (leaderDocs.isNotEmpty) 'docs': leaderDocs,
        if (fieldNames.isNotEmpty) 'fn': fieldNames,
        'units': [for (final u in units) u.toJson()],
      };
  static Alloc fromObj(Obj o) => fromJson(o.data, id: o.id);
  static Alloc fromJson(Map j, {String? id}) => Alloc(
        id: id,
        name: '${j['name'] ?? ''}',
        type: '${j['type'] ?? ''}',
        leaderLabel: '${j['leader'] ?? ''}',
        period: '${j['period'] ?? 'trip'}',
        from: (j['from'] as num?)?.toInt() ?? 0,
        to: (j['to'] as num?)?.toInt() ?? 0,
        leaderDocs: [for (final x in (j['docs'] as List? ?? const [])) '$x'],
        fieldNames: [for (final x in (j['fn'] as List? ?? const [])) '$x'],
        units: [for (final u in (j['units'] as List? ?? const [])) Unit.fromJson(u as Map)],
      );
  Unit? unitOf(String memberId) => units.where((u) => u.members.contains(memberId) || u.leader == memberId).firstOrNull;

  /// Записи до 1.2 хранили единицы внутри распределения — при следующем сохранении они станут отдельными объектами.
  bool legacy = false;

  /// Шапка распределения без единиц: единицы — отдельные объекты `unit:<распределение>:<единица>`,
  /// чтобы два человека, правящие разные машины/номера, не затирали друг друга.
  Map<String, dynamic> toHeadJson() => toJson()..remove('units');

  static String unitObjId(String allocId, String unitId) => 'unit:$allocId:$unitId';
  static bool isUnitObj(Obj o) => o.id.startsWith('unit:');

  /// Данные объекта-единицы: порядок `o` нужен, чтобы единицы шли как их расставил гид.
  static Map<String, dynamic> unitObjData(String allocId, Unit u, int order) => {'alloc': allocId, 'o': order, ...u.toJson()};

  /// Собрать распределения из объектов: шапки + отдельные единицы (поверх старых встроенных).
  static List<Alloc> assemble(Iterable<Obj> objs) {
    final heads = <String, Alloc>{};
    final byAlloc = <String, List<(int, Unit)>>{};
    for (final o in objs) {
      if (isUnitObj(o)) {
        byAlloc.putIfAbsent('${o.data['alloc']}', () => []).add(((o.data['o'] as num?)?.toInt() ?? 0, Unit.fromJson(o.data)));
      } else {
        final a = fromObj(o);
        a.legacy = a.units.isNotEmpty;
        heads[o.id] = a;
      }
    }
    for (final e in heads.entries) {
      final l = byAlloc[e.key];
      if (l == null) continue;
      l.sort((x, y) => x.$1.compareTo(y.$1));
      for (final (_, u) in l) {
        final i = e.value.units.indexWhere((x) => x.id == u.id);
        if (i >= 0) {
          e.value.units[i] = u;
        } else {
          e.value.units.add(u);
        }
      }
    }
    return heads.values.toList();
  }

  /// Копия (для сравнения «до» и «после» правки).
  Alloc copy() {
    final a = Alloc.fromJson(toJson(), id: id);
    a.legacy = legacy;
    return a;
  }
}

/// Подсказки (не ограничения): типы распределений, виды единиц и подписи старшего.
const allocTypeHints = ['Машины', 'Лодки', 'Каяки', 'Яхты', 'Палатки', 'Номера', 'Хостел', 'Каюты', 'Команды', 'Группы', 'Столики', 'Вагоны'];
const unitKindHints = ['single', 'double', 'twin', 'triple', 'dorm', 'hostel 4-местный', 'hostel 8-местный', 'каюта', 'двухместный каяк', 'одноместный каяк'];
const leaderHints = ['Водитель', 'Шкипер', 'Капитан', 'Старший', 'Главный по палатке'];

/// Готовые наборы для быстрого старта.
List<Alloc> starterAllocs() => [
      Alloc(name: 'Машины', type: 'Машины', leaderLabel: 'Водитель', leaderDocs: ['Водительские права'], fieldNames: ['Номер авто'], units: [Unit(name: 'Машина 1', cap: 5), Unit(name: 'Машина 2', cap: 5)]),
      Alloc(name: 'Лодки', type: 'Лодки', leaderLabel: 'Старший', units: [Unit(name: 'Лодка 1', cap: 2), Unit(name: 'Лодка 2', cap: 2)]),
      Alloc(name: 'Яхты', type: 'Яхты', leaderLabel: 'Шкипер', leaderDocs: ['Шкиперская лицензия'], units: [Unit(name: 'Яхта 1', cap: 8)]),
      Alloc(name: 'Палатки', type: 'Палатки', leaderLabel: 'Главный по палатке', units: [Unit(name: 'Палатка 1', cap: 3), Unit(name: 'Палатка 2', cap: 3)]),
      Alloc(name: 'Номера', type: 'Номера', period: 'nightly', fieldNames: ['Отель', 'Этаж', 'Код от двери'], units: [Unit(name: 'Номер 1', kind: 'double', cap: 2), Unit(name: 'Номер 2', kind: 'twin', cap: 2)]),
    ];

// ---------------- запись на активность ----------------

class SignOpt {
  String id, name;
  int cap;
  SignOpt({String? id, required this.name, this.cap = 0}) : id = id ?? newId().substring(0, 6);
  Map<String, dynamic> toJson() => {'id': id, 'name': name, if (cap > 0) 'cap': cap};
  static SignOpt fromJson(Map j) => SignOpt(id: '${j['id']}', name: '${j['name'] ?? ''}', cap: (j['cap'] as num?)?.toInt() ?? 0);
}

/// Настройки записи у пункта плана (объект `signup`, id = 'su:<пункт>').
class Signup {
  final String planId;
  int cap, min, price, childPrice, due, payDue;
  bool perPerson, closed, cancelled, guidePays;
  bool staffToo; // гид и помощники тоже адресаты напоминаний и «Мне сделать»
  String currency;
  List<SignOpt> opts;
  List<QField> fields;
  String expenseId;
  Signup({
    required this.planId,
    this.cap = 0,
    this.min = 0,
    this.price = 0,
    this.childPrice = -1,
    this.due = 0,
    this.payDue = 0,
    this.perPerson = true,
    this.closed = false,
    this.cancelled = false,
    this.guidePays = true,
    this.staffToo = false,
    this.currency = 'EUR',
    List<SignOpt>? opts,
    List<QField>? fields,
    this.expenseId = '',
  })  : opts = opts ?? [],
        fields = fields ?? [];
  static String idFor(String planId) => 'su:$planId';
  Map<String, dynamic> toJson() => {
        'plan': planId,
        if (cap > 0) 'cap': cap,
        if (min > 0) 'min': min,
        if (price > 0) 'price': price,
        if (childPrice >= 0) 'child': childPrice,
        if (due > 0) 'due': due,
        if (payDue > 0) 'payDue': payDue,
        'per': perPerson,
        if (closed) 'closed': true,
        if (cancelled) 'cancelled': true,
        'gp': guidePays,
        if (staffToo) 'me': true,
        'cur': currency,
        if (opts.isNotEmpty) 'opts': [for (final o in opts) o.toJson()],
        if (fields.isNotEmpty) 'fields': [for (final f in fields) f.toJson()],
        if (expenseId.isNotEmpty) 'exp': expenseId,
      };
  static Signup fromJson(Map j) => Signup(
        planId: '${j['plan']}',
        cap: (j['cap'] as num?)?.toInt() ?? 0,
        min: (j['min'] as num?)?.toInt() ?? 0,
        price: (j['price'] as num?)?.toInt() ?? 0,
        childPrice: (j['child'] as num?)?.toInt() ?? -1,
        due: (j['due'] as num?)?.toInt() ?? 0,
        payDue: (j['payDue'] as num?)?.toInt() ?? 0,
        perPerson: j['per'] != false,
        closed: j['closed'] == true,
        cancelled: j['cancelled'] == true,
        guidePays: j['gp'] != false,
        staffToo: j['me'] == true,
        currency: '${j['cur'] ?? 'EUR'}',
        opts: [for (final o in (j['opts'] as List? ?? const [])) SignOpt.fromJson(o as Map)],
        fields: [for (final f in (j['fields'] as List? ?? const [])) QField.fromJson(f as Map)],
        expenseId: '${j['exp'] ?? ''}',
      );
  bool get open => !closed && !cancelled && (due == 0 || DateTime.now().millisecondsSinceEpoch < due);
}

/// Запись участника (объект `sign`, id = 'sg:<пункт>:<участник>').
class Sign {
  final String planId, memberId;
  String status; // in | out
  String opt;
  int joined; // когда записался впервые — порядок для мест и листа ожидания
  bool paid, ok; // ok — старое подтверждение гида в самой записи (до 1.1.1); теперь — объект SignPay
  Map<String, dynamic> answers; // открытые ответы на вопросы при записи
  Map<String, dynamic> sealed; // ответы «только гиду»: зашифрованы для гида и помощников
  String by;
  Sign({required this.planId, required this.memberId, this.status = 'in', this.opt = '', this.joined = 0, this.paid = false, this.ok = false, Map<String, dynamic>? answers, Map<String, dynamic>? sealed, this.by = ''})
      : answers = answers ?? {},
        sealed = sealed ?? {};
  static String idFor(String planId, String memberId) => 'sg:$planId:$memberId';
  Map<String, dynamic> toJson() => {
        'plan': planId,
        'member': memberId,
        'st': status,
        if (opt.isNotEmpty) 'opt': opt,
        'joined': joined,
        if (paid) 'paid': true,
        if (ok) 'ok': true,
        if (answers.isNotEmpty) 'ans': answers,
        if (sealed.isNotEmpty) 'sealed': sealed,
        if (by.isNotEmpty) 'by': by,
      };
  static Sign fromJson(Map j) => Sign(
        planId: '${j['plan']}',
        memberId: '${j['member']}',
        status: '${j['st'] ?? 'in'}',
        opt: '${j['opt'] ?? ''}',
        joined: (j['joined'] as num?)?.toInt() ?? 0,
        paid: j['paid'] == true,
        ok: j['ok'] == true,
        answers: Map<String, dynamic>.from((j['ans'] as Map?) ?? const {}),
        sealed: Map<String, dynamic>.from((j['sealed'] as Map?) ?? const {}),
        by: '${j['by'] ?? ''}',
      );
}

/// Решение гида по записи участника (объект `spay`, id = 'sp:<пункт>:<участник>'): оплата подтверждена,
/// убран из списка, переведён из листа ожидания. Отдельный объект — чтобы правка гида не затирала
/// «Не пойду» или смену варианта самим участником (и наоборот).
class SignPay {
  final String planId, memberId;
  bool ok; // оплата подтверждена
  int removed; // гид убрал из записи: когда (запишется заново позже — снова в очереди); 0 — нет
  int boost; // гид поставил в список вне очереди: время решения (0 — нет)
  SignPay({required this.planId, required this.memberId, this.ok = false, this.removed = 0, this.boost = 0});
  /// Убран ли гидом именно этот раз записи.
  bool removes(Sign s) => removed > 0 && removed >= s.joined;
  static String idFor(String planId, String memberId) => 'sp:$planId:$memberId';
  Map<String, dynamic> toJson() => {'plan': planId, 'member': memberId, if (ok) 'ok': true, if (removed > 0) 'rm': removed, if (boost > 0) 'boost': boost};
  static SignPay fromJson(Map j) =>
      SignPay(planId: '${j['plan']}', memberId: '${j['member']}', ok: j['ok'] == true, removed: (j['rm'] as num?)?.toInt() ?? 0, boost: (j['boost'] as num?)?.toInt() ?? 0);
}

/// Кто записан, кто в листе ожидания — одинаково на всех телефонах: места по порядку записи.
/// [pays] — решения гида (SignPay по участнику): убранные не считаются, поставленные гидом вне очереди идут первыми.
(List<Sign>, List<Sign>) splitSigns(Signup su, List<Sign> all, {Map<String, SignPay> pays = const {}}) {
  int boost(Sign s) => pays[s.memberId]?.boost ?? 0;
  final ins = all.where((s) => s.status == 'in' && !(pays[s.memberId]?.removes(s) ?? false)).toList()
    ..sort((a, b) {
      final ba = boost(a), bb = boost(b);
      if ((ba > 0) != (bb > 0)) return ba > 0 ? -1 : 1;
      if (ba > 0) return ba.compareTo(bb);
      final c = a.joined.compareTo(b.joined);
      return c != 0 ? c : a.memberId.compareTo(b.memberId); // одинаковое время — одинаково на всех телефонах
    });
  final inList = <Sign>[], wait = <Sign>[];
  final used = <String, int>{};
  for (final s in ins) {
    final o = su.opts.where((x) => x.id == s.opt).firstOrNull;
    final optFull = o != null && o.cap > 0 && (used[o.id] ?? 0) >= o.cap;
    final full = su.cap > 0 && inList.length >= su.cap;
    if (full || optFull) {
      wait.add(s);
    } else {
      inList.add(s);
      if (o != null) used[o.id] = (used[o.id] ?? 0) + 1;
    }
  }
  return (inList, wait);
}

// ---------------- сборы денег ----------------

class Fund {
  String id, title, currency, to; // to — кому сдают (участник)
  int cents, child, due; // cents — с человека (perPerson) или всего
  bool perPerson, closed, refund;
  Fund({String? id, required this.title, this.currency = 'EUR', required this.to, this.cents = 0, this.child = -1, this.due = 0, this.perPerson = true, this.closed = false, this.refund = false})
      : id = id ?? newId();
  Map<String, dynamic> toJson() => {
        'title': title,
        'cur': currency,
        'to': to,
        'cents': cents,
        if (child >= 0) 'child': child,
        if (due > 0) 'due': due,
        'per': perPerson,
        if (closed) 'closed': true,
        if (refund) 'refund': true,
      };
  static Fund fromObj(Obj o) => Fund(
        id: o.id,
        title: '${o.data['title'] ?? ''}',
        currency: '${o.data['cur'] ?? 'EUR'}',
        to: '${o.data['to'] ?? ''}',
        cents: (o.data['cents'] as num?)?.toInt() ?? 0,
        child: (o.data['child'] as num?)?.toInt() ?? -1,
        due: (o.data['due'] as num?)?.toInt() ?? 0,
        perPerson: o.data['per'] != false,
        closed: o.data['closed'] == true,
        refund: o.data['refund'] == true,
      );
  /// Сколько с участника.
  int dueFor(Member m, int people) {
    if (perPerson) return m.isChild && child >= 0 ? child : cents;
    return people == 0 ? 0 : (cents / people).round();
  }
}

class FundPay {
  final String fund, member;
  bool sent, ok;
  String transfer; // id перевода, созданного при подтверждении
  FundPay({required this.fund, required this.member, this.sent = false, this.ok = false, this.transfer = ''});
  static String idFor(String fund, String member) => 'fp:$fund:$member';
  Map<String, dynamic> toJson() => {'fund': fund, 'member': member, 'sent': sent, 'ok': ok, if (transfer.isNotEmpty) 'tr': transfer};
  static FundPay fromJson(Map j) =>
      FundPay(fund: '${j['fund']}', member: '${j['member']}', sent: j['sent'] == true, ok: j['ok'] == true, transfer: '${j['tr'] ?? ''}');
}

// ---------------- часовой пояс поездки ----------------

/// Пояс поездки: IANA-имя («Asia/Bangkok») — смещение считается на нужную дату, с летним временем,
/// без интернета (пакет timezone). Старые записи и ручной выбор «UTC+5:30» — постоянное смещение [off].
/// [endName] — пояс финиша, если поездка в другом поясе заканчивается. [manual] — выбран вручную (сам не меняется).
class TripTz {
  final String name, endName;
  final int off, endOff;
  final bool manual;
  const TripTz({this.name = '', this.off = 0, this.endName = '', this.endOff = 0, this.manual = false});
  bool get known => name.isNotEmpty;
  bool get endsHome => endName.isEmpty || endName == name || (_iana(name) == null && endOff == off);
  static TripTz fromJson(Map? j) => j == null
      ? const TripTz()
      : TripTz(
          name: '${j['name'] ?? ''}',
          off: (j['off'] as num?)?.toInt() ?? 0,
          endName: '${j['endName'] ?? ''}',
          endOff: (j['endOff'] as num?)?.toInt() ?? 0,
          // ручной выбор старых версий — смещение без IANA-имени («UTC+3»)
          manual: j['manual'] == true || ('${j['name'] ?? ''}'.startsWith('UTC') && '${j['name']}' != 'UTC'),
        );
  Map<String, dynamic> toJson() => {
        'name': name,
        'off': off,
        if (endName.isNotEmpty) 'endName': endName,
        if (endName.isNotEmpty) 'endOff': endOff,
        if (manual) 'manual': true,
      };

  /// Смещение пояса поездки (секунды) в момент [t].
  int offAt(DateTime t) {
    final loc = _iana(name);
    return loc == null ? off : loc.timeZone(t.millisecondsSinceEpoch).offset.inSeconds;
  }

  /// Время поездки (по поясу начала) для момента [t]: поля DateTime — «часы на стене» в поясе поездки.
  DateTime tripTime(DateTime t) => t.toUtc().add(Duration(seconds: offAt(t)));

  /// Отличается ли пояс телефона от пояса поездки в момент [at] (по умолчанию — сейчас).
  bool differs([DateTime? at]) {
    final t = at ?? DateTime.now();
    return known && t.timeZoneOffset.inSeconds != offAt(t);
  }

  /// Время вводится и показывается крупно в поясе поездки, если поездка в него возвращается;
  /// иначе (перелёт в другой пояс без возврата) — по часам телефона.
  bool get inTripZone => known && endsHome;

  /// «Часы на стене» пункта в поясе, в котором он показан крупно.
  DateTime shown(DateTime when) => inTripZone ? tripTime(when) : when;

  /// День пункта в плане (для раскладки по дням).
  DateTime dayOf(DateTime when) {
    final s = shown(when);
    return DateTime(s.year, s.month, s.day);
  }

  /// Точный момент для дня [day] и «ЧЧ:ММ» [hm] в поясе ввода (см. [inTripZone]).
  int momentOf(DateTime day, String hm) {
    final p = hm.split(':');
    final h = int.tryParse(p.first) ?? 0, m = p.length > 1 ? int.tryParse(p[1]) ?? 0 : 0;
    if (!inTripZone) return DateTime(day.year, day.month, day.day, h, m).millisecondsSinceEpoch;
    final loc = _iana(name);
    if (loc != null) return tzl.TZDateTime(loc, day.year, day.month, day.day, h, m).millisecondsSinceEpoch;
    return DateTime.utc(day.year, day.month, day.day, h, m).millisecondsSinceEpoch - off * 1000;
  }

  /// Короткое имя пояса для подписей: «Bangkok», «UTC+5:30».
  String get short => _iana(name) == null ? name : name.split('/').last.replaceAll('_', ' ');

  /// Подпись пояса с текущим смещением: «Asia/Bangkok (UTC+7)».
  String label([DateTime? at]) => known ? (_iana(name) == null ? name : '$name (${utcLabel(offAt(at ?? DateTime.now()))})') : '';
}

bool _tzReady = false;

/// Пояс по IANA-имени (null — имя не IANA, например «UTC+3» или пусто).
tzl.Location? _iana(String name) {
  if (name.isEmpty || !name.contains('/')) return null;
  if (!_tzReady) {
    _tzReady = true;
    try {
      tzdata.initializeTimeZones();
    } catch (_) {}
  }
  try {
    return tzl.getLocation(name);
  } catch (_) {
    return null;
  }
}

/// Все IANA-пояса (для ручного выбора).
List<String> ianaZones() {
  _iana('Europe/Moscow');
  return tzl.timeZoneDatabase.locations.keys.where((k) => k.contains('/') && !k.startsWith('Etc/')).toList()..sort();
}

/// Одна функция «день + ЧЧ:ММ в поясе поездки → точный момент (мс)» — для всех мест, где вводится время
/// (план, импорт, шаблоны, брони, прибытие и отъезд). Пояс неизвестен — по часам телефона.
int tripMoment(TripTz tz, DateTime day, String hm) => tz.momentOf(day, hm);

/// Обратно: день и «ЧЧ:ММ», как их видит пользователь в поясе поездки.
(DateTime, String) tripWall(TripTz tz, DateTime when) => (tz.dayOf(when), hhmm(tz.shown(when)));

/// Момент [t], записанный при поясе [from], — тот же день и «ЧЧ:ММ» в поясе [to].
/// Бронь «только дата» (метка 7 мс) остаётся полуднем нового пояса.
DateTime? retimeMoment(DateTime? t, TripTz from, TripTz to) {
  if (t == null) return null;
  final (d, hm) = tripWall(from, t);
  if (t.millisecond == 7) return DateTime.fromMillisecondsSinceEpoch(tripMoment(to, d, '12:00') ~/ 1000 * 1000 + 7);
  return DateTime.fromMillisecondsSinceEpoch(tripMoment(to, d, hm));
}

/// Когда сбор (момент, мс): дата не хранится отдельно — её дают «висит до» и «ЧЧ:ММ» (сбор ≤ 24 ч до конца срока).
/// «ЧЧ:ММ» сбора — в поясе поездки [tz] (пояс неизвестен — по часам телефона) [Решено 05.12.2026].
int? meetingMoment(Trip t, TripTz tz) {
  final hm = t.meetingTime;
  if (hm == null || !hm.contains(':') || t.meetingUntil <= 0) return null;
  final d = tz.dayOf(DateTime.fromMillisecondsSinceEpoch(t.meetingUntil));
  var c = tripMoment(tz, d, hm);
  if (c > t.meetingUntil) c = tripMoment(tz, DateTime(d.year, d.month, d.day - 1), hm);
  return c;
}

/// Новое «висит до» точки сбора при смене пояса [from] → [to]: день и «ЧЧ:ММ» сбора те же,
/// срок после сбора тот же. null — точки сбора со временем нет.
int? retimeMeetingUntil(Trip t, TripTz from, TripTz to) {
  if (t.meetingText == null) return null;
  final at = meetingMoment(t, from);
  if (at == null) return null;
  final (d, hm) = tripWall(from, DateTime.fromMillisecondsSinceEpoch(at));
  return t.meetingUntil + (tripMoment(to, d, hm) - at);
}

String hhmm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String utcLabel(int off) {
  final s = off < 0 ? '−' : '+';
  final a = off.abs();
  final h = a ~/ 3600, m = (a % 3600) ~/ 60;
  return 'UTC$s$h${m > 0 ? ':${m.toString().padLeft(2, '0')}' : ''}';
}

/// Подписи времени пункта плана: (крупно, мелко или пусто).
/// Один пояс у поездки — пояс начала. Если телефон в другом поясе, время показывается двумя строками;
/// главное — пояс начала, если поездка возвращается в него, иначе — пояс, где мы сейчас (телефон).
(String, String) planTimeLabels(DateTime when, TripTz tz) {
  if (!tz.differs(when)) return (hhmm(when), '');
  final trip = '${hhmm(tz.tripTime(when))} ${tz.short}';
  final here = trf('у вас {0}', [hhmm(when)]);
  return tz.endsHome ? (hhmm(tz.tripTime(when)), here) : (hhmm(when), trip);
}

// ---------------- слияние правок ----------------
// Общие объекты — «последняя версия побеждает» целиком. Чтобы два человека, правившие одно и то же
// в разное время, не затирали друг друга, экран правки сохраняет только то, что изменил сам:
// берёт последнюю версию из базы и накладывает на неё свои изменения относительно открытой версии.

bool _same(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

/// Трёхстороннее слияние по ключам: [orig] — что было при открытии, [mine] — что стало у меня,
/// [latest] — что сейчас в базе (могли поправить другие). Мои изменения побеждают, чужие сохраняются.
Map<String, dynamic> merge3(Map orig, Map mine, Map? latest) {
  if (latest == null) return Map<String, dynamic>.from(mine);
  final out = Map<String, dynamic>.from(latest);
  for (final k in {...orig.keys, ...mine.keys}) {
    if (_same(orig[k], mine[k])) continue;
    if (mine.containsKey(k)) {
      out['$k'] = mine[k];
    } else {
      out.remove(k);
    }
  }
  return out;
}

/// Слияние распределения: шапка — по ключам, единицы — по id (каждая своя: добавлена, удалена, изменена).
/// Один человек — в одной единице: если после слияния он оказался в двух, остаётся там, куда его поставил я.
Map<String, dynamic> mergeAlloc(Map orig, Map mine, Map? latest) {
  if (latest == null) return Map<String, dynamic>.from(mine);
  final head = merge3({...orig}..remove('units'), {...mine}..remove('units'), {...latest}..remove('units'));
  List<Map> units(Map m) => [for (final u in (m['units'] as List? ?? const [])) u as Map];
  final o = {for (final u in units(orig)) '${u['id']}': u};
  final my = {for (final u in units(mine)) '${u['id']}': u};
  final out = <Map>[];
  final touched = <String>{};
  for (final u in units(latest)) {
    final id = '${u['id']}';
    if (o.containsKey(id) && !my.containsKey(id)) continue; // я удалил
    if (my.containsKey(id) && !_same(o[id], my[id])) {
      out.add(my[id]!);
      touched.add(id);
    } else {
      out.add(u);
    }
  }
  for (final u in units(mine)) {
    final id = '${u['id']}';
    if (!o.containsKey(id) && !out.any((x) => '${x['id']}' == id)) {
      out.add(u); // добавил я
      touched.add(id);
    }
  }
  // человек в двух единицах: мои изменения главнее
  final mineHas = <String, String>{};
  for (final u in out.where((u) => touched.contains('${u['id']}'))) {
    for (final m in [...(u['members'] as List? ?? const []), if (u['leader'] != null) u['leader']]) {
      mineHas['$m'] = '${u['id']}';
    }
  }
  final fixed = [
    for (final u in out)
      if (touched.contains('${u['id']}'))
        u
      else
        {
          ...u,
          'members': [for (final m in (u['members'] as List? ?? const [])) if (mineHas['$m'] == null) m],
          if (u['leader'] != null && mineHas['${u['leader']}'] != null) 'leader': null,
        }..removeWhere((k, v) => k == 'leader' && v == null),
  ];
  return {...head, 'units': fixed};
}

/// Одно дело участника для строки «Мне сделать».
class TodoItem {
  final String kind; // form | signup | pay | fund
  final String id; // анкета, пункт плана или сбор
  final String memberId; // за кого (я или мой ребёнок)
  final String title;
  final int due; // срок, мс (0 — нет)
  const TodoItem(this.kind, this.id, this.memberId, this.title, {this.due = 0});
}

// ---------------- служба ----------------

class OrgService extends ChangeNotifier {
  OrgService(this.repo, this.direct, {required this.serverOn, this.isEconomy}) {
    repo.ingestListeners.add(_onIngested);
    Future.delayed(const Duration(seconds: 40), tick);
    _timer = Timer.periodic(const Duration(minutes: 30), (_) => tick());
  }
  final Repo repo;
  final DirectService direct;
  final bool Function() serverOn;

  /// Экономный режим (или платная сеть): фоновая погода не качается; по кнопке в «Памятках» — можно.
  final bool Function()? isEconomy;

  /// Где сейчас телефон (широта, долгота) — чтобы уточнить пояс «UTC+N» до названия; задаёт AppState.
  (double, double)? Function()? myPlace;
  Timer? _timer;
  final _rolesCache = <String, Roles>{};

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<Roles> roles(String tripId) async => _rolesCache[tripId] = await repo.roles(tripId);
  Roles? cachedRoles(String tripId) => _rolesCache[tripId];

  void _onIngested(List<SyncEvent> events) {
    final roleTrips = {for (final e in events) if (e.type == 'role') e.tripId};
    for (final t in roleTrips) {
      _rolesCache.remove(t);
      unawaited(_resealMine(t));
    }
    // пришёл ключ телефона (ident) — дозапечатать ответы тем, кому раньше не смогли («увидит позже»)
    final identTrips = {for (final e in events) if (e.type == 'ident' && !roleTrips.contains(e.tripId)) e.tripId};
    for (final t in identTrips) {
      unawaited(_resealMine(t, onlyMissing: true));
    }
    for (final e in events) {
      if (e.type == 'obj' && e.data['kind'] == kTicket) unawaited(_fetchTicket(e.tripId, e.data['id'] as String));
    }
    // пояс поездки сменили не здесь — досчитать время того, что этот телефон записал, не зная о смене
    for (final t in {for (final e in events) if (e.type == 'obj' && e.data['id'] == 'tz:${e.tripId}') e.tripId}) {
      unawaited(fixTzLag(t));
    }
    final signTrips = {
      for (final e in events)
        if (e.type == 'obj' && (e.data['kind'] == kSign || e.data['kind'] == kSignup || e.data['kind'] == kSignPay)) e.tripId
    };
    for (final t in signTrips) {
      unawaited(_checkWaitlist(t));
    }
  }

  /// Решения гида по записи на пункт [planId]: участник → SignPay.
  Future<Map<String, SignPay>> signPays(String tripId, String planId) async => {
        for (final o in await repo.objs(tripId, kSignPay))
          if (o.data['plan'] == planId) '${o.data['member']}': SignPay.fromJson(o.data),
      };

  /// Записи и решения по пункту: (записи, решения гида).
  Future<(List<Sign>, Map<String, SignPay>)> signsOf(String tripId, String planId) async => (
        [for (final o in await repo.objs(tripId, kSign)) if (o.data['plan'] == planId) Sign.fromJson(o.data)],
        await signPays(tripId, planId),
      );

  /// Записи и решения по всем пунктам за один проход: план → (записи, решения гида).
  Future<Map<String, (List<Sign>, Map<String, SignPay>)>> signsAll(String tripId) async {
    final signs = <String, List<Sign>>{};
    for (final o in await repo.objs(tripId, kSign)) {
      final pid = '${o.data['plan']}';
      (signs[pid] ??= []).add(Sign.fromJson(o.data));
    }
    final pays = <String, Map<String, SignPay>>{};
    for (final o in await repo.objs(tripId, kSignPay)) {
      final pid = '${o.data['plan']}';
      (pays[pid] ??= {})['${o.data['member']}'] = SignPay.fromJson(o.data);
    }
    return {
      for (final id in {...signs.keys, ...pays.keys}) id: (signs[id] ?? <Sign>[], pays[id] ?? <String, SignPay>{}),
    };
  }

  /// Освободилось место — первый из листа ожидания попадает сам; ему — уведомление.
  /// И наоборот: после синхронизации (мест стало меньше, кто-то записался раньше) — «вы в листе ожидания».
  Future<void> _checkWaitlist(String tripId) async {
    try {
      final b = await repo.bundle(tripId);
      final me = b.me;
      if (me == null) return;
      final mine = {me.id, ...b.members.where((m) => m.isChild && m.walletId == me.walletId).map((m) => m.id)};
      final plan = {for (final i in await repo.plan(tripId)) i.id: i};
      final signAll = await signsAll(tripId);
      for (final o in await repo.objs(tripId, kSignup)) {
        final su = Signup.fromJson(o.data);
        final (signs, pays) = signAll[su.planId] ?? (<Sign>[], <String, SignPay>{});
        final (ins, wait) = splitSigns(su, signs, pays: pays);
        for (final id in mine) {
          final key = 'su_state:${su.planId}:$id';
          final now = ins.any((s) => s.memberId == id) ? 'in' : (wait.any((s) => s.memberId == id) ? 'wait' : '');
          final before = await repo.getSetting(key);
          if (before == now) continue;
          await repo.setSetting(key, now);
          final who = b.member(id);
          final title = plan[su.planId]?.title ?? '';
          if (before == 'wait' && now == 'in') {
            await showTripNotice(
              tripId: tripId,
              title: trf('Освободилось место: {0}', [title]),
              body: who == null || who.isMe ? tr('Вы в списке') : trf('{0} в списке', [who.name]),
            );
          } else if (before == 'in' && now == 'wait') {
            await showTripNotice(
              tripId: tripId,
              title: trf('Мест не хватило: {0}', [title]),
              body: who == null || who.isMe ? tr('Вы в листе ожидания') : trf('{0} в листе ожидания', [who.name]),
            );
          } else if (before == 'in' && now == '' && (pays[id]?.removed ?? 0) > 0) {
            await showTripNotice(tripId: tripId, title: trf('Гид убрал из записи: {0}', [title]), body: who?.name ?? '');
          }
        }
      }
    } catch (e) {
      debugPrint('org: лист ожидания $e');
    }
  }

  // ---------- анкеты ----------

  Future<List<FormDef>> forms(String tripId) async => [for (final o in await repo.objs(tripId, kForm)) FormDef.fromObj(o)];

  /// Старшие во всех распределениях (водители, шкиперы…).
  Future<Set<String>> leaders(String tripId) async => {
        for (final a in await allocs(tripId))
          for (final u in a.units)
            if (u.leader != null) u.leader!,
      };

  /// Гид и помощники (id участников) — не адресаты своих запросов и напоминаний.
  Future<Set<String>> staffIds(String tripId) async => (await roles(tripId)).staff.toSet();

  /// Кто выбыл (участник → с какого дня, мс).
  Future<Map<String, int>> leavers(String tripId) async =>
      {for (final o in await repo.objs(tripId, kLeave)) '${o.data['member']}': (o.data['from'] as num?)?.toInt() ?? 0};

  /// Кто уже ответил на анкету — без расшифровки (быстро, для счётчиков и «Мне сделать»).
  Future<Set<String>> answeredBy(String tripId, String formId) async =>
      {for (final o in await repo.objs(tripId, kAns)) if (o.data['form'] == formId) '${o.data['member']}'};

  /// Кто ответил на какие анкеты — один проход по ответам: анкета → участники.
  Future<Map<String, Set<String>>> answeredByAll(String tripId) async {
    final out = <String, Set<String>>{};
    for (final o in await repo.objs(tripId, kAns)) {
      (out['${o.data['form']}'] ??= <String>{}).add('${o.data['member']}');
    }
    return out;
  }

  /// Зашифровать [priv] для гида и помощников (кроме меня). (запечатано, у кого ещё нет ключа)
  Future<(Map<String, dynamic>, List<String>)> sealForStaff(TripBundle b, Map<String, dynamic> priv) async {
    final sealed = <String, dynamic>{};
    final noKey = <String>[];
    if (priv.isEmpty) return (sealed, noKey);
    final r = await roles(b.trip.id);
    final bytes = utf8.encode(jsonEncode(priv));
    for (final sid in r.staff) {
      final m = b.member(sid);
      if (m == null || m.isMe) continue; // своё приватное — только на своём телефоне, в журнал открытым не идёт
      if (m.pub == null) {
        noKey.add(m.name);
        continue;
      }
      sealed[sid] = await direct.sealFor(m.pub!, bytes);
    }
    return (sealed, noKey);
  }

  /// Открыть часть, запечатанную для меня ([sealed] — {участник: {eph, box}}). null — не для меня.
  Future<Map<String, dynamic>?> openForMe(TripBundle b, Map sealed) async {
    final mine = b.me == null ? null : sealed[b.me!.id];
    if (mine is! Map) return null;
    try {
      if (mine['plain'] is Map) return Map<String, dynamic>.from(mine['plain'] as Map); // записи до 1.1.1
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(await direct.openSealed('${mine['eph']}', '${mine['box']}'))) as Map);
    } catch (_) {
      return null;
    }
  }

  /// Сохранить свой ответ: открытые поля — как есть, приватные — зашифрованы для гида и помощников.
  /// Возвращает имена тех, у кого ещё нет ключа телефона: им ответ дозапечатается сам, когда ключ придёт.
  Future<List<String>> saveAnswer(TripBundle b, FormDef f, String memberId, Map<String, dynamic> values) async {
    final pub = <String, dynamic>{}, priv = <String, dynamic>{};
    for (final fld in f.fields) {
      if (!values.containsKey(fld.id)) continue;
      (fld.isPublic ? pub : priv)[fld.id] = values[fld.id];
    }
    final (sealed, noKey) = await sealForStaff(b, priv);
    // своя копия приватного — только на телефоне (чтобы видеть и переотправлять)
    await repo.setJson('my_ans:${f.id}:$memberId', priv);
    await repo.putObj(b.trip.id, kAns, '${f.id}:$memberId', {'form': f.id, 'member': memberId, 'pub': pub, 'sealed': sealed});
    await rememberMyData(f, values);
    return noKey;
  }

  /// Отозвать ответ.
  Future<void> withdrawAnswer(String tripId, String formId, String memberId) async {
    await repo.setJson('my_ans:$formId:$memberId', null);
    await repo.delObj(tripId, kAns, '$formId:$memberId');
  }

  /// Удалить анкету у всех вместе со всеми ответами на неё.
  Future<void> deleteForm(String tripId, String formId) async {
    for (final o in await repo.objs(tripId, kAns)) {
      if (o.data['form'] == formId) await repo.delObj(tripId, kAns, o.id);
    }
    await repo.delObj(tripId, kForm, formId);
  }

  /// Ответы на анкету; приватные значения открываются, если они зашифрованы для меня (гид, помощник).
  Future<List<Answer>> answers(TripBundle b, String formId) async {
    final me = b.me?.id;
    final out = <Answer>[];
    for (final o in await repo.objs(b.trip.id, kAns)) {
      if (o.data['form'] != formId) continue;
      final member = '${o.data['member']}';
      final vals = Map<String, dynamic>.from((o.data['pub'] as Map?) ?? const {});
      final sealed = (o.data['sealed'] as Map?) ?? const {};
      final open = await openForMe(b, sealed);
      if (open != null) vals.addAll(open);
      if (member == me || o.device == repo.deviceId) {
        final own = await repo.getJson('my_ans:$formId:$member');
        if (own is Map) vals.addAll(Map<String, dynamic>.from(own));
      }
      out.add(Answer(formId, member, vals, o.ts, sealedForMe: open != null || o.device == repo.deviceId, hasPrivate: sealed.isNotEmpty));
    }
    return out;
  }

  /// Новый гид или помощник (или пришёл ключ телефона): переотправить свои ответы, чтобы и он их видел.
  /// [onlyMissing] — только те ответы, где кого-то из гида и помощников с ключом ещё нет.
  Future<void> _resealMine(String tripId, {bool onlyMissing = false}) async {
    try {
      final b = await repo.bundle(tripId);
      final me = b.me;
      if (me == null) return;
      final r = await roles(tripId);
      final ready = {for (final id in r.staff) if (b.member(id) case final m? when !m.isMe && m.pub != null) id};
      for (final f in await forms(tripId)) {
        for (final mid in [me.id, ...b.members.where((m) => m.isChild && m.walletId == me.walletId).map((m) => m.id)]) {
          final o = await repo.obj('${f.id}:$mid');
          if (o == null || o.device != repo.deviceId) continue;
          final priv = await repo.getJson('my_ans:${f.id}:$mid');
          if (priv is! Map || priv.isEmpty) continue;
          final have = {for (final k in ((o.data['sealed'] as Map?) ?? const {}).keys) '$k'};
          if (onlyMissing && ready.every(have.contains)) continue;
          final values = {...Map<String, dynamic>.from((o.data['pub'] as Map?) ?? const {}), ...Map<String, dynamic>.from(priv)};
          // документы из анкеты: новому гиду или помощнику — переотправить защищённо
          for (final fld in f.fields.where((x) => x.type == FieldType.doc || x.type == FieldType.file)) {
            final v = values[fld.id];
            if (v is Map && v['docId'] != null) {
              final to = {for (final x in (v['to'] as List? ?? const [])) '$x'};
              if (!ready.every(to.contains)) {
                values[fld.id] = {...v, 'sent': false};
                await _queueDoc(tripId, f.id, mid, fld.id, '${v['docId']}');
              }
            }
          }
          await saveAnswer(b, f, mid, values);
        }
      }
    } catch (e) {
      debugPrint('org: reseal $e');
    }
  }

  /// «Мне сделать»: анкеты (за себя и детей своего кошелька), запись, оплата записи, сборы.
  /// Без расшифровки ответов — быстро, можно звать на каждое изменение. Гид и помощники — только
  /// если в запросе стоит «и мне тоже»; выбывший ничего не должен.
  Future<List<TodoItem>> myTodo(TripBundle b) async {
    final me = b.me;
    final t = b.trip.id;
    if (me == null) return const [];
    final gone = await leavers(t);
    if (gone.containsKey(me.id)) return const [];
    final staff = await staffIds(t);
    final lead = await leaders(t);
    final out = <TodoItem>[];
    final kids = [me, ...b.members.where((m) => m.isChild && m.walletId == me.walletId)];
    final answeredAll = await answeredByAll(t);
    for (final f in await forms(t)) {
      final ans = answeredAll[f.id] ?? const <String>{};
      for (final m in kids) {
        if (f.isFor(m.id, lead, staff: staff) && !ans.contains(m.id)) out.add(TodoItem('form', f.id, m.id, f.title, due: f.due));
      }
    }
    final plan = {for (final i in await repo.plan(t)) i.id: i};
    final signAll = await signsAll(t);
    for (final o in await repo.objs(t, kSignup)) {
      final su = Signup.fromJson(o.data);
      final item = plan[su.planId];
      if (item == null || su.cancelled) continue;
      final (signs, pays) = signAll[su.planId] ?? (<Sign>[], <String, SignPay>{});
      final (ins, _) = splitSigns(su, signs, pays: pays);
      final mine = ins.where((x) => x.memberId == me.id).firstOrNull;
      if (mine != null && su.price > 0 && !su.guidePays && !mine.paid && !mine.ok && !(pays[me.id]?.ok ?? false)) {
        out.add(TodoItem('pay', su.planId, me.id, item.title, due: su.payDue));
      }
      final addressed = su.staffToo || !staff.contains(me.id);
      if (addressed && su.open && !signs.any((x) => x.memberId == me.id)) out.add(TodoItem('signup', su.planId, me.id, item.title, due: su.due));
    }
    for (final o in await repo.objs(t, kFund)) {
      final f = Fund.fromObj(o);
      if (f.closed || f.to == me.id) continue;
      final pay = await repo.obj(FundPay.idFor(f.id, me.id));
      if (pay == null || pay.data['sent'] != true) out.add(TodoItem('fund', f.id, me.id, f.title, due: f.due));
    }
    return out;
  }

  // ---------- документы в анкетах: только защищённая отправка (DocsService) ----------

  /// Очередь документов, которые ещё не ушли гиду (нет интернета, нет ключа гида, новый помощник).
  Future<List<Map<String, dynamic>>> pendingDocs([String? tripId]) async => [
        for (final x in (await repo.getJson('doc_pending') as List? ?? const []))
          if (x is Map && (tripId == null || x['trip'] == tripId)) Map<String, dynamic>.from(x),
      ];

  Future<void> _queueDoc(String tripId, String formId, String memberId, String fieldId, String docId) async {
    final l = await pendingDocs();
    l.removeWhere((x) => x['trip'] == tripId && x['form'] == formId && x['member'] == memberId && x['field'] == fieldId);
    l.add({'trip': tripId, 'form': formId, 'member': memberId, 'field': fieldId, 'doc': docId});
    await repo.setJson('doc_pending', l);
  }

  /// Поставить документ из «Моих документов» на защищённую отправку гиду и помощникам по ответу анкеты.
  /// Значение поля — только отметка: {'doc': название, 'docId', 'sent', 'to': [кому ушло]}.
  Future<Map<String, dynamic>> docAnswer(String tripId, String formId, String memberId, String fieldId, String docId, String name) async {
    await _queueDoc(tripId, formId, memberId, fieldId, docId);
    return {'doc': name, 'docId': docId, 'sent': false};
  }

  bool _flushing = false;

  /// Отправить документы из очереди через [docs] (нужен интернет). Возвращает, сколько ушло.
  /// Вызывается после «Отправить» в анкете и при появлении сети (строка «Мне сделать», вкладка «Гид»).
  Future<int> flushPendingDocs(DocsService docs) async {
    if (_flushing || !serverOn()) return 0;
    _flushing = true;
    var sent = 0;
    try {
      final all = await pendingDocs();
      final mine = await docs.list();
      final left = <Map<String, dynamic>>[];
      for (final x in all) {
        final tripId = '${x['trip']}';
        final doc = mine.where((d) => d.id == x['doc']).firstOrNull;
        if (doc == null) continue; // документ удалили с телефона — отправлять нечего
        try {
          final b = await repo.bundle(tripId);
          await docs.share(b, [doc]);
          final r = await roles(tripId);
          final to = [for (final id in r.staff) if (b.member(id) case final m? when !m.isMe && m.pub != null) id];
          final f = (await forms(tripId)).where((f) => f.id == x['form']).firstOrNull;
          final o = await repo.obj('${x['form']}:${x['member']}');
          final priv = await repo.getJson('my_ans:${x['form']}:${x['member']}');
          if (f != null && o != null && priv is Map) {
            final values = {...Map<String, dynamic>.from((o.data['pub'] as Map?) ?? const {}), ...Map<String, dynamic>.from(priv)};
            final v = values['${x['field']}'];
            values['${x['field']}'] = {...(v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{}), 'doc': doc.name, 'docId': doc.id, 'sent': true, 'to': to};
            await saveAnswer(b, f, '${x['member']}', values);
          }
          sent++;
        } catch (e) {
          debugPrint('org: документ ${x['doc']}: $e');
          left.add(x);
        }
      }
      await repo.setJson('doc_pending', left);
    } finally {
      _flushing = false;
    }
    if (sent > 0) notifyListeners();
    return sent;
  }

  /// «Мои данные» на телефоне: ответы подставляются в следующих поездках (по названию поля).
  Future<Map<String, dynamic>> myData() async => Map<String, dynamic>.from((await repo.getJson('my_data') as Map?) ?? const {});

  Future<void> rememberMyData(FormDef f, Map<String, dynamic> values) async {
    final d = await myData();
    for (final fld in f.fields) {
      final v = values[fld.id];
      if (v == null || fld.type == FieldType.file || fld.type == FieldType.doc) continue;
      if (v is String && v.trim().isEmpty) continue;
      d[fld.label.trim().toLowerCase()] = v;
    }
    await repo.setJson('my_data', d);
  }

  /// Экстренные контакты участников (для гида): участник → [(подпись, телефон)].
  /// Только поля с отметкой «Экстренный контакт» (обычный «Ваш телефон» сюда не попадает).
  Future<Map<String, List<(String, String)>>> emergency(TripBundle b) async {
    final out = <String, List<(String, String)>>{};
    for (final f in await forms(b.trip.id)) {
      final em = f.fields.where((x) => x.emergency).toList();
      if (em.isEmpty) continue;
      for (final a in await answers(b, f.id)) {
        for (final x in em) {
          final v = '${a.values[x.id] ?? ''}'.trim();
          if (v.isNotEmpty) (out[a.memberId] ??= []).add((x.label, v));
        }
      }
    }
    return out;
  }

  // ---------- распределение ----------

  Future<List<Alloc>> allocs(String tripId) async => Alloc.assemble(await repo.objs(tripId, kAlloc));

  /// Единицы, которые за время правки изменил кто-то другой, а я тоже менял: «Изменено другим».
  Future<List<String>> allocConflicts(String tripId, Alloc before, Alloc mine) async {
    final now = (await allocs(tripId)).where((x) => x.id == before.id).firstOrNull;
    if (now == null) return const [];
    String j(Unit? u) => u == null ? '' : jsonEncode(u.toJson());
    final out = <String>[];
    for (final u in mine.units) {
      final was = before.units.where((x) => x.id == u.id).firstOrNull;
      final cur = now.units.where((x) => x.id == u.id).firstOrNull;
      if (j(was) != j(u) && j(cur) != j(was)) out.add(u.name);
    }
    for (final u in before.units) {
      if (!mine.units.any((x) => x.id == u.id) && j(now.units.where((x) => x.id == u.id).firstOrNull) != j(u)) out.add(u.name);
    }
    return out;
  }

  /// Сохранить распределение: шапка и каждая изменённая единица — отдельными объектами.
  /// [before] — как было при открытии (null — новое). Пишутся только изменённые единицы.
  Future<void> saveAlloc(String tripId, Alloc a, {Alloc? before}) async {
    final headSame = before != null && !before.legacy && jsonEncode(before.toHeadJson()) == jsonEncode(a.toHeadJson());
    if (!headSame) await repo.putObj(tripId, kAlloc, a.id, a.toHeadJson());
    for (var i = 0; i < a.units.length; i++) {
      final u = a.units[i];
      final was = before == null || before.legacy ? null : before.units.where((x) => x.id == u.id).firstOrNull;
      final wasOrder = was == null ? -1 : before!.units.indexOf(was);
      if (was != null && wasOrder == i && jsonEncode(was.toJson()) == jsonEncode(u.toJson())) continue;
      await repo.putObj(tripId, kAlloc, Alloc.unitObjId(a.id, u.id), Alloc.unitObjData(a.id, u, i));
    }
    if (before != null) {
      for (final u in before.units) {
        if (!a.units.any((x) => x.id == u.id)) await repo.delObj(tripId, kAlloc, Alloc.unitObjId(a.id, u.id));
      }
    }
  }

  /// Удалить распределение вместе с единицами.
  Future<void> deleteAlloc(String tripId, Alloc a) async {
    for (final u in a.units) {
      await repo.delObj(tripId, kAlloc, Alloc.unitObjId(a.id, u.id));
    }
    await repo.delObj(tripId, kAlloc, a.id);
    await repo.delObj(tripId, kForm, 'lf:${a.id}');
  }

  // ---------- шаблоны гида (на телефоне, для любой поездки) ----------

  Future<List<Map<String, dynamic>>> templates(String kind) async =>
      [for (final x in (await repo.getJson('tpl:$kind') as List? ?? const [])) Map<String, dynamic>.from(x as Map)];

  Future<void> saveTemplate(String kind, String name, Map<String, dynamic> data) async {
    final l = await templates(kind);
    l.removeWhere((x) => x['name'] == name);
    l.add({'name': name, 'data': data});
    await repo.setJson('tpl:$kind', l);
    notifyListeners();
  }

  Future<void> deleteTemplate(String kind, String name) async {
    await repo.setJson('tpl:$kind', [for (final x in await templates(kind)) if (x['name'] != name) x]);
    notifyListeners();
  }

  // ---------- приватные файлы (ответ «только гиду», билет человеку) ----------

  /// Зашифровать файл случайным ключом и положить на сервер одноразово для каждого получателя.
  /// Возвращает {получатель: {share, key}} — это кладётся в зашифрованную для него часть.
  Future<Map<String, Map<String, String>>> uploadPrivate(String tripId, String path, List<String> recipients) async {
    if (!serverOn()) throw tr('Нужен интернет: файл уходит через сервер в зашифрованном виде');
    final plain = await File(path).readAsBytes();
    final out = <String, Map<String, String>>{};
    for (final r in recipients) {
      final share = 'doc-${newId()}';
      final key = Uint8List.fromList(List.generate(32, (_) => Random.secure().nextInt(256)));
      final enc = await compute(_encrypt, [key, plain]);
      final res = await http
          .put(Uri.https(serverHost, '/blob/${NearbySync.tripHash(tripId)}/$share'), body: enc, headers: {
            'content-type': 'application/octet-stream',
            ...await ServerAuth.headers('PUT', '/blob/${NearbySync.tripHash(tripId)}/$share'),
          })
          .timeout(const Duration(minutes: 3));
      TrafficMeter.add(enc.length);
      if (res.statusCode != 200) throw trf('Сервер ответил {0}', [res.statusCode]);
      out[r] = {'share': share, 'key': base64Encode(key)};
    }
    return out;
  }

  /// Скачать приватный файл (один раз; потом — с телефона). Возвращает путь.
  Future<String?> fetchPrivate(String tripId, String share, String key, String name) async {
    final dir = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'org', tripId));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final ext = p.extension(name).isEmpty ? '' : p.extension(name);
    final path = p.join(dir.path, '$share$ext');
    if (File(path).existsSync()) return path;
    if (!serverOn()) return null;
    try {
      final r = await http.get(Uri.https(serverHost, '/blob/${NearbySync.tripHash(tripId)}/$share')).timeout(const Duration(minutes: 3));
      if (r.statusCode != 200) return null;
      TrafficMeter.add(r.bodyBytes.length);
      final plain = await compute(_decrypt, [Uint8List.fromList(base64Decode(key)), r.bodyBytes]);
      await File(path).writeAsBytes(plain);
      // «получено» — через общую очередь с повтором (нет сети, 403): иначе копия лежала бы на сервере до срока
      final q = MediaService.instance;
      if (q != null) {
        q.haveHash(NearbySync.tripHash(tripId), share);
      } else {
        await http.post(Uri.https(serverHost, '/blob-have'),
            headers: {'content-type': 'application/json', ...await ServerAuth.headers('POST', '/blob-have')},
            body: jsonEncode({'t': NearbySync.tripHash(tripId), 'dev': repo.deviceId, 'ids': [share]}));
      }
      return path;
    } catch (e) {
      debugPrint('org: файл $share: $e');
      return null;
    }
  }

  // ---------- билеты на каждого ----------

  /// Отправить билет (страницу или файл) участнику [m]: читает только его телефон
  /// (ребёнок или человек без телефона — тот, кто за него отвечает: взрослый того же кошелька).
  Future<void> sendTicket(TripBundle b, {required String bookingId, required String bookingTitle, required Member m, required String path, int part = 0}) async {
    final to = ticketHolder(b, m);
    if (to == null || to.pub == null) throw trf('Нет ключа телефона: {0} — пусть откроет Roamly с интернетом', [m.name]);
    final id = 'tk:$bookingId:${m.id}:$part';
    final name = '$bookingTitle — ${m.name}${part > 0 ? ' (${part + 1})' : ''}${p.extension(path)}';
    if (to.isMe) {
      // билет себе (гид с группой): просто лежит на телефоне
      await repo.setJson('tkt:$id', {'name': name, 'path': path, 'sig': 'self'});
      await repo.putObj(b.trip.id, kTicket, id, {'booking': bookingId, 'member': m.id, 'to': to.id, 'title': bookingTitle, 'self': true});
    } else {
      final up = await uploadPrivate(b.trip.id, path, [to.id]);
      final sealed = await direct.sealFor(to.pub!, utf8.encode(jsonEncode({...up[to.id]!, 'name': name})));
      await repo.putObj(b.trip.id, kTicket, id, {'booking': bookingId, 'member': m.id, 'to': to.id, 'title': bookingTitle, ...sealed});
    }
    // у гида — копия, чтобы видеть и заменить
    await repo.setJson('tkt_src:$id', path);
  }

  /// Получен ли билет [o] телефоном получателя (последняя версия).
  Future<bool> ticketReceived(Obj o) async {
    if (o.data['self'] == true) return true;
    final g = await repo.obj('tg:${o.id}');
    return g != null && g.data['sig'] == '${o.ts}';
  }

  /// Убрать билет у человека (заменили или ошиблись).
  Future<void> dropTicket(String tripId, String objId) => repo.delObj(tripId, kTicket, objId);

  /// Кто получает билет участника: он сам или взрослый его кошелька с телефоном.
  Member? ticketHolder(TripBundle b, Member m) {
    if (m.device != null && m.pub != null && !m.isChild) return m;
    return b.members.where((x) => x.walletId == m.walletId && !x.isChild && x.pub != null).firstOrNull ?? (m.pub != null ? m : null);
  }

  /// Мои билеты по поездке (в том числе за детей): [(бронь, участник, название, путь или null)].
  Future<List<(String, String, String, String?)>> myTickets(TripBundle b) async {
    final me = b.me?.id;
    final out = <(String, String, String, String?)>[];
    for (final o in await repo.objs(b.trip.id, kTicket)) {
      if (o.data['to'] != me) continue;
      final got = await repo.getJson('tkt:${o.id}');
      final path = got is Map ? got['path'] as String? : null;
      out.add(('${o.data['booking']}', '${o.data['member']}', got is Map ? '${got['name']}' : '${o.data['title']}', path));
      if (path == null || !File(path).existsSync()) unawaited(_fetchTicket(b.trip.id, o.id));
    }
    return out;
  }

  // Загрузка билета: одна за раз и с растущей паузой после неудачи (30 с … 10 мин) — экран «Мои билеты»
  // перечитывается на каждое изменение базы и не должен превращаться в цикл запросов.
  final _tktBusy = <String>{};
  final _tktRetry = <String, (DateTime, int)>{}; // билет → (не раньше, сколько раз не вышло)

  Future<void> _fetchTicket(String tripId, String objId) async {
    if (_tktBusy.contains(objId)) return;
    final wait = _tktRetry[objId];
    if (wait != null && DateTime.now().isBefore(wait.$1)) return;
    _tktBusy.add(objId);
    try {
      await _fetchTicketNow(tripId, objId);
    } finally {
      _tktBusy.remove(objId);
    }
  }

  void _ticketFailed(String objId) {
    final n = (_tktRetry[objId]?.$2 ?? 0) + 1;
    _tktRetry[objId] = (DateTime.now().add(Duration(seconds: min(600, 30 << min(n - 1, 5)))), n);
  }

  Future<void> _fetchTicketNow(String tripId, String objId) async {
    try {
      final o = await repo.obj(objId);
      if (o == null) return;
      final b = await repo.bundle(tripId);
      if (o.data['to'] != b.me?.id) return;
      if (o.data['self'] == true) return;
      final got = await repo.getJson('tkt:$objId');
      final sig = '${o.ts}';
      if (got is Map && got['sig'] == sig && got['path'] != null && File('${got['path']}').existsSync()) return;
      final j = jsonDecode(utf8.decode(await direct.openSealed('${o.data['eph']}', '${o.data['box']}'))) as Map;
      final path = await fetchPrivate(tripId, '${j['share']}', '${j['key']}', '${j['name']}');
      if (path == null) {
        // не скачалось (нет интернета) — не затирать уже скачанный файл; название запоминаем один раз
        // (запись на каждую неудачу будила бы экран, а он — новую загрузку)
        _ticketFailed(objId);
        if (got is! Map) await repo.setJson('tkt:$objId', {'name': '${j['name']}', 'path': null, 'sig': ''}, notify: true);
        return;
      }
      _tktRetry.remove(objId);
      await repo.setJson('tkt:$objId', {'name': '${j['name']}', 'path': path, 'sig': sig}, notify: true);
      // гиду: «билет получен» (видно в «Гид → Билеты»)
      await repo.putObj(tripId, kTicketGot, 'tg:$objId', {'t': objId, 'sig': sig});
    } catch (e) {
      _ticketFailed(objId);
      debugPrint('org: билет $objId: $e');
    }
  }

  // ---------- погода и часовой пояс (через наш сервер, с кешем) ----------

  Future<TripTz> tripTz(String tripId) async => TripTz.fromJson((await repo.obj('tz:$tripId'))?.data);

  Future<void> setTripTz(String tripId, TripTz tz) => repo.putObj(tripId, kTz, 'tz:$tripId', tz.toJson());

  /// Сменить пояс поездки. [retime] — сохранить «часы на стене» пунктов плана, броней и точки сбора:
  /// то, что гид ввёл как «09:00», останется 09:00 и в новом поясе (иначе всё уедет на разницу поясов).
  /// Возвращает, сколько пунктов и броней пересчитано.
  Future<int> changeTripTz(TripBundle b, TripTz tz, {bool retime = true}) async {
    final id = b.trip.id;
    // сначала досчитать своё после прошлой (чужой) смены — иначе оно пересчиталось бы от неверного пояса
    await fixTzLag(id);
    final old = await tripTz(id);
    await setTripTz(id, tz);
    if (!retime) return 0;
    var n = 0;
    for (final i in await repo.plan(id)) {
      if (await _retimePlan(i, old, tz)) n++;
    }
    for (final x in await repo.bookings(id)) {
      if (await _retimeBooking(id, x, old, tz)) n++;
    }
    // точка сбора: «ЧЧ:ММ» то же, значит «висит до» сдвигается на разницу поясов
    await _retimeMeeting((await repo.bundle(id)).trip, old, tz, b.me?.id);
    return n;
  }

  Future<bool> _retimePlan(PlanItem i, TripTz from, TripTz to) async {
    final (d, hm) = tripWall(from, i.when);
    final at = tripMoment(to, d, hm);
    if (at == i.when.millisecondsSinceEpoch) return false;
    await repo.editPlanFields(i.tripId, i.id, {'at': at, 'day': d.millisecondsSinceEpoch, 'time': hm});
    return true;
  }

  Future<bool> _retimeBooking(String tripId, Booking x, TripTz from, TripTz to) async {
    final s = retimeMoment(x.start, from, to), e = retimeMoment(x.end, from, to);
    if (s == x.start && e == x.end) return false;
    await repo.saveBooking(tripId, Booking(
        id: x.id, kind: x.kind, title: x.title, start: s, end: e, place: x.place, code: x.code, note: x.note, mediaId: x.mediaId, authorId: x.authorId));
    return true;
  }

  Future<bool> _retimeMeeting(Trip t, TripTz from, TripTz to, String? authorId) async {
    final until = retimeMeetingUntil(t, from, to);
    if (until == null || until == t.meetingUntil) return false;
    await repo.setMeeting(t, t.meetingText!, t.meetingTime!, authorId, lat: t.meetingLat, lng: t.meetingLng, until: until, quiet: true);
    return true;
  }

  final _tzFixRun = <String, Future<int>>{};

  /// Досчёт после смены пояса, сделанной не здесь. Тот, кто менял пояс, пересчитал только то, что видел.
  /// Пункт плана, бронь или точку сбора, которые ЭТОТ телефон записал, ещё не зная о смене, досчитывает
  /// он сам: «ЧЧ:ММ» остаётся тем, что вводили. Правило не зависит от часов и сходится: пересчитывает только
  /// телефон-автор действующего значения времени и только то, что он записал до того, как получил смену
  /// (по порядку записей в своём журнале); после пересчёта новая запись стоит уже после смены.
  /// Возвращает, сколько записей поправлено.
  Future<int> fixTzLag(String tripId) => _tzFixRun[tripId] ??= _fixTzLag(tripId).whenComplete(() {
        _tzFixRun.remove(tripId); // именно блок: вернуть сам Future из whenComplete — значит ждать себя вечно
      });

  Future<int> _fixTzLag(String tripId) async {
    try {
      final o = await repo.obj('tz:$tripId');
      if (o == null) return 0;
      final sig = '${o.ts}:${o.device}';
      if (await repo.getSetting('tz_fix:$tripId') == sig) return 0;
      final log = await repo.timeLog(tripId);
      var cur = const TripTz();
      var curTs = -1, lastTz = -1;
      var curDev = '';
      // действующее значение времени: 'p:<пункт>' / 'b:<бронь>' / 'm' → кто записал, когда по журналу и при каком поясе
      final w = <String, ({int ts, String id, String device, int idx, TripTz tz})>{};
      void put(String key, SyncEvent e, int i) {
        final x = w[key];
        if (x == null || e.ts > x.ts || (e.ts == x.ts && e.id.compareTo(x.id) > 0)) {
          w[key] = (ts: e.ts, id: e.id, device: e.device, idx: i, tz: cur);
        }
      }

      for (var i = 0; i < log.length; i++) {
        final e = log[i], d = e.data;
        switch (e.type) {
          case 'obj':
            if (d['id'] != 'tz:$tripId') break;
            if (e.ts > curTs || (e.ts == curTs && e.device.compareTo(curDev) > 0)) {
              cur = d['del'] == true || d['data'] is! Map ? const TripTz() : TripTz.fromJson(d['data'] as Map);
              curTs = e.ts;
              curDev = e.device;
              lastTz = i;
            }
          case 'plan':
            final m = d['i'];
            if (m is! Map || m['at'] is! num || m['at'] == 0) break;
            // пункт создаётся один раз; любая правка времени новее создания
            w.putIfAbsent('p:${m['id']}', () => (ts: 0, id: '', device: e.device, idx: i, tz: cur));
          case 'plan.edit':
            if (d['at'] is num && d['at'] != 0) put('p:${d['id']}', e, i);
          case 'booking':
            put('b:${d['id']}', e, i);
          case 'meeting':
            put('m', e, i);
        }
      }
      final now = await tripTz(tripId);
      bool same(TripTz a, TripTz b) => a.name == b.name && a.off == b.off && a.endName == b.endName && a.endOff == b.endOff;
      final mine = {
        for (final e in w.entries)
          if (e.value.device == repo.deviceId && e.value.idx < lastTz && !same(e.value.tz, now)) e.key: e.value.tz,
      };
      var n = 0;
      if (mine.isNotEmpty) {
        for (final i in await repo.plan(tripId)) {
          final from = mine['p:${i.id}'];
          if (from != null && i.at > 0 && await _retimePlan(i, from, now)) n++;
        }
        for (final x in await repo.bookings(tripId)) {
          final from = mine['b:${x.id}'];
          if (from != null && await _retimeBooking(tripId, x, from, now)) n++;
        }
        final from = mine['m'];
        if (from != null) {
          final b = await repo.bundle(tripId);
          if (await _retimeMeeting(b.trip, from, now, b.me?.id)) n++;
        }
      }
      await repo.setSetting('tz_fix:$tripId', sig);
      return n;
    } catch (e) {
      debugPrint('org: досчёт пояса $tripId: $e');
      return 0;
    }
  }

  /// Пояс по координатам (сервер → open-meteo): IANA-имя и смещение (на дату [date], если сервер умеет).
  /// null — нет интернета. Смещение на любую дату телефон потом считает сам по имени.
  Future<(String, int)?> tzAt(double lat, double lng, {DateTime? date}) async {
    if (!serverOn()) return null;
    try {
      final r = await http
          .get(Uri.https(serverHost, '/tz', {'lat': '$lat', 'lng': '$lng', if (date != null) 'date': date.toIso8601String().substring(0, 10)}))
          .timeout(const Duration(seconds: 10));
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body) as Map;
      return ('${j['tz']}', (j['off'] as num).toInt());
    } catch (_) {
      return null;
    }
  }

  /// Определить пояс поездки сам: по старту и финишу плана (или точке сбора). Только у гида/помощника.
  /// Выбранный вручную пояс не трогает. Пункты, уже внесённые в план, сохраняют свои «ЧЧ:ММ».
  Future<void> autoTz(TripBundle b, {bool force = false}) async {
    final cur = await tripTz(b.trip.id);
    if (cur.manual && !force) return;
    final pts = (await repo.plan(b.trip.id)).where((i) => i.lat != null).toList();
    final mk = await marks(b.trip.id);
    PlanItem? find(String? id) => pts.where((i) => i.id == id).firstOrNull;
    final start = find(mk['start']) ?? pts.firstOrNull;
    double? sLat = start?.lat, sLng = start?.lng;
    if (sLat == null && b.trip.meetingLat != null) {
      sLat = b.trip.meetingLat;
      sLng = b.trip.meetingLng;
    }
    if (sLat == null) return;
    final s = await tzAt(sLat, sLng!, date: b.trip.start);
    if (s == null) return;
    // Один пояс — пояс начала [Решено 05.12.2026]; выехали из него — гид подтверждает смену (tzMoveOffer).
    final tz = TripTz(name: s.$1, off: s.$2);
    if (tz.name == cur.name && cur.endName.isEmpty && !cur.manual) return;
    await changeTripTz(b, tz);
  }

  /// Гид или помощник выехал из пояса поездки: смещение телефона (секунды), если пора спросить
  /// «Обновить часовой пояс поездки?». null — спрашивать не нужно (не штаб, поездка не идёт, пояс тот же, уже отказались).
  Future<int?> tzMoveOffer(TripBundle b) async {
    final t = b.trip;
    if (!t.isTrip || !await repo.isPrivileged(t.id) || await repo.isFinished(t.id)) return null;
    final now = DateTime.now();
    if (now.isBefore(t.start.subtract(const Duration(days: 1))) || now.isAfter(t.end.add(const Duration(days: 2)))) return null;
    final tz = await tripTz(t.id);
    if (!tz.known || !tz.differs(now)) return null;
    final off = now.timeZoneOffset.inSeconds;
    final since = await phoneTzSince(off);
    if (await repo.getSetting('tz_no:${t.id}') == '$off') return null;
    // Пояс поездки только что выбрал другой гид/помощник, а этот телефон пояс не менял — «обратно» не
    // предлагаем (иначе двое в разных поясах перетягивали бы пояс друг у друга). Телефон переедет — спросим.
    final o = await repo.obj('tz:${t.id}');
    if (o != null && tz.manual && o.device != repo.deviceId && o.ts > since) {
      await repo.setSetting('tz_no:${t.id}', '$off');
      return null;
    }
    return off;
  }

  /// С какого времени (мс) телефон в поясе со смещением [off] — насколько это известно приложению.
  Future<int> phoneTzSince(int off) async {
    final p = (await repo.getSetting('tz_phone') ?? '').split(':');
    if (p.length == 2 && p[0] == '$off') return int.tryParse(p[1]) ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    await repo.setSetting('tz_phone', '$off:$now');
    return now;
  }

  /// «Не менять»: больше не спрашивать, пока телефон в этом же поясе.
  Future<void> declineTzMove(String tripId) => repo.setSetting('tz_no:$tripId', '${DateTime.now().timeZoneOffset.inSeconds}');

  /// Перевести поездку в пояс, где сейчас телефон гида, — у всех. Время пунктов плана и броней («ЧЧ:ММ») сохраняется.
  /// Имя пояса — по месту ([lat], [lng], нужен интернет); без него — смещение («UTC+7»).
  Future<TripTz> moveTzHere(TripBundle b, {double? lat, double? lng}) async {
    final now = DateTime.now();
    final off = now.timeZoneOffset.inSeconds;
    var tz = TripTz(name: utcLabel(off), off: off, manual: true);
    if (lat != null && lng != null) {
      final r = await tzAt(lat, lng, date: now);
      if (r != null && TripTz(name: r.$1, off: r.$2).offAt(now) == off) tz = TripTz(name: r.$1, off: r.$2, manual: true);
    }
    await changeTripTz(b, tz);
    // без интернета или места вышло только смещение («UTC+7») — уточним до названия пояса, когда появится связь
    if (tz.name.startsWith('UTC')) {
      await repo.setSetting('tz_rough:${b.trip.id}', '$off');
    } else {
      await repo.setSetting('tz_rough:${b.trip.id}', '');
    }
    await repo.addMessage(Message(
        id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1,
        text: '🕒 Часовой пояс поездки теперь ${tz.label(now)}. Время в плане осталось прежним.'));
    return tz;
  }

  /// Пояс поездки этот телефон поставил смещением («UTC+7», не было интернета) — молча заменить на точный
  /// (с названием и летним временем), как только есть связь и место [Решено 05.12.2026]. Только если пояс поездки
  /// с тех пор никто не менял, телефон всё ещё в том же поясе, и точный пояс даёт сейчас то же смещение.
  Future<void> refineRoughTz(TripBundle b) async {
    final k = 'tz_rough:${b.trip.id}';
    final rough = await repo.getSetting(k);
    if (rough == null || rough.isEmpty) return;
    final now = DateTime.now();
    final off = now.timeZoneOffset.inSeconds;
    final cur = await tripTz(b.trip.id);
    if ('$off' != rough || cur.name != utcLabel(off) || await repo.isFinished(b.trip.id) || !await repo.isPrivileged(b.trip.id)) {
      await repo.setSetting(k, '');
      return;
    }
    final at = myPlace?.call();
    if (at == null || !serverOn()) return;
    final r = await tzAt(at.$1, at.$2, date: now);
    if (r == null) return;
    final tz = TripTz(name: r.$1, off: r.$2, manual: true);
    if (!tz.name.contains('/') || tz.offAt(now) != off) return;
    await changeTripTz(b, tz);
    await repo.setSetting(k, '');
  }

  /// Старт, финиш (id пунктов плана) и строка гида для «Главного».
  /// Хранится по ключу отдельными объектами ('mk:<поездка>:<ключ>'), чтобы строка гида и старт/финиш,
  /// поправленные на разных телефонах, не затирали друг друга. Старый общий объект 'mk:<поездка>' — запасной.
  Future<Map<String, String>> marks(String tripId) async {
    final out = await _marksOld(tripId);
    final old = await repo.obj('mk:$tripId');
    for (final o in await repo.objs(tripId, kMark)) {
      if (!o.id.startsWith('mk:$tripId:')) continue;
      if (old != null && old.ts > o.ts && old.data.containsKey(o.data['k'])) continue;
      out['${o.data['k']}'] = '${o.data['v'] ?? ''}';
    }
    return out;
  }

  Future<Map<String, String>> _marksOld(String tripId) async =>
      {for (final e in ((await repo.obj('mk:$tripId'))?.data ?? const {}).entries) e.key: '${e.value}'};

  /// Записать только изменившиеся ключи (каждый — своим объектом).
  Future<void> setMarks(String tripId, Map<String, String> m) async {
    final cur = await marks(tripId);
    for (final e in m.entries) {
      if (cur[e.key] == e.value) continue;
      await repo.putObj(tripId, kMark, 'mk:$tripId:${e.key}', {'k': e.key, 'v': e.value});
    }
  }

  Future<void> setMark(String tripId, String key, String value) => setMarks(tripId, {key: value});

  /// Прогноз по дням поездки (по точкам плана). Хранится на телефоне: без интернета — последний.
  Future<Map<String, dynamic>> weather(String tripId) async => Map<String, dynamic>.from((await repo.getJson('wx:$tripId') as Map?) ?? const {});

  Future<void> refreshWeather(TripBundle b, {bool force = false}) async {
    if (!serverOn()) return;
    if (!force && (isEconomy?.call() ?? false)) return;
    final old = await weather(b.trip.id);
    final at = (old['at'] as num?)?.toInt() ?? 0;
    if (!force && DateTime.now().millisecondsSinceEpoch - at < 6 * 3600000) return;
    final plan = (await repo.plan(b.trip.id)).where((i) => i.lat != null).toList();
    double? lat = plan.firstOrNull?.lat ?? b.trip.meetingLat, lng = plan.firstOrNull?.lng ?? b.trip.meetingLng;
    if (lat == null) return;
    final days = <String, dynamic>{};
    Map? climate;
    try {
      // точка на каждый день: пункт плана этого дня, иначе предыдущая
      final byDay = <String, (double, double)>{};
      for (final i in plan) {
        byDay.putIfAbsent(dayKey(i.localDay), () => (i.lat!, i.lng!));
      }
      final points = <(double, double)>{(lat, lng!), ...byDay.values};
      for (final pt in points.take(6)) {
        final r = await http
            .get(Uri.https(serverHost, '/weather', {'lat': pt.$1.toStringAsFixed(2), 'lng': pt.$2.toStringAsFixed(2)}))
            .timeout(const Duration(seconds: 15));
        if (r.statusCode != 200) continue;
        final j = jsonDecode(r.body) as Map;
        for (final d in (j['days'] as List? ?? const [])) {
          final m = d as Map;
          final k = '${m['d']}'.replaceAll('-', '');
          final want = byDay[k];
          if (want == null || (want.$1 - pt.$1).abs() < 0.01 && (want.$2 - pt.$2).abs() < 0.01 || !days.containsKey(k)) days[k] = m;
        }
      }
      final r2 = await http
          .get(Uri.https(serverHost, '/climate', {
            'lat': lat.toStringAsFixed(2),
            'lng': lng.toStringAsFixed(2),
            'from': b.trip.start.toIso8601String().substring(0, 10),
            'to': b.trip.end.toIso8601String().substring(0, 10),
          }))
          .timeout(const Duration(seconds: 15));
      if (r2.statusCode == 200) climate = jsonDecode(r2.body) as Map;
    } catch (e) {
      debugPrint('org: погода $e');
    }
    if (days.isEmpty && climate == null) return;
    await repo.setJson('wx:${b.trip.id}', {'at': DateTime.now().millisecondsSinceEpoch, 'days': days, if (climate != null) 'climate': climate}, notify: true);
  }

  /// Раз в полчаса: погода (у всех); пояс, напоминания по срокам записи и сборов, опасная погода — только
  /// на телефоне гида (у помощников — нет, иначе каждое напоминание приходило бы столько раз, сколько их).
  Future<void> tick() async {
    try {
      await phoneTzSince(DateTime.now().timeZoneOffset.inSeconds);
      for (final t in await repo.trips()) {
        if (!t.isTrip || t.archived) continue;
        final now = DateTime.now();
        if (t.end.isBefore(now.subtract(const Duration(days: 1))) || t.start.isAfter(now.add(const Duration(days: 30)))) continue;
        final b = await repo.bundle(t.id);
        await fixTzLag(t.id);
        await refineRoughTz(b);
        await refreshWeather(b);
        final r = await roles(t.id);
        if (!r.isGuide(b.me?.id)) continue;
        await autoTz(b);
        await _deadlineReminders(b);
        await _weatherAlert(b);
      }
    } catch (e) {
      debugPrint('org: tick $e');
    }
  }

  Future<void> _post(TripBundle b, String text, {List<String> at = const []}) => repo.sendText(
      Message(id: newId(), tripId: b.trip.id, authorId: b.me?.id, kind: MsgKind.text, text: text, created: DateTime.now(), channel: 1),
      at: at);

  /// Упомянуть участников (push даже без звука): телефоны.
  List<String> devicesOf(TripBundle b, Iterable<String> memberIds) => [
        for (final id in memberIds)
          if (b.member(id)?.device case final d?) d,
      ];

  /// Кому напоминать: взрослые участники без гида и помощников (если не «и мне тоже») и без выбывших.
  Future<List<Member>> _addressees(TripBundle b, {bool staffToo = false}) async {
    final staff = staffToo ? const <String>{} : await staffIds(b.trip.id);
    final gone = await leavers(b.trip.id);
    return b.members.where((m) => !m.isChild && !staff.contains(m.id) && !gone.containsKey(m.id)).toList();
  }

  Future<void> _deadlineReminders(TripBundle b) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    const day = 86400000;
    final plan = {for (final i in await repo.plan(b.trip.id)) i.id: i};
    final signAll = await signsAll(b.trip.id);
    for (final o in await repo.objs(b.trip.id, kSignup)) {
      final su = Signup.fromJson(o.data);
      final item = plan[su.planId];
      if (item == null || su.closed || su.cancelled) continue;
      final (signs, pays) = signAll[su.planId] ?? (<Sign>[], <String, SignPay>{});
      if (su.due > now && su.due - now < day && await repo.getSetting('rem_su:${o.id}') == null) {
        final answered = {for (final s in signs) s.memberId};
        final silent = [for (final m in await _addressees(b, staffToo: su.staffToo)) if (!answered.contains(m.id)) m.id];
        if (silent.isNotEmpty) {
          await _post(b, '⏰ Запись на «${item.title}» закрывается через сутки. Ещё не ответили: ${silent.map((i) => b.member(i)?.name).join(', ')}',
              at: devicesOf(b, silent));
        }
        await repo.setSetting('rem_su:${o.id}', '1');
      }
      if (su.due > 0 && su.due <= now && !su.closed) {
        // срок вышел — запись закрыта сама (только закрытие: остальные настройки — из последней версии)
        su.closed = true;
        await repo.putObj(b.trip.id, kSignup, o.id, su.toJson());
        final (ins, _) = splitSigns(su, signs, pays: pays);
        await _post(b, su.min > 0 && ins.length < su.min
            ? '⚠️ Запись на «${item.title}» закрыта: записались ${ins.length}, минимум ${su.min}. Гиду — решить, проводить ли.'
            : '✅ Запись на «${item.title}» закрыта: ${ins.length} чел.');
      }
      if (su.payDue > now && su.payDue - now < day && await repo.getSetting('rem_pay:${o.id}') == null) {
        final (ins, _) = splitSigns(su, signs, pays: pays);
        final unpaid = ins.where((s) => !s.ok && !s.paid && !(pays[s.memberId]?.ok ?? false)).map((s) => s.memberId).toList();
        if (unpaid.isNotEmpty) {
          await _post(b, '💳 Оплатить «${item.title}» нужно до завтра: ${unpaid.map((i) => b.member(i)?.name).join(', ')}', at: devicesOf(b, unpaid));
        }
        await repo.setSetting('rem_pay:${o.id}', '1');
      }
    }
    for (final o in await repo.objs(b.trip.id, kFund)) {
      final f = Fund.fromObj(o);
      if (f.closed || f.due <= now || f.due - now > day || await repo.getSetting('rem_fund:${o.id}') != null) continue;
      final pays = {for (final x in await repo.objs(b.trip.id, kFpay)) if (x.data['fund'] == f.id) '${x.data['member']}': FundPay.fromJson(x.data)};
      final left = [
        for (final m in await _addressees(b, staffToo: true))
          if (m.id != f.to && !(pays[m.id]?.ok ?? false) && !(pays[m.id]?.sent ?? false)) m.id
      ];
      if (left.isNotEmpty) await _post(b, '💶 «${f.title}»: сдать до завтра. Ещё не сдали: ${left.map((i) => b.member(i)?.name).join(', ')}', at: devicesOf(b, left));
      await repo.setSetting('rem_fund:${o.id}', '1');
    }
  }

  Future<void> _weatherAlert(TripBundle b) async {
    final wx = await weather(b.trip.id);
    final days = (wx['days'] as Map?) ?? const {};
    final now = DateTime.now();
    final tomorrow = dayKey(DateTime(now.year, now.month, now.day + 1));
    final d = days[tomorrow];
    if (d is! Map || await repo.getSetting('wx_alert:${b.trip.id}:$tomorrow') != null) return;
    final wind = (d['wind'] as num?)?.toDouble() ?? 0, tmax = (d['max'] as num?)?.toDouble() ?? 0, tmin = (d['min'] as num?)?.toDouble() ?? 0;
    final warn = [
      if (wind >= 60) 'ветер до ${wind.round()} км/ч',
      if (tmin <= -10) 'мороз до ${tmin.round()}°',
      if (tmax >= 35) 'жара до ${tmax.round()}°',
    ];
    if (warn.isEmpty) return;
    await repo.setSetting('wx_alert:${b.trip.id}:$tomorrow', '1');
    await _post(b, '🌬 Завтра: ${warn.join(', ')}. Одевайтесь по погоде.');
  }
}

/// Строка погоды на день из кеша: «+8…+14°, ветер 40 км/ч, дождь 70%».
/// «Обычно в эти даты» (прошлый год): строка.
String climateLine(Map c) {
  String t(Object? v) => v is num ? (v > 0 ? '+${v.round()}' : '${v.round()}') : '?';
  return trf('В эти даты год назад: {0}…{1}°, ветер до {2} км/ч, дождливых дней {3} из {4}', [t(c['min']), t(c['max']), c['wind'], c['rainy'], c['n']]);
}

String weatherLine(Map d) {
  final mn = (d['min'] as num?)?.round(), mx = (d['max'] as num?)?.round();
  final wind = (d['wind'] as num?)?.round();
  final rain = (d['rain'] as num?)?.round();
  String t(int? v) => v == null ? '?' : (v > 0 ? '+$v' : '$v');
  return [
    '${t(mn)}…${t(mx)}°',
    if (wind != null && wind >= 20) trf('ветер {0} км/ч', [wind]),
    if (rain != null && rain >= 30) trf('осадки {0}%', [rain]),
  ].join(', ');
}

Future<Uint8List> _encrypt(List<Uint8List> a) async {
  final box = await AesGcm.with256bits().encrypt(a[1], secretKey: SecretKey(a[0]));
  return Uint8List.fromList(box.concatenation());
}

Future<Uint8List> _decrypt(List<Uint8List> a) async {
  final box = SecretBox.fromConcatenation(a[1], nonceLength: 12, macLength: 16);
  return Uint8List.fromList(await AesGcm.with256bits().decrypt(box, secretKey: SecretKey(a[0])));
}
