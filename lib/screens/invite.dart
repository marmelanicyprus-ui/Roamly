import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_state.dart';
import '../data.dart';
import '../invite_code.dart';

/// QR приглашения: ссылка roamly://join с данными поездки.
/// Лимит телефонов в поездке (ТЗ 7): проверяет телефон организатора по своему тарифу.
/// null — можно приглашать; иначе — текст, почему нельзя. [adding] — сколько людей добавляем.
Future<String?> phoneLimitBlock(AppState s, TripBundle b, {int adding = 1}) async {
  if (!b.trip.isTrip && b.trip.kind != 2) return null;
  if (!await s.repo.isOrganizer(b.trip.id)) return null;
  final phones = b.members.where((m) => !m.isChild || m.device != null).length;
  final limit = s.features.phoneLimit;
  if (phones + adding <= limit) return null;
  return s.features.mePremium
      ? 'В Premium — до $limit телефонов в поездке. Уже $phones.'
      : 'В бесплатном тарифе — до $limit телефонов в поездке (уже $phones). '
          'С Premium — до ${s.features.premiumPhones}. Premium выдаётся в поддержке (меню → «Мой ID»).';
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
      appBar: AppBar(title: const Text('Пригласить в поездку')),
      body: b == null
          ? const Center(child: CircularProgressIndicator())
          : _block != null
          ? Center(child: Padding(padding: const EdgeInsets.all(32), child: Text(_block!, textAlign: TextAlign.center)))
          : ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text('${b.trip.name} · ${b.members.length} участников',
                    textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
                const SizedBox(height: 16),
                SegmentedButton<bool>(
                  segments: const [
                    ButtonSegment(value: false, label: Text('Участник')),
                    ButtonSegment(value: true, label: Text('Ребёнок с телефоном')),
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
                Text('Новый участник открывает Roamly → «Присоединиться» и сканирует этот код. Интернет не нужен: поездка копируется прямо из кода.',
                    textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant, height: 1.4)),
                const SizedBox(height: 24),
                FilledButton(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Готово'),
                ),
              ],
            ),
    );
  }
}
