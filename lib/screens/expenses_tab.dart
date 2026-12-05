// Вынесено из trip.dart (02.12.2026), чтобы правки разных разделов не мешали друг другу.
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:roamly/i18n.dart';
import '../app_state.dart';
import '../data.dart';
import '../money.dart';
import 'add_expense.dart';

import 'trip.dart';

// ================= РАСХОДЫ =================

class ExpensesTab extends StatefulWidget {
  const ExpensesTab({super.key, required this.b});
  final TripBundle b;
  @override
  State<ExpensesTab> createState() => _ExpensesTabState();
}

class _ExpensesTabState extends State<ExpensesTab> with RepoListener<ExpensesTab> {
  List<Expense> _ex = [];
  List<Transfer> _tr = [];
  Map<String, String> _authors = {}; // трата → телефон, который её записал
  bool _staff = false; // гид или помощник
  bool _done = false; // поездка завершена — только чтение

  @override
  Future<void> reload() async {
    final t = widget.b.trip.id;
    final ex = await repo.expenses(t);
    final trs = await repo.transfers(t);
    final fin = await repo.finishState(widget.b.trip);
    final authors = await repo.expenseAuthors(t);
    final staff = await repo.isPrivileged(t);
    // поездка завершилась сама (никто не нажал «Завершить») — гиду и помощникам правка трат остаётся: могли остаться долги
    final done = fin.finished && !(fin.auto && staff);
    if (mounted) {
      setState(() {
        _ex = ex;
        _tr = trs;
        _done = done;
        _authors = authors;
        _staff = staff;
      });
    }
  }

  String _cur() => widget.b.trip.currency;
  String _wname(String id) => widget.b.wallet(id)?.name ?? '—';

  /// Править и удалять трату: кто её записал, кто платил, гид и помощники.
  bool _canChange(Expense e) {
    if (_done) return false;
    final me = widget.b.me;
    return _staff || _authors[e.id] == repo.deviceId || (me != null && e.payerId == me.id);
  }

  Member? _byDevice(String? dev) => dev == null ? null : widget.b.members.where((m) => m.device == dev).firstOrNull;

  /// «Вернул»: только должник, получатель или гид; сумму можно поправить (вернул часть).
  Future<void> _returned(Settlement s) async {
    final cur = _cur();
    final c = TextEditingController(text: (s.cents / 100).toStringAsFixed(2).replaceAll('.', lang == 'en' ? '.' : ','));
    final cents = await showDialog<int>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(trf('{0} вернул(а) {1}?', [_wname(s.fromWallet), _wname(s.toWallet)])),
        content: TextField(
          controller: c,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: InputDecoration(labelText: trf('Сумма, {0}', [cur]), helperText: tr('Вернул часть — исправьте сумму')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, parseCents(c.text)), child: Text(tr('Отметить'))),
        ],
      ),
    );
    c.dispose();
    if (cents == null || cents <= 0) return;
    final b = widget.b;
    await repo.addTransfer(
      Transfer(id: newId(), tripId: b.trip.id, fromWallet: s.fromWallet, toWallet: s.toWallet, cents: cents, created: DateTime.now()),
      // уходит всем — по-русски, показывается как есть
      '${_wname(s.fromWallet)} вернул(а) ${money(cents, cur)} → ${_wname(s.toWallet)}',
    );
  }

  bool _myWallet(String w) => widget.b.me?.walletId == w;

  Future<void> _undoTransfer(Transfer t) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Отменить возврат?')),
        content: Text('${_wname(t.fromWallet)} → ${_wname(t.toWallet)} · ${money(t.cents, _cur())}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Нет'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Отменить'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final who = widget.b.me?.name ?? App.read(context).myName;
    await repo.deleteTransfer(widget.b.trip.id, t.id, '↩️ $who отменил(а) возврат ${_wname(t.fromWallet)} → ${_wname(t.toWallet)} ${money(t.cents, _cur())}');
  }

  Future<void> _delete(Expense e) async {
    final cur = _cur();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Удалить трату?')),
        content: Text('${e.title} · ${money(e.tripCents, cur)}\n\n${tr('Пропадёт у всех, в чате останется строка, кто удалил.')}'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('Удалить'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final b = widget.b;
    final who = b.me?.name ?? App.read(context).myName;
    await repo.deleteExpense(e.id);
    // след в чате: сама строка траты удаляется вместе с ней
    await repo.addMessage(Message(
      id: newId(),
      tripId: b.trip.id,
      kind: MsgKind.system,
      text: '🗑 $who удалил(а) трату «${e.title}» · ${money(e.tripCents, cur)}',
      created: DateTime.now(),
    ));
  }

  /// Доли по людям внутри кошелька: «Аня 20 €, Борис 10 €» (по правилам — дети по проценту поездки, поровну — одинаково).
  String _peopleLine(TripBundle b, Expense e, Wallet w) {
    final ms = b.membersOf(w.id);
    final part = e.parts[w.id] ?? 0;
    if (ms.length < 2 || part == 0 || e.mode == SplitMode.manual) return ms.map((m) => m.name).join(', ');
    final byId = splitByWeights(part, {for (final m in ms) m.id: e.mode == SplitMode.equal ? 1.0 : weightOf(m, b.trip.childPercent)});
    if (byId.isEmpty) return ms.map((m) => m.name).join(', ');
    return ms.map((m) => '${m.name} ${money(byId[m.id] ?? 0, _cur())}').join(', ');
  }

  /// Подробно: кто платил, кто записал, доли по кошелькам; править и удалить.
  void _details(Expense e) {
    final b = widget.b;
    final cur = _cur();
    final author = _byDevice(_authors[e.id]);
    final can = _canChange(e);
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(16, 0, 16, 16), children: [
          Row(children: [
            Icon(categoryIcon(e.category)),
            const SizedBox(width: 10),
            Expanded(child: Text(e.title, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600))),
            Text(money(e.tripCents, cur), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 6),
          Text(
            [
              trf('Платил(а): {0}', [b.member(e.payerId)?.name ?? '—']),
              if (author != null && author.id != e.payerId) trf('записал(а): {0}', [author.name]),
              DateFormat('d MMM, HH:mm', lang).format(e.created),
              _modeLabel(e.mode),
              if (e.currency != cur) trf('оплачено {0} по курсу {1}', [money(e.amountCents, e.currency), e.rate.toStringAsFixed(4)]),
            ].join(' · '),
            style: TextStyle(color: Theme.of(ctx).colorScheme.onSurfaceVariant),
          ),
          const Divider(height: 20),
          for (final w in b.wallets)
            ListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(w.name),
              subtitle: Text(_peopleLine(b, e, w)),
              trailing: Text((e.parts[w.id] ?? 0) == 0 ? tr('не участвует') : money(e.parts[w.id]!, cur),
                  style: TextStyle(fontWeight: (e.parts[w.id] ?? 0) == 0 ? null : FontWeight.w600)),
            ),
          if (can) ...[
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.delete_outline),
                  label: Text(tr('Удалить')),
                  onPressed: () {
                    Navigator.pop(ctx);
                    _delete(e);
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FilledButton.icon(
                  icon: const Icon(Icons.edit_outlined),
                  label: Text(tr('Изменить')),
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.push(context, MaterialPageRoute(builder: (_) => AddExpenseScreen(tripId: b.trip.id, edit: e)));
                  },
                ),
              ),
            ]),
          ] else if (!_done)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(tr('Изменить или удалить могут тот, кто записал, плательщик и гид.'), style: const TextStyle(fontSize: 12)),
            ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.b;
    final cs = Theme.of(context).colorScheme;
    final cur = _cur();
    final bal = balances(b, _ex, _tr);
    final my = b.me?.walletId;
    final myBal = my == null ? 0 : (bal[my] ?? 0);
    final total = _ex.fold<int>(0, (a, e) => a + e.tripCents);
    final myShare = my == null ? 0 : _ex.fold<int>(0, (a, e) => a + (e.parts[my] ?? 0));
    final plan = settle(bal);
    final mine = plan.where((s) => _myWallet(s.fromWallet) || _myWallet(s.toWallet)).toList();
    final others = plan.where((s) => !mine.contains(s)).toList();
    final myWalletMembers = my == null ? <Member>[] : b.membersOf(my);
    final kids = myWalletMembers.where((m) => m.isChild).length;

    Widget settleTile(Settlement s, {bool mineRow = false}) {
      final can = _staff || _myWallet(s.fromWallet) || _myWallet(s.toWallet); // и гид, и помощник — возврат между другими людьми
      final title = !mineRow
          ? '${_wname(s.fromWallet)} → ${_wname(s.toWallet)}'
          : _myWallet(s.fromWallet)
              ? trf('Вы должны {0}', [_wname(s.toWallet)])
              : trf('Вам вернёт {0}', [_wname(s.fromWallet)]);
      return ListTile(
        contentPadding: EdgeInsets.zero,
        dense: !mineRow,
        title: Text(title, style: TextStyle(fontSize: 14, fontWeight: mineRow ? FontWeight.w600 : null)),
        subtitle: Text(money(s.cents, cur), style: const TextStyle(fontWeight: FontWeight.w600)),
        trailing: can ? FilledButton.tonal(onPressed: () => _returned(s), child: Text(tr('Вернул'))) : null,
      );
    }

    return Scaffold(
      backgroundColor: Colors.transparent,
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 96),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(kids > 0 ? trf('Ваш кошелёк · с детьми: {0}', [kids]) : tr('Ваш кошелёк'), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
                const SizedBox(height: 6),
                Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
                  Text(
                    myBal == 0 ? money(0, cur) : '${myBal > 0 ? '+' : ''}${money(myBal, cur)}',
                    style: TextStyle(fontSize: 30, fontWeight: FontWeight.w700, color: myBal >= 0 ? cs.primary : cs.error),
                  ),
                  const SizedBox(width: 8),
                  Text(myBal > 0 ? tr('вам должны') : myBal < 0 ? tr('вы должны') : tr('всё ровно'), style: TextStyle(color: cs.onSurfaceVariant)),
                ]),
                const SizedBox(height: 4),
                Text(trf('Всего в поездке {0} · ваша доля {1}', [money(total, cur), money(myShare, cur)]), style: const TextStyle(fontSize: 13)),
                for (final s in mine) settleTile(s, mineRow: true),
                if (others.isNotEmpty)
                  Theme(
                    data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
                    child: ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: Text(trf('Остальные переводы · {0}', [others.length]), style: const TextStyle(fontSize: 14)),
                      children: [for (final s in others) settleTile(s)],
                    ),
                  ),
              ]),
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
            child: Text(trf('Траты · {0}', [_ex.length]), style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          if (_ex.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Text(tr('Пока нет трат. Нажмите «Трата».'), textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
            )
          else
            Card(
              child: Column(children: [
                for (final e in _ex)
                  ListTile(
                    leading: CircleAvatar(
                      backgroundColor: cs.primary.withValues(alpha: 0.14),
                      child: Icon(categoryIcon(e.category), color: cs.primary, size: 20),
                    ),
                    title: Text(e.title),
                    subtitle: Text([
                      b.member(e.payerId)?.name ?? '—',
                      if (my != null) (e.parts[my] ?? 0) == 0 ? tr('вас не касается') : trf('ваша доля {0}', [money(e.parts[my]!, cur)]),
                      if (e.currency != cur) money(e.amountCents, e.currency),
                    ].join(' · ')),
                    trailing: Text(money(e.tripCents, cur), style: const TextStyle(fontWeight: FontWeight.w600)),
                    onTap: () => _details(e),
                    onLongPress: _canChange(e) ? () => _delete(e) : null,
                  ),
              ]),
            ),
          if (_tr.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
              child: Text(trf('Возвраты · {0}', [_tr.length]), style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
            Card(
              child: Column(children: [
                for (final t in _tr)
                  ListTile(
                    dense: true,
                    leading: const Icon(Icons.swap_horiz),
                    title: Text('${_wname(t.fromWallet)} → ${_wname(t.toWallet)}'),
                    subtitle: Text(t.id.startsWith('fp:') || t.id.startsWith('fr:')
                        ? trf('{0} · сбор — отменяется в разделе «Сборы»', [DateFormat('d MMM', lang).format(t.created)])
                        : DateFormat('d MMM, HH:mm', lang).format(t.created)),
                    trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                      Text(money(t.cents, cur), style: const TextStyle(fontWeight: FontWeight.w600)),
                      if (!t.id.startsWith('fp:') && !t.id.startsWith('fr:') && (_staff || _myWallet(t.fromWallet) || _myWallet(t.toWallet)))
                        IconButton(icon: const Icon(Icons.undo, size: 20), tooltip: tr('Отменить возврат'), onPressed: () => _undoTransfer(t)),
                    ]),
                  ),
              ]),
            ),
          ],
        ],
      ),
      floatingActionButton: _done
          ? null
          : FloatingActionButton.extended(
              heroTag: 'addExpense',
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => AddExpenseScreen(tripId: b.trip.id))),
              icon: const Icon(Icons.add),
              label: Text(tr('Трата')),
            ),
    );
  }

  String _modeLabel(SplitMode m) => switch (m) {
        SplitMode.rules => tr('по правилам'),
        SplitMode.equal => tr('поровну'),
        SplitMode.manual => tr('вручную'),
      };
}
