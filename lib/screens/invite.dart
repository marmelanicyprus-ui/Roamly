import 'package:flutter/material.dart';
import 'package:roamly/i18n.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../app_state.dart';
import '../data.dart';
import '../invite_code.dart';

/// QR приглашения: ссылка roamly://join с данными поездки.
/// Отправить приглашение: системное «Поделиться» (WhatsApp, Telegram, SMS, почта — что есть на телефоне).
Future<void> shareInvite(BuildContext context, String text, {String? hint}) async {
  if (hint != null) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(hint), duration: const Duration(seconds: 3)));
  }
  await SharePlus.instance.share(ShareParams(text: text));
}

/// Лимит телефонов в поездке (ТЗ 7): проверяет телефон организатора по своему тарифу.
/// null — можно приглашать; иначе — текст, почему нельзя. [adding] — сколько людей добавляем.
Future<String?> phoneLimitBlock(AppState s, TripBundle b, {int adding = 1}) async {
  if (!b.trip.isTrip && b.trip.kind != 2) return null;
  if (!await s.repo.isOrganizer(b.trip.id)) return null;
  final phones = b.members.where((m) => !m.isChild || m.device != null).length;
  final limit = s.features.phoneLimit;
  if (phones + adding <= limit) return null;
  return s.features.mePremium
      ? trf('В Premium — до {0} телефонов в поездке. Уже {1}.', [limit, phones])
      : trf('В бесплатном тарифе — до {0} телефонов в поездке (уже {1}). С Premium — до {2}. Premium выдаётся в поддержке (меню → «Мой ID»).', [limit, phones, s.features.premiumPhones]);
}

class InviteScreen extends StatefulWidget {
  const InviteScreen({super.key, required this.tripId});
  final String tripId;
  @override
  State<InviteScreen> createState() => _InviteScreenState();
}

class _InviteScreenState extends State<InviteScreen> {
  TripBundle? _b;
  bool _child = false;
  String? _block;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_b != null) return;
    final s = App.read(context);
    s.repo.bundle(widget.tripId).then((b) async {
      final block = await phoneLimitBlock(s, b);
      if (mounted) {
        setState(() {
          _b = b;
          _block = block;
        });
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = _b;
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(b == null ? tr('Пригласить') : (b.trip.kind == 2 ? tr('Пригласить в группу') : tr('Пригласить в поездку')))),
      body: b == null
          ? const Center(child: CircularProgressIndicator())
          : _block != null
          ? Center(child: Padding(padding: const EdgeInsets.all(32), child: Text(_block!, textAlign: TextAlign.center)))
          : ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(trf('{0} · {1} участников', [b.trip.name, b.members.length]),
                    textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
                const SizedBox(height: 16),
                SegmentedButton<bool>(
                  segments: [
                    ButtonSegment(value: false, label: Text(tr('Участник'))),
                    ButtonSegment(value: true, label: Text(tr('Ребёнок с телефоном'))),
                  ],
                  selected: {_child},
                  showSelectedIcon: false,
                  onSelectionChanged: (s) => setState(() => _child = s.first),
                ),
                const SizedBox(height: 20),
                Center(
                  child: Container(
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: cs.outlineVariant),
                    ),
                    child: QrImageView(
                      data: buildInviteLink(b, asChild: _child),
                      size: 230,
                      backgroundColor: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text(tr('Новый участник открывает Roamly → «Присоединиться» и сканирует этот код. Интернет не нужен: поездка копируется прямо из кода.'),
                    textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant, height: 1.4)),
                const SizedBox(height: 20),
                FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  icon: const Icon(Icons.share),
                  label: Text(tr('Отправить ссылку')),
                  onPressed: () {
                    final kind = b.trip.kind == 2 ? tr('группу') : (b.trip.isDirect ? tr('чат') : tr('поездку'));
                    shareInvite(context, trf('Приглашаю в {0} «{1}» в Roamly offline. Открой ссылку — там и приложение, и приглашение: {2}',
                        [kind, b.trip.name, buildInviteWebLink(b, asChild: _child)]));
                  },
                ),
                const SizedBox(height: 6),
                Text(tr('Ссылку можно отправить заранее, до поездки, — по ней вступят в любой момент. Не выкладывайте её в открытый доступ.'),
                    textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                const SizedBox(height: 16),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                  onPressed: () => Navigator.pop(context),
                  child: Text(tr('Готово')),
                ),
              ],
            ),
    );
  }
}
