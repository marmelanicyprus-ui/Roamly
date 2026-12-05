// 1.2.3: время точки сбора считается в поясе поездки, а не телефона.
import 'package:flutter_test/flutter_test.dart';
import 'package:roamly/data.dart';
import 'package:roamly/org/org.dart';
import 'package:roamly/screens/meeting.dart';

void main() {
  test('сбор «09:00» — в поясе поездки, даже если телефон в другом поясе', () {
    final here = DateTime.now().timeZoneOffset.inSeconds;
    final tz = TripTz(name: 'UTC+X', off: here + 5 * 3600);
    final d = DateTime(2027, 1, 8);
    final at = tripMoment(tz, d, '09:00'); // 09:00 по поездке = 04:00 по телефону
    final t = Trip(id: 't', name: 'x', type: TripType.hike, start: d, end: d.add(const Duration(days: 3)), created: d)
      ..meetingText = 'Причал'
      ..meetingTime = '09:00'
      ..meetingUntil = at + 3600 * 1000;
    expect(meetingAt(t, tz)!.millisecondsSinceEpoch, at);
    expect(DateTime.fromMillisecondsSinceEpoch(at).hour, 4);
    expect(hhmm(tripWallClock(tz, meetingAt(t, tz)!)), '09:00');
    // пояс неизвестен — по часам телефона, как раньше
    final t2 = Trip(id: 't2', name: 'x', type: TripType.hike, start: d, end: d, created: d)
      ..meetingTime = '09:00'
      ..meetingUntil = DateTime(2027, 1, 8, 10).millisecondsSinceEpoch;
    expect(meetingAt(t2), DateTime(2027, 1, 8, 9));
  });
}
