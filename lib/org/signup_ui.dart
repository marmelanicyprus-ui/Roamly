// Запись на активность (п. 8): каяки, экскурсия, ужин, трансфер — вид пункта плана.
// Места, минимум, цена, сроки записи и оплаты, варианты, вопросы; лист ожидания — по порядку записи.
// Участник записывается сам (и за детей своего кошелька); решения гида (оплата подтверждена, убран,
// вне очереди) — отдельный объект SignPay, чтобы правки гида и участника не затирали друг друга.
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';
import '../money.dart';
import '../screens/trip.dart' show RepoListener;
import '../theme.dart';
import 'common_ui.dart';
import 'org.dart';

/// Блок «Запись» в пункте плана. [readOnly] касается только настроек гида: записаться, отказаться
/// и отметить оплату участник может всегда, пока поездка не завершена и запись открыта.
class SignupSection extends StatefulWidget {
  const SignupSection({super.key, required this.b, required this.item, this.readOnly = false});
  final TripBundle b;
  final PlanItem item;
  final bool readOnly;
  @override
  State<SignupSection> createState() => _SignupSectionState();
}

class _SignupSectionState extends State<SignupSection> with RepoListener<SignupSection> {
  Signup? _su;
  List<Sign> _signs = [];
  Map<String, SignPay> _pays = {};
  bool _staff = false;
  bool _finished = false;

  @override
  Future<void> reload() async {
    final b = widget.b;
    final org = App.read(context).org;
    final o = await repo.obj(Signup.idFor(widget.item.id));
    final (signs, pays) = await org.signsOf(b.trip.id, widget.item.id);
    final r = await org.roles(b.trip.id);
    final fin = await repo.isFinished(b.trip.id);
    if (mounted) {
      setState(() {
        _su = o == null ? null : Signup.fromJson(o.data);
        _signs = signs;
        _pays = pays;
        _staff = amStaff(r, App.read(context).repo);
        _finished = fin;
      });
    }
  }

  List<Member> get _mine {
    final me = widget.b.me;
    if (me == null) return [];
    return [me, ...widget.b.members.where((m) => m.isChild && m.walletId == me.walletId)];
  }

  @override
  Widget build(BuildContext context) {
    final su = _su;
    final cs = Theme.of(context).colorScheme;
    final b = widget.b;
    final staffEdit = _staff && !_finished;
    if (su == null) {
      if (!staffEdit) return const SizedBox.shrink();
      return ListTile(
        leading: const Icon(Icons.how_to_reg_outlined),
        title: Text(tr('Включить запись')),
        subtitle: Text(tr('Места, цена, срок записи и оплаты — для каяков, экскурсий, ужина')),
        onTap: () => openSignupEditor(context, b, widget.item),
      );
    }
    final (ins, wait) = splitSigns(su, _signs, pays: _pays);
    final left = su.cap > 0 ? su.cap - ins.length : null;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(Icons.how_to_reg, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                su.cancelled ? tr('Запись отменена') : su.closed ? trf('Запись закрыта · {0} чел.', [ins.length]) : (left == null ? trf('Записались {0}', [ins.length]) : trf('Осталось {0} мест из {1}', [left < 0 ? 0 : left, su.cap])),
                style: TextStyle(fontWeight: FontWeight.w600, color: su.cancelled ? cs.error : null),
              ),
            ),
            if (staffEdit)
              TextButton(onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SignupManageScreen(b: b, item: widget.item))), child: Text(tr('Управлять'))),
          ]),
          Text(signupTerms(su), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
          if (su.opts.isNotEmpty)
            Text(su.opts.map((o) => '${o.name}: ${ins.where((s) => s.opt == o.id).length}${o.cap > 0 ? '/${o.cap}' : ''}').join(' · '), style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          for (final m in _mine) SignRow(b: b, su: su, member: m, signs: _signs, pays: _pays, finished: _finished),
        ]),
      ),
    );
  }
}

/// Условия записи одной строкой: цена, детям, минимум, сроки.
String signupTerms(Signup su) => [
      if (su.price > 0) trf('{0} {1}', [money(su.price, su.currency), su.perPerson ? tr('с человека') : tr('всего')]),
      if (su.childPrice >= 0) trf('детям {0}', [money(su.childPrice, su.currency)]),
      if (su.min > 0) trf('состоится от {0} чел.', [su.min]),
      if (su.due > 0) trf('записаться до {0}', [fmtMs(su.due)]),
      if (su.payDue > 0) trf('оплатить до {0}', [fmtMs(su.payDue)]),
    ].join(' · ');

/// Строка участника (я или мой ребёнок): статус и кнопки «Записаться / Не пойду / Я оплатил».
class SignRow extends StatelessWidget {
  const SignRow({super.key, required this.b, required this.su, required this.member, required this.signs, required this.pays, this.finished = false});
  final TripBundle b;
  final Signup su;
  final Member member;
  final List<Sign> signs;
  final Map<String, SignPay> pays;
  final bool finished;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final m = member;
    final (ins, wait) = splitSigns(su, signs, pays: pays);
    final s = signs.where((x) => x.memberId == m.id).firstOrNull;
    final inPlace = ins.any((x) => x.memberId == m.id);
    final waitPos = wait.indexWhere((x) => x.memberId == m.id);
    final removed = s != null && (pays[m.id]?.removes(s) ?? false);
    final ok = (s?.ok ?? false) || (pays[m.id]?.ok ?? false);
    final status = s == null
        ? tr('не ответил(а)')
        : s.status == 'out'
            ? tr('не пойдёт')
            : removed
                ? tr('гид убрал(а) из записи')
                : inPlace
                    ? [
                        tr('записан(а)'),
                        if (su.opts.isNotEmpty) su.opts.where((o) => o.id == s.opt).firstOrNull?.name ?? '',
                        if (su.price > 0) ok ? tr('оплата подтверждена') : (s.paid ? tr('оплатил(а), ждёт подтверждения') : (su.guidePays ? '' : tr('не оплачено'))),
                      ].where((t) => t.isNotEmpty).join(' · ')
                    : trf('в листе ожидания, {0}-й', [waitPos + 1]);
    final canChange = !finished && su.open;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: Avatar(m.name, size: 30, device: m.device),
      title: Text(m.isMe ? tr('Я') : m.name),
      subtitle: Text(status, style: TextStyle(color: inPlace ? cs.primary : null)),
      trailing: Wrap(spacing: 4, children: [
        if (canChange && (s == null || s.status == 'out' || removed))
          FilledButton.tonal(
            onPressed: () => setSign(context, b, su, m, 'in'),
            child: Text(su.cap > 0 && ins.length >= su.cap ? tr('В лист ожидания') : tr('Записаться')),
          ),
        if (canChange && (s == null || (s.status == 'in' && !removed))) TextButton(onPressed: () => setSign(context, b, su, m, 'out'), child: Text(tr('Не пойду'))),
        if (inPlace && su.price > 0 && !su.guidePays && !s!.paid && !ok && !finished)
          TextButton(
            onPressed: () async {
              final repo = App.read(context).repo;
              s.paid = true;
              await repo.putObj(b.trip.id, kSign, Sign.idFor(su.planId, m.id), s.toJson());
            },
            child: Text(tr('Я оплатил')),
          ),
      ]),
    );
  }
}

/// Записать или отписать участника [m] (себя, своего ребёнка; гид — кого угодно).
Future<void> setSign(BuildContext context, TripBundle b, Signup su, Member m, String status, {bool byGuide = false}) async {
  final s = App.read(context);
  final (signs, pays) = await s.org.signsOf(b.trip.id, su.planId);
  final old = signs.where((x) => x.memberId == m.id).firstOrNull;
  var answers = old?.answers ?? <String, dynamic>{};
  var priv = <String, dynamic>{};
  if (status == 'in' && su.fields.isNotEmpty && context.mounted) {
    final prevPriv = old == null ? null : await s.org.openForMe(b, old.sealed);
    if (!context.mounted) return;
    final a = await _askSignQuestions(context, su, {...answers, ...?prevPriv}, skipRequired: byGuide);
    if (a == null) return;
    answers = {for (final f in su.fields) if (f.isPublic && a[f.id] != null) f.id: a[f.id]};
    priv = {for (final f in su.fields) if (!f.isPublic && a[f.id] != null) f.id: a[f.id]};
  }
  var o = old?.opt ?? '';
  if (status == 'in' && su.opts.isNotEmpty && context.mounted) {
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(tr('Какой вариант'), style: const TextStyle(fontWeight: FontWeight.w600))),
          for (final x in su.opts)
            ListTile(title: Text(x.name), subtitle: x.cap > 0 ? Text(trf('мест {0}', [x.cap])) : null, selected: x.id == o, onTap: () => Navigator.pop(ctx, x.id)),
        ]),
      ),
    );
    if (pick == null) return;
    o = pick;
  }
  final removed = old != null && (pays[m.id]?.removes(old) ?? false);
  final fresh = status == 'in' && (old == null || old.status != 'in' || removed);
  final (sealed, _) = await s.org.sealForStaff(b, priv);
  final sign = Sign(
    planId: su.planId,
    memberId: m.id,
    status: status,
    opt: o,
    joined: fresh ? DateTime.now().millisecondsSinceEpoch : (old?.joined ?? DateTime.now().millisecondsSinceEpoch),
    paid: status == 'in' && (old?.paid ?? false),
    answers: answers,
    sealed: priv.isEmpty ? (status == 'in' ? old?.sealed ?? {} : {}) : sealed,
    by: b.me?.id ?? '',
  );
  if (priv.isNotEmpty) await s.repo.setJson('my_sign:${su.planId}:${m.id}', priv);
  await s.repo.putObj(b.trip.id, kSign, Sign.idFor(su.planId, m.id), sign.toJson());
}

Future<Map<String, dynamic>?> _askSignQuestions(BuildContext context, Signup su, Map<String, dynamic> prev, {bool skipRequired = false}) async {
  final c = {for (final f in su.fields) f.id: TextEditingController(text: '${prev[f.id] ?? ''}')};
  String? err; // ошибка показывается в самом диалоге: снэкбар скрывается за затемнением
  final r = await showDialog<Map<String, dynamic>>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text(tr('Вопросы при записи')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final f in su.fields)
              TextField(
                controller: c[f.id],
                decoration: InputDecoration(
                  labelText: '${f.label}${f.required ? ' *' : ''}',
                  helperText: [if (f.hint.isNotEmpty) f.hint, if (!f.isPublic) tr('видят только гид и помощники')].join(' · ').nullIfEmpty,
                ),
              ),
            if (err != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(err!, style: TextStyle(color: Theme.of(ctx).colorScheme.error))),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(
            onPressed: () {
              if (!skipRequired && su.fields.any((f) => f.required && c[f.id]!.text.trim().isEmpty)) {
                setS(() => err = tr('Ответьте на вопросы со звёздочкой'));
                return;
              }
              Navigator.pop(ctx, {for (final e in c.entries) if (e.value.text.trim().isNotEmpty) e.key: e.value.text.trim()});
            },
            child: Text(tr('Записаться')),
          ),
        ],
      ),
    ),
  );
  return r;
}

extension on String {
  String? get nullIfEmpty => isEmpty ? null : this;
}

/// Открыть настройки записи у пункта (новая — с проверкой Premium).
Future<void> openSignupEditor(BuildContext context, TripBundle b, PlanItem item) async {
  final s = App.read(context);
  final o = await s.repo.obj(Signup.idFor(item.id));
  if (!context.mounted) return;
  if (o == null && !s.features.check(context, 'org.signup')) return;
  Navigator.push(
    context,
    MaterialPageRoute(builder: (_) => SignupEditScreen(b: b, su: o == null ? Signup(planId: item.id, currency: b.trip.currency) : Signup.fromJson(o.data), isNew: o == null)),
  );
}

class SignupEditScreen extends StatefulWidget {
  const SignupEditScreen({super.key, required this.b, required this.su, this.isNew = false});
  final TripBundle b;
  final Signup su;
  final bool isNew;
  @override
  State<SignupEditScreen> createState() => _SignupEditScreenState();
}

class _SignupEditScreenState extends State<SignupEditScreen> {
  late final Map<String, dynamic> _orig = widget.su.toJson();
  late final Signup su = Signup.fromJson(widget.su.toJson());
  late final _cap = TextEditingController(text: su.cap > 0 ? '${su.cap}' : '');
  late final _min = TextEditingController(text: su.min > 0 ? '${su.min}' : '');
  late final _price = TextEditingController(text: su.price > 0 ? (su.price / 100).toStringAsFixed(2) : '');
  late final _child = TextEditingController(text: su.childPrice >= 0 ? (su.childPrice / 100).toStringAsFixed(2) : '');
  bool _saved = false;

  void _read() {
    su.cap = int.tryParse(_cap.text.trim()) ?? 0;
    su.min = int.tryParse(_min.text.trim()) ?? 0;
    su.price = parseCents(_price.text) ?? 0;
    su.childPrice = _child.text.trim().isEmpty ? -1 : (parseCents(_child.text) ?? -1);
  }

  bool get _changed {
    _read();
    return !sameJson(_orig, su.toJson());
  }

  Future<void> _save() async {
    final s = App.read(context);
    _read();
    final id = Signup.idFor(su.planId);
    final latest = await s.repo.obj(id);
    // сохраняю только то, что изменил сам: правки другого гида или помощника (и «закрыта по сроку») не теряются
    final data = widget.isNew ? su.toJson() : merge3(_orig, su.toJson(), latest?.data);
    await s.repo.putObj(widget.b.trip.id, kSignup, id, data);
    _saved = true;
    if (widget.isNew) {
      final item = (await s.repo.plan(widget.b.trip.id)).where((i) => i.id == su.planId).firstOrNull;
      final staff = su.staffToo ? const <String>{} : await s.org.staffIds(widget.b.trip.id);
      final to = widget.b.members.where((m) => !m.isMe && !staff.contains(m.id)).map((m) => m.id);
      await s.repo.sendText(
        Message(
          id: newId(),
          tripId: widget.b.trip.id,
          authorId: widget.b.me?.id,
          kind: MsgKind.text,
          created: DateTime.now(),
          channel: 1,
          text: '✋ Запись на «${item?.title ?? ''}»${su.cap > 0 ? ': ${su.cap} мест' : ''}${su.due > 0 ? ', до ${fmtMs(su.due)}' : ''}. Записаться — вверху «Важного»: «Мне сделать»',
        ),
        at: s.org.devicesOf(widget.b, to),
      );
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final cur = {...currencies, widget.b.trip.currency, su.currency}.toList();
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (did, _) async {
        if (did) return;
        if (_saved || !_changed || await confirm(context, tr('Выйти без сохранения?'), ok: 'Выйти')) {
          _saved = true;
          if (context.mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(title: Text(tr('Запись')), actions: [
          PopupMenuButton<String>(
            onSelected: (v) async {
              final s = App.read(context);
              if (v == 'tpl') {
                final n = await askText(context, tr('Название шаблона'));
                if (n == null || n.isEmpty) return;
                _read();
                await s.org.saveTemplate(kSignup, n, {...su.toJson(), 'plan': ''});
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Сохранено в «Мои шаблоны»'))));
              } else if (v == 'load') {
                final mine = await s.org.templates(kSignup);
                if (!context.mounted) return;
                final t = await pickTemplate(context, mine, const [], onDelete: (n) => s.org.deleteTemplate(kSignup, n));
                if (t == null || t.isEmpty) return;
                final x = Signup.fromJson({...t, 'plan': su.planId});
                setState(() {
                  su
                    ..cap = x.cap
                    ..min = x.min
                    ..price = x.price
                    ..childPrice = x.childPrice
                    ..perPerson = x.perPerson
                    ..guidePays = x.guidePays
                    ..currency = x.currency
                    ..opts = x.opts
                    ..fields = x.fields;
                  _cap.text = su.cap > 0 ? '${su.cap}' : '';
                  _min.text = su.min > 0 ? '${su.min}' : '';
                  _price.text = su.price > 0 ? (su.price / 100).toStringAsFixed(2) : '';
                  _child.text = su.childPrice >= 0 ? (su.childPrice / 100).toStringAsFixed(2) : '';
                });
              } else if (v == 'off') {
                if (!await confirm(context, tr('Убрать запись?'), text: tr('Списки записавшихся пропадут. Трата на записанных, если была, удалится.'), ok: 'Убрать')) return;
                if (su.expenseId.isNotEmpty) await s.repo.deleteExpense(su.expenseId);
                await s.repo.delObj(widget.b.trip.id, kSignup, Signup.idFor(su.planId));
                _saved = true;
                if (context.mounted) Navigator.pop(context);
              }
            },
            itemBuilder: (_) => [
              PopupMenuItem(value: 'load', child: Text(tr('Из моих шаблонов'))),
              PopupMenuItem(value: 'tpl', child: Text(tr('Сохранить как шаблон'))),
              if (!widget.isNew) PopupMenuItem(value: 'off', child: Text(tr('Убрать запись'))),
            ],
          ),
          TextButton(onPressed: _save, child: Text(tr('Сохранить'))),
        ]),
        body: ListView(padding: const EdgeInsets.fromLTRB(16, 8, 16, 80), children: [
          Row(children: [
            Expanded(child: TextField(controller: _cap, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('Мест'), hintText: tr('без ограничения')))),
            const SizedBox(width: 12),
            Expanded(child: TextField(controller: _min, keyboardType: TextInputType.number, decoration: InputDecoration(labelText: tr('Минимум, чтобы состоялось')))),
          ]),
          Row(children: [
            Expanded(child: TextField(controller: _price, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: InputDecoration(labelText: tr('Цена')))),
            const SizedBox(width: 8),
            DropdownButton<String>(
              value: su.currency,
              items: [for (final c in cur) DropdownMenuItem(value: c, child: Text(c))],
              onChanged: (v) => setState(() => su.currency = v ?? su.currency),
            ),
          ]),
          SegmentedButton<bool>(
            segments: [ButtonSegment(value: true, label: Text(tr('с человека'))), ButtonSegment(value: false, label: Text(tr('всего')))],
            selected: {su.perPerson},
            onSelectionChanged: (v) => setState(() => su.perPerson = v.first),
          ),
          TextField(controller: _child, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: InputDecoration(labelText: tr('Цена для детей (не обязательно)'))),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: su.guidePays,
            onChanged: (v) => setState(() => su.guidePays = v),
            title: Text(su.guidePays ? tr('Платит гид за всех') : tr('Каждый платит сам')),
            subtitle: Text(su.guidePays ? tr('Одной кнопкой — трата на записанных, каждый должен гиду') : tr('Участник отмечает «Я оплатил», гид подтверждает')),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: su.staffToo,
            onChanged: (v) => setState(() => su.staffToo = v),
            title: Text(tr('И мне тоже')),
            subtitle: Text(tr('Гид и помощники тоже получат напоминание и «Мне сделать»')),
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event),
            title: Text(su.due > 0 ? trf('Записаться до {0}', [fmtMs(su.due)]) : tr('Срок записи — нет')),
            trailing: su.due > 0 ? IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => su.due = 0)) : null,
            onTap: () async {
              final v = await pickDateTime(context, initial: su.due);
              if (v != null) setState(() => su.due = v);
            },
          ),
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.payments_outlined),
            title: Text(su.payDue > 0 ? trf('Оплатить до {0}', [fmtMs(su.payDue)]) : tr('Срок оплаты — нет')),
            trailing: su.payDue > 0 ? IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => su.payDue = 0)) : null,
            onTap: () async {
              final v = await pickDateTime(context, initial: su.payDue);
              if (v != null) setState(() => su.payDue = v);
            },
          ),
          const Divider(),
          Text(tr('Варианты (не обязательно)'), style: const TextStyle(fontWeight: FontWeight.w600)),
          for (final o in List.of(su.opts))
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(o.name),
              subtitle: Text(o.cap > 0 ? trf('мест {0}', [o.cap]) : tr('без ограничения')),
              trailing: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => su.opts.remove(o))),
            ),
          OutlinedButton.icon(
            icon: const Icon(Icons.add),
            label: Text(tr('Вариант')),
            onPressed: () async {
              final n = await askText(context, tr('Вариант'), hint: tr('Двухместный каяк / утро / рыба'));
              if (n == null || n.isEmpty || !context.mounted) return;
              final c = await askText(context, tr('Мест у варианта (пусто — без ограничения)'), keyboard: TextInputType.number);
              setState(() => su.opts.add(SignOpt(name: n, cap: int.tryParse(c ?? '') ?? 0)));
            },
          ),
          const Divider(),
          Text(tr('Вопросы при записи (не обязательно)'), style: const TextStyle(fontWeight: FontWeight.w600)),
          for (final f in List.of(su.fields))
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text('${f.label}${f.required ? ' *' : ''}'),
              subtitle: Text(f.isPublic ? tr('видят все') : tr('только гиду')),
              onTap: () => setState(() => f.public = !f.public),
              trailing: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => su.fields.remove(f))),
            ),
          OutlinedButton.icon(
            icon: const Icon(Icons.add),
            label: Text(tr('Вопрос')),
            onPressed: () async {
              final n = await askText(context, tr('Вопрос'), hints: [tr('Размер гидрокостюма'), tr('Вес, кг'), tr('Умею плавать')]);
              if (n != null && n.isNotEmpty) setState(() => su.fields.add(QField(label: n, required: true)));
            },
          ),
          if (su.fields.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(tr('Нажмите на вопрос, чтобы переключить: «видят все» или «только гиду» (зашифровано).'),
                  style: TextStyle(fontSize: 12, color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ),
        ]),
      ),
    );
  }
}

class SignupManageScreen extends StatefulWidget {
  const SignupManageScreen({super.key, required this.b, required this.item});
  final TripBundle b;
  final PlanItem item;
  @override
  State<SignupManageScreen> createState() => _SignupManageScreenState();
}

class _SignupManageScreenState extends State<SignupManageScreen> with RepoListener<SignupManageScreen> {
  Signup? _su;
  List<Sign> _signs = [];
  Map<String, SignPay> _pays = {};
  Map<String, Map<String, dynamic>> _priv = {};
  Set<String> _staff = {};
  Map<String, int> _gone = {};

  @override
  Future<void> reload() async {
    final org = App.read(context).org;
    final b = widget.b;
    final o = await repo.obj(Signup.idFor(widget.item.id));
    final (signs, pays) = await org.signsOf(b.trip.id, widget.item.id);
    final priv = <String, Map<String, dynamic>>{};
    for (final s in signs) {
      final x = await org.openForMe(b, s.sealed);
      if (x != null) priv[s.memberId] = x;
    }
    final staff = await org.staffIds(b.trip.id);
    final gone = await org.leavers(b.trip.id);
    if (mounted) {
      setState(() {
        _su = o == null ? null : Signup.fromJson(o.data);
        _signs = signs;
        _pays = pays;
        _priv = priv;
        _staff = staff;
        _gone = gone;
      });
    }
  }

  /// Записать только изменившиеся настройки (закрыть, открыть, отменить, трата) — поверх последней версии.
  Future<void> _patch(Map<String, dynamic> change) async {
    final id = Signup.idFor(widget.item.id);
    final latest = await repo.obj(id);
    if (latest == null) return;
    final data = {...latest.data, ...change}..removeWhere((k, v) => v == null);
    await repo.putObj(widget.b.trip.id, kSignup, id, data);
  }

  Future<void> _pay(String memberId, SignPay Function(SignPay) f) async {
    final cur = _pays[memberId] ?? SignPay(planId: widget.item.id, memberId: memberId);
    await repo.putObj(widget.b.trip.id, kSignPay, SignPay.idFor(widget.item.id, memberId), f(cur).toJson());
  }

  int _priceFor(Signup su, String memberId) {
    final m = widget.b.member(memberId);
    return m != null && m.isChild && su.childPrice >= 0 ? su.childPrice : su.price;
  }

  /// Платит гид: трата на записанных (доля каждого — по цене), каждый должен гиду.
  Future<void> _expense(Signup su, List<Sign> ins) async {
    final s = App.read(context);
    final b = widget.b;
    final cur = b.trip.currency;
    final rate = su.currency == cur ? 1.0 : (s.rates.rate(su.currency, cur) ?? 0);
    if (rate == 0) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Нет курса {0} → {1} — нужен интернет', [su.currency, cur]))));
      return;
    }
    final parts = <String, int>{};
    var total = 0;
    if (su.perPerson) {
      for (final x in ins) {
        final w = b.member(x.memberId)?.walletId;
        if (w == null) continue;
        final c = _priceFor(su, x.memberId);
        total += c;
        parts[w] = (parts[w] ?? 0) + (c * rate).round();
      }
    } else {
      total = su.price;
      final weights = <String, double>{};
      for (final x in ins) {
        final w = b.member(x.memberId)?.walletId;
        if (w != null) weights[w] = (weights[w] ?? 0) + 1;
      }
      parts.addAll(splitByWeights((total * rate).round(), weights));
    }
    if (parts.isEmpty || b.me == null) return;
    final id = su.expenseId.isNotEmpty ? su.expenseId : newId();
    final exists = su.expenseId.isNotEmpty && await s.repo.expense(id) != null;
    final e = Expense(
      id: id,
      tripId: b.trip.id,
      title: widget.item.title,
      category: 'Развлечения',
      amountCents: total,
      currency: su.currency,
      rate: rate,
      tripCents: parts.values.fold(0, (a, v) => a + v),
      payerId: b.me!.id,
      mode: SplitMode.manual,
      created: DateTime.now(),
      parts: parts,
    );
    if (exists) {
      await s.repo.editExpense(e);
    } else {
      await s.repo.addExpense(e, b.me?.id);
    }
    await _patch({'exp': id});
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Трата добавлена: каждый записанный должен вам свою долю'))));
  }

  Future<void> _personMenu(Signup su, Sign s, bool waiting) async {
    final b = widget.b;
    final name = b.member(s.memberId)?.name ?? '—';
    final v = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(name, style: const TextStyle(fontWeight: FontWeight.w600))),
          if (waiting) ListTile(leading: const Icon(Icons.upgrade), title: Text(tr('Взять в список вне очереди')), onTap: () => Navigator.pop(ctx, 'boost')),
          ListTile(leading: const Icon(Icons.person_remove_outlined), title: Text(tr('Убрать из записи')), onTap: () => Navigator.pop(ctx, 'rm')),
        ]),
      ),
    );
    if (v == 'boost') await _pay(s.memberId, (p) => p..boost = DateTime.now().millisecondsSinceEpoch);
    if (v == 'rm') {
      if (!mounted || !await confirm(context, trf('Убрать {0} из записи?', [name]))) return;
      await _pay(s.memberId, (p) => p
        ..removed = DateTime.now().millisecondsSinceEpoch
        ..boost = 0);
    }
  }

  @override
  Widget build(BuildContext context) {
    final su = _su;
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    if (su == null) return Scaffold(appBar: AppBar(), body: const SizedBox.shrink());
    final (ins, wait) = splitSigns(su, _signs, pays: _pays);
    final answered = {for (final s in _signs) if (!(_pays[s.memberId]?.removes(s) ?? false)) s.memberId};
    final silent = b.members.where((m) => !answered.contains(m.id) && !m.isChild && !_gone.containsKey(m.id) && (su.staffToo || !_staff.contains(m.id))).toList();
    final outs = _signs.where((s) => s.status == 'out').toList();
    String line(Sign s) => [
          if (su.opts.isNotEmpty) su.opts.where((o) => o.id == s.opt).firstOrNull?.name ?? '',
          for (final f in su.fields)
            if ((s.answers[f.id] ?? _priv[s.memberId]?[f.id]) != null) '${f.label}: ${s.answers[f.id] ?? _priv[s.memberId]?[f.id]}',
        ].where((t) => t.isNotEmpty).join(' · ');
    bool ok(Sign s) => s.ok || (_pays[s.memberId]?.ok ?? false);
    return Scaffold(
      appBar: AppBar(title: Text(widget.item.title), actions: [
        IconButton(
          icon: const Icon(Icons.ios_share),
          tooltip: tr('Выгрузить список'),
          onPressed: () => SharePlus.instance.share(ShareParams(text: [
            '${widget.item.title} — ${ins.length} ${tr('чел.')}',
            if (su.opts.isNotEmpty) for (final o in su.opts) '${o.name}: ${ins.where((s) => s.opt == o.id).length}',
            '',
            for (final (i, s) in ins.indexed) '${i + 1}. ${b.member(s.memberId)?.name ?? ''}${line(s).isEmpty ? '' : ' — ${line(s)}'}',
          ].join('\n'))),
        ),
        IconButton(icon: const Icon(Icons.edit_outlined), tooltip: tr('Настройки записи'), onPressed: () => openSignupEditor(context, b, widget.item)),
      ]),
      body: ListView(padding: const EdgeInsets.only(bottom: 40), children: [
        ListTile(
          title: Text(trf('Записаны: {0}{1}', [ins.length, su.cap > 0 ? ' / ${su.cap}' : ''])),
          subtitle: Text([
            if (wait.isNotEmpty) trf('в листе ожидания {0}', [wait.length]),
            if (su.min > 0 && ins.length < su.min) trf('до минимума не хватает {0}', [su.min - ins.length]),
            if (su.cancelled) tr('отменено'),
          ].join(' · ')),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(spacing: 8, runSpacing: 4, children: [
            if (silent.isNotEmpty && !su.cancelled)
              FilledButton.tonal(
                onPressed: () async {
                  final s = App.read(context);
                  await s.repo.sendText(
                    Message(
                        id: newId(),
                        tripId: b.trip.id,
                        authorId: b.me?.id,
                        kind: MsgKind.text,
                        created: DateTime.now(),
                        channel: 1,
                        text: '✋ Запишитесь или откажитесь: «${widget.item.title}» — ${silent.map((m) => '@${m.name}').join(' ')}. Вверху «Важного» → «Мне сделать»'),
                    at: s.org.devicesOf(b, silent.map((m) => m.id)),
                  );
                  if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Напомнили'))));
                },
                child: Text(trf('Напомнить ({0})', [silent.length])),
              ),
            if (su.price > 0 && su.guidePays && ins.isNotEmpty && !su.cancelled)
              FilledButton.tonal(onPressed: () => _expense(su, ins), child: Text(su.expenseId.isEmpty ? tr('Создать трату на записанных') : tr('Обновить трату'))),
            if (!su.closed && !su.cancelled) OutlinedButton(onPressed: () => _patch({'closed': true}), child: Text(tr('Закрыть запись'))),
            if (su.closed && !su.cancelled)
              OutlinedButton(
                onPressed: () => _patch({'closed': null, if (su.due > 0 && su.due < DateTime.now().millisecondsSinceEpoch) 'due': null}),
                child: Text(tr('Открыть снова')),
              ),
            if (!su.cancelled)
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: cs.error),
                onPressed: () async {
                  final hasExp = su.expenseId.isNotEmpty;
                  if (!await confirm(context, tr('Отменить активность?'),
                      text: hasExp ? tr('Все увидят, что она не состоится. Трата на записанных удалится — никто никому не должен.') : tr('Все увидят, что она не состоится.'),
                      ok: 'Отменить')) {
                    return;
                  }
                  if (hasExp) await repo.deleteExpense(su.expenseId);
                  await _patch({'cancelled': true, 'exp': null});
                  final paid = [for (final s in ins) if (s.paid || ok(s)) b.member(s.memberId)?.name ?? ''];
                  if (!context.mounted) return;
                  await App.read(context).repo.sendText(
                      Message(
                          id: newId(),
                          tripId: b.trip.id,
                          authorId: b.me?.id,
                          kind: MsgKind.text,
                          created: DateTime.now(),
                          channel: 1,
                          text: '❌ «${widget.item.title}» отменено${paid.isEmpty ? '' : '. Оплатившим вернём деньги: ${paid.join(', ')}'}'),
                      at: App.read(context).org.devicesOf(b, ins.map((s) => s.memberId)));
                },
                child: Text(tr('Отменить')),
              ),
          ]),
        ),
        sectionTitle(context, trf('Записаны · {0}', [ins.length])),
        for (final s in ins)
          ListTile(
            leading: Avatar(b.member(s.memberId)?.name ?? '?', size: 32, device: b.member(s.memberId)?.device),
            title: Text(b.member(s.memberId)?.name ?? '—'),
            subtitle: line(s).isEmpty ? null : Text(line(s)),
            onLongPress: () => _personMenu(su, s, false),
            trailing: su.price > 0
                ? FilterChip(
                    label: Text(ok(s) ? tr('оплачено') : (s.paid ? tr('подтвердить') : tr('не оплачено'))),
                    selected: ok(s),
                    onSelected: (v) => _pay(s.memberId, (p) => p..ok = v),
                  )
                : IconButton(icon: const Icon(Icons.more_vert), onPressed: () => _personMenu(su, s, false)),
          ),
        if (wait.isNotEmpty) sectionTitle(context, trf('Лист ожидания · {0}', [wait.length])),
        for (final (i, s) in wait.indexed)
          ListTile(
            leading: CircleAvatar(radius: 16, child: Text('${i + 1}')),
            title: Text(b.member(s.memberId)?.name ?? '—'),
            subtitle: line(s).isEmpty ? null : Text(line(s)),
            trailing: IconButton(icon: const Icon(Icons.more_vert), onPressed: () => _personMenu(su, s, true)),
          ),
        if (outs.isNotEmpty) sectionTitle(context, trf('Не пойдут · {0}', [outs.length])),
        for (final s in outs) ListTile(dense: true, title: Text(b.member(s.memberId)?.name ?? '—')),
        if (silent.isNotEmpty) sectionTitle(context, trf('Не ответили · {0}', [silent.length])),
        for (final m in silent)
          ListTile(
            dense: true,
            title: Text(m.name),
            trailing: su.cancelled ? null : TextButton(onPressed: () => setSign(context, b, su, m, 'in', byGuide: true), child: Text(tr('Записать'))),
          ),
        if (ins.isNotEmpty || wait.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr('Долгое нажатие или ⋮ у человека — убрать из записи или взять из листа ожидания.'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
      ]),
    );
  }
}

