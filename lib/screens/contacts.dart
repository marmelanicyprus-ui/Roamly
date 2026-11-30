// Контакты: все, с кем вы были в одной беседе, + приглашения в Roamly по ссылке.
import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_state.dart';
import '../calls/call_screen.dart';
import '../data.dart';
import '../theme.dart';
import 'trip.dart';

const _apkLink = 'https://github.com/marmelanicyprus-ui/Roamly/releases/download/android/roamly.apk';

class ContactsScreen extends StatefulWidget {
  const ContactsScreen({super.key});
  @override
  State<ContactsScreen> createState() => _ContactsScreenState();
}

class _ContactsScreenState extends State<ContactsScreen> with RepoListener<ContactsScreen> {
  List<Contact> _list = [];
  Set<String> _blocked = {};
  bool _loaded = false;

  @override
  Future<void> reload() async {
    final list = await repo.contacts();
    final blocked = await repo.blockedDevices();
    if (mounted) {
      setState(() {
        _list = list;
        _blocked = blocked;
        _loaded = true;
      });
    }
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
        final room = await s.calls.start(b, video: false, myName: s.myName);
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
        content: Text(trf('Ключ телефона {0} ещё не пришёл. Пусть {1} обновит Roamly до 0.5.1, откроет его рядом с вами или в интернете и нажмёт ⟳ в Контактах.', [c.name, c.name])),
      ));
      return;
    }
    await openDirect(context, viaTripId: c.viaTripId!, memberId: c.viaMemberId!, call: call);
  }

  /// Приглашение в Roamly: имя не спрашиваем — ссылку шлют через мессенджер, отправитель и так виден.
  /// Имя придёт само, когда человек откроет ссылку.
  Future<void> _invite() async {
    final s = App.read(context);
    final link = await s.direct.inviteLink(tr('Новый контакт'), 'EUR');
    final text = trf('Привет! Давай общаться в Roamly offline — сообщения и звонки, рядом работает даже без интернета.\n1) Установи приложение: {0}\n2) Открой эту ссылку (или отсканируй в приложении): {1}', [_apkLink, link]);
    if (!mounted) return;
    _share(text, link);
  }

  Future<void> _refresh() async {
    final s = App.read(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final n = await s.direct.ensureIdent(force: true);
      s.server.poke();
      messenger.showSnackBar(SnackBar(content: Text(trf('Ключ отправлен в беседы: {0}. Остальные увидят вас, когда будут на связи.', [n]))));
    } catch (e) {
      messenger.showSnackBar(SnackBar(duration: const Duration(seconds: 8), content: Text(trf('Ошибка ключа: {0}', [e]))));
    }
    reload();
  }

  void _share(String text, String link) {
    Future<void> go(Uri u) async {
      if (!await launchUrl(u, mode: LaunchMode.externalApplication) && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Не удалось открыть приложение'))));
      }
    }

    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            title: Text(tr('Пригласить в Roamly'), style: TextStyle(fontWeight: FontWeight.w600)),
            subtitle: Text(tr('Ссылка личная: кто её откроет, попадёт в личный чат с вами. Отправьте её одному человеку.')),
          ),
          ListTile(
            leading: const Icon(Icons.sms_outlined),
            title: const Text('SMS'),
            onTap: () => go(Uri(scheme: 'sms', queryParameters: {'body': text})),
          ),
          ListTile(
            leading: const Icon(Icons.chat_outlined),
            title: const Text('WhatsApp'),
            onTap: () => go(Uri.https('wa.me', '/', {'text': text})),
          ),
          ListTile(
            leading: const Icon(Icons.send_outlined),
            title: const Text('Telegram'),
            onTap: () => go(Uri.https('t.me', '/share/url', {'url': _apkLink, 'text': text})),
          ),
          ListTile(
            leading: const Icon(Icons.copy),
            title: Text(tr('Скопировать текст')),
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (ctx.mounted) Navigator.pop(ctx);
              if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Скопировано'))));
            },
          ),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }

  Widget _diag(ColorScheme cs) {
    final err = App.read(context).direct.lastError;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Text(
        err == null ? tr('Ключ этого телефона в порядке') : trf('Ошибка ключа: {0}', [err]),
        style: TextStyle(fontSize: 12, color: err == null ? cs.onSurfaceVariant : cs.error),
      ),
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
          : _list.isEmpty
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
                  itemCount: _list.length + 1,
                  separatorBuilder: (_, __) => const Divider(height: 1, indent: 72),
                  itemBuilder: (_, i) {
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
                              : c.device != null
                                  ? tr('ждём ключ с его телефона')
                                  : tr('телефон пока не на связи')),
                      onTap: () => _open(c),
                      trailing: IconButton(icon: const Icon(Icons.call_outlined), tooltip: tr('Позвонить'), onPressed: () => _open(c, call: true)),
                    );
                  },
                ),
    );
  }
}
