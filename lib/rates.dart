// Курсы валют (ТЗ 6.3): курс дня ЕЦБ через наш сервер; без интернета — последний известный (kv `rates`).
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'data.dart';
import 'sync/server_sync.dart' show serverHost;

class Rates {
  Rates(this.repo);
  final Repo repo;
  Map<String, double> _eur = {}; // 1 EUR = x валюты
  String date = '';

  Future<void> load() async {
    final j = await repo.getJson('rates');
    if (j is Map) _set(j);
  }

  void _set(Map j) {
    date = '${j['date'] ?? ''}';
    _eur = {'EUR': 1.0, for (final e in ((j['rates'] as Map?) ?? const {}).entries) '${e.key}': (e.value as num).toDouble()};
  }

  /// Обновить с сервера (раз в 12 ч сервер берёт курсы ЕЦБ).
  Future<void> refresh() async {
    try {
      final r = await http.get(Uri.https(serverHost, '/rates')).timeout(const Duration(seconds: 10));
      if (r.statusCode != 200) return;
      final j = jsonDecode(r.body) as Map;
      if ((j['rates'] as Map?)?.isEmpty ?? true) return;
      await repo.setJson('rates', j);
      _set(j);
    } catch (_) {}
  }

  /// Коды всех валют, для которых известны курсы.
  List<String> get codes => _eur.keys.toList()..sort();

  /// Сколько единиц [to] за 1 [from]; null — курса нет.
  double? rate(String from, String to) {
    if (from == to) return 1;
    final f = _eur[from], t = _eur[to];
    if (f == null || t == null || f == 0) return null;
    return t / f;
  }
}
