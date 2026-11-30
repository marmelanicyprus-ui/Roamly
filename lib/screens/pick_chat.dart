// Выбор беседы: куда переслать сообщение или заметку.
import 'package:roamly/i18n.dart';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../data.dart';
import '../theme.dart';

class ChatChoice {
  final Trip trip;
  final String title;
  final String? device; // для аватарки личного чата
  ChatChoice(this.trip, this.title, this.device);
}

/// Все беседы этого телефона (кроме архивных) с понятными названиями.
Future<List<ChatChoice>> listChats(Repo repo, {String? except}) async {
  final out = <ChatChoice>[];
  for (final t in await repo.trips()) {
    if (t.id == except || t.archived) continue;
    if (t.isDirect) {
      final b = await repo.bundle(t.id);
      final peer = b.members.where((m) => !m.isMe).firstOrNull;
      out.add(ChatChoice(t, peer?.name ?? t.name, peer?.device));
    } else {
      out.add(ChatChoice(t, t.name, null));
    }
  }
  out.sort((a, b) => a.trip.kind == 3 ? -1 : b.trip.kind == 3 ? 1 : a.title.toLowerCase().compareTo(b.title.toLowerCase()));
  return out;
}

final Map<String, MemoryImage> _tripImages = {};

Widget chatIcon(Trip t, String title, {String? device, double size = 40}) {
  if (t.isDirect) return Avatar(title, size: size, device: device);
  final av = t.avatar;
  if (av != null && av.isNotEmpty) {
    final key = '${t.id}:${av.length}:${av.hashCode}';
    final img = _tripImages[key] ??= MemoryImage(base64Decode(av));
    return CircleAvatar(radius: size / 2, backgroundImage: img);
  }
  final (IconData icon, Color color) = switch (t.kind) {
    2 => (Icons.groups_2_outlined, Color(0xFF7C3AED)),
    3 => (Icons.bookmark_outline, accentLight),
    _ => (tripIcon(t.type), tripColor(t.type)),
  };
  return CircleAvatar(radius: size / 2, backgroundColor: color, child: Icon(icon, color: Colors.white, size: size * 0.5));
}

/// Показать список бесед; вернёт выбранную (null — отмена).
Future<Trip?> pickChat(BuildContext context, {String? except, String title = 'Переслать в…'}) async {
  final repo = App.read(context).repo;
  final list = await listChats(repo, except: except);
  if (!context.mounted) return null;
  return showModalBottomSheet<Trip>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (ctx) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      builder: (ctx, sc) => ListView(controller: sc, children: [
        ListTile(title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600))),
        for (final c in list)
          ListTile(
            leading: chatIcon(c.trip, c.title, device: c.device),
            title: Text(c.title),
            subtitle: Text(switch (c.trip.kind) { 1 => tr('личный чат'), 2 => tr('группа'), 3 => tr('только вы'), _ => tr('поездка') }),
            onTap: () => Navigator.pop(ctx, c.trip),
          ),
        if (list.isEmpty) ListTile(title: Text(tr('Других бесед пока нет'))),
      ]),
    ),
  );
}
