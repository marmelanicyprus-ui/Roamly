import 'package:flutter/material.dart';

import 'package:roamly/i18n.dart';
import '../app_state.dart';
import '../data.dart';
import '../money.dart';
import '../theme.dart';

/// Категории хранятся по-русски (уходят другим), показываются через tr().
const categories = ['Еда', 'Жильё', 'Транспорт', 'Топливо', 'Развлечения', 'Другое'];

IconData categoryIcon(String c) => switch (c) {
      'Еда' => Icons.shopping_cart_outlined,
      'Жильё' => Icons.bed_outlined,
      'Транспорт' => Icons.directions_bus_outlined,
      'Топливо' => Icons.local_gas_station_outlined,
      'Развлечения' => Icons.local_activity_outlined,
      _ => Icons.receipt_long_outlined,
    };

/// Выбор валюты: частые сверху, поиск по коду.
Future<String?> pickCurrency(BuildContext context, {required String current, String? tripCurrency}) {
  final q = ValueNotifier('');
  // частые сверху, дальше — все валюты, для которых есть курс
  final all = <String>{...currencies, ...App.read(context).rates.codes}.toList();
  final list = [if (tripCurrency != null) tripCurrency, ...all.where((c) => c != tripCurrency)];
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (ctx) => Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
      child: SizedBox(
      height: MediaQuery.of(ctx).size.height * 0.7,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
          child: TextField(
            autofocus: false,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(prefixIcon: const Icon(Icons.search), hintText: tr('Код валюты, например THB')),
            onChanged: (v) => q.value = v.trim().toUpperCase(),
          ),
        ),
        Expanded(
          child: ValueListenableBuilder<String>(
            valueListenable: q,
            builder: (_, query, __) {
              final shown = list.where((c) => c.contains(query)).toList();
              return ListView(children: [
                for (final c in shown)
                  ListTile(
                    dense: true,
                    title: Text(c),
                    subtitle: c == tripCurrency ? Text(tr('валюта поездки')) : null,
                    trailing: c == current ? const Icon(Icons.check) : null,
                    onTap: () => Navigator.pop(ctx, c),
                  ),
              ]);
            },
          ),
        ),
      ]),
    ),
    ),
  );
}

class AddExpenseScreen extends StatefulWidget {
  const AddExpenseScreen({super.key, required this.tripId, this.edit});
  final String tripId;

  /// Правка существующей траты (null — новая).
  final Expense? edit;
  @override
  State<AddExpenseScreen> createState() => _AddExpenseScreenState();
}

class _AddExpenseScreenState extends State<AddExpenseScreen> {
  TripBundle? _b;
  final _amount = TextEditingController();
  final _title = TextEditingController();
  final _rate = TextEditingController();
  String _category = 'Еда';
  String _currency = 'EUR';
  String? _payer;
  SplitMode _mode = SplitMode.rules;
  /// Люди, снятые с этой траты (галочки по людям внутри кошелька).
  final Set<String> _off = {};
  /// Выбывшие к дате траты — в делении не участвуют.
  Set<String> _left = {};
  Set<String> _invited = {};
  final Map<String, TextEditingController> _manual = {};
  bool _loaded = false;
  /// Курс подставлен сам (ЕЦБ) — подсказка; false — введён руками или пусто.
  bool _rateAuto = false;

  bool get _editing => widget.edit != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    final s = App.read(context);
    () async {
      final b = await s.repo.bundle(widget.tripId);
      final leave = await s.repo.leftMembers(widget.tripId);
      final invited = await s.repo.invitedMembers(widget.tripId);
      if (!mounted) return;
      final e = widget.edit;
      final at = (e?.created ?? DateTime.now()).millisecondsSinceEpoch;
      setState(() {
        _b = b;
        _left = {for (final x in leave.entries) if (x.value <= at) x.key};
        _invited = invited;
        for (final w in b.wallets) {
          _manual[w.id] = TextEditingController();
        }
        if (e == null) {
          _currency = b.trip.currency;
          final me = b.me;
          _payer = me != null && !_left.contains(me.id) ? me.id : _payerChoices(b).firstOrNull?.id ?? b.members.first.id;
        } else {
          _currency = e.currency;
          _amount.text = (e.amountCents / 100).toStringAsFixed(2).replaceAll('.', lang == 'en' ? '.' : ',');
          _title.text = e.title == e.category ? '' : e.title;
          _category = categories.contains(e.category) ? e.category : 'Другое';
          _payer = e.payerId;
          _mode = e.mode;
          if (e.currency != b.trip.currency) _rate.text = '${e.rate}';
          // кошельки без доли — сняты целиком
          for (final w in b.wallets) {
            if ((e.parts[w.id] ?? 0) == 0) _off.addAll(b.membersOf(w.id).map((m) => m.id));
            if (e.mode == SplitMode.manual && (e.parts[w.id] ?? 0) > 0) {
              _manual[w.id]!.text = (e.parts[w.id]! / 100).toStringAsFixed(2).replaceAll('.', lang == 'en' ? '.' : ',');
            }
          }
        }
      });
    }();
  }

  @override
  void dispose() {
    _amount.dispose();
    _title.dispose();
    _rate.dispose();
    for (final c in _manual.values) {
      c.dispose();
    }
    super.dispose();
  }

  /// Кто мог платить: взрослые, не выбывшие и уже вступившие (+ нынешний плательщик при правке).
  List<Member> _payerChoices(TripBundle b) => [
        for (final m in b.members)
          if ((!m.isChild && !_left.contains(m.id) && !_invited.contains(m.id)) || m.id == widget.edit?.payerId) m,
      ];

  int get _amountCents => parseCents(_amount.text) ?? 0;
  double get _rateValue => double.tryParse(_rate.text.replaceAll(',', '.').replaceAll(' ', '')) ?? 0;
  int get _tripCents => _currency == _b!.trip.currency ? _amountCents : (_amountCents * _rateValue).round();

  /// Люди кошелька, которые участвуют в трате.
  List<Member> _inWallet(Wallet w) => _b!.membersOf(w.id).where((m) => !_left.contains(m.id) && !_off.contains(m.id)).toList();

  bool _walletOn(Wallet w) => _inWallet(w).isNotEmpty;

  double _weight(Member m) => _mode == SplitMode.equal ? 1.0 : weightOf(m, _b!.trip.childPercent);

  Map<String, int> _parts() {
    final b = _b!;
    final total = _tripCents;
    if (_mode == SplitMode.manual) {
      return {
        for (final w in b.wallets)
          if ((parseCents(_manual[w.id]!.text) ?? 0) > 0) w.id: parseCents(_manual[w.id]!.text)!,
      };
    }
    return splitByWeights(total, {
      for (final w in b.wallets)
        if (_walletOn(w)) w.id: _inWallet(w).fold<double>(0, (a, m) => a + _weight(m)),
    });
  }

  String? get _error {
    if (_amountCents <= 0) return tr('Введите сумму');
    if (_currency != _b!.trip.currency && _rateValue <= 0) return trf('Укажите курс {0} → {1}', [_currency, _b!.trip.currency]);
    if (_mode != SplitMode.manual && !_b!.wallets.any(_walletOn)) return tr('Отметьте, на кого делим');
    final parts = _parts();
    if (parts.isEmpty) {
      return _mode == SplitMode.manual ? tr('Впишите доли') : tr('У отмеченных нет долей (дети при 0%) — отметьте взрослых');
    }
    final sum = parts.values.fold<int>(0, (a, v) => a + v);
    if (_mode == SplitMode.manual && sum != _tripCents) {
      return trf('Сумма долей {0} ≠ {1}', [money(sum, _b!.trip.currency), money(_tripCents, _b!.trip.currency)]);
    }
    return null;
  }

  Future<void> _save() async {
    if (_error != null) return;
    final b = _b!;
    final old = widget.edit;
    final e = Expense(
      id: old?.id ?? newId(),
      tripId: b.trip.id,
      title: _title.text.trim().isEmpty ? _category : _title.text.trim(),
      category: _category,
      amountCents: _amountCents,
      currency: _currency,
      rate: _currency == b.trip.currency ? 1 : _rateValue,
      tripCents: _tripCents,
      payerId: _payer!,
      mode: _mode,
      created: old?.created ?? DateTime.now(),
      parts: _parts(),
    );
    final repo = App.read(context).repo;
    if (old == null) {
      await repo.addExpense(e, b.me?.id);
    } else {
      await repo.editExpenseFull(e);
    }
    if (mounted) Navigator.pop(context);
  }

  Future<void> _pickCurrency() async {
    final b = _b!;
    final cur = b.trip.currency;
    final v = await pickCurrency(context, current: _currency, tripCurrency: cur);
    if (v == null || !mounted) return;
    setState(() {
      _currency = v;
      // курс дня ЕЦБ (или последний известный без интернета); нет — поле пустое, а не прежний курс
      final r = v == cur ? null : App.read(context).rates.rate(v, cur);
      _rate.text = r == null ? '' : r.toStringAsFixed(4);
      _rateAuto = r != null;
    });
  }

  String _walletSubtitle(Wallet w) {
    final ms = _inWallet(w);
    final kids = ms.where((m) => m.isChild).length;
    final adults = ms.length - kids;
    final shares = ms.fold<double>(0, (a, m) => a + _weight(m));
    final s = shares == shares.roundToDouble() ? shares.toInt().toString() : shares.toStringAsFixed(1).replaceAll('.', ',');
    final who = kids > 0 ? trf('{0} взр. + {1} дет.', [adults, kids]) : trf('{0} взр.', [adults]);
    return trf('{0} · {1} · {2} дол.', [ms.map((m) => m.name).join(', '), who, s]);
  }

  void _toggleWallet(Wallet w, bool on) {
    final ids = _b!.membersOf(w.id).map((m) => m.id);
    setState(() => on ? _off.removeAll(ids) : _off.addAll(ids));
  }

  Widget _walletTile(Wallet w, Map<String, int> parts, ColorScheme cs, String cur) {
    final all = _b!.membersOf(w.id);
    final active = all.where((m) => !_left.contains(m.id)).toList();
    if (_mode == SplitMode.manual) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Expanded(child: Text(active.isEmpty ? trf('{0} · выбыл(а)', [w.name]) : w.name)),
          SizedBox(
            width: 110,
            child: TextField(
              controller: _manual[w.id],
              textAlign: TextAlign.right,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              decoration: const InputDecoration(hintText: '0,00'),
              onChanged: (_) => setState(() {}),
            ),
          ),
        ]),
      );
    }
    final on = _walletOn(w);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      CheckboxListTile(
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        value: on,
        onChanged: active.isEmpty ? null : (v) => _toggleWallet(w, v == true),
        title: Text(w.name),
        subtitle: Text(active.isEmpty ? tr('выбыл(а) — в новых тратах не участвует') : (on ? _walletSubtitle(w) : tr('не участвует')),
            style: const TextStyle(fontSize: 12)),
        secondary: Text(money(parts[w.id] ?? 0, cur), style: const TextStyle(fontWeight: FontWeight.w600)),
      ),
      // в семейном кошельке — галочки по людям: «ел только один»
      if (all.length > 1 && active.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(left: 40, bottom: 6),
          child: Wrap(spacing: 6, runSpacing: 4, children: [
            for (final m in all)
              FilterChip(
                visualDensity: VisualDensity.compact,
                label: Text(_left.contains(m.id) ? trf('{0} · выбыл(а)', [m.name]) : m.name),
                selected: !_left.contains(m.id) && !_off.contains(m.id),
                onSelected: _left.contains(m.id) ? null : (v) => setState(() => v ? _off.remove(m.id) : _off.add(m.id)),
              ),
          ]),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final b = _b;
    if (b == null) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final cs = Theme.of(context).colorScheme;
    final cur = b.trip.currency;
    final parts = _parts();
    final err = _error;
    final rates = App.read(context).rates;
    final payers = _payerChoices(b);
    return Scaffold(
      appBar: AppBar(title: Text(_editing ? tr('Изменить трату') : tr('Новая трата'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Expanded(
                    child: TextField(
                      controller: _amount,
                      autofocus: !_editing,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      style: const TextStyle(fontSize: 32, fontWeight: FontWeight.w700),
                      decoration: const InputDecoration(hintText: '0,00', border: InputBorder.none),
                      onChanged: (_) => setState(() {}),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _pickCurrency,
                    icon: const Icon(Icons.expand_more),
                    label: Text(_currency, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                  ),
                ]),
                if (_currency != cur) ...[
                  const SizedBox(height: 8),
                  TextField(
                    controller: _rate,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(
                      labelText: trf('Курс: 1 {0} = ? {1}', [_currency, cur]),
                      helperText: _rate.text.trim().isEmpty
                          ? tr('Курса этой валюты на телефоне нет — введите вручную')
                          : _rateAuto
                              ? trf('Курс ЕЦБ на {0}; можно поправить', [rates.date])
                              : null,
                      helperStyle: _rate.text.trim().isEmpty ? TextStyle(color: cs.error) : null,
                    ),
                    onChanged: (_) => setState(() => _rateAuto = false),
                  ),
                  const SizedBox(height: 4),
                  Text(trf('В валюте поездки: {0}', [money(_tripCents, cur)]), style: TextStyle(color: cs.onSurfaceVariant)),
                ],
                const SizedBox(height: 12),
                Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final c in categories)
                    ChoiceChip(
                      avatar: Icon(categoryIcon(c), size: 18),
                      label: Text(tr(c)),
                      selected: _category == c,
                      showCheckmark: false,
                      onSelected: (_) => setState(() => _category = c),
                    ),
                ]),
                const SizedBox(height: 12),
                TextField(
                  controller: _title,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(labelText: tr('Описание'), hintText: tr(_category)),
                ),
                const SizedBox(height: 8),
                Row(children: [
                  Text(tr('Платил'), style: TextStyle(color: cs.onSurfaceVariant)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: DropdownButton<String>(
                      isExpanded: true,
                      value: payers.any((m) => m.id == _payer) ? _payer : null,
                      items: [
                        for (final m in payers)
                          DropdownMenuItem(
                            value: m.id,
                            child: Row(children: [
                              Avatar(m.name, size: 26, device: m.device),
                              const SizedBox(width: 8),
                              Flexible(child: Text(m.isMe ? trf('{0} (вы)', [m.name]) : m.name, overflow: TextOverflow.ellipsis)),
                            ]),
                          ),
                      ],
                      onChanged: (v) => setState(() => _payer = v),
                    ),
                  ),
                ]),
              ]),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SegmentedButton<SplitMode>(
                  segments: [
                    ButtonSegment(value: SplitMode.rules, label: Text(tr('По правилам'))),
                    ButtonSegment(value: SplitMode.equal, label: Text(tr('Поровну'))),
                    ButtonSegment(value: SplitMode.manual, label: Text(tr('Вручную'))),
                  ],
                  selected: {_mode},
                  showSelectedIcon: false,
                  onSelectionChanged: (s) => setState(() => _mode = s.first),
                ),
                const SizedBox(height: 8),
                Text(
                  switch (_mode) {
                    SplitMode.rules => trf('Правило поездки: дети платят {0}%. Снимите галочку с тех, кого трата не касается', [b.trip.childPercent]),
                    SplitMode.equal => tr('Каждый отмеченный — одна доля, дети тоже'),
                    SplitMode.manual => trf('Впишите сумму каждого кошелька в {0}', [cur]),
                  },
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
                for (final w in b.wallets) _walletTile(w, parts, cs, cur),
              ]),
            ),
          ),
          const SizedBox(height: 88),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (err != null && _amount.text.isNotEmpty)
              Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(err, style: TextStyle(color: cs.error))),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
              onPressed: err == null && _payer != null ? _save : null,
              child: Text(tr('Сохранить')),
            ),
            const SizedBox(height: 4),
            Text(_editing ? tr('Изменится у всех') : tr('Появится в чате поездки'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          ]),
        ),
      ),
    );
  }
}
