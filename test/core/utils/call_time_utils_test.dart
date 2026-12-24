import 'package:astro_astrologer/core/utils/call_time_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('CallTimeUtils (astro_astrologer)', () {
    test('parses explicit UTC ISO timestamp without negative shift', () {
      final now = DateTime.utc(2026, 12, 24, 9, 30, 0).toLocal();
      final startedAt = CallTimeUtils.parseServerTimestamp(
        '2026-12-24T09:28:06.000000Z',
        now: now,
      );

      expect(startedAt, isNotNull);
      expect(
        CallTimeUtils.computeElapsedSeconds(startedAt, now: now),
        114,
      );
      expect(CallTimeUtils.formatDuration(114), '01:54');
    });

    test('prevents naive local Y-m-d H:i:s timestamp from producing negative elapsed', () {
      final localNow = DateTime(2026, 12, 24, 15, 0, 0);
      final startedAt = CallTimeUtils.parseServerTimestamp(
        '2026-12-24 14:58:06',
        now: localNow,
      );

      expect(startedAt, isNotNull);
      final elapsed = CallTimeUtils.computeElapsedSeconds(
        startedAt,
        now: localNow,
      );
      expect(elapsed, 114);
      expect(CallTimeUtils.formatDuration(elapsed), '01:54');
    });

    test('handles slight clock skew without jumping hours or going negative', () {
      final localNow = DateTime(2026, 12, 24, 15, 0, 0);
      final startedAt = CallTimeUtils.parseServerTimestamp(
        '2026-12-24 15:02:00',
        now: localNow,
      );

      expect(startedAt, isNotNull);
      final elapsed = CallTimeUtils.computeElapsedSeconds(
        startedAt,
        fallbackSeconds: 45,
        now: localNow,
      );
      expect(elapsed, 45);
      final safeStart = CallTimeUtils.safeStartedAt(
        startedAt,
        fallbackSeconds: 45,
        now: localNow,
      );
      expect(safeStart.isAfter(localNow), isFalse);
      expect(localNow.difference(safeStart).inSeconds, 45);
    });

    test('formatDuration clamps negative inputs to 00:00', () {
      expect(CallTimeUtils.formatDuration(-19686), '00:00');
      expect(CallTimeUtils.formatDuration(-1), '00:00');
      expect(CallTimeUtils.formatDuration(0), '00:00');
      expect(CallTimeUtils.formatDuration(114), '01:54');
    });
  });
}
