// Обмен рядом iPhone ↔ iPhone (Multipeer Connectivity). События: connected / lost / data.
import 'dart:async';

import 'package:flutter/services.dart';

class MultipeerEvent {
  final String type; // connected, lost, data
  final String peer;
  final Uint8List? data;
  MultipeerEvent(this.type, this.peer, this.data);
}

class Multipeer {
  static const _ch = MethodChannel('roamly_mp');
  static const _ev = EventChannel('roamly_mp/events');

  static Stream<MultipeerEvent> get events => _ev.receiveBroadcastStream().map((e) {
        final m = (e as Map).cast<String, Object?>();
        return MultipeerEvent(m['e'] as String? ?? '', m['peer'] as String? ?? '', m['data'] as Uint8List?);
      });

  static Future<bool> start(String device) async => await _ch.invokeMethod<bool>('start', {'device': device}) ?? false;
  static Future<void> stop() => _ch.invokeMethod('stop');
  static Future<void> browse(bool on) => _ch.invokeMethod('browse', {'on': on});
  static Future<bool> send(String peer, Uint8List data) async => await _ch.invokeMethod<bool>('send', {'peer': peer, 'data': data}) ?? false;
}
