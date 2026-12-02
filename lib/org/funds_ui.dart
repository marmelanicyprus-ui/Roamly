// Сборы денег, авансы и возвраты, выбывание (п. 14).
// Подтверждённая сдача денег — обычный перевод в журнале, поэтому аванс сам засчитывается в балансах.
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';
import '../money.dart';
import '../screens/add_expense.dart' show pickCurrency;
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
  Map<String, int> _rounds = {}; // id подтверждения → сколько раз возвращали (для id перевода)
  Set<String> _sent = {}; // «я перевёл» — отдельные объекты участников: fs:<сбор>:<участник>
  Map<String, int> _leave = {};
  bool _staff = false;

  @override
  Future<void> reload() async {
    final t = widget.b.trip.id;
    final funds = [for (final o in await repo.objs(t, kFund)) Fund.fromObj(o)];
    final raw = await repo.objs(t, kFpay);
    final pays = {for (final o in raw) if (o.id.startsWith('fp:')) o.id: FundPay.fromJson(o.data)};
    final rounds = {for (final o in raw) if (o.id.startsWith('fp:')) o.id: (o.data['round'] as num?)?.toInt() ?? 0};
    final sent = {for (final o in raw) if (o.id.startsWith('fs:') && o.data['sent'] == true) 'fp:${o.id.substring(3)}'};
    final leave = await repo.leftMembers(t);
    if (!mounted) return;
    final r = await App.read(context).org.roles(t);
    if (mounted) {
      setState(() {
        _funds = funds;
        _pays = pays;
        _rounds = rounds;
        _sent = sent;
        _leave = leave;
        _staff = r.privileged(widget.b.me?.id);
      });
    }
  }

  /// Кто сдаёт: без получателя, без детей (если с них не берут) и без выбывших.
  List<Member> _payers(Fund f) => widget.b.members
      .where((m) => m.id != f.to && !_left(m.id) && (!m.isChild || (f.perPerson && f.child > 0)))
      .toList();

  bool _left(String memberId) {
    final from = _leave[memberId];
    return from != null && from <= DateTime.now().millisecondsSinceEpoch;
  }

  /// Участник отметил «перевёл» (свой объект) или старая отметка в подтверждении.
  bool _isSent(String pid) => _sent.contains(pid) || (_pays[pid]?.sent ?? false);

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
                  TextButton.icon(
                    icon: const Icon(Icons.expand_more),
                    label: Text(cur),
                    onPressed: () async {
                      final v = await pickCurrency(ctx, current: cur, tripCurrency: b.trip.currency);
                      if (v != null) setS(() => cur = v);
                    },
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
  /// id перевода постоянный (`fp:<сбор>:<участник>`, после возврата — с номером круга): два гида,
  /// подтвердившие одновременно, создадут один и тот же перевод, а не двойной аванс.
  /// [ok] = false — отменить подтверждение: перевод убирается из балансов.
  Future<void> _confirm(Fund f, Member m, bool ok) async {
    final s = App.read(context);
    final b = widget.b;
    final pid = FundPay.idFor(f.id, m.id);
    final pay = _pays[pid] ?? FundPay(fund: f.id, member: m.id);
    final round = _rounds[pid] ?? 0;
    final to = b.member(f.to);
    if (ok && !pay.ok) {
      final rate = f.currency == b.trip.currency ? 1.0 : s.rates.rate(f.currency, b.trip.currency);
      if (rate == null || to == null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Нет курса {0} → {1} — нужен интернет', [f.currency, b.trip.currency]))));
        return;
      }
      final cents = (f.dueFor(m, _payers(f).length) * rate).round();
      final tid = round == 0 ? pid : '$pid:$round';
      await s.repo.addTransfer(
        Transfer(id: tid, tripId: b.trip.id, fromWallet: m.walletId, toWallet: to.walletId, cents: cents, created: DateTime.now()),
        '${m.name} сдал(а) «${f.title}»: ${money(cents, b.trip.currency)} → ${to.name}',
      );
      pay.transfer = tid;
      pay.ok = true;
      pay.sent = true;
    } else if (!ok && pay.ok) {
      final yes = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(trf('Отменить: {0} сдал(а)?', [m.name])),
          content: Text(tr('Перевод уберётся из балансов. Отметьте снова, когда деньги придут.')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Нет'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отменить'))),
          ],
        ),
      );
      if (yes != true) return;
      if (pay.transfer.isNotEmpty) {
        await s.repo.deleteTransfer(b.trip.id, pay.transfer, '↩️ Отменено: ${m.name} сдал(а) «${f.title}»');
      }
      pay.ok = false;
      pay.transfer = '';
      // следующий круг — новый id перевода (старый уже в «удалённых»)
      await s.repo.putObj(b.trip.id, kFpay, pid, {...pay.toJson(), 'round': round + 1});
      return;
    }
    await s.repo.putObj(b.trip.id, kFpay, pid, {...pay.toJson(), 'round': round});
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
      Transfer(id: 'fr:${t.id}', tripId: b.trip.id, fromWallet: to.walletId, toWallet: m.walletId, cents: t.cents, created: DateTime.now()),
      '${to.name} вернул(а) ${m.name} «${f.title}»: ${money(t.cents, b.trip.currency)}',
    );
    pay.ok = false;
    pay.sent = false;
    pay.transfer = '';
    await s.repo.putObj(b.trip.id, kFpay, pid, {...pay.toJson(), 'round': (_rounds[pid] ?? 0) + 1});
    await s.repo.putObj(b.trip.id, kFpay, 'fs:${f.id}:${m.id}', {'fund': f.id, 'member': m.id, 'sent': false});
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
            trailing: _staff || e.key == me?.id
                ? TextButton(onPressed: () => cancelLeave(context, b, e.key), child: Text(tr('Отменить')))
                : null,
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
                        : _isSent(FundPay.idFor(f.id, me.id))
                            ? tr('Вы отметили «перевёл» — ждём подтверждения')
                            : trf('С вас {0}', [money(f.dueFor(me, payers.length), f.currency)]),
                    style: TextStyle(color: (mine?.ok ?? false) ? cs.primary : cs.error, fontWeight: FontWeight.w600),
                  ),
                ),
                if (!(mine?.ok ?? false) && !_isSent(FundPay.idFor(f.id, me.id)))
                  FilledButton.tonal(
                    // своя отметка — отдельный объект: не перетирает подтверждение гида
                    onPressed: () => repo.putObj(b.trip.id, kFpay, 'fs:${f.id}:${me.id}', {'fund': f.id, 'member': me.id, 'sent': true}),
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
                      onChanged: f.closed ? null : (v) => _confirm(f, m, v ?? false),
                      title: Text(m.name),
                      subtitle: Text((_pays[FundPay.idFor(f.id, m.id)]?.ok ?? false)
                          ? tr('сдал(а) — в балансе')
                          : _isSent(FundPay.idFor(f.id, m.id))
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
/// Объект `leave` хранит прежние доли пересчитанных трат (`orig`): повторное выбывание их не режет
/// ещё раз, а «Отменить» возвращает доли как было.
Future<void> markLeave(BuildContext context, TripBundle b, String memberId) async {
  final s = App.read(context);
  final m = b.member(memberId);
  if (m == null) return;
  // диапазон шире поездки (до и после), а «сегодня» не должно выходить за него
  final now = DateTime.now();
  final first = b.trip.start.isBefore(now) ? b.trip.start.subtract(const Duration(days: 60)) : now.subtract(const Duration(days: 60));
  final lastRaw = b.trip.end.add(const Duration(days: 60));
  final last = lastRaw.isAfter(now) ? lastRaw : now.add(const Duration(days: 1));
  final from = await pickDateTime(context, initial: now.millisecondsSinceEpoch, time: false, first: first, last: last);
  if (from == null || !context.mounted) return;
  final day = DateTime.fromMillisecondsSinceEpoch(from);
  final start = DateTime(day.year, day.month, day.day).millisecondsSinceEpoch;
  final prev = await s.repo.obj('lv:${m.id}');
  final orig = <String, Map<String, int>>{
    for (final e in ((prev?.data['orig'] as Map?) ?? const {}).entries)
      '${e.key}': {for (final p in (e.value as Map).entries) '${p.key}': (p.value as num).toInt()},
  };
  final left = {...(await s.repo.leftMembers(b.trip.id)).keys}..remove(m.id);
  // уже пересчитанные (повторное выбывание) — не трогаем второй раз
  final ex = (await s.repo.expenses(b.trip.id))
      .where((e) => e.created.millisecondsSinceEpoch >= start && (e.parts[m.walletId] ?? 0) > 0 && !orig.containsKey(e.id))
      .toList();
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
                subtitle: Text(recalcWithout(b, e, m, alreadyLeft: left) == null
                    ? trf('{0} · разделена вручную — поправьте саму трату', [money(e.parts[m.walletId] ?? 0, b.trip.currency)])
                    : money(e.parts[m.walletId] ?? 0, b.trip.currency)),
              ),
            const SizedBox(height: 8),
            Text(tr('В новых тратах и сборах его уже не будет. Отменить выбывание можно в «Деньги: сборы».'),
                style: const TextStyle(fontSize: 12)),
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
  if (staff) {
    for (final e in ex.where((e) => pick.contains(e.id))) {
      final parts = recalcWithout(b, e, m, alreadyLeft: left);
      if (parts == null) continue;
      orig[e.id] = Map.of(e.parts);
      e.parts = parts;
      await s.repo.editExpense(e);
    }
  }
  await s.repo.putObj(b.trip.id, kLeave, 'lv:${m.id}', {'member': m.id, 'from': start, if (orig.isNotEmpty) 'orig': orig});
  if (prev == null) {
    await s.repo.addMessage(Message(
        id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1, text: '🚪 ${m.name} выбывает с ${fmtMs(from, time: false)}${staff ? '' : ' · гид, пересчитайте траты'}'));
  }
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

/// Отменить выбывание: доли пересчитанных трат возвращаются как были (это может только гид или помощник).
Future<void> cancelLeave(BuildContext context, TripBundle b, String memberId) async {
  final s = App.read(context);
  final m = b.member(memberId);
  final o = await s.repo.obj('lv:$memberId');
  if (m == null || o == null || !context.mounted) return;
  final orig = (o.data['orig'] as Map?) ?? const {};
  final staff = await s.repo.isPrivileged(b.trip.id);
  if (!context.mounted) return;
  if (orig.isNotEmpty && !staff) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Траты уже пересчитаны — отменить может гид или помощник'))));
    return;
  }
  final yes = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(trf('{0} остаётся в поездке?', [m.name])),
      content: Text(orig.isEmpty ? tr('Отметка о выбывании снимется.') : trf('Доли в пересчитанных тратах ({0}) вернутся как были.', [orig.length])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Нет'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отменить выбывание'))),
      ],
    ),
  );
  if (yes != true) return;
  final ex = {for (final e in await s.repo.expenses(b.trip.id)) e.id: e};
  for (final entry in orig.entries) {
    final e = ex['${entry.key}'];
    if (e == null) continue;
    e.parts = {for (final p in (entry.value as Map).entries) '${p.key}': (p.value as num).toInt()};
    await s.repo.editExpense(e);
  }
  await s.repo.delObj(b.trip.id, kLeave, 'lv:$memberId');
  await s.repo.addMessage(Message(id: newId(), tripId: b.trip.id, kind: MsgKind.system, created: DateTime.now(), channel: 1, text: '↩️ ${m.name} остаётся в поездке'));
}

/// Доли траты без выбывшего, по тому, как трату делили ([Expense.mode]):
/// «по правилам» — доля кошелька уменьшается на вес человека (дети — по проценту поездки),
/// «поровну» — на одну долю из числа людей кошелька, «вручную» — только если в кошельке больше
/// никого не остаётся (иначе null: правит гид в самой трате). [alreadyLeft] — выбывшие раньше:
/// их в кошельке уже не считаем, чтобы не резать долю повторно.
Map<String, int>? recalcWithout(TripBundle b, Expense e, Member m, {Set<String> alreadyLeft = const {}}) {
  final wallet = b.membersOf(m.walletId).where((x) => !alreadyLeft.contains(x.id) || x.id == m.id).toList();
  final cp = b.trip.childPercent;
  double w(Member x) => e.mode == SplitMode.equal ? 1.0 : weightOf(x, cp);
  final double keep;
  if (e.mode == SplitMode.manual) {
    if (wallet.any((x) => x.id != m.id)) return null;
    keep = 0;
  } else {
    final total = wallet.fold<double>(0, (a, x) => a + w(x));
    if (total <= 0) return null;
    keep = 1 - w(m) / total;
  }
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
