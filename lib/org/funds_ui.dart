// Сборы денег, авансы и возвраты, выбывание (п. 14).
// Подтверждённая сдача денег — обычный перевод в журнале, поэтому аванс сам засчитывается в балансах.
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';
import '../money.dart';
import '../screens/trip.dart' show RepoListener;
import 'common_ui.dart';
import 'org.dart';

class FundsScreen extends StatefulWidget {
  const FundsScreen({super.key, required this.b});
  final TripBundle b;
  @override
  State<FundsScreen> createState() => _FundsScreenState();
}

class _FundsScreenState extends State<FundsScreen> with RepoListener<FundsScreen> {
  List<Fund> _funds = [];
  Map<String, FundPay> _pays = {};
  Map<String, int> _leave = {};
  bool _staff = false;

  @override
  Future<void> reload() async {
    final t = widget.b.trip.id;
    final funds = [for (final o in await repo.objs(t, kFund)) Fund.fromObj(o)];
    final pays = {for (final o in await repo.objs(t, kFpay)) o.id: FundPay.fromJson(o.data)};
    final leave = {for (final o in await repo.objs(t, kLeave)) '${o.data['member']}': (o.data['from'] as num).toInt()};
    if (!mounted) return;
    final r = await App.read(context).org.roles(t);
    if (mounted) {
      setState(() {
        _funds = funds;
        _pays = pays;
        _leave = leave;
        _staff = r.privileged(widget.b.me?.id);
      });
    }
  }

  List<Member> _payers(Fund f) => widget.b.members.where((m) => m.id != f.to && (!m.isChild || (f.perPerson && f.child > 0))).toList();

  Future<void> _new() async {
    final s = App.read(context);
    if (!s.features.check(context, 'org.funds')) return;
    final b = widget.b;
    final title = TextEditingController(), amount = TextEditingController(), child = TextEditingController();
    var per = true, cur = b.trip.currency, due = 0;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
          child: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                HintField(controller: title, label: tr('За что'), hints: [tr('Аванс за машину'), tr('Отель'), tr('Паром'), tr('Общая касса')]),
                Row(children: [
                  Expanded(child: TextField(controller: amount, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: InputDecoration(labelText: tr('Сумма')))),
                  const SizedBox(width: 8),
                  DropdownButton<String>(
                    value: cur,
                    items: [for (final c in {...currencies, b.trip.currency}) DropdownMenuItem(value: c, child: Text(c))],
                    onChanged: (v) => setS(() => cur = v ?? cur),
                  ),
                ]),
                SegmentedButton<bool>(
                  segments: [ButtonSegment(value: true, label: Text(tr('с человека'))), ButtonSegment(value: false, label: Text(tr('всего, поровну')))],
                  selected: {per},
                  onSelectionChanged: (v) => setS(() => per = v.first),
                ),
                if (per) TextField(controller: child, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: InputDecoration(labelText: tr('С детей (пусто — не сдают)'))),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.event),
                  title: Text(due > 0 ? trf('Сдать до {0}', [fmtMs(due, time: false)]) : tr('Срок — не указан')),
                  onTap: () async {
                    final v = await pickDateTime(ctx, initial: due, time: false);
                    if (v != null) setS(() => due = v);
                  },
                ),
                Align(alignment: Alignment.centerRight, child: FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Объявить сбор')))),
              ]),
            ),
          ),
        ),
      ),
    );
    if (ok != true) return;
    final cents = parseCents(amount.text) ?? 0;
    if (cents <= 0 || b.me == null) return;
    final f = Fund(
      title: title.text.trim().isEmpty ? tr('Сбор') : title.text.trim(),
      currency: cur,
      to: b.me!.id,
      cents: cents,
      child: child.text.trim().isEmpty ? -1 : (parseCents(child.text) ?? -1),
      due: due,
      perPerson: per,
    );
    await s.repo.putObj(b.trip.id, kFund, f.id, f.toJson());
    final payers = _payers(f);
    await s.repo.sendText(
      Message(
        id: newId(),
        tripId: b.trip.id,
        authorId: b.me?.id,
        kind: MsgKind.text,
        created: DateTime.now(),
        channel: 1,
        text: '💶 Сбор «${f.title}»: ${per ? '${money(cents, cur)} с человека' : '${money(cents, cur)} на всех (${money(f.dueFor(b.me!, payers.length), cur)} с каждого)'}'
            '${due > 0 ? ', до ${fmtMs(due, time: false)}' : ''}. Сдать: ${b.me!.name}. Меню поездки ⋮ → «Деньги: сборы»',
      ),
      at: s.org.devicesOf(b, payers.map((m) => m.id)),
    );
  }

  /// Подтвердить сдачу: перевод участник → получатель (в валюте поездки) — аванс засчитывается в балансе.
  Future<void> _confirm(Fund f, Member m, bool ok) async {
    final s = App.read(context);
    final b = widget.b;
    final pid = FundPay.idFor(f.id, m.id);
    final pay = _pays[pid] ?? FundPay(fund: f.id, member: m.id);
    if (ok && pay.transfer.isEmpty) {
      final to = b.member(f.to);
      final rate = f.currency == b.trip.currency ? 1.0 : s.rates.rate(f.currency, b.trip.currency);
      if (rate == null || to == null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Нет курса {0} → {1} — нужен интернет', [f.currency, b.trip.currency]))));
        return;
      }
      final cents = (f.dueFor(m, _payers(f).length) * rate).round();
      final tid = newId();
      await s.repo.addTransfer(
        Transfer(id: tid, tripId: b.trip.id, fromWallet: m.walletId, toWallet: to.walletId, cents: cents, created: DateTime.now()),
        '${m.name} сдал(а) «${f.title}»: ${money(cents, b.trip.currency)} → ${to.name}',
      );
      pay.transfer = tid;
    }
    pay.ok = ok;
    if (ok) pay.sent = true;
    await s.repo.putObj(b.trip.id, kFpay, pid, pay.toJson());
  }

  Future<void> _close(Fund f) async {
    final s = App.read(context);
    final refund = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(trf('Закрыть сбор «{0}»?', [f.title])),
        content: Text(tr('Если поездку отменили или перенесли — закройте с возвратом: покажу, кому сколько вернуть.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('С возвратом'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Закрыть'))),
        ],
      ),
    );
    if (refund == null) return;
    f.closed = true;
    f.refund = refund;
    await s.repo.putObj(widget.b.trip.id, kFund, f.id, f.toJson());
  }

  Future<void> _refundOne(Fund f, Member m) async {
    final s = App.read(context);
    final b = widget.b;
    final pid = FundPay.idFor(f.id, m.id);
    final pay = _pays[pid];
    if (pay == null || !pay.ok) return;
    final trs = await s.repo.transfers(b.trip.id);
    final t = trs.where((x) => x.id == pay.transfer).firstOrNull;
    final to = b.member(f.to);
    if (t == null || to == null) return;
    await s.repo.addTransfer(
      Transfer(id: newId(), tripId: b.trip.id, fromWallet: to.walletId, toWallet: m.walletId, cents: t.cents, created: DateTime.now()),
      '${to.name} вернул(а) ${m.name} «${f.title}»: ${money(t.cents, b.trip.currency)}',
    );
    pay.ok = false;
    pay.sent = false;
    pay.transfer = '';
    await s.repo.putObj(b.trip.id, kFpay, pid, pay.toJson());
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    final me = b.me;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Деньги: сборы'))),
      floatingActionButton: _staff ? FloatingActionButton.extended(onPressed: _new, icon: const Icon(Icons.add), label: Text(tr('Сбор'))) : null,
      body: ListView(padding: const EdgeInsets.only(bottom: 90), children: [
        if (_funds.isEmpty) emptyHint(context, _staff ? tr('Объявите сбор: аванс за машину, отель, общая касса. Кто сдал — видно, аванс сам засчитается в расходах.') : tr('Сборов пока нет')),
        for (final f in _funds) _fundCard(f, cs, me),
        sectionTitle(context, tr('Выбывание')),
        for (final e in _leave.entries)
          ListTile(
            dense: true,
            leading: const Icon(Icons.logout),
            title: Text(trf('{0} — выбыл(а) с {1}', [b.member(e.key)?.name ?? '—', fmtMs(e.value, time: false)])),
          ),
        if (me != null)
          ListTile(
            leading: const Icon(Icons.exit_to_app),
            title: Text(_staff ? tr('Отметить выбывание') : tr('Я выбываю')),
            subtitle: Text(tr('Траты после даты пересчитаются без человека; покажу итог: кто кому должен')),
            onTap: () async {
              final who = _staff ? await pickMember(context, b, title: tr('Кто выбывает')) : me.id;
              if (who == null || !context.mounted) return;
              await markLeave(context, b, who);
            },
          ),
      ]),
    );
  }

  Widget _fundCard(Fund f, ColorScheme cs, Member? me) {
    final b = widget.b;
    final payers = _payers(f);
    final done = payers.where((m) => _pays[FundPay.idFor(f.id, m.id)]?.ok ?? false).toList();
    final mine = me == null ? null : _pays[FundPay.idFor(f.id, me.id)];
    final iPay = me != null && payers.any((m) => m.id == me.id);
    final staff = _staff || f.to == me?.id;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(f.title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16))),
            if (f.closed) Chip(label: Text(f.refund ? tr('возврат') : tr('закрыт'))),
            if (staff && !f.closed) TextButton(onPressed: () => _close(f), child: Text(tr('Закрыть'))),
          ]),
          Text([
            f.perPerson ? trf('{0} с человека', [money(f.cents, f.currency)]) : trf('{0} на всех', [money(f.cents, f.currency)]),
            trf('сдать: {0}', [b.member(f.to)?.name ?? '—']),
            if (f.due > 0) trf('до {0}', [fmtMs(f.due, time: false)]),
            trf('сдали {0} из {1}', [done.length, payers.length]),
          ].join(' · '), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
          if (iPay && !f.closed)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(children: [
                Expanded(
                  child: Text(
                    mine?.ok ?? false
                        ? tr('Вы сдали ✓')
                        : (mine?.sent ?? false)
                            ? tr('Вы отметили «перевёл» — ждём подтверждения')
                            : trf('С вас {0}', [money(f.dueFor(me, payers.length), f.currency)]),
                    style: TextStyle(color: (mine?.ok ?? false) ? cs.primary : cs.error, fontWeight: FontWeight.w600),
                  ),
                ),
                if (!(mine?.sent ?? false))
                  FilledButton.tonal(
                    onPressed: () => repo.putObj(b.trip.id, kFpay, FundPay.idFor(f.id, me.id), FundPay(fund: f.id, member: me.id, sent: true).toJson()),
                    child: Text(tr('Я перевёл')),
                  ),
              ]),
            ),
          if (staff)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(f.refund ? tr('Кому вернуть') : tr('Кто сдал')),
              children: [
                for (final m in payers)
                  if (!f.refund)
                    CheckboxListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      value: _pays[FundPay.idFor(f.id, m.id)]?.ok ?? false,
                      onChanged: f.closed || (_pays[FundPay.idFor(f.id, m.id)]?.ok ?? false) ? null : (v) => _confirm(f, m, v ?? false),
                      title: Text(m.name),
                      subtitle: Text((_pays[FundPay.idFor(f.id, m.id)]?.ok ?? false)
                          ? tr('сдал(а) — в балансе')
                          : (_pays[FundPay.idFor(f.id, m.id)]?.sent ?? false)
                              ? tr('пишет, что перевёл(а) — подтвердите')
                              : trf('не сдал(а) · {0}', [money(f.dueFor(m, payers.length), f.currency)])),
                    )
                  else if (_pays[FundPay.idFor(f.id, m.id)]?.ok ?? false)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(m.name),
                      subtitle: Text(trf('вернуть {0}', [money(f.dueFor(m, payers.length), f.currency)])),
                      trailing: FilledButton.tonal(onPressed: () => _refundOne(f, m), child: Text(tr('Вернул'))),
                    ),
                if (!f.closed && payers.any((m) => !(_pays[FundPay.idFor(f.id, m.id)]?.ok ?? false)))
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton(
                      onPressed: () async {
                        final s = App.read(context);
                        final left = payers.where((m) => !(_pays[FundPay.idFor(f.id, m.id)]?.ok ?? false)).toList();
                        await s.repo.sendText(
                          Message(
                              id: newId(),
                              tripId: b.trip.id,
                              authorId: b.me?.id,
                              kind: MsgKind.text,
                              created: DateTime.now(),
                              channel: 1,
                              text: '💶 Напоминание: «${f.title}» — ${left.map((m) => '@${m.name}').join(' ')}'),
                          at: s.org.devicesOf(b, left.map((m) => m.id)),
                        );
                      },
                      child: Text(tr('Напомнить тем, кто не сдал')),
                    ),
                  ),
              ],
            ),
        ]),
      ),
    );
  }
}

/// Выбывание: с какой даты; какие траты пересчитать без человека; итог «должен / вернут».
Future<void> markLeave(BuildContext context, TripBundle b, String memberId) async {
  final s = App.read(context);
  final m = b.member(memberId);
  if (m == null) return;
  final from = await pickDateTime(context, initial: DateTime.now().millisecondsSinceEpoch, time: false, first: b.trip.start.subtract(const Duration(days: 30)), last: b.trip.end.add(const Duration(days: 1)));
  if (from == null || !context.mounted) return;
  final day = DateTime.fromMillisecondsSinceEpoch(from);
  final start = DateTime(day.year, day.month, day.day).millisecondsSinceEpoch;
  final ex = (await s.repo.expenses(b.trip.id)).where((e) => e.created.millisecondsSinceEpoch >= start && (e.parts[m.walletId] ?? 0) > 0).toList();
  if (!context.mounted) return;
  final pick = {for (final e in ex) e.id};
  final staff = await s.repo.isPrivileged(b.trip.id);
  if (!context.mounted) return;
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setS) => AlertDialog(
        title: Text(trf('{0} выбывает с {1}', [m.name, fmtMs(from, time: false)])),
        content: SizedBox(
          width: 400,
          child: ListView(shrinkWrap: true, children: [
            Text(ex.isEmpty
                ? tr('Трат после этой даты с его долей нет.')
                : staff
                    ? tr('Какие траты пересчитать без него? Оплаченное и невозвратное — снимите галочку.')
                    : tr('Траты после этой даты пересчитает гид. Ниже — что попадает.')),
            for (final e in ex)
              CheckboxListTile(
                dense: true,
                value: pick.contains(e.id),
                onChanged: staff ? (v) => setS(() => v == true ? pick.add(e.id) : pick.remove(e.id)) : null,
                title: Text(e.title),
                subtitle: Text(money(e.parts[m.walletId] ?? 0, b.trip.currency)),
              ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отметить'))),
        ],
      ),
    ),
  );
  if (ok != true) return;
  await s.repo.putObj(b.trip.id, kLeave, 'lv:${m.id}', {'member': m.id, 'from': start});
  if (staff) {
    for (final e in ex.where((e) => pick.contains(e.id))) {
      final parts = recalcWithout(b, e, m);
      if (parts == null) continue;
      e.parts = parts;
      await s.repo.editExpense(e);
    }
  }
  await s.repo.addMessage(Message(
      id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1, text: '🚪 ${m.name} выбывает с ${fmtMs(from, time: false)}'));
  if (!context.mounted) return;
  // итог выбывшего
  final exAll = await s.repo.expenses(b.trip.id);
  final trs = await s.repo.transfers(b.trip.id);
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(trf('Итог: {0}', [m.name])),
      content: Text(myTotalLine(b, exAll, trs, m.walletId)),
      actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Понятно')))],
    ),
  );
}

/// Доли траты без выбывшего: доля его кошелька уменьшается на его вес, остальное делится заново.
Map<String, int>? recalcWithout(TripBundle b, Expense e, Member m) {
  final wallet = b.membersOf(m.walletId);
  final cp = b.trip.childPercent;
  final total = wallet.fold<double>(0, (a, x) => a + weightOf(x, cp));
  if (total <= 0) return null;
  final keep = 1 - weightOf(m, cp) / total;
  final weights = {
    for (final p in e.parts.entries)
      if (p.key == m.walletId) p.key: p.value * keep else p.key: p.value.toDouble(),
  }..removeWhere((k, v) => v <= 0);
  if (weights.isEmpty) return null;
  return splitByWeights(e.tripCents, weights);
}

/// «Должен 120 € Анне» / «Вам вернут 40 €» / «Всё рассчитано ✓» — для кошелька.
String myTotalLine(TripBundle b, List<Expense> ex, List<Transfer> trs, String walletId) {
  final bal = balances(b, ex, trs);
  final plan = settle(bal);
  final cur = b.trip.currency;
  final owe = plan.where((x) => x.fromWallet == walletId).toList();
  final get = plan.where((x) => x.toWallet == walletId).toList();
  if (owe.isEmpty && get.isEmpty) return tr('Всё рассчитано ✓');
  return [
    for (final x in owe) trf('Должен {0} → {1}', [money(x.cents, cur), b.wallet(x.toWallet)?.name ?? '—']),
    for (final x in get) trf('Вам вернёт {0}: {1}', [b.wallet(x.fromWallet)?.name ?? '—', money(x.cents, cur)]),
  ].join('\n');
}
