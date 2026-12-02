// Люди из групп и контактов: выбрать для новой поездки или группы и пригласить автоматически.
// Приглашение уходит зашифрованным ключом телефона человека через общую беседу (как личный чат),
// человек попадает в поездку сам, без QR. Кого пока нельзя пригласить так (нет ключа) — добавляется
// по имени, а позвать можно по QR.
import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import 'invite.dart' show inviteLimit, phonesIn, limitText, phoneLimitBlock;
import '../data.dart';
import '../theme.dart';

class Person {
  final String name;
  final String? device;
  final String? pub;
  final String? viaTrip; // беседа, через которую отправим приглашение
  final String? viaMember;
  Person(this.name, this.device, this.pub, this.viaTrip, this.viaMember);
  bool get canInvite => device != null && pub != null && viaTrip != null && viaMember != null;
  String get key => device ?? 'name:${name.toLowerCase()}';
}

class _Group {
  final Trip trip;
  final List<Person> people;
  _Group(this.trip, this.people);
}

/// Выбор людей: группы целиком или по одному, и контакты.
/// [phonesLeft] — сколько ещё телефонов можно добавить по лимиту тарифа (null — без лимита);
/// [limitNote] — текст, если выбрали больше.
Future<List<Person>?> pickPeople(BuildContext context, {Set<String> exclude = const {}, String? title, int? phonesLeft, String? limitNote}) async {
  final s = App.read(context);
  final repo = s.repo;
  final groups = <_Group>[];
  for (final t in await repo.trips()) {
    if (!t.isGroup || t.archived) continue;
    final b = await repo.bundle(t.id);
    groups.add(_Group(t, [
      for (final m in b.members)
        if (!m.isMe && m.device != repo.deviceId) Person(m.name, m.device, m.pub, t.id, m.id),
    ]));
  }
  final contacts = [
    for (final c in await repo.contacts())
      if (c.device != null) Person(c.name, c.device, c.pub, c.inviteTrip, c.inviteMember),
  ];
  if (!context.mounted) return null;
  return Navigator.push<List<Person>>(
    context,
    MaterialPageRoute(
        builder: (_) => _PickPeopleScreen(
            groups: groups, contacts: contacts, exclude: exclude, title: title ?? tr('Из групп и контактов'), phonesLeft: phonesLeft, limitNote: limitNote)),
  );
}

class _PickPeopleScreen extends StatefulWidget {
  const _PickPeopleScreen({required this.groups, required this.contacts, required this.exclude, required this.title, this.phonesLeft, this.limitNote});
  final int? phonesLeft;
  final String? limitNote;
  final List<_Group> groups;
  final List<Person> contacts;
  final Set<String> exclude;
  final String title;
  @override
  State<_PickPeopleScreen> createState() => _PickPeopleScreenState();
}

class _PickPeopleScreenState extends State<_PickPeopleScreen> {
  final Map<String, Person> _sel = {};

  void _toggle(Person p, bool on) => setState(() => on ? _sel[p.key] = p : _sel.remove(p.key));

  Widget _tile(Person p) {
    final done = widget.exclude.contains(p.key);
    return CheckboxListTile(
      value: done || _sel.containsKey(p.key),
      onChanged: done ? null : (v) => _toggle(p, v ?? false),
      secondary: Avatar(p.name, size: 36, device: p.device),
      title: Text(p.name),
      subtitle: Text(done ? tr('уже участник') : p.canInvite ? tr('получит приглашение сам') : tr('позовите по QR')),
    );
  }

  /// Выбрано телефонов больше, чем позволяет лимит.
  bool get _over => widget.phonesLeft != null && _sel.values.where((p) => p.canInvite).length > widget.phonesLeft!;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: ListView(padding: const EdgeInsets.only(bottom: 96), children: [
        if (widget.groups.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Text(tr('Группы'), style: TextStyle(fontWeight: FontWeight.w600, color: cs.primary)),
          ),
        for (final g in widget.groups)
          ExpansionTile(
            leading: const CircleAvatar(backgroundColor: Color(0xFF7C3AED), child: Icon(Icons.groups_2_outlined, color: Colors.white)),
            title: Text(g.trip.name),
            subtitle: Text(trf('{0} чел.', [g.people.length])),
            trailing: TextButton(
              onPressed: () => setState(() {
                for (final p in g.people) {
                  if (!widget.exclude.contains(p.key)) _sel[p.key] = p;
                }
              }),
              child: Text(tr('Всю группу')),
            ),
            children: [for (final p in g.people) _tile(p)],
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
          child: Text(tr('Контакты'), style: TextStyle(fontWeight: FontWeight.w600, color: cs.primary)),
        ),
        for (final p in widget.contacts) _tile(p),
        if (widget.contacts.isEmpty && widget.groups.isEmpty)
          Padding(
            padding: const EdgeInsets.all(24),
            child: Text(tr('Пока никого нет. Люди появятся из общих поездок, групп и личных чатов.'),
                textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
          ),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (_over)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(widget.limitNote ?? trf('Можно добавить ещё телефонов: {0}', [widget.phonesLeft]),
                    style: TextStyle(fontSize: 12, color: cs.error)),
              ),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
              onPressed: _sel.isEmpty || _over ? null : () => Navigator.pop(context, _sel.values.toList()),
              child: Text(_sel.isEmpty ? tr('Выберите людей') : trf('Добавить: {0}', [_sel.length])),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Разослать приглашения тем, кого добавили в беседу [tripId]: memberId → человек.
/// Возвращает, скольким ушло (остальных — по QR).
Future<int> invitePeople(AppState s, String tripId, Map<String, Person> added) async {
  final b = await s.repo.bundle(tripId);
  var n = 0;
  for (final e in added.entries) {
    final p = e.value;
    if (!p.canInvite) continue;
    try {
      await s.direct.inviteInto(b, viaTripId: p.viaTrip!, viaMemberId: p.viaMember!, you: e.key);
      n++;
    } catch (err) {
      debugPrint('invite ${p.name}: $err');
    }
  }
  return n;
}

/// Добавить людей в уже существующую поездку или группу.
Future<void> addPeopleTo(BuildContext context, TripBundle b) async {
  final s = App.read(context);
  final messenger = ScaffoldMessenger.of(context);
  if (b.trip.isTrip && !await s.repo.isPrivileged(b.trip.id)) {
    messenger.showSnackBar(SnackBar(content: Text(tr('В поездку людей добавляет организатор или гид.'))));
    return;
  }
  final have = {for (final m in b.members) m.device ?? 'name:${m.name.toLowerCase()}'};
  final limit = await inviteLimit(s, b);
  final phones = phonesIn(b);
  if (!context.mounted) return;
  final people = await pickPeople(context,
      exclude: have,
      title: trf('Добавить в «{0}»', [b.trip.name]),
      phonesLeft: limit > 0 ? (limit - phones).clamp(0, 1000) : null,
      limitNote: limit > 0 ? limitText(s, limit, phones) : null);
  if (people == null || people.isEmpty) return;
  // за время выбора состав мог измениться — предел проверяем ещё раз по свежим данным
  final fresh = await s.repo.bundle(b.trip.id);
  final block = await phoneLimitBlock(s, fresh, adding: people.where((p) => p.canInvite).length);
  if (block != null) {
    messenger.showSnackBar(SnackBar(duration: const Duration(seconds: 8), content: Text(block)));
    return;
  }
  final members = <Member>[], wallets = <Wallet>[];
  final added = <String, Person>{};
  for (final p in people) {
    final w = Wallet(id: newId(), tripId: b.trip.id, name: 'Кошелёк: ${p.name}'); // уходит другим — по-русски
    // телефон записываем, только если приглашение уйдёт само; иначе человек вступит по QR и выберет себя
    final m = Member(id: newId(), tripId: b.trip.id, name: p.name, isChild: false, walletId: w.id,
        device: p.canInvite ? p.device : null, pub: p.canInvite ? p.pub : null);
    wallets.add(w);
    members.add(m);
    added[m.id] = p;
  }
  try {
    await s.repo.publishRoster(b.trip.id, members, wallets);
    final n = await invitePeople(s, b.trip.id, added);
    messenger.showSnackBar(SnackBar(
      content: Text(n == people.length ? trf('Добавлено: {0}. Приглашения ушли', [people.length]) : trf('Добавлено: {0}, приглашения ушли {1}. Остальных позовите по QR или ссылкой', [people.length, n])),
    ));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(trf('Не получилось добавить: {0}', [e]))));
  }
}

/// Новая постоянная группа: название и люди.
class CreateGroupScreen extends StatefulWidget {
  const CreateGroupScreen({super.key});
  @override
  State<CreateGroupScreen> createState() => _CreateGroupScreenState();
}

class _CreateGroupScreenState extends State<CreateGroupScreen> {
  final _name = TextEditingController();
  final List<Person> _people = [];
  bool _busy = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _add() async {
    final s = App.read(context);
    final limit = s.features.phoneLimit;
    final phones = 1 + _people.where((p) => p.canInvite).length;
    final more = await pickPeople(context,
        exclude: {for (final p in _people) p.key},
        title: tr('Кто в группе'),
        phonesLeft: (limit - phones).clamp(0, 1000),
        limitNote: limitText(s, limit, phones));
    if (more != null) setState(() => _people.addAll(more));
  }

  Future<void> _create() async {
    final name = _name.text.trim();
    if (name.isEmpty || _busy) return;
    final s = App.read(context);
    final phones = 1 + _people.where((p) => p.canInvite).length;
    if (phones > s.features.phoneLimit) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(limitText(s, s.features.phoneLimit, phones))));
      return;
    }
    setState(() => _busy = true);
    try {
      await _doCreate(name);
    } catch (e) {
      if (mounted) {
        setState(() => _busy = false);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(trf('Не получилось создать: {0}', [e]))));
      }
    }
  }

  Future<void> _doCreate(String name) async {
    final s = App.read(context);
    final nav = Navigator.of(context);
    final id = newId();
    final now = DateTime.now();
    final trip = Trip(id: id, name: name, type: TripType.hike, start: now, end: now.add(const Duration(days: 36500)), created: now, kind: 2, organizer: s.repo.deviceId);
    final myW = Wallet(id: newId(), tripId: id, name: 'Кошелёк: ${s.myName}');
    final me = Member(id: newId(), tripId: id, name: s.myName, isChild: false, walletId: myW.id, isMe: true, device: s.repo.deviceId);
    final wallets = [myW], members = [me];
    final added = <String, Person>{};
    for (final p in _people) {
      final w = Wallet(id: newId(), tripId: id, name: 'Кошелёк: ${p.name}');
      final m = Member(id: newId(), tripId: id, name: p.name, isChild: false, walletId: w.id,
          device: p.canInvite ? p.device : null, pub: p.canInvite ? p.pub : null);
      wallets.add(w);
      members.add(m);
      added[m.id] = p;
    }
    final messenger = ScaffoldMessenger.of(context);
    await s.repo.createTrip(trip, wallets, members, systemText: 'Группа «$name» создана'); // уходит другим — по-русски
    final n = await invitePeople(s, id, added);
    if (added.isNotEmpty) {
      messenger.showSnackBar(SnackBar(
        content: Text(n == added.length
            ? trf('Приглашения ушли: {0}', [n])
            : trf('Приглашения ушли: {0} из {1}. Остальных позовите по QR или ссылкой', [n, added.length])),
      ));
    }
    nav.pop(id);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Новая группа'))),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        TextField(
          controller: _name,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: InputDecoration(labelText: tr('Название'), hintText: tr('Например, Семья или Samba')),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 8),
        Text(tr('Постоянная группа — те же люди годами: чат, «Важное», фото и звонки, без дат и маршрута. Из группы удобно собирать поездки.'), style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant)),
        const SizedBox(height: 16),
        Row(children: [
          Expanded(child: Text(trf('Участники · {0}', [_people.length + 1]), style: const TextStyle(fontWeight: FontWeight.w600))),
          TextButton.icon(onPressed: _add, icon: const Icon(Icons.person_add_alt), label: Text(tr('Добавить'))),
        ]),
        Card(
          child: Column(children: [
            ListTile(leading: Avatar(App.of(context).myName, size: 36, device: App.of(context).repo.deviceId), title: Text(trf('{0} (вы)', [App.of(context).myName]))),
            for (final p in _people)
              ListTile(
                leading: Avatar(p.name, size: 36, device: p.device),
                title: Text(p.name),
                subtitle: Text(p.canInvite ? tr('получит приглашение сам') : tr('позовите по QR')),
                trailing: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => _people.remove(p))),
              ),
          ]),
        ),
        const SizedBox(height: 8),
        Text(tr('Остальных можно позвать по QR или ссылкой из меню группы.'), style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
            onPressed: _name.text.trim().isEmpty || _busy ? null : _create,
            child: Text(tr('Создать группу')),
          ),
        ),
      ),
    );
  }
}
