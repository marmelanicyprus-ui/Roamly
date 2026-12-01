// Карточка «Главное» (п. 11) вверху поездки и раздел «Организация».
// Всё собирается само: план, брони, точка сбора, распределение, анкеты, запись, сборы, погода, пояс.
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../app_state.dart';
import '../data.dart';
import '../geo/open_in.dart';
import '../i18n.dart';
import '../screens/plan_item.dart' show PlanItemScreen;
import '../screens/trip.dart' show RepoListener;
import 'alloc_ui.dart';
import 'common_ui.dart';
import 'forms_ui.dart';
import 'funds_ui.dart';
import 'memos_ui.dart';
import 'org.dart';
import 'tickets_ui.dart';

class _Todo {
  final String text;
  final VoidCallback onTap;
  _Todo(this.text, this.onTap);
}

class MainCard extends StatefulWidget {
  const MainCard({super.key, required this.b});
  final TripBundle b;
  @override
  State<MainCard> createState() => _MainCardState();
}

class _MainCardState extends State<MainCard> with RepoListener<MainCard> {
  bool _collapsed = false;
  bool _loaded = false;
  PlanItem? _start, _finish, _next;
  List<String> _mine = [];
  List<_Todo> _todo = [];
  String _guideLine = '';
  String _weather = '';
  String _total = '';
  int _memos = 0, _tickets = 0;
  TripTz _tz = const TripTz();
  bool _staff = false;
  bool _finished = false;

  TripBundle get b => widget.b;

  @override
  Future<void> reload() async {
    final s = App.read(context);
    final org = s.org;
    final t = b.trip.id;
    final me = b.me;
    final collapsed = await repo.getSetting('main_collapsed:$t') == '1';
    final plan = await repo.plan(t);
    final mk = await org.marks(t);
    final tz = await org.tripTz(t);
    final r = await org.roles(t);
    final finished = await repo.isFinished(t);
    PlanItem? find(String? id) => plan.where((i) => i.id == id).firstOrNull;
    final now = DateTime.now();
    final next = plan.where((i) => i.when.isAfter(now.subtract(const Duration(minutes: 30))) && !i.done).firstOrNull;
    // моё: распределения и билеты
    final mine = <String>[];
    if (me != null) {
      for (final a in await org.allocs(t)) {
        final u = a.unitOf(me.id);
        if (u != null) mine.add('${a.type.isNotEmpty ? a.type : a.name}: ${unitLabel(b, a, u)}');
      }
    }
    final tickets = (await org.myTickets(b)).length;
    // мне сделать: анкеты, запись (оплата), сборы
    final todo = <_Todo>[];
    if (me != null) {
      final leaders = await org.leaders(t);
      final kids = [me, ...b.members.where((m) => m.isChild && m.walletId == me.walletId)];
      for (final f in await org.forms(t)) {
        final ans = {for (final a in await org.answers(b, f.id)) a.memberId};
        for (final m in kids) {
          if (f.isFor(m.id, leaders) && !ans.contains(m.id)) {
            todo.add(_Todo(m.isMe ? trf('Заполнить «{0}»', [f.title]) : trf('Заполнить «{0}» за {1}', [f.title, m.name]),
                () => Navigator.push(context, MaterialPageRoute(builder: (_) => FormFillScreen(b: b, form: f, member: m)))));
          }
        }
      }
      final signs = [for (final o in await repo.objs(t, kSign)) Sign.fromJson(o.data)];
      for (final o in await repo.objs(t, kSignup)) {
        final su = Signup.fromJson(o.data);
        final item = find(su.planId);
        if (item == null || su.cancelled) continue;
        final (ins, _) = splitSigns(su, [for (final x in signs) if (x.planId == su.planId) x]);
        final mineSign = ins.where((x) => x.memberId == me.id).firstOrNull;
        if (mineSign != null && su.price > 0 && !su.guidePays && !mineSign.paid && !mineSign.ok) {
          todo.add(_Todo(trf('Оплатить «{0}»{1}', [item.title, su.payDue > 0 ? trf(' до {0}', [fmtMs(su.payDue, time: false)]) : '']), () => openPlanItem(context, b, item)));
        }
        if (su.open && !signs.any((x) => x.planId == su.planId && x.memberId == me.id)) {
          todo.add(_Todo(trf('Записаться или отказаться: «{0}»', [item.title]), () => openPlanItem(context, b, item)));
        }
      }
      for (final o in await repo.objs(t, kFund)) {
        final f = Fund.fromObj(o);
        if (f.closed || f.to == me.id) continue;
        final pay = await repo.obj(FundPay.idFor(f.id, me.id));
        if (pay == null || pay.data['sent'] != true) {
          todo.add(_Todo(trf('Сдать «{0}»{1}', [f.title, f.due > 0 ? trf(' до {0}', [fmtMs(f.due, time: false)]) : '']),
              () => Navigator.push(context, MaterialPageRoute(builder: (_) => FundsScreen(b: b)))));
        }
      }
    }
    final wx = await org.weather(t);
    final tomorrow = DateTime(now.year, now.month, now.day + 1);
    final today = DateTime(now.year, now.month, now.day);
    final days = (wx['days'] as Map?) ?? const {};
    var weather = '';
    if (days[dayKey(today)] is Map && !today.isAfter(b.trip.end)) weather = trf('Сегодня: {0}', [weatherLine(days[dayKey(today)] as Map)]);
    if (days[dayKey(tomorrow)] is Map && !tomorrow.isAfter(b.trip.end)) {
      weather = [weather, trf('Завтра: {0}', [weatherLine(days[dayKey(tomorrow)] as Map)])].where((x) => x.isNotEmpty).join('\n');
    }
    if (weather.isEmpty && wx['climate'] is Map) weather = climateLine(wx['climate'] as Map);
    // мой итог по деньгам
    var total = '';
    if (me != null) {
      final ex = await repo.expenses(t);
      if (ex.isNotEmpty) total = myTotalLine(b, ex, await repo.transfers(t), me.walletId);
    }
    final memos = (await repo.objs(t, kMemo)).length;
    if (!mounted) return;
    setState(() {
      _loaded = true;
      _collapsed = collapsed;
      _start = find(mk['start']) ?? plan.firstOrNull;
      _finish = find(mk['finish']) ?? (plan.length > 1 ? plan.last : null);
      _next = next;
      _mine = mine;
      _todo = todo;
      _guideLine = mk['line'] ?? '';
      _weather = weather;
      _total = total;
      _memos = memos;
      _tickets = tickets;
      _tz = tz;
      _staff = r.privileged(me?.id);
      _finished = finished;
    });
  }

  String _when(PlanItem i) {
    final d = _tz.known ? _tz.tripTime(i.when) : i.when;
    return '${DateFormat('d MMM', lang).format(d)}, ${planTimeLabels(i.when, _tz).$1}';
  }

  Widget _place(String label, PlanItem i, ColorScheme cs) => InkWell(
        onTap: () => openPlanItem(context, b, i),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 3),
          child: Row(children: [
            SizedBox(width: 64, child: Text(label, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant))),
            Expanded(child: Text('${i.title} · ${_when(i)}', style: const TextStyle(fontSize: 13))),
            if (i.lat != null)
              InkWell(onTap: () => showOpenIn(context, i.lat!, i.lng!, i.title), child: Icon(Icons.directions, size: 18, color: cs.primary)),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (!_loaded || !b.trip.isTrip) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final t = b.trip;
    final meet = t.meetingText != null && t.meetingText!.isNotEmpty ? '${t.meetingText}${t.meetingTime == null ? '' : ' · ${t.meetingTime}'}' : '';
    final headline = _todo.isNotEmpty
        ? trf('Мне сделать: {0}', [_todo.length])
        : meet.isNotEmpty
            ? trf('Сбор: {0}', [meet])
            : _next != null
                ? trf('Дальше: {0} · {1}', [_next!.title, _when(_next!)])
                : '${DateFormat('d MMM', lang).format(t.start)} — ${DateFormat('d MMM', lang).format(t.end)}';
    return Material(
      color: cs.primaryContainer.withValues(alpha: 0.45),
      child: InkWell(
        onTap: () async {
          setState(() => _collapsed = !_collapsed);
          await repo.setSetting('main_collapsed:${t.id}', _collapsed ? '1' : '0');
        },
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.star_rounded, size: 18, color: cs.primary),
              const SizedBox(width: 6),
              Expanded(child: Text(_collapsed ? headline : tr('Главное'), maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600))),
              Icon(_collapsed ? Icons.expand_more : Icons.expand_less, size: 20),
            ]),
            if (!_collapsed) ...[
              const SizedBox(height: 4),
              Text(
                '${DateFormat('d MMM', lang).format(t.start)} — ${DateFormat('d MMM', lang).format(t.end)}'
                '${_tz.differs() ? ' · ${trf('время поездки {0}', [utcLabel(_tz.off)])}' : ''}',
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
              if (_start != null) _place(tr('Старт'), _start!, cs),
              if (_finish != null && _finish != _start) _place(tr('Финиш'), _finish!, cs),
              if (meet.isNotEmpty) Text(trf('Сбор: {0}', [meet]), style: TextStyle(fontSize: 13, color: cs.error, fontWeight: FontWeight.w600)),
              if (_next != null && !_finished) _place(tr('Дальше'), _next!, cs),
              for (final m in _mine) Text(m, style: TextStyle(fontSize: 13, color: cs.primary)),
              if (_tickets > 0)
                InkWell(
                  onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => MyTicketsScreen(b: b))),
                  child: Text(trf('🎫 Мои билеты: {0}', [_tickets]), style: TextStyle(fontSize: 13, color: cs.primary)),
                ),
              if (_weather.isNotEmpty) Text(_weather, style: const TextStyle(fontSize: 13)),
              if (_total.isNotEmpty) Text(_total, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
              for (final x in _todo)
                InkWell(
                  onTap: x.onTap,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(children: [
                      Icon(Icons.priority_high, size: 16, color: cs.error),
                      Expanded(child: Text(x.text, style: TextStyle(fontSize: 13, color: cs.error))),
                    ]),
                  ),
                ),
              if (_guideLine.isNotEmpty) Text(_guideLine, style: const TextStyle(fontSize: 13, fontStyle: FontStyle.italic)),
              Wrap(spacing: 6, children: [
                if (_memos > 0)
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.push_pin_outlined, size: 16),
                    label: Text(trf('Памятки ({0})', [_memos])),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => MemosScreen(b: b))),
                  ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  avatar: const Icon(Icons.dashboard_customize_outlined, size: 16),
                  label: Text(tr('Организация')),
                  onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => OrgHubScreen(b: b))),
                ),
                if (_staff)
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    avatar: const Icon(Icons.edit_note, size: 16),
                    label: Text(_guideLine.isEmpty ? tr('Строка гида') : tr('Изменить строку')),
                    onPressed: () async {
                      final org = App.read(context).org;
                      final v = await askText(context, tr('Строка гида в «Главном»'), initial: _guideLine, hint: tr('Связь с гидом: +56…, после 22:00 — только SOS'));
                      if (v == null) return;
                      await org.setMarks(t.id, {...await org.marks(t.id), 'line': v});
                    },
                  ),
              ]),
            ],
          ]),
        ),
      ),
    );
  }
}

/// Открыть пункт плана (только чтение для участников).
Future<void> openPlanItem(BuildContext context, TripBundle b, PlanItem i) async {
  final s = App.read(context);
  final ro = await s.repo.isFinished(b.trip.id) || !await s.repo.isPrivileged(b.trip.id);
  if (!context.mounted) return;
  Navigator.push(context, MaterialPageRoute(builder: (_) => PlanItemScreen(b: b, itemId: i.id, readOnly: ro)));
}

/// Раздел «Организация»: всё для гида и участников в одном месте.
class OrgHubScreen extends StatefulWidget {
  const OrgHubScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<OrgHubScreen> createState() => _OrgHubScreenState();
}

class _OrgHubScreenState extends State<OrgHubScreen> with RepoListener<OrgHubScreen> {
  bool _staff = false;

  @override
  Future<void> reload() async {
    final r = await App.read(context).org.roles(widget.b.trip.id);
    if (mounted) setState(() => _staff = r.privileged(widget.b.me?.id));
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    void go(Widget w) => Navigator.push(context, MaterialPageRoute(builder: (_) => w));
    return Scaffold(
      appBar: AppBar(title: Text(tr('Организация'))),
      body: ListView(children: [
        ListTile(
          leading: const Icon(Icons.assignment_outlined),
          title: Text(tr('Анкеты')),
          subtitle: Text(_staff ? tr('Спросить у участников что угодно: данные, экстренный контакт, права') : tr('Что просит заполнить гид')),
          onTap: () => go(FormsScreen(b: b)),
        ),
        ListTile(
          leading: const Icon(Icons.flight_land),
          title: Text(tr('Прибытие и отъезд')),
          subtitle: Text(_staff ? tr('Кто когда прилетает — таблица и трансферы') : tr('Укажите свой путь туда и обратно')),
          onTap: () => go(_staff ? ArrivalsScreen(b: b) : FormsScreen(b: b)),
        ),
        ListTile(
          leading: const Icon(Icons.directions_car_outlined),
          title: Text(tr('Распределение')),
          subtitle: Text(tr('Машины, лодки, палатки, номера — кто где')),
          onTap: () => go(AllocListScreen(b: b)),
        ),
        ListTile(leading: const Icon(Icons.confirmation_number_outlined), title: Text(tr('Мои билеты')), onTap: () => go(MyTicketsScreen(b: b))),
        ListTile(
          leading: const Icon(Icons.payments_outlined),
          title: Text(tr('Деньги: сборы')),
          subtitle: Text(tr('Авансы, кто сдал, возвраты, выбывание')),
          onTap: () => go(FundsScreen(b: b)),
        ),
        ListTile(leading: const Icon(Icons.push_pin_outlined), title: Text(tr('Памятки и погода')), onTap: () => go(MemosScreen(b: b))),
        if (_staff)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr('Запись на активность — в пункте плана («Включить запись»). Билеты на каждого — в «Бронях»: бронь → «Билеты на каждого». Импорт маршрута — во вкладке «План» (⋮).'),
                style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
          ),
      ]),
    );
  }
}
