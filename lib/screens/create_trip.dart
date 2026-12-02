import 'package:flutter/material.dart';

import 'package:roamly/i18n.dart';
import '../app_state.dart';
import '../data.dart';
import '../money.dart';
import '../theme.dart';
import 'home.dart' show dateRange;
import 'invite.dart';
import 'people.dart';

/// Порядок типов на экране: «Город» первым и по умолчанию (не «Яхта»).
const _typeOrder = [TripType.city, TripType.hike, TripType.car, TripType.yacht];

class _DraftMember {
  String name;
  bool isChild;
  int wallet; // индекс кошелька в _wallets
  final bool isMe;
  final Person? person; // из группы или контактов — получит приглашение сам
  _DraftMember(this.name, this.isChild, this.wallet, {this.isMe = false, this.person});
}

class CreateTripScreen extends StatefulWidget {
  const CreateTripScreen({super.key});
  @override
  State<CreateTripScreen> createState() => _CreateTripScreenState();
}

class _CreateTripScreenState extends State<CreateTripScreen> {
  final _name = TextEditingController();
  TripType _type = TripType.city;
  bool _busy = false;
  late DateTimeRange _dates;
  String _currency = 'EUR';
  int _childPercent = 50;
  final List<String> _wallets = [];
  final List<_DraftMember> _members = [];
  bool _inited = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_inited) return;
    _inited = true;
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    _dates = DateTimeRange(start: today, end: today.add(const Duration(days: 6)));
    final me = App.read(context).myName;
    _wallets.add('Кошелёк: $me'); // уходит другим — по-русски
    _members.add(_DraftMember(me, false, 0, isMe: true));
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _pickDates() async {
    final r = await showDateRangePicker(
      context: context,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
      initialDateRange: _dates,
    );
    if (r != null) setState(() => _dates = r);
  }

  /// Добавить участника по имени или исправить ([edit]).
  Future<void> _addMember([_DraftMember? edit]) async {
    final nameC = TextEditingController(text: edit?.name ?? '');
    var isChild = edit?.isChild ?? false;
    var wallet = edit?.wallet ?? -1; // -1 = новый свой кошелёк
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) => AlertDialog(
          title: Text(edit == null ? tr('Участник') : tr('Изменить участника')),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            TextField(
              controller: nameC,
              autofocus: true,
              enabled: edit?.isMe != true && edit?.person == null,
              textCapitalization: TextCapitalization.words,
              decoration: InputDecoration(labelText: tr('Имя')),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(tr('Ребёнок')),
              subtitle: Text(trf('платит {0}% доли', [_childPercent])),
              value: isChild,
              onChanged: edit?.isMe == true ? null : (v) => setD(() {
                isChild = v;
                if (v && wallet == -1) wallet = 0;
              }),
            ),
            const SizedBox(height: 4),
            Text(tr('Кошелёк — кто платит вместе'), style: TextStyle(fontSize: 13)),
            DropdownButton<int>(
              isExpanded: true,
              value: wallet,
              items: [
                if (edit == null) DropdownMenuItem(value: -1, child: Text(tr('Свой кошелёк'))),
                for (var i = 0; i < _wallets.length; i++) DropdownMenuItem(value: i, child: Text(_wallets[i])),
              ],
              onChanged: (v) => setD(() => wallet = v ?? -1),
            ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(edit == null ? tr('Добавить') : tr('Сохранить'))),
          ],
        ),
      ),
    );
    final name = nameC.text.trim();
    if (ok != true || name.isEmpty) return;
    if (edit != null) {
      setState(() {
        // свой кошелёк «Кошелёк: имя» переименовываем вместе с человеком
        final w = edit.wallet;
        if (_wallets[w] == 'Кошелёк: ${edit.name}' && _members.where((m) => m.wallet == w).length == 1) _wallets[w] = 'Кошелёк: $name';
        edit.name = name;
        edit.isChild = isChild;
        if (wallet >= 0) edit.wallet = wallet;
      });
      return;
    }
    setState(() {
      var w = wallet;
      if (w == -1) {
        _wallets.add('Кошелёк: $name');
        w = _wallets.length - 1;
      }
      _members.add(_DraftMember(name, isChild, w));
    });
  }

  Future<void> _fromPeople() async {
    final have = {for (final m in _members) if (m.person != null) m.person!.key};
    // лимит телефонов (ТЗ 7): я + те, кому приглашение уйдёт само
    final s = App.read(context);
    final limit = s.features.phoneLimit;
    final phones = 1 + _members.where((m) => m.person?.canInvite == true).length;
    final people = await pickPeople(context,
        exclude: have, title: tr('Кто едет'), phonesLeft: (limit - phones).clamp(0, 1000), limitNote: limitText(s, limit, phones));
    if (people == null || !mounted) return;
    setState(() {
      for (final p in people) {
        _wallets.add('Кошелёк: ${p.name}');
        _members.add(_DraftMember(p.name, false, _wallets.length - 1, person: p));
      }
    });
  }

  Future<void> _create() async {
    if (_busy) return;
    // предел телефонов по тарифу: я + те, кому приглашение уйдёт само (люди «по имени» не считаются)
    final s0 = App.read(context);
    final phones = 1 + _members.where((m) => m.person?.canInvite == true).length;
    if (phones > s0.features.phoneLimit) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(limitText(s0, s0.features.phoneLimit, phones))));
      return;
    }
    setState(() => _busy = true);
    try {
      await _doCreate();
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не получилось создать: {0}', [e]))));
      }
    }
  }

  Future<void> _doCreate() async {
    final name = _name.text.trim().isEmpty ? '${_type.label}: ${dateRange(_dates.start, _dates.end)}' : _name.text.trim();
    final repo = App.read(context).repo;
    final tripId = newId();
    final trip = Trip(
      id: tripId,
      name: name,
      type: _type,
      start: _dates.start,
      end: _dates.end,
      currency: _currency,
      childPercent: _childPercent,
      created: DateTime.now(),
      organizer: repo.deviceId,
    );
    // Пустые кошельки (все участники ушли в другие) не создаём.
    final used = _members.map((m) => m.wallet).toSet();
    final wallets = <int, Wallet>{
      for (var i = 0; i < _wallets.length; i++)
        if (used.contains(i)) i: Wallet(id: newId(), tripId: tripId, name: _wallets[i]),
    };
    final s = App.read(context);
    final added = <String, Person>{};
    final members = <Member>[];
    for (final m in _members) {
      final mem = Member(
        id: newId(),
        tripId: tripId,
        name: m.name,
        isChild: m.isChild,
        walletId: wallets[m.wallet]!.id,
        isMe: m.isMe,
        // телефон знаем, только если приглашение уйдёт само; иначе человек вступит по QR и выберет себя
        device: m.isMe ? repo.deviceId : (m.person?.canInvite == true ? m.person!.device : null),
        pub: m.person?.canInvite == true ? m.person!.pub : null,
      );
      members.add(mem);
      if (m.person != null) added[mem.id] = m.person!;
    }
    final messenger = ScaffoldMessenger.of(context);
    final nav = Navigator.of(context);
    await repo.createTrip(trip, wallets.values.toList(), members);
    final n = await invitePeople(s, tripId, added);
    if (added.isNotEmpty) {
      messenger.showSnackBar(SnackBar(
        duration: const Duration(seconds: 5),
        content: Text(n == added.length
            ? trf('Приглашения ушли: {0}', [n])
            : trf('Приглашения ушли: {0} из {1}. Остальных позовите по QR или ссылкой', [n, added.length])),
      ));
    }
    nav.pushReplacement(MaterialPageRoute(builder: (_) => InviteScreen(tripId: tripId, afterCreate: true)));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Новая поездка'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(children: [
                TextField(
                  controller: _name,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(labelText: tr('Название'), hintText: tr('Например, Кипр: яхта')),
                ),
                const SizedBox(height: 12),
                InkWell(
                  onTap: _pickDates,
                  borderRadius: BorderRadius.circular(12),
                  child: InputDecorator(
                    decoration: InputDecoration(labelText: tr('Даты')),
                    child: Text(dateRange(_dates.start, _dates.end)),
                  ),
                ),
              ]),
            ),
          ),
          const SizedBox(height: 16),
          Text(tr('Тип поездки — настроит функции и списки'), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
          const SizedBox(height: 8),
          Row(children: [
            for (final t in _typeOrder)
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(right: t == _typeOrder.last ? 0 : 8),
                  child: _TypeCard(type: t, selected: _type == t, onTap: () => setState(() => _type = t)),
                ),
              ),
          ]),
          const SizedBox(height: 6),
          Text(tr('Автобус, вело, горы и другие типы — позже.'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(children: [
                Row(children: [
                  Expanded(child: Text(tr('Валюта поездки'))),
                  DropdownButton<String>(
                    value: _currency,
                    underline: const SizedBox(),
                    items: [for (final c in currencies) DropdownMenuItem(value: c, child: Text(c))],
                    onChanged: (v) => setState(() => _currency = v ?? 'EUR'),
                  ),
                ]),
                Row(children: [
                  Expanded(child: Text(tr('Дети платят'))),
                  DropdownButton<int>(
                    value: _childPercent,
                    underline: const SizedBox(),
                    items: [
                      DropdownMenuItem(value: 0, child: Text(tr('бесплатно'))),
                      DropdownMenuItem(value: 50, child: Text('50%')),
                      DropdownMenuItem(value: 100, child: Text(tr('полную долю'))),
                    ],
                    onChanged: (v) => setState(() => _childPercent = v ?? 50),
                  ),
                ]),
              ]),
            ),
          ),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(child: Text(trf('Участники · {0}', [_members.length]), style: const TextStyle(fontWeight: FontWeight.w600))),
            TextButton.icon(onPressed: _addMember, icon: const Icon(Icons.person_add_alt), label: Text(tr('По имени'))),
          ]),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(onPressed: _fromPeople, icon: const Icon(Icons.groups_2_outlined), label: Text(tr('Из групп и контактов'))),
          ),
          Card(
            child: Column(children: [
              for (final m in _members)
                ListTile(
                  onTap: () => _addMember(m),
                  leading: Avatar(m.name, size: 36, device: m.person?.device),
                  title: Text(m.isMe ? trf('{0} (вы)', [m.name]) : m.name),
                  subtitle: Text([
                    if (m.isChild) tr('ребёнок'),
                    _wallets[m.wallet],
                    if (m.person?.canInvite == true) tr('приглашение придёт само'),
                    if (m.person != null && !m.person!.canInvite) tr('позовите по QR'),
                  ].join(' · ')),
                  trailing: m.isMe
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close),
                          tooltip: tr('Убрать'),
                          onPressed: () => setState(() => _members.remove(m)),
                        ),
                ),
            ]),
          ),
          const SizedBox(height: 8),
          Text(
              App.of(context).features.mePremium
                  ? trf('Остальных можно пригласить по QR или ссылкой после создания. Нажмите на участника, чтобы исправить. В Premium — до {0} телефонов в поездке; люди без телефона (дети, бабушка) не считаются.', [App.of(context).features.phoneLimit])
                  : trf('Остальных можно пригласить по QR или ссылкой после создания. Нажмите на участника, чтобы исправить. Бесплатно — до {0} телефонов в поездке; люди без телефона (дети, бабушка) не считаются.', [App.of(context).features.phoneLimit]),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
          const SizedBox(height: 88),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
            onPressed: _busy ? null : _create,
            child: Text(tr('Создать и пригласить')),
          ),
        ),
      ),
    );
  }
}

class _TypeCard extends StatelessWidget {
  const _TypeCard({required this.type, required this.selected, required this.onTap});
  final TripType type;
  final bool selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected ? cs.primary.withValues(alpha: 0.14) : cs.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: selected ? cs.primary : cs.outlineVariant, width: selected ? 2 : 1),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: SizedBox(
          height: 92,
          child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(tripIcon(type), size: 28, color: selected ? cs.primary : tripColor(type)),
            const SizedBox(height: 8),
            Text(tr(type.label), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: selected ? FontWeight.w600 : FontWeight.w500)),
          ]),
        ),
      ),
    );
  }
}
