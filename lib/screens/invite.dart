import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:roamly/i18n.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../app_state.dart';
import '../data.dart';
import '../invite_code.dart';
import '../plural.dart';
import 'trip.dart';

/// QR приглашения: ссылка https://roamly.rest/j#… с данными поездки (камера без Roamly откроет страницу установки).
/// Отправить приглашение: системное «Поделиться» (WhatsApp, Telegram, SMS, почта — что есть на телефоне).
/// Возвращает false, если человек закрыл окно «Поделиться», ничего не отправив (если система это сообщает).
Future<bool> shareInvite(BuildContext context, String text, {String? hint}) async {
  if (hint != null) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(hint), duration: const Duration(seconds: 3)));
  }
  try {
    final r = await SharePlus.instance.share(ShareParams(text: text));
    return r.status != ShareResultStatus.dismissed;
  } catch (_) {
    return false;
  }
}

/// Сколько телефонов уже в беседе: участники с телефоном в Roamly (взрослые «по имени» и дети без телефона не считаются).
int phonesIn(TripBundle b) => b.members.where((m) => m.isMe || m.device != null).length;

/// Лимит телефонов, который кладём в приглашение (ТЗ 7). 0 — без лимита (личный чат, заметки).
/// Организатор знает свой тариф. Участник тариф организатора не знает: если телефонов уже больше бесплатного
/// лимита — у организатора Premium, иначе — лимит по своему тарифу.
Future<int> inviteLimit(AppState s, TripBundle b) async {
  if (!b.trip.isTrip && !b.trip.isGroup) return 0;
  final f = s.features;
  if (await s.repo.isOrganizer(b.trip.id)) return f.phoneLimit;
  return phonesIn(b) > f.freePhones ? f.premiumPhones : f.phoneLimit;
}

/// Лимит телефонов в беседе. null — можно добавлять; иначе — текст, почему нельзя.
/// [adding] — сколько телефонов добавляем.
Future<String?> phoneLimitBlock(AppState s, TripBundle b, {int adding = 1}) async {
  final limit = await inviteLimit(s, b);
  if (limit <= 0) return null;
  final phones = phonesIn(b);
  if (phones + adding <= limit) return null;
  return limitText(s, limit, phones);
}

String limitText(AppState s, int limit, int phones) => s.features.mePremium
    ? trf('В Premium — до {0} телефонов в поездке. Уже телефонов: {1}.', [limit, phones])
    : trf('В бесплатном тарифе — до {0} телефонов в поездке (уже телефонов: {1}). С Premium — до {2}. Premium выдаёт поддержка: «Помощь и о программе» → ID телефона.',
        [limit, phones, s.features.premiumPhones]);

class InviteScreen extends StatefulWidget {
  const InviteScreen({super.key, required this.tripId, this.afterCreate = false});
  final String tripId;

  /// Открыт сразу после создания: «Готово» ведёт в саму поездку, а не на главную.
  final bool afterCreate;
  @override
  State<InviteScreen> createState() => _InviteScreenState();
}

class _InviteScreenState extends State<InviteScreen> {
  TripBundle? _b;
  bool _child = false;
  String? _block;
  String? _organizer;
  int _limit = 0;
  bool _canInvite = true; // в поездке приглашает организатор или гид

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_b != null) return;
    final s = App.read(context);
    s.repo.bundle(widget.tripId).then((b) async {
      final block = await phoneLimitBlock(s, b);
      final org = b.trip.organizer ?? await s.repo.organizerDevice(b.trip.id);
      final limit = await inviteLimit(s, b);
      final canInvite = !b.trip.isTrip || await s.repo.isPrivileged(b.trip.id);
      if (mounted) {
        setState(() {
          _canInvite = canInvite;
          _b = b;
          _block = block;
          _organizer = org;
          _limit = limit;
        });
      }
    });
  }

  String _link(TripBundle b) => buildInviteWebLink(b, asChild: _child, organizer: _organizer, limit: _limit);

  void _done() {
    if (widget.afterCreate) {
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => TripScreen(tripId: widget.tripId)));
    } else {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = _b;
    final cs = Theme.of(context).colorScheme;
    final group = b?.trip.isGroup ?? false;
    final noPhone = b == null ? 0 : b.members.where((m) => !m.isMe && m.device == null && !m.isChild).length;
    return Scaffold(
      appBar: AppBar(title: Text(b == null ? tr('Пригласить') : (group ? tr('Пригласить в группу') : tr('Пригласить в поездку')))),
      body: b == null
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(24),
              children: [
                Text(trf('{0} · {1}', [b.trip.name, membersLabel(b.members.length)]),
                    textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant)),
                if (!_canInvite) ...[
                  const SizedBox(height: 24),
                  Icon(Icons.lock_outline, size: 48, color: cs.onSurfaceVariant),
                  const SizedBox(height: 12),
                  Text(tr('В поездку приглашает организатор или гид — от этого зависит предел телефонов по тарифу. Попросите его показать код или прислать ссылку.'),
                      textAlign: TextAlign.center, style: TextStyle(color: cs.onSurfaceVariant, height: 1.4)),
                  const SizedBox(height: 20),
                  OutlinedButton(
                    style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                    onPressed: _done,
                    child: Text(tr('Готово')),
                  ),
                ] else ...[
                if (_block != null) ...[
                  const SizedBox(height: 12),
                  Card(
                    color: cs.errorContainer,
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Text(_block!, style: TextStyle(color: cs.onErrorContainer)),
                        const SizedBox(height: 6),
                        Text(
                            noPhone > 0
                                ? tr('Новые люди вступить не смогут. Те, кто уже есть в списке без телефона, — смогут: пусть отсканируют код и выберут себя.')
                                : tr('Новые люди вступить не смогут.'),
                            style: TextStyle(fontSize: 12, color: cs.onErrorContainer)),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            icon: const Icon(Icons.copy, size: 18),
                            label: Text(tr('Скопировать ID телефона для поддержки')),
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: 'Roamly · ID ${App.read(context).repo.deviceId}'));
                              ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Скопировано'))));
                            },
                          ),
                        ),
                      ]),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                if (!group)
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
                      data: _link(b),
                      size: 230,
                      backgroundColor: Colors.white,
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                Text(
                    group
                        ? tr('Наведите на код камеру телефона или откройте Roamly → «Присоединиться». Нет приложения — откроется страница установки. Интернет для вступления не нужен: группа копируется прямо из кода.')
                        : tr('Наведите на код камеру телефона или откройте Roamly → «Присоединиться». Нет приложения — откроется страница установки. Интернет для вступления не нужен: поездка копируется прямо из кода.'),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: cs.onSurfaceVariant, height: 1.4)),
                const SizedBox(height: 20),
                FilledButton.icon(
                  style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                  icon: const Icon(Icons.share),
                  label: Text(tr('Отправить ссылку')),
                  onPressed: () {
                    final kind = group ? tr('группу') : (b.trip.isDirect ? tr('чат') : tr('поездку'));
                    shareInvite(context, trf('Приглашаю в {0} «{1}» в Roamly Rest. Открой ссылку — там и приложение, и приглашение: {2}', [kind, b.trip.name, _link(b)]));
                  },
                ),
                const SizedBox(height: 6),
                Text(tr('Ссылку можно отправить заранее, до поездки, — по ней вступят в любой момент. Не выкладывайте её в открытый доступ.'),
                    textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant)),
                const SizedBox(height: 16),
                OutlinedButton(
                  style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(46)),
                  onPressed: _done,
                  child: Text(widget.afterCreate ? (group ? tr('Открыть группу') : tr('Открыть поездку')) : tr('Готово')),
                ),
                ],
              ],
            ),
    );
  }
}
