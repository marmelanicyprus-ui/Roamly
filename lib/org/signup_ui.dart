// Запись на активность (п. 8): каяки, экскурсия, ужин, трансфер — вид пункта плана.
// Места, минимум, цена, сроки записи и оплаты, варианты, вопросы; лист ожидания — по порядку записи.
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

/// Блок «Запись» в пункте плана.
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
  bool _staff = false;

  @override
  Future<void> reload() async {
    final b = widget.b;
    final o = await repo.obj(Signup.idFor(widget.item.id));
    final signs = [for (final s in await repo.objs(b.trip.id, kSign)) if (s.data['plan'] == widget.item.id) Sign.fromJson(s.data)];
    if (!mounted) return;
    final r = await App.read(context).org.roles(b.trip.id);
    if (mounted) {
      setState(() {
        _su = o == null ? null : Signup.fromJson(o.data);
        _signs = signs;
        _staff = r.privileged(b.me?.id);
      });
    }
  }

  List<Member> get _mine {
    final me = widget.b.me;
    if (me == null) return [];
    return [me, ...widget.b.members.where((m) => m.isChild && m.walletId == me.walletId)];
  }

  Future<void> _set(Member m, String status, {String? opt}) async {
    final su = _su!;
    final old = _signs.where((s) => s.memberId == m.id).firstOrNull;
    Map<String, dynamic> answers = old?.answers ?? {};
    if (status == 'in' && su.fields.isNotEmpty) {
      final a = await _ask(su, answers);
      if (a == null) return;
      answers = a;
    }
    String o = opt ?? old?.opt ?? '';
    if (status == 'in' && su.opts.isNotEmpty && opt == null) {
      if (!mounted) return;
      final pick = await showModalBottomSheet<String>(
        context: context,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final x in su.opts) ListTile(title: Text(x.name), subtitle: x.cap > 0 ? Text(trf('мест {0}', [x.cap])) : null, onTap: () => Navigator.pop(ctx, x.id)),
          ]),
        ),
      );
      if (pick == null) return;
      o = pick;
    }
    final s = Sign(
      planId: su.planId,
      memberId: m.id,
      status: status,
      opt: o,
      joined: status == 'in' && (old == null || old.status != 'in') ? DateTime.now().millisecondsSinceEpoch : (old?.joined ?? DateTime.now().millisecondsSinceEpoch),
      paid: old?.paid ?? false,
      ok: old?.ok ?? false,
      answers: answers,
      by: widget.b.me?.id ?? '',
    );
    await repo.putObj(widget.b.trip.id, kSign, Sign.idFor(su.planId, m.id), s.toJson());
  }

  Future<Map<String, dynamic>?> _ask(Signup su, Map<String, dynamic> prev) async {
    final c = {for (final f in su.fields) f.id: TextEditingController(text: '${prev[f.id] ?? ''}')};
    return showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Вопросы при записи')),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            for (final f in su.fields) TextField(controller: c[f.id], decoration: InputDecoration(labelText: '${f.label}${f.required ? ' *' : ''}', helperText: f.hint.isEmpty ? null : f.hint)),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(
            onPressed: () {
              if (su.fields.any((f) => f.required && c[f.id]!.text.trim().isEmpty)) return;
              Navigator.pop(ctx, {for (final e in c.entries) if (e.value.text.trim().isNotEmpty) e.key: e.value.text.trim()});
            },
            child: Text(tr('Записаться')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final su = _su;
    final cs = Theme.of(context).colorScheme;
    final b = widget.b;
    if (su == null) {
      if (!_staff || widget.readOnly) return const SizedBox.shrink();
      return ListTile(
        leading: const Icon(Icons.how_to_reg_outlined),
        title: Text(tr('Включить запись')),
        subtitle: Text(tr('Места, цена, срок записи и оплаты — для каяков, экскурсий, ужина')),
        onTap: () {
          if (!App.read(context).features.check(context, 'org.signup')) return;
          Navigator.push(context, MaterialPageRoute(builder: (_) => SignupEditScreen(b: b, su: Signup(planId: widget.item.id, currency: b.trip.currency), isNew: true)));
        },
      );
    }
    final (ins, wait) = splitSigns(su, _signs);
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
            if (_staff && !widget.readOnly)
              TextButton(onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SignupManageScreen(b: b, item: widget.item))), child: Text(tr('Управлять'))),
          ]),
          Text([
            if (su.price > 0) trf('{0} {1}', [money(su.price, su.currency), su.perPerson ? tr('с человека') : tr('всего')]),
            if (su.childPrice >= 0) trf('детям {0}', [money(su.childPrice, su.currency)]),
            if (su.min > 0) trf('состоится от {0} чел.', [su.min]),
            if (su.due > 0) trf('записаться до {0}', [fmtMs(su.due)]),
            if (su.payDue > 0) trf('оплатить до {0}', [fmtMs(su.payDue)]),
          ].join(' · '), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
          if (su.opts.isNotEmpty)
            Text(su.opts.map((o) => '${o.name}: ${ins.where((s) => s.opt == o.id).length}${o.cap > 0 ? '/${o.cap}' : ''}').join(' · '), style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          for (final m in _mine) _myRow(m, su, ins, wait),
        ]),
      ),
    );
  }

  Widget _myRow(Member m, Signup su, List<Sign> ins, List<Sign> wait) {
    final cs = Theme.of(context).colorScheme;
    final s = _signs.where((x) => x.memberId == m.id).firstOrNull;
    final inPlace = ins.any((x) => x.memberId == m.id);
    final waitPos = wait.indexWhere((x) => x.memberId == m.id);
    final status = s == null
        ? tr('не ответил(а)')
        : s.status == 'out'
            ? tr('не пойдёт')
            : inPlace
                ? [
                    tr('записан(а)'),
                    if (su.opts.isNotEmpty) su.opts.where((o) => o.id == s.opt).firstOrNull?.name ?? '',
                    if (su.price > 0) s.ok ? tr('оплата подтверждена') : (s.paid ? tr('оплатил(а), ждёт подтверждения') : (su.guidePays ? '' : tr('не оплачено'))),
                  ].where((t) => t.isNotEmpty).join(' · ')
                : trf('в листе ожидания, {0}-й', [waitPos + 1]);
    final canChange = !widget.readOnly && su.open;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: Avatar(m.name, size: 30, device: m.device),
      title: Text(m.isMe ? tr('Я') : m.name),
      subtitle: Text(status, style: TextStyle(color: inPlace ? cs.primary : null)),
      trailing: Wrap(spacing: 4, children: [
        if (canChange && (s == null || s.status == 'out')) FilledButton.tonal(onPressed: () => _set(m, 'in'), child: Text(su.cap > 0 && ins.length >= su.cap ? tr('В лист ожидания') : tr('Записаться'))),
        if (canChange && s != null && s.status == 'in') TextButton(onPressed: () => _set(m, 'out'), child: Text(tr('Не пойду'))),
        if (canChange && s == null) TextButton(onPressed: () => _set(m, 'out'), child: Text(tr('Не пойду'))),
        if (inPlace && su.price > 0 && !su.guidePays && !s!.paid && !widget.readOnly)
          TextButton(
            onPressed: () async {
              s.paid = true;
              await repo.putObj(widget.b.trip.id, kSign, Sign.idFor(su.planId, m.id), s.toJson());
            },
            child: Text(tr('Я оплатил')),
          ),
      ]),
    );
  }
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
  late final Signup su = Signup.fromJson(widget.su.toJson());
  late final _cap = TextEditingController(text: su.cap > 0 ? '${su.cap}' : '');
  late final _min = TextEditingController(text: su.min > 0 ? '${su.min}' : '');
  late final _price = TextEditingController(text: su.price > 0 ? (su.price / 100).toStringAsFixed(2) : '');
  late final _child = TextEditingController(text: su.childPrice >= 0 ? (su.childPrice / 100).toStringAsFixed(2) : '');

  Future<void> _save() async {
    final s = App.read(context);
    su.cap = int.tryParse(_cap.text.trim()) ?? 0;
    su.min = int.tryParse(_min.text.trim()) ?? 0;
    su.price = parseCents(_price.text) ?? 0;
    su.childPrice = _child.text.trim().isEmpty ? -1 : (parseCents(_child.text) ?? -1);
    await s.repo.putObj(widget.b.trip.id, kSignup, Signup.idFor(su.planId), su.toJson());
    if (widget.isNew) {
      final item = (await s.repo.plan(widget.b.trip.id)).where((i) => i.id == su.planId).firstOrNull;
      await s.repo.sendText(
        Message(
          id: newId(),
          tripId: widget.b.trip.id,
          authorId: widget.b.me?.id,
          kind: MsgKind.text,
          created: DateTime.now(),
          channel: 1,
          text: '✋ Запись на «${item?.title ?? ''}»${su.cap > 0 ? ': ${su.cap} мест' : ''}${su.due > 0 ? ', до ${fmtMs(su.due)}' : ''}. План → пункт → «Записаться»',
        ),
        at: s.org.devicesOf(widget.b, widget.b.members.where((m) => !m.isMe).map((m) => m.id)),
      );
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr('Запись')), actions: [
        PopupMenuButton<String>(
          onSelected: (v) async {
            final s = App.read(context);
            if (v == 'tpl') {
              final n = await askText(context, tr('Название шаблона'));
              if (n == null || n.isEmpty) return;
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
              if (!await confirm(context, tr('Убрать запись?'), text: tr('Списки записавшихся пропадут.'), ok: 'Убрать')) return;
              await s.repo.delObj(widget.b.trip.id, kSignup, Signup.idFor(su.planId));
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
            value: currencies.contains(su.currency) ? su.currency : currencies.first,
            items: [for (final c in currencies) DropdownMenuItem(value: c, child: Text(c))],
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
            trailing: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => su.fields.remove(f))),
          ),
        OutlinedButton.icon(
          icon: const Icon(Icons.add),
          label: Text(tr('Вопрос')),
          onPressed: () async {
            final n = await askText(context, tr('Вопрос'), hints: [tr('Размер гидрокостюма'), tr('Вес, кг'), tr('Умею плавать')]);
            if (n != null && n.isNotEmpty) setState(() => su.fields.add(QField(label: n, required: true, public: true)));
          },
        ),
      ]),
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

  @override
  Future<void> reload() async {
    final o = await repo.obj(Signup.idFor(widget.item.id));
    final signs = [for (final s in await repo.objs(widget.b.trip.id, kSign)) if (s.data['plan'] == widget.item.id) Sign.fromJson(s.data)];
    if (mounted) {
      setState(() {
        _su = o == null ? null : Signup.fromJson(o.data);
        _signs = signs;
      });
    }
  }

  Future<void> _put(Signup su) => repo.putObj(widget.b.trip.id, kSignup, Signup.idFor(su.planId), su.toJson());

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
    if (parts.isEmpty) return;
    final id = su.expenseId.isNotEmpty ? su.expenseId : newId();
    final exists = su.expenseId.isNotEmpty && await s.repo.expense(id) != null;
    await (exists ? (Expense e, String? _) => s.repo.editExpense(e) : s.repo.addExpense)(
      Expense(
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
      ),
      b.me?.id,
    );
    su.expenseId = id;
    await _put(su);
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Трата добавлена: каждый записанный должен вам свою долю'))));
  }

  @override
  Widget build(BuildContext context) {
    final su = _su;
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    if (su == null) return Scaffold(appBar: AppBar(), body: const SizedBox.shrink());
    final (ins, wait) = splitSigns(su, _signs);
    final answered = {for (final s in _signs) s.memberId};
    final silent = b.members.where((m) => !answered.contains(m.id) && !m.isChild).toList();
    final outs = _signs.where((s) => s.status == 'out').toList();
    String line(Sign s) => [
          if (su.opts.isNotEmpty) su.opts.where((o) => o.id == s.opt).firstOrNull?.name ?? '',
          for (final f in su.fields)
            if (s.answers[f.id] != null) '${f.label}: ${s.answers[f.id]}',
        ].where((t) => t.isNotEmpty).join(' · ');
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
        IconButton(icon: const Icon(Icons.edit_outlined), onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => SignupEditScreen(b: b, su: su)))),
      ]),
      body: ListView(padding: const EdgeInsets.only(bottom: 40), children: [
        ListTile(
          title: Text(trf('Записаны: {0}{1}', [ins.length, su.cap > 0 ? ' / ${su.cap}' : ''])),
          subtitle: Text([
            if (wait.isNotEmpty) trf('в листе ожидания {0}', [wait.length]),
            if (su.min > 0 && ins.length < su.min) trf('до минимума не хватает {0}', [su.min - ins.length]),
          ].join(' · ')),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(spacing: 8, runSpacing: 4, children: [
            if (silent.isNotEmpty)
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
                        text: '✋ Запишитесь или откажитесь: «${widget.item.title}» — ${silent.map((m) => '@${m.name}').join(' ')}'),
                    at: s.org.devicesOf(b, silent.map((m) => m.id)),
                  );
                },
                child: Text(trf('Напомнить ({0})', [silent.length])),
              ),
            if (su.price > 0 && su.guidePays && ins.isNotEmpty)
              FilledButton.tonal(onPressed: () => _expense(su, ins), child: Text(su.expenseId.isEmpty ? tr('Создать трату на записанных') : tr('Обновить трату'))),
            if (!su.closed && !su.cancelled)
              OutlinedButton(
                onPressed: () async {
                  su.closed = true;
                  await _put(su);
                },
                child: Text(tr('Закрыть запись')),
              ),
            if (su.closed && !su.cancelled)
              OutlinedButton(
                onPressed: () async {
                  su.closed = false;
                  if (su.due > 0 && su.due < DateTime.now().millisecondsSinceEpoch) su.due = 0;
                  await _put(su);
                },
                child: Text(tr('Открыть снова')),
              ),
            if (!su.cancelled)
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: cs.error),
                onPressed: () async {
                  if (!await confirm(context, tr('Отменить активность?'), text: tr('Все увидят, что она не состоится.'), ok: 'Отменить')) return;
                  su.cancelled = true;
                  await _put(su);
                  await repo.addMessage(Message(
                      id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1, text: '❌ «${widget.item.title}» отменено'));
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
            trailing: su.price > 0
                ? FilterChip(
                    label: Text(s.ok ? tr('оплачено') : (s.paid ? tr('подтвердить') : tr('не оплачено'))),
                    selected: s.ok,
                    onSelected: (v) async {
                      s.ok = v;
                      if (v) s.paid = true;
                      await repo.putObj(b.trip.id, kSign, Sign.idFor(su.planId, s.memberId), s.toJson());
                    },
                  )
                : null,
          ),
        if (wait.isNotEmpty) sectionTitle(context, trf('Лист ожидания · {0}', [wait.length])),
        for (final (i, s) in wait.indexed)
          ListTile(leading: CircleAvatar(radius: 16, child: Text('${i + 1}')), title: Text(b.member(s.memberId)?.name ?? '—'), subtitle: line(s).isEmpty ? null : Text(line(s))),
        if (outs.isNotEmpty) sectionTitle(context, trf('Не пойдут · {0}', [outs.length])),
        for (final s in outs) ListTile(dense: true, title: Text(b.member(s.memberId)?.name ?? '—')),
        if (silent.isNotEmpty) sectionTitle(context, trf('Не ответили · {0}', [silent.length])),
        for (final m in silent)
          ListTile(
            dense: true,
            title: Text(m.name),
            trailing: TextButton(
              onPressed: () async {
                await repo.putObj(b.trip.id, kSign, Sign.idFor(su.planId, m.id),
                    Sign(planId: su.planId, memberId: m.id, joined: DateTime.now().millisecondsSinceEpoch, by: b.me?.id ?? '').toJson());
              },
              child: Text(tr('Записать')),
            ),
          ),
      ]),
    );
  }
}
