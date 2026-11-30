import 'package:roamly/i18n.dart';
import 'package:flutter/material.dart';

/// Чек-лист «Подготовить к роумингу». Автоматическая загрузка — в следующих сборках.
class RoamingPrepScreen extends StatefulWidget {
  const RoamingPrepScreen({super.key});
  @override
  State<RoamingPrepScreen> createState() => _RoamingPrepScreenState();
}

class _RoamingPrepScreenState extends State<RoamingPrepScreen> {
  final _done = <int>{};
  static final _items = [
    (tr('Офлайн-карта региона'), tr('загрузка карт — в следующей сборке')),
    (tr('Брони и билеты'), tr('добавьте их в план поездки')),
    (tr('Курсы валют'), tr('пока вводятся вручную в трате')),
    (tr('Участники и контакты'), tr('добавлены в поездку')),
    (tr('Номера экстренных служб'), tr('в Европе — 112')),
    (tr('Медкарта телефона'), tr('Medical ID / «Экстренная информация» в настройках телефона')),
    (tr('Спутниковый SOS'), tr('проверьте, есть ли он на вашем телефоне')),
  ];

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Подготовить к роумингу'))),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Row(children: [
                SizedBox(
                  width: 56,
                  height: 56,
                  child: CircularProgressIndicator(value: _done.length / _items.length, strokeWidth: 6, backgroundColor: cs.surfaceContainerHighest),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(trf('Готово {0} из {1}', [_done.length, _items.length]),
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                ),
              ]),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            child: Column(children: [
              for (var i = 0; i < _items.length; i++)
                CheckboxListTile(
                  value: _done.contains(i),
                  onChanged: (v) => setState(() => v == true ? _done.add(i) : _done.remove(i)),
                  title: Text(_items[i].$1),
                  subtitle: Text(_items[i].$2),
                ),
            ]),
          ),
        ],
      ),
    );
  }
}
