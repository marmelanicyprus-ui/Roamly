// «Предложить гиду» (1.1): план и точку сбора ведут гид и помощники; участник не упирается в кнопку,
// которая молча не работает, а предлагает — сообщение во «Важное» с кнопкой «Добавить» у гида и помощников.
// Данные предложения — в refId сообщения: planreq:<base64url json> или meetreq:<base64url json>.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:roamly/i18n.dart';

import '../app_state.dart';
import '../data.dart';
import '../screens/meeting.dart' show editMeeting;
import '../screens/plan_tab.dart' show addPlanDialog;

const _plan = 'planreq:', _meet = 'meetreq:';

bool isSuggestionRef(String? r) => r != null && (r.startsWith(_plan) || r.startsWith(_meet));

String _enc(Map<String, dynamic> m) => base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');

Map<String, dynamic>? _dec(String s) {
  try {
    return Map<String, dynamic>.from(jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(s)))) as Map);
  } catch (_) {
    return null;
  }
}

/// Данные предложения из refId: ('plan' | 'meet', данные).
(String, Map<String, dynamic>)? parseSuggestion(String? refId) {
  if (refId == null) return null;
  if (refId.startsWith(_plan)) return switch (_dec(refId.substring(_plan.length))) { final m? => ('plan', m), _ => null };
  if (refId.startsWith(_meet)) return switch (_dec(refId.substring(_meet.length))) { final m? => ('meet', m), _ => null };
  return null;
}

Future<void> _post(BuildContext context, TripBundle b, String text, String refId) async {
  final s = App.read(context);
  // текст уходит другим — по-русски, без перевода (как системные строки чата)
  await s.repo.sendText(Message(
    id: newId(),
    tripId: b.trip.id,
    authorId: b.me?.id,
    kind: MsgKind.text,
    text: text,
    refId: refId,
    created: DateTime.now(),
    channel: 1,
  ));
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Предложение отправлено гиду и помощникам во «Важное»'))));
  }
}

/// Предложить пункт плана. [day] — день, [hm] — «ЧЧ:ММ» (как видит пользователь, в поясе поездки).
Future<void> suggestPlan(BuildContext context, TripBundle b,
    {required String title, DateTime? day, String? hm, double? lat, double? lng, String note = '', String link = ''}) async {
  final when = day == null ? '' : ' — ${DateFormat('d MMMM', 'ru').format(day)}${hm == null ? '' : ', $hm'}';
  await _post(
    context,
    b,
    '💡 Предлагаю в план: $title$when${note.isEmpty ? '' : '\n$note'}',
    _plan +
        _enc({
          't': title,
          if (day != null) 'd': DateTime(day.year, day.month, day.day).millisecondsSinceEpoch,
          if (hm != null) 'hm': hm,
          if (lat != null) 'lat': lat,
          if (lng != null) 'lng': lng,
          if (note.isNotEmpty) 'n': note,
          if (link.isNotEmpty) 'l': link,
        }),
  );
}

/// Предложить точку сбора: место, время, [at] — момент сбора (мс).
Future<void> suggestMeeting(BuildContext context, TripBundle b, {required String text, required String hm, int at = 0, double? lat, double? lng}) async {
  final day = at > 0 ? DateFormat('d MMMM', 'ru').format(DateTime.fromMillisecondsSinceEpoch(at)) : '';
  await _post(
    context,
    b,
    '📍 Предлагаю точку сбора: $text${day.isEmpty ? '' : ', $day'} $hm',
    _meet + _enc({'t': text, 'hm': hm, if (at > 0) 'at': at, if (lat != null) 'lat': lat, if (lng != null) 'lng': lng}),
  );
}

/// Кнопка в пузыре предложения: у гида и помощников — «Добавить в план» / «Поставить точку сбора».
class SuggestionAction extends StatefulWidget {
  const SuggestionAction({super.key, required this.b, required this.refId});
  final TripBundle b;
  final String refId;
  @override
  State<SuggestionAction> createState() => _SuggestionActionState();
}

class _SuggestionActionState extends State<SuggestionAction> {
  bool _staff = false;
  bool _done = false; // уже добавлено (на этом телефоне): второй раз не предлагаем

  String get _key => 'sugg_done:${widget.b.trip.id}:${widget.refId.hashCode}';

  @override
  void initState() {
    super.initState();
    final repo = App.read(context).repo;
    repo.isPrivileged(widget.b.trip.id).then((v) async {
      final done = await repo.getSetting(_key) == '1';
      if (mounted) {
        setState(() {
          _staff = v;
          _done = done;
        });
      }
    });
  }

  Future<void> _markDone() async {
    await App.read(context).repo.setSetting(_key, '1');
    if (mounted) setState(() => _done = true);
  }

  @override
  Widget build(BuildContext context) {
    final sg = parseSuggestion(widget.refId);
    if (sg == null || !_staff) return const SizedBox.shrink();
    final (kind, d) = sg;
    if (_done) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(Icons.check_circle_outline, size: 18, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 6),
          Text(kind == 'plan' ? tr('Добавлено в план') : tr('Точка сбора поставлена'), style: const TextStyle(fontSize: 13)),
        ]),
      );
    }
    return TextButton.icon(
      style: TextButton.styleFrom(padding: EdgeInsets.zero, visualDensity: VisualDensity.compact),
      icon: Icon(kind == 'plan' ? Icons.event_available : Icons.flag_outlined, size: 18),
      label: Text(kind == 'plan' ? tr('Добавить в план') : tr('Поставить точку сбора')),
      onPressed: () async {
        final lat = (d['lat'] as num?)?.toDouble(), lng = (d['lng'] as num?)?.toDouble();
        final repo = App.read(context).repo;
        if (kind == 'plan') {
          final day = (d['d'] as num?)?.toInt();
          final added = await addPlanDialog(context, widget.b,
              day: day == null ? null : DateTime.fromMillisecondsSinceEpoch(day),
              title: '${d['t'] ?? ''}',
              hm: d['hm'] as String?,
              lat: lat,
              lng: lng,
              note: '${d['n'] ?? ''}',
              link: '${d['l'] ?? ''}');
          if (added && mounted) await _markDone();
        } else {
          await editMeeting(context, widget.b,
              text: '${d['t'] ?? ''}', hm: d['hm'] as String?, at: (d['at'] as num?)?.toInt(), lat: lat, lng: lng);
          // точка поставлена — в поездке теперь тот же текст
          final t = (await repo.bundle(widget.b.trip.id)).trip;
          if (mounted && t.meetingText == '${d['t'] ?? ''}') await _markDone();
        }
      },
    );
  }
}
