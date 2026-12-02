// Строка «Мне сделать: N» вверху «Важного» (замена карточки «Главное»): анкеты, запись, оплата, сборы —
// с кнопками сразу к делу. Без расшифровки ответов, поэтому лёгкая: пересчёт не чаще раза в полсекунды.
import 'dart:async';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../i18n.dart';
import '../screens/plan_item.dart' show PlanItemScreen;
import '../screens/trip.dart' show RepoListener;
import 'common_ui.dart';
import 'forms_ui.dart';
import 'funds_ui.dart';
import 'org.dart';

/// Открыть пункт плана: правка настроек — гид и помощники, участники записываются сами.
Future<void> openPlanItem(BuildContext context, TripBundle b, PlanItem i) async {
  final s = App.read(context);
  final ro = await s.repo.isFinished(b.trip.id) || !await s.repo.isPrivileged(b.trip.id);
  if (!context.mounted) return;
  Navigator.push(context, MaterialPageRoute(builder: (_) => PlanItemScreen(b: b, itemId: i.id, readOnly: ro)));
}

class TodoBar extends StatefulWidget {
  const TodoBar({super.key, required this.b});
  final TripBundle b;
  @override
  State<TodoBar> createState() => _TodoBarState();
}

class _TodoBarState extends State<TodoBar> with RepoListener<TodoBar> {
  List<TodoItem> _todo = [];
  int _pendingDocs = 0;
  bool _open = false;
  Timer? _debounce;
  bool _busy = false;

  TripBundle get b => widget.b;

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  @override
  Future<void> reload() async {
    // не чаще раза в 400 мс: журнал меняется на каждое сообщение
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), _load);
  }

  Future<void> _load() async {
    if (!mounted || _busy) return;
    _busy = true;
    try {
      final s = App.read(context);
      if (!b.trip.isTrip || await repo.isFinished(b.trip.id)) {
        if (mounted && (_todo.isNotEmpty || _pendingDocs > 0)) {
          setState(() {
            _todo = [];
            _pendingDocs = 0;
          });
        }
        return;
      }
      final todo = await s.org.myTodo(b);
      final pend = (await s.org.pendingDocs(b.trip.id)).length;
      if (mounted) {
        setState(() {
          _todo = todo;
          _pendingDocs = pend;
        });
      }
      if (pend > 0) {
        // есть сеть — документы из анкет уходят гиду сами
        unawaited(s.org.flushPendingDocs(s.docs).then((n) {
          if (n > 0 && mounted) _load();
        }));
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _go(TodoItem t) async {
    final s = App.read(context);
    final nav = Navigator.of(context);
    switch (t.kind) {
      case 'form':
        final f = (await s.org.forms(b.trip.id)).where((x) => x.id == t.id).firstOrNull;
        final m = b.member(t.memberId);
        if (f != null && m != null) nav.push(MaterialPageRoute(builder: (_) => FormFillScreen(b: b, form: f, member: m)));
      case 'signup' || 'pay':
        final i = (await repo.plan(b.trip.id)).where((x) => x.id == t.id).firstOrNull;
        if (i != null && mounted) await openPlanItem(context, b, i);
      case 'fund':
        nav.push(MaterialPageRoute(builder: (_) => FundsScreen(b: b)));
    }
  }

  String _label(TodoItem t) {
    final m = b.member(t.memberId);
    final who = m != null && !m.isMe ? ' · ${m.name}' : '';
    final due = t.due > 0 ? ' · ${trf('до {0}', [fmtMs(t.due, time: false)])}' : '';
    return switch (t.kind) {
      'form' => '${trf('Заполнить «{0}»', [t.title])}$who$due',
      'signup' => '${trf('Записаться или отказаться: «{0}»', [t.title])}$due',
      'pay' => '${trf('Оплатить «{0}»', [t.title])}$due',
      _ => '${trf('Сдать «{0}»', [t.title])}$due',
    };
  }

  @override
  Widget build(BuildContext context) {
    if (_todo.isEmpty && _pendingDocs == 0) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    final one = _todo.length == 1;
    return Material(
      color: cs.errorContainer.withValues(alpha: 0.5),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (_todo.isNotEmpty)
          InkWell(
            onTap: () => one ? _go(_todo.first) : setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
              child: Row(children: [
                Icon(Icons.priority_high, size: 18, color: cs.error),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(one ? '${tr('Мне сделать')}: ${_label(_todo.first)}' : trf('Мне сделать: {0}', [_todo.length]),
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: FontWeight.w600, color: cs.onErrorContainer)),
                ),
                Icon(one ? Icons.chevron_right : (_open ? Icons.expand_less : Icons.expand_more), size: 20),
              ]),
            ),
          ),
        if (_open && !one)
          for (final t in _todo)
            InkWell(
              onTap: () => _go(t),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(40, 6, 12, 6),
                child: Row(children: [
                  Expanded(child: Text(_label(t), style: const TextStyle(fontSize: 13))),
                  const Icon(Icons.chevron_right, size: 18),
                ]),
              ),
            ),
        if (_pendingDocs > 0)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Text(trf('Документов ждут отправки гиду: {0} — уйдут сами, когда появится интернет', [_pendingDocs]),
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ),
      ]),
    );
  }
}
