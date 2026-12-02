// Контакты: все, с кем вы были в одной беседе, + приглашения в Roamly по ссылке.
import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import 'invite.dart' show shareInvite;
import '../invite_code.dart';
import '../calls/call_screen.dart';
import '../data.dart';
import '../theme.dart';
import 'trip.dart';


class ContactsScreen extends StatefulWidget {
  const ContactsScreen({super.key});
  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> with RepoListener<ContactsScreen> {
  List<Contact> _list = [];
  Set<String> _blocked = {};
  Map<String, Map> _pending = {};
  bool _loaded = false;

  @override
  Future<void> reload() async {
    // люди без телефона (дети, добавленные по имени) — не контакты: им нельзя ни написать, ни позвонить
    final list = [for (final c in await repo.contacts()) if (c.device != null || c.directTripId != null) c];
    final blocked = await repo.blockedDevices();
    final pending = await repo.pendingInvites2();
    if (mounted) {
      setState(() {
        _list = list;
        _blocked = blocked;
        _pending = pending;
        _loaded = true;
      });
    }
  }

  String _inviteText(String link) =>
      trf('Привет! Давай общаться в Roamly Rest — сообщения и звонки, рядом работает даже без интернета. Открой ссылку — там и приложение, и наш чат: {0}', [link]);

  Widget _pendingTile(String tripId, Map v, ColorScheme cs) {
    final ts = (v['ts'] as num?)?.toInt() ?? 0;
    final left = 7 - (DateTime.now().millisecondsSinceEpoch - ts) ~/ 86400000;
    final to = parseInvite('${v['link']}')?.members.skip(1).firstOrNull?.name ?? '';
    return ListTile(
      leading: CircleAvatar(backgroundColor: cs.surfaceContainerHighest, child: const Icon(Icons.hourglass_top)),
      title: Text(to.isEmpty || to == 'Новый контакт' ? tr('Приглашение отправлено · ждём') : trf('Приглашение для {0} · ждём', [to])),
      subtitle: Text(trf('Исчезнет само через {0} дн., если не откроют', [left < 1 ? 1 : left])),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          icon: const Icon(Icons.send_outlined),
          tooltip: tr('Отправить ещё раз'),
          onPressed: () => shareInvite(context, _inviteText(webLinkFor('${v['link']}'))),
        ),
        IconButton(
          icon: const Icon(Icons.close),
          tooltip: tr('Отменить'),
          onPressed: () async {
            await repo.dropPendingDm(tripId);
            await repo.deleteTrip(tripId);
          },
        ),
      ]),
    );
  }

  Future<void> _blockMenu(Contact c) async {
    if (c.device == null) return;
    final blocked = _blocked.contains(c.device);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(blocked ? trf('Разблокировать {0}?', [c.name]) : trf('Заблокировать {0}?', [c.name])),
        content: Text(blocked
            ? tr('Снова будут видны его сообщения, придут звонки и уведомления.')
            : tr('Его сообщения будут скрыты во всех беседах, звонки и уведомления от него не придут.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(blocked ? tr('Разблокировать') : tr('Заблокировать'))),
        ],
      ),
    );
    if (ok == true) await repo.setBlocked(c.device!, !blocked);
  }

  Future<void> _open(Contact c, {bool call = false}) async {
    if (c.device != null && _blocked.contains(c.device)) {
      _blockMenu(c);
      return;
    }
    if (c.directTripId != null) {
      final s = App.read(context);
      final nav = Navigator.of(context);
      if (call) {
        final b = await s.repo.bundle(c.directTripId!);
        final String room;
        try {
          room = await s.calls.start(b, video: false, myName: s.myName);
        } catch (e) {
          if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));
          return;
        }
        nav.push(MaterialPageRoute(builder: (_) => CallScreen(tripId: b.trip.id, room: room, video: false, title: c.name, outgoing: true)));
      } else {
        nav.push(MaterialPageRoute(builder: (_) => TripScreen(tripId: c.directTripId!)));
      }
      return;
    }
    if (c.viaTripId == null || c.viaMemberId == null) return;
    if (c.pub == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        duration: const Duration(seconds: 6),
        content: Text(trf('Ключ телефона {0} ещё не пришёл. Он придёт сам, когда {0} откроет Roamly рядом с вами или в интернете.', [c.name])),
      ));
      return;
    }
    await openDirect(context, viaTripId: c.viaTripId!, memberId: c.viaMemberId!, call: call);
  }

  /// Приглашение в Roamly: имя не спрашиваем — ссылку шлют через мессенджер, отправитель и так виден.
  /// Имя придёт само, когда человек откроет ссылку.
  Future<void> _invite() async {
    final s = App.read(context);
    // необязательная подпись «кому» — чтобы в списке ожидающих было видно, кто это
    final nameC = TextEditingController();
    final label = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('Кого приглашаете?')),
        content: TextField(
          controller: nameC,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: InputDecoration(labelText: tr('Имя (необязательно)'), helperText: tr('Только для вас: чтобы потом узнать приглашение')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('Отмена'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, nameC.text.trim()), child: Text(tr('Дальше'))),
        ],
      ),
    );
    if (label == null || !mounted) return; // отменили — ничего не создаём
    final roamlyLink = await s.direct.inviteLink(label.isEmpty ? 'Новый контакт' : label, 'EUR'); // в данных — по-русски
    final text = _inviteText(webLinkFor(roamlyLink));
    if (!mounted) return;
    final sent = await shareInvite(context, text, hint: tr('Ссылка личная: кто её откроет, попадёт в личный чат с вами. Отправьте её одному человеку.'));
    // закрыли «Поделиться», ничего не отправив, — «ждём» не создаём
    if (!sent) await s.direct.cancelInviteLink(roamlyLink);
  }

  Future<void> _refresh() async {
    final s = App.read(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final n = await s.direct.ensureIdent(force: true);
      s.server.poke();
      messenger.showSnackBar(SnackBar(content: Text(trf('Готово: ваши данные для связи отправлены в беседах: {0}. Остальные увидят вас, когда будут на связи.', [n]))));
    } catch (_) {
      messenger.showSnackBar(SnackBar(duration: const Duration(seconds: 8), content: Text(s.direct.lastError ?? tr('Не получилось. Проверьте интернет и попробуйте ещё раз.'))));
    }
    reload();
  }


  /// Служебная строка только когда что-то не так, понятным текстом (раньше здесь всегда писали про ключ).
  Widget _diag(ColorScheme cs) {
    final err = App.read(context).direct.lastError;
    if (err == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Text(err, style: TextStyle(fontSize: 12, color: cs.error)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Контакты')), actions: [
        IconButton(icon: const Icon(Icons.refresh), tooltip: tr('Отправить свой ключ заново'), onPressed: _refresh),
      ]),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _invite,
        icon: const Icon(Icons.person_add_alt),
        label: Text(tr('Пригласить')),
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : _list.isEmpty && _pending.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(
                        tr('Здесь появятся все, с кем вы в одной поездке, и те, кто принял ваше приглашение. Им можно написать и позвонить лично.'),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                      _diag(cs),
                    ]),
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.only(bottom: 96),
                  itemCount: _pending.length + _list.length + 1,
                  separatorBuilder: (_, __) => const Divider(height: 1, indent: 72),
                  itemBuilder: (_, i) {
                    if (i < _pending.length) {
                      final e = _pending.entries.elementAt(i);
                      return _pendingTile(e.key, e.value, cs);
                    }
                    i -= _pending.length;
                    if (i == _list.length) return _diag(cs);
                    final c = _list[i];
                    return ListTile(
                      leading: Avatar(c.name, size: 44, device: c.device),
                      title: Text(c.name),
                      onLongPress: () => _blockMenu(c),
                      subtitle: Text(c.device != null && _blocked.contains(c.device)
                          ? tr('заблокирован · нажмите, чтобы разблокировать')
                          : c.directTripId != null
                          ? tr('личный чат')
                          : c.pub != null
                              ? tr('из общей поездки · можно писать')
                              : tr('ждём ключ с его телефона')),
                      onTap: () => _open(c),
                      trailing: IconButton(icon: const Icon(Icons.call_outlined), tooltip: tr('Позвонить'), onPressed: () => _open(c, call: true)),
                    );
                  },
                ),
    );
  }
}
