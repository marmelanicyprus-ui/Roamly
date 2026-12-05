// Вкладка «Гид» (только гид и помощники): люди со статусами, запросы, распределение, активности, билеты,
// деньги, памятки, инструменты плана и роли — всё, что раньше пряталось в меню и карточке «Главное».
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../data.dart';
import '../docs/docs_screens.dart' show GuideDocsScreen;
import '../i18n.dart';
import '../screens/plan_tab.dart' show editTripTz;
import '../screens/trip.dart' show RepoListener, openDirect;
import '../theme.dart';
import '../trip_end/trip_end.dart' show confirmFinish;
import 'alloc_ui.dart';
import 'common_ui.dart';
import 'forms_ui.dart';
import 'funds_ui.dart';
import 'memos_ui.dart';
import 'org.dart';
import 'plan_import.dart';
import 'roles_ui.dart';
import 'signup_ui.dart';
import 'tickets_ui.dart';

/// Статусы одного участника для строки в списке «Люди».
class PersonStatus {
  final int docs; // сколько документов он прислал гиду
  final int formsDone, formsAll; // анкеты: ответил / должен
  final bool? allocated; // null — распределений нет
  final int fundsLeft; // сборов не сдал
  final int? left; // выбыл с этого дня (мс)
  const PersonStatus({this.docs = 0, this.formsDone = 0, this.formsAll = 0, this.allocated, this.fundsLeft = 0, this.left});
}

class GuideTab extends StatefulWidget {
  const GuideTab({super.key, required this.b});
  final TripBundle b;
  @override
  State<GuideTab> createState() => _GuideTabState();
}

class _GuideTabState extends State<GuideTab> with RepoListener<GuideTab> {
  Roles? _roles;
  Map<String, PersonStatus> _st = {};
  List<(PlanItem, int, int)> _acts = []; // пункт плана, записались, лист ожидания
  List<(Booking, int, int)> _books = []; // бронь, билетов выдано, получено
  int _memos = 0, _funds = 0, _forms = 0, _allocs = 0;
  Timer? _debounce;
  bool _busy = false;
  bool _again = false; // пока грузили, пришли новые записи — перечитать ещё раз
  Set<String> _staffIds = {};

  TripBundle get b => widget.b;

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  @override
  Future<void> reload() async {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 500), _load);
  }

  Future<void> _load() async {
    if (!mounted) return;
    if (_busy) {
      _again = true;
      return;
    }
    _busy = true;
    _again = false;
    try {
      final s = App.read(context);
      final org = s.org;
      final t = b.trip.id;
      final roles = await org.roles(t);
      final gone = await org.leavers(t);
      final staff = await org.staffIds(t);
      final leaders = await org.leaders(t);
      final forms = await org.forms(t);
      final answered = await org.answeredByAll(t);
      final received = await s.docs.receivedBy(t);
      final allocs = await org.allocs(t);
      final funds = [for (final o in await repo.objs(t, kFund)) Fund.fromObj(o)].where((f) => !f.closed).toList();
      final fpays = {for (final x in await repo.objs(t, kFpay)) '${x.data['fund']}:${x.data['member']}': FundPay.fromJson(x.data)};
      final st = <String, PersonStatus>{};
      for (final m in b.members) {
        var all = 0, done = 0;
        for (final f in forms) {
          if (f.isFor(m.id, leaders, staff: staff)) {
            all++;
            if ((answered[f.id] ?? const <String>{}).contains(m.id)) done++;
          }
        }
        var left = 0;
        for (final f in funds) {
          if (!fundPayer(f, m, left: gone[m.id])) continue;
          final p = fpays['${f.id}:${m.id}'];
          if (!(p?.ok ?? false) && !(p?.sent ?? false)) left++;
        }
        st[m.id] = PersonStatus(
          docs: received[m.id] ?? 0,
          formsDone: done,
          formsAll: all,
          allocated: allocs.isEmpty ? null : allocs.any((a) => a.unitOf(m.id) != null),
          fundsLeft: left,
          left: gone[m.id],
        );
      }
      final plan = await repo.plan(t);
      final acts = <(PlanItem, int, int)>[];
      final signAll = await org.signsAll(t);
      for (final o in await repo.objs(t, kSignup)) {
        final su = Signup.fromJson(o.data);
        final item = plan.where((i) => i.id == su.planId).firstOrNull;
        if (item == null) continue;
        final (signs, pays) = signAll[su.planId] ?? (<Sign>[], <String, SignPay>{});
        final (ins, wait) = splitSigns(su, signs, pays: pays);
        acts.add((item, ins.length, wait.length));
      }
      final books = <(Booking, int, int)>[];
      final tickets = await repo.objs(t, kTicket);
      for (final bk in await repo.bookings(t)) {
        final mine = tickets.where((o) => o.data['booking'] == bk.id).toList();
        if (mine.isEmpty) continue;
        var got = 0;
        for (final o in mine) {
          if (await org.ticketReceived(o)) got++;
        }
        books.add((bk, mine.length, got));
      }
      final memos = (await repo.objs(t, kMemo)).length;
      if (!mounted) return;
      setState(() {
        _roles = roles;
        _st = st;
        _acts = acts;
        _books = books;
        _memos = memos;
        _funds = funds.length;
        _forms = forms.length;
        _allocs = allocs.length;
        _staffIds = staff.toSet();
      });
    } finally {
      _busy = false;
      if (_again && mounted) {
        _again = false;
        unawaited(_load());
      }
    }
  }

  void _go(Widget w) => Navigator.push(context, MaterialPageRoute(builder: (_) => w));

  Future<void> _askDocs() async {
    final s = App.read(context);
    final staff = await s.org.staffIds(b.trip.id);
    final got = await s.docs.receivedBy(b.trip.id);
    final who = [for (final m in b.members) if (!m.isChild && !m.isMe && m.device != null && !staff.contains(m.id) && (got[m.id] ?? 0) == 0) m];
    if (!mounted) return;
    if (who.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Все уже прислали документы'))));
      return;
    }
    if (!await confirm(context, trf('Попросить документы: {0}?', [who.map((m) => m.name).join(', ')]), text: tr('Сообщение уйдёт в «Важное» с упоминанием только тех, кто ещё не прислал.'), ok: 'Попросить')) return;
    await s.docs.ask(b, who: who);
  }

  Future<void> _addActivity() async {
    final s = App.read(context);
    if (!s.features.check(context, 'org.signup')) return;
    final plan = await repo.plan(b.trip.id);
    final have = {for (final a in _acts) a.$1.id};
    final free = plan.where((i) => !have.contains(i.id)).toList();
    if (!mounted) return;
    if (free.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сначала добавьте пункт в «План»'))));
      return;
    }
    final i = await showModalBottomSheet<PlanItem>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
          child: ListView(shrinkWrap: true, children: [
            ListTile(title: Text(tr('На какой пункт плана включить запись?'), style: const TextStyle(fontWeight: FontWeight.w600))),
            for (final x in free) ListTile(title: Text(x.title), subtitle: Text(fmtMs(x.when.millisecondsSinceEpoch)), onTap: () => Navigator.pop(ctx, x)),
          ]),
        ),
      ),
    );
    if (i == null || !mounted) return;
    await openSignupEditor(context, b, i);
  }

  Future<void> _tickets() async {
    final books = await repo.bookings(b.trip.id);
    if (!mounted) return;
    final pick = await showModalBottomSheet<Object>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
          child: ListView(shrinkWrap: true, children: [
            ListTile(title: Text(tr('Билеты на каждого'), style: const TextStyle(fontWeight: FontWeight.w600)), subtitle: Text(tr('Каждый получит только свой билет, зашифрованный для его телефона'))),
            ListTile(leading: const Icon(Icons.add), title: Text(tr('Новые билеты (без общего файла)')), onTap: () => Navigator.pop(ctx, 'new')),
            for (final x in books) ListTile(leading: const Icon(Icons.confirmation_number_outlined), title: Text(x.title), subtitle: Text(x.place), onTap: () => Navigator.pop(ctx, x)),
          ]),
        ),
      ),
    );
    if (pick == null || !mounted) return;
    var booking = pick is Booking ? pick : null;
    var isNew = false;
    if (pick == 'new') {
      if (!App.read(context).features.check(context, 'org.tickets')) return;
      final name = await askText(context, tr('Что за билеты'), hint: tr('Рейс Лиссабон — Порту, паром, экскурсия…'));
      if (name == null || name.trim().isEmpty || !mounted) return;
      // бронь без файла: общий PDF с билетами всех не рассылается, каждому уходит только его страница
      booking = Booking(id: newId(), tripId: b.trip.id, kind: BookingKind.event, title: name.trim(), authorId: b.me?.id);
      isNew = true; // сохранится после первой удачной рассылки, а не сразу
    }
    if (booking != null && mounted) _go(TicketsSplitScreen(b: b, booking: booking, saveOnSend: isNew));
  }

  Future<void> _roleSheet() async {
    final r = _roles;
    if (r == null) return;
    final m = await pickMember(context, b, title: tr('Кому назначить роль'));
    if (m == null || !mounted) return;
    final who = b.member(m);
    if (who != null) await showRoleMenu(context, b, r, who);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final r = _roles;
    if (r == null) return const Center(child: CircularProgressIndicator());
    if (!amStaff(r, repo)) return emptyHint(context, tr('Вкладка для гида и помощников'));
    final people = [...b.members.where((m) => !m.isMe)]..sort((a, x) => (r.isGuide(x.id) ? 2 : r.isAssistant(x.id) ? 1 : 0).compareTo(r.isGuide(a.id) ? 2 : r.isAssistant(a.id) ? 1 : 0));
    Widget tile(IconData icon, String title, String sub, VoidCallback onTap, {Widget? trailing}) =>
        ListTile(leading: Icon(icon), title: Text(title), subtitle: sub.isEmpty ? null : Text(sub), trailing: trailing ?? const Icon(Icons.chevron_right), onTap: onTap);
    return ListView(padding: const EdgeInsets.only(bottom: 40), children: [
      sectionTitle(context, tr('Люди')),
      if (people.isEmpty) emptyHint(context, tr('Пока вы одни — пригласите остальных')),
      for (final m in people) _personRow(m, r, cs),
      sectionTitle(context, tr('Анкеты и документы')),
      tile(Icons.assignment_outlined, tr('Анкеты'), _forms == 0 ? tr('Спросить у участников что угодно') : trf('Запросов: {0}', [_forms]), () => _go(FormsScreen(b: b))),
      tile(Icons.flight_land, tr('Прибытие и отъезд'), tr('Кто когда прилетает — таблица и трансферы'), () => _go(ArrivalsScreen(b: b))),
      tile(Icons.folder_shared_outlined, tr('Документы для гида'), tr('Что прислали участники — только вы и помощники'), () => _go(GuideDocsScreen(b: b)), trailing: IconButton(icon: const Icon(Icons.campaign_outlined), tooltip: tr('Попросить документы у тех, кто не прислал'), onPressed: _askDocs)),
      sectionTitle(context, tr('Организация')),
      tile(Icons.directions_car_outlined, tr('Распределение'), _allocs == 0 ? tr('Машины, лодки, палатки, номера — кто где') : trf('Распределений: {0}', [_allocs]), () => _go(AllocListScreen(b: b))),
      sectionTitle(context, tr('Активности'), trailing: IconButton(icon: const Icon(Icons.add), tooltip: tr('Включить запись на пункт плана'), onPressed: _addActivity)),
      if (_acts.isEmpty) Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 8), child: Text(tr('Запись на экскурсию, лодку, ужин: «+» — выбрать пункт плана. Участники записываются сами, лист ожидания — сам.'), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))),
      for (final a in _acts)
        ListTile(
          leading: const Icon(Icons.how_to_reg_outlined),
          title: Text(a.$1.title),
          subtitle: Text([trf('Записались {0}', [a.$2]), if (a.$3 > 0) trf('в листе ожидания {0}', [a.$3])].join(' · ')),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _go(SignupManageScreen(b: b, item: a.$1)),
        ),
      sectionTitle(context, tr('Билеты'), trailing: IconButton(icon: const Icon(Icons.add), tooltip: tr('Билеты на каждого'), onPressed: _tickets)),
      if (_books.isEmpty) Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 8), child: Text(tr('Один PDF с билетами всех: телефон сам разрежет его по страницам и найдёт, чей какой.'), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant))),
      for (final x in _books)
        ListTile(
          leading: Icon(Icons.confirmation_number_outlined, color: x.$3 == x.$2 ? cs.primary : null),
          title: Text(x.$1.title),
          subtitle: Text(x.$3 == x.$2 ? trf('Билеты у всех: {0}', [x.$2]) : trf('Получили {0} из {1} — остальные получат, когда выйдут в интернет', [x.$3, x.$2])),
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _go(TicketsSplitScreen(b: b, booking: x.$1)),
        ),
      sectionTitle(context, tr('Деньги')),
      tile(Icons.payments_outlined, tr('Сборы'), _funds == 0 ? tr('Авансы, кто сдал, возвраты, выбывание') : trf('Открытых сборов: {0}', [_funds]), () => _go(FundsScreen(b: b))),
      sectionTitle(context, tr('Памятки и план')),
      tile(Icons.push_pin_outlined, tr('Памятки и погода'), _memos == 0 ? '' : trf('Памяток: {0}', [_memos]), () => _go(MemosScreen(b: b))),
      tile(Icons.upload_file_outlined, tr('Импорт маршрута'), tr('Из DOCX, PDF или текста — в план'), () {
        if (App.read(context).features.check(context, 'org.plan_import')) _go(RouteImportScreen(b: b));
      }),
      tile(Icons.route_outlined, tr('Трек GPX / KML'), tr('Линия маршрута на карте'), () => addTrack(context, b)),
      tile(Icons.bookmark_add_outlined, tr('Сохранить план как шаблон'), '', () => savePlanTemplate(context, b)),
      tile(Icons.bookmarks_outlined, tr('Взять план из шаблона'), '', () => applyPlanTemplate(context, b)),
      tile(Icons.schedule_outlined, tr('Часовой пояс поездки'), '', () => editTripTz(context, b)),
      sectionTitle(context, tr('Роли')),
      tile(Icons.support_agent, tr('Помощники и передача роли гида'), trf('Гид: {0}', [b.member(r.guide)?.name ?? '—']), _roleSheet),
      tile(Icons.flag_outlined, tr('Завершить поездку'), tr('Фотокнига, удаление документов у гида'), () async {
        if (await repo.isFinished(b.trip.id)) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Поездка уже завершена'))));
        } else if (mounted) {
          confirmFinish(context, b);
        }
      }),
    ]);
  }

  Widget _personRow(Member m, Roles r, ColorScheme cs) {
    final s = _st[m.id] ?? const PersonStatus();
    final bad = cs.error;
    final parts = <InlineSpan>[];
    void add(String text, {bool warn = false}) {
      if (parts.isNotEmpty) parts.add(const TextSpan(text: '  '));
      parts.add(TextSpan(text: text, style: warn ? TextStyle(color: bad) : null));
    }

    if (s.left != null) {
      add(tr('выбыл(а)'), warn: true);
    } else if (m.device == null && !m.isChild) {
      add(tr('без приложения'), warn: true);
    } else {
      if (!m.isChild && (s.docs > 0 || !_staffIds.contains(m.id))) add(s.docs > 0 ? trf('📄 {0}', [s.docs]) : tr('📄 нет'), warn: s.docs == 0);
      if (s.formsAll > 0) add(trf('📝 {0}/{1}', [s.formsDone, s.formsAll]), warn: s.formsDone < s.formsAll);
      if (s.allocated != null) add(s.allocated! ? tr('🚗 есть') : tr('🚗 нет'), warn: !s.allocated!);
      if (s.fundsLeft > 0) add(trf('💶 не сдал: {0}', [s.fundsLeft]), warn: true);
    }
    return ListTile(
      leading: Avatar(m.name, size: 40, device: m.device),
      title: nameWithRole(m.name, r, m.id),
      subtitle: parts.isEmpty ? (m.isChild ? Text(tr('ребёнок')) : null) : Text.rich(TextSpan(children: parts), style: const TextStyle(fontSize: 13)),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => _go(PersonScreen(b: b, member: m)),
      onLongPress: m.isChild || r.isGuide(m.id) ? null : () => showRoleMenu(context, b, r, m),
    );
  }
}

/// Всё об одном человеке: связь, экстренный контакт, роль, документы, ответы анкет, распределение.
class PersonScreen extends StatefulWidget {
  const PersonScreen({super.key, required this.b, required this.member});
  final TripBundle b;
  final Member member;
  @override
  State<PersonScreen> createState() => _PersonScreenState();
}

class _PersonScreenState extends State<PersonScreen> with RepoListener<PersonScreen> {
  Roles? _roles;
  List<(String, List<(String, String)>)> _answers = []; // анкета → строки «вопрос: ответ»
  List<(String, String)> _emergency = [];
  List<String> _docs = [];
  List<String> _allocs = [];
  int? _left;

  Member get m => widget.member;
  TripBundle get b => widget.b;

  @override
  Future<void> reload() async {
    final s = App.read(context);
    final t = b.trip.id;
    final roles = await s.org.roles(t);
    final answers = <(String, List<(String, String)>)>[];
    final em = <(String, String)>[];
    for (final f in await s.org.forms(t)) {
      final a = (await s.org.answers(b, f.id)).where((x) => x.memberId == m.id).firstOrNull;
      if (a == null) continue;
      final rows = <(String, String)>[];
      for (final x in f.fields) {
        final v = a.values[x.id];
        if (v == null) {
          if (!x.isPublic && !a.sealedForMe) rows.add((x.label, tr('скрыто: ответ ещё не дошёл')));
          continue;
        }
        final text = answerText(x, v);
        if (text.isEmpty) continue;
        rows.add((x.label, text));
        if (x.emergency) em.add((x.label, text));
      }
      answers.add((f.title, rows));
    }
    final docs = [for (final d in await s.docs.guideDocs(t)) if (d.from == m.id) d.name];
    final allocs = [for (final a in await s.org.allocs(t)) if (a.unitOf(m.id) case final u?) '${a.type.isNotEmpty ? a.type : a.name}: ${unitLabel(b, a, u)}'];
    final gone = await s.org.leavers(t);
    if (mounted) {
      setState(() {
        _roles = roles;
        _answers = answers;
        _emergency = em;
        _docs = docs;
        _allocs = allocs;
        _left = gone[m.id];
      });
    }
  }

  String _tel(String v) => v.replaceAll(RegExp(r'[^0-9+]'), '');

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final r = _roles;
    return Scaffold(
      appBar: AppBar(title: Text(m.name)),
      body: ListView(padding: const EdgeInsets.only(bottom: 40), children: [
        ListTile(
          leading: Avatar(m.name, size: 48, device: m.device),
          title: r == null ? Text(m.name) : nameWithRole(m.name, r, m.id),
          subtitle: Text(_left != null ? tr('выбыл(а) из поездки') : m.isChild ? tr('ребёнок') : m.device == null ? tr('без приложения или ещё не вступил(а)') : tr('в Roamly')),
        ),
        if (m.device != null && !m.isMe)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(spacing: 8, children: [
              OutlinedButton.icon(icon: const Icon(Icons.chat_bubble_outline), label: Text(tr('Написать')), onPressed: () => openDirect(context, viaTripId: b.trip.id, memberId: m.id)),
              OutlinedButton.icon(icon: const Icon(Icons.call_outlined), label: Text(tr('Позвонить')), onPressed: () => openDirect(context, viaTripId: b.trip.id, memberId: m.id, call: true)),
            ]),
          ),
        if (_emergency.isNotEmpty) ...[
          sectionTitle(context, tr('Экстренный контакт')),
          for (final e in _emergency)
            ListTile(
              leading: Icon(Icons.emergency_outlined, color: sosColor(context)),
              title: Text(e.$2),
              subtitle: Text(e.$1),
              trailing: IconButton(icon: const Icon(Icons.call), onPressed: () => launchUrl(Uri.parse('tel:${_tel(e.$2)}'))),
            ),
        ],
        if (r != null && !m.isChild && !m.isMe && !r.isGuide(m.id))
          ListTile(leading: const Icon(Icons.support_agent), title: Text(tr('Роль в поездке')), trailing: const Icon(Icons.chevron_right), onTap: () => showRoleMenu(context, b, r, m)),
        if (_allocs.isNotEmpty) ...[sectionTitle(context, tr('Распределение')), for (final a in _allocs) ListTile(dense: true, title: Text(a))],
        sectionTitle(context, tr('Документы')),
        if (_docs.isEmpty)
          ListTile(dense: true, title: Text(tr('Документов нет'), style: TextStyle(color: cs.error)))
        else
          for (final d in _docs) ListTile(dense: true, leading: const Icon(Icons.description_outlined), title: Text(d), onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => GuideDocsScreen(b: b)))),
        for (final a in _answers) ...[
          sectionTitle(context, a.$1),
          for (final row in a.$2) ListTile(dense: true, title: Text(row.$2), subtitle: Text(row.$1)),
        ],
        if (_answers.isEmpty) emptyHint(context, tr('Анкет от этого человека пока нет')),
      ]),
    );
  }
}
