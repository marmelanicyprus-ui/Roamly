import 'package:flutter/material.dart';
import 'package:roamly/i18n.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../app_state.dart';
import '../data.dart';
import '../invite_code.dart';
import '../plural.dart';
import '../theme.dart';
import 'home.dart' show dateRange;
import 'trip.dart';

/// Камера для QR-приглашения.
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});
  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  final _controller = MobileScannerController(formats: const [BarcodeFormat.qrCode]);
  bool _handled = false;
  String? _hint;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_handled) return;
    for (final b in capture.barcodes) {
      final raw = b.rawValue;
      if (raw == null) continue;
      final p = parseInvite(raw);
      if (p != null) {
        _handled = true;
        Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => JoinScreen(payload: p)));
        return;
      }
      setState(() => _hint = tr('Это не приглашение Roamly'));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text(tr('Сканировать приглашение')),
        actions: [
          IconButton(
            tooltip: tr('Фонарик'),
            icon: const Icon(Icons.flashlight_on_outlined),
            onPressed: () => _controller.toggleTorch(),
          ),
        ],
      ),
      body: Stack(children: [
        MobileScanner(controller: _controller, onDetect: _onDetect),
        Center(
          child: Container(
            width: 250,
            height: 250,
            decoration: BoxDecoration(
              border: Border.all(color: Colors.white, width: 3),
              borderRadius: BorderRadius.circular(24),
            ),
          ),
        ),
        Positioned(
          left: 24,
          right: 24,
          bottom: 48,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(12)),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(
                _hint ?? tr('Наведите камеру на QR-код в телефоне организатора'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 15),
              ),
              const SizedBox(height: 8),
              TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: Colors.white),
                icon: const Icon(Icons.content_paste),
                label: Text(tr('Вставить ссылку-приглашение')),
                onPressed: () async {
                  final p = await inviteFromClipboard();
                  if (!mounted) return;
                  if (p == null) {
                    setState(() => _hint = tr('Скопируйте ссылку-приглашение из сообщения и нажмите ещё раз'));
                    return;
                  }
                  _handled = true;
                  Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => JoinScreen(payload: p)));
                },
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// Подтверждение: кто вы в этой поездке.
class JoinScreen extends StatefulWidget {
  const JoinScreen({super.key, required this.payload});
  final InvitePayload payload;

  /// Беседы, чей экран присоединения уже открыт: вторая такая же ссылка второй экран не открывает.
  static final Set<String> open = {};
  @override
  State<JoinScreen> createState() => _JoinScreenState();
}

class _JoinScreenState extends State<JoinScreen> {
  String? _picked; // id участника из списка
  bool _new = false; // «меня нет в списке»
  bool _exists = false;
  bool _checked = false;
  bool _ready = false;
  bool _busy = false;
  String? _guess; // единственный свободный участник с вашим именем — только подсказка, сам не выбирается

  InvitePayload get p => widget.payload;

  @override
  void initState() {
    super.initState();
    JoinScreen.open.add(p.trip.id);
  }

  @override
  void dispose() {
    JoinScreen.open.remove(p.trip.id);
    super.dispose();
  }

  /// Место можно выбрать: у участника ещё нет телефона; ребёнка — только по QR «Ребёнок с телефоном».
  bool _free(Member m) => !p.withPhone.contains(m.id) && (!m.isChild || p.asChild);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_checked) return;
    _checked = true;
    final s = App.read(context);
    s.repo.hasTrip(p.trip.id).then((v) {
      if (!mounted) return;
      setState(() {
        _exists = v;
        _ready = true;
        // Ничего не выбираем за человека (Петя/Пётр — разные люди, чужое место занять нельзя):
        // только подсказка «Вы — один из них?» у строки с тем же именем.
        final same = p.members.where((m) => _free(m) && m.name.trim().toLowerCase() == s.myName.trim().toLowerCase()).toList();
        _guess = same.length == 1 ? same.first.id : null;
        // личное приглашение: второй участник — это вы (имя подставится ваше)
        if (p.trip.isDirect && p.members.length == 2) _picked = p.members[1].id;
        // в списке нет свободных мест — сразу «новый участник» (если предел тарифа позволяет)
        if (_picked == null && !p.members.any(_free) && inviteJoinBlock(p, null) == null) _new = true;
      });
    });
  }

  String? _blockText(String? meId) {
    final s = App.read(context);
    return switch (inviteJoinBlock(p, meId)) {
      'taken' => p.trip.isDirect
          ? tr('Эту ссылку уже открыл другой телефон. Попросите прислать новую.')
          : tr('У этого участника уже есть телефон в Roamly. Выберите себя или «Меня нет в списке».'),
      'limit' => trf('В этой беседе уже {0} — это предел тарифа организатора. Новых людей он может подключить с Premium; вы можете выбрать себя в списке, если организатор вас вписал.', [phonesLabel(p.phones)]),
      _ => s.myName.isEmpty ? tr('Сначала введите имя') : null,
    };
  }

  Future<void> _join() async {
    if (_busy) return;
    final s = App.read(context);
    final meId = _new ? null : _picked;
    final block = _blockText(meId);
    if (block != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(block)));
      return;
    }
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    final nav = Navigator.of(context);
    try {
      if (await s.repo.hasTrip(p.trip.id)) {
        nav.pushReplacement(MaterialPageRoute(builder: (_) => TripScreen(tripId: p.trip.id)));
        return;
      }
      await joinInvite(s.repo, p, myName: s.myName, meId: meId, announce: !p.trip.isDirect);
      s.server.poke();
      nav.pushReplacement(MaterialPageRoute(builder: (_) => TripScreen(tripId: p.trip.id)));
      if (!p.trip.isDirect) {
        messenger.showSnackBar(SnackBar(
          duration: const Duration(seconds: 8),
          content: Text(p.trip.isGroup
              ? tr('Вы вступили в группу. История придёт, когда рядом будет кто-то из группы или появится интернет.')
              : tr('Вы вступили. История — переписка, траты и план — придёт, когда рядом будет кто-то из участников или появится интернет.')),
        ));
      }
    } catch (e) {
      if (mounted) setState(() => _busy = false);
      messenger.showSnackBar(SnackBar(content: Text(trf('Не получилось вступить: {0}', [e]))));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final me = App.of(context).myName;
    if (p.trip.isDirect) return _direct(cs);
    final canJoin = _ready && !_exists && !_busy && (_new || _picked != null);
    final noPhone = p.members.where(_free).isNotEmpty;
    final limitHit = inviteJoinBlock(p, null) == 'limit'; // «Меня нет в списке» закрыт предлогом тарифа
    return Scaffold(
      appBar: AppBar(title: Text(tr('Присоединиться'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              contentPadding: const EdgeInsets.all(16),
              leading: CircleAvatar(radius: 26, backgroundColor: tripColor(p.trip.type), child: Icon(tripIcon(p.trip.type), color: Colors.white)),
              title: Text(p.trip.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 17)),
              subtitle: Text(p.trip.isGroup
                  ? trf('группа · {0}', [membersLabel(p.members.length)])
                  : trf('{0} · {1} · {2}', [tr(p.trip.type.label), dateRange(p.trip.start, p.trip.end), membersLabel(p.members.length)])),
            ),
          ),
          const SizedBox(height: 16),
          if (!_ready)
            const Center(child: CircularProgressIndicator())
          else if (_exists)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(p.trip.isGroup ? tr('Эта группа уже есть на телефоне.') : tr('Эта поездка уже есть на телефоне.')),
                  const SizedBox(height: 12),
                  FilledButton(
                    onPressed: () => Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => TripScreen(tripId: p.trip.id))),
                    child: Text(p.trip.isGroup ? tr('Открыть группу') : tr('Открыть поездку')),
                  ),
                ]),
              ),
            )
          else ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
              child: Text(p.trip.isGroup ? tr('Кто вы в этой группе?') : tr('Кто вы в этой поездке?'), style: TextStyle(fontWeight: FontWeight.w600, color: cs.onSurface)),
            ),
            if (noPhone)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                child: Text(_guess != null
                    ? trf('Вы — {0}? Нажмите на своё имя. Если организатор уже вписал вас, выберите себя, иначе траты разделятся на лишнего человека.', [p.members.firstWhere((m) => m.id == _guess).name])
                    : tr('Если организатор уже вписал вас — выберите себя, иначе траты разделятся на лишнего человека.'),
                    style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
              ),
            Card(
              child: Column(children: [
                for (final m in p.members)
                  ListTile(
                    enabled: _free(m),
                    leading: Avatar(m.name, size: 36),
                    title: Text(m.name),
                    subtitle: p.withPhone.contains(m.id)
                        ? Text(tr('уже в Roamly'))
                        : m.isChild
                            ? Text(p.asChild ? tr('ребёнок') : tr('ребёнок · вступает по QR «Ребёнок с телефоном»'))
                            : _guess == m.id
                                ? Text(tr('Вы — один из них?'), style: TextStyle(color: cs.primary))
                                : null,
                    trailing: !_free(m)
                        ? null
                        : (!_new && _picked == m.id)
                            ? Icon(Icons.check_circle, color: cs.primary)
                            : const Icon(Icons.radio_button_unchecked),
                    onTap: () => setState(() {
                      _picked = m.id;
                      _new = false;
                    }),
                  ),
                ListTile(
                  enabled: !limitHit,
                  leading: const CircleAvatar(radius: 18, child: Icon(Icons.person_add_alt, size: 18)),
                  title: Text(trf('Меня нет в списке — добавить «{0}»', [me])),
                  subtitle: Text(limitHit
                      ? trf('В беседе уже {0} — предел тарифа организатора', [phonesLabel(p.phones)])
                      : p.asChild ? tr('как ребёнка со своим телефоном') : tr('со своим кошельком')),
                  trailing: _new ? Icon(Icons.check_circle, color: cs.primary) : const Icon(Icons.radio_button_unchecked),
                  onTap: limitHit ? null : () => setState(() => _new = true),
                ),
              ]),
            ),
            const SizedBox(height: 12),
            Text(
              p.trip.isGroup
                  ? tr('Группа копируется на ваш телефон, интернет не нужен. Переписка и фото придут, когда рядом будет кто-то из группы или появится интернет.')
                  : tr('Поездка копируется на ваш телефон, интернет не нужен. Переписка, траты и план придут, когда рядом будет кто-то из участников или появится интернет.'),
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
          ],
        ],
      ),
      bottomNavigationBar: !_ready || _exists
          ? null
          : SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: canJoin ? _join : null,
                  child: Text(_new || _picked != null ? tr('Присоединиться') : tr('Выберите себя в списке')),
                ),
              ),
            ),
    );
  }

  /// Приглашение в личный чат: без списков и дат — просто «начать чат».
  Widget _direct(ColorScheme cs) {
    final who = p.inviterName.isEmpty ? tr('Вас') : p.inviterName;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Личный чат'))),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Avatar(who, size: 72),
            const SizedBox(height: 16),
            Text(p.inviterName.isEmpty ? tr('Вас приглашают в личный чат') : trf('{0} приглашает вас в личный чат', [who]),
                textAlign: TextAlign.center, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Text(tr('Сообщения и звонки. Рядом работает даже без интернета.'),
                textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
            const SizedBox(height: 24),
            if (!_ready)
              const CircularProgressIndicator()
            else
              FilledButton(
                style: FilledButton.styleFrom(minimumSize: const Size(240, 50)),
                onPressed: _busy ? null : (_exists ? () => Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => TripScreen(tripId: p.trip.id))) : _join),
                child: Text(_exists ? tr('Открыть чат') : (p.inviterName.isEmpty ? tr('Начать чат') : trf('Начать чат с {0}', [p.inviterName]))),
              ),
          ]),
        ),
      ),
    );
  }
}
