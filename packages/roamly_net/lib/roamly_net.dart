// Какая сейчас сеть (Android): платная ли, роуминг, раздаю ли я сам, имя Wi‑Fi.
import 'package:flutter/services.dart';

class NetState {
  final bool online, wifi, cellular, metered, roaming, hotspot;
  final String? ssid;
  const NetState({this.online = false, this.wifi = false, this.cellular = false, this.metered = false, this.roaming = false, this.hotspot = false, this.ssid});
  static const unknown = NetState(online: true);
}

class RoamlyNet {
  static const _ch = MethodChannel('roamly_net');

  static Future<NetState> state() async {
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('state');
      if (m == null) return NetState.unknown;
      return NetState(
        online: m['online'] == true,
        wifi: m['wifi'] == true,
        cellular: m['cellular'] == true,
        metered: m['metered'] == true,
        roaming: m['roaming'] == true,
        hotspot: m['hotspot'] == true,
        ssid: m['ssid'] as String?,
      );
    } catch (_) {
      return NetState.unknown;
    }
  }

  /// Страна по мобильной сети и по SIM (ISO, строчными; пусто — неизвестно). iPhone и без SIM — пусто.
  static Future<({String net, String sim})> countries() async {
    try {
      final m = await _ch.invokeMapMethod<String, Object?>('country');
      return (net: '${m?['net'] ?? ''}'.toUpperCase(), sim: '${m?['sim'] ?? ''}'.toUpperCase());
    } catch (_) {
      return (net: '', sim: '');
    }
  }

  /// Запретить скриншоты экрана (FLAG_SECURE), пока открыт документ.
  static Future<void> secure(bool on) async {
    try {
      await _ch.invokeMethod('secure', {'on': on});
    } catch (_) {}
  }
}
