/// Shared call timestamp parsing and duration formatting helpers.
///
/// Normalizes ISO-8601 UTC timestamps (`Z` / explicit offset) as well as naive
/// server timestamps (`Y-m-d H:i:s` serialized in `Asia/Kolkata`), while
/// guaranteeing elapsed call durations are never negative.
class CallTimeUtils {
  static const Duration _futureSkewTolerance = Duration(seconds: 30);
  static const Duration _timezoneOffsetThreshold = Duration(minutes: 30);
  static const Duration _istOffset = Duration(hours: 5, minutes: 30);

  /// Parses [input] into a local [DateTime].
  ///
  /// Avoids shifting naive server timestamps into the future relative to [now].
  static DateTime? parseServerTimestamp(dynamic input, {DateTime? now}) {
    if (input == null) return null;
    if (input is DateTime) return input.toLocal();

    final raw = input.toString().trim();
    if (raw.isEmpty) return null;

    final isoCandidate = raw.replaceAll(' ', 'T');
    final hasExplicitZone = RegExp(
      r'(Z|[+-]\d{2}:?\d{2})$',
      caseSensitive: false,
    ).hasMatch(isoCandidate);

    if (hasExplicitZone) {
      return DateTime.tryParse(isoCandidate)?.toLocal();
    }

    final refNow = (now ?? DateTime.now()).toLocal();
    final maxAllowed = refNow.add(_futureSkewTolerance);

    final localParsed = DateTime.tryParse(isoCandidate);
    if (localParsed != null && !localParsed.isAfter(maxAllowed)) {
      return localParsed;
    }

    // Only attempt timezone reinterpretation if the parsed timestamp looks far
    // enough in the future to reflect a timezone mismatch rather than slight
    // client/server clock skew.
    if (localParsed != null &&
        localParsed.difference(refNow) > _timezoneOffsetThreshold) {
      final utcParsed = DateTime.tryParse('${isoCandidate}Z')?.toLocal();
      if (utcParsed != null && !utcParsed.isAfter(maxAllowed)) {
        return utcParsed;
      }

      final asIstUtc = DateTime.utc(
        localParsed.year,
        localParsed.month,
        localParsed.day,
        localParsed.hour,
        localParsed.minute,
        localParsed.second,
        localParsed.millisecond,
        localParsed.microsecond,
      ).subtract(_istOffset);
      final istToLocal = asIstUtc.toLocal();
      if (!istToLocal.isAfter(maxAllowed)) {
        return istToLocal;
      }

      final offsetAdjusted = localParsed.subtract(refNow.timeZoneOffset);
      if (!offsetAdjusted.isAfter(maxAllowed)) {
        return offsetAdjusted;
      }
    }

    return localParsed ?? DateTime.tryParse('${isoCandidate}Z')?.toLocal();
  }

  /// Computes non-negative elapsed seconds from [startedAt] to [now].
  static int computeElapsedSeconds(
    DateTime? startedAt, {
    int fallbackSeconds = 0,
    DateTime? now,
  }) {
    final safeFallback = fallbackSeconds < 0 ? 0 : fallbackSeconds;
    if (startedAt == null) return safeFallback;

    final refNow = (now ?? DateTime.now()).toLocal();
    final diff = refNow.difference(startedAt.toLocal()).inSeconds;
    if (diff < 0) return safeFallback;
    return diff;
  }

  /// Returns a non-future local [DateTime] for timers and chronometers.
  static DateTime safeStartedAt(
    DateTime? startedAt, {
    int fallbackSeconds = 0,
    DateTime? now,
  }) {
    final refNow = (now ?? DateTime.now()).toLocal();
    final safeFallback = fallbackSeconds < 0 ? 0 : fallbackSeconds;
    if (startedAt == null) {
      return refNow.subtract(Duration(seconds: safeFallback));
    }
    final localStart = startedAt.toLocal();
    if (localStart.isAfter(refNow)) {
      return refNow.subtract(Duration(seconds: safeFallback));
    }
    return localStart;
  }

  /// Formats [totalSeconds] as `MM:SS`, clamping negative values to `00:00`.
  static String formatDuration(int totalSeconds) {
    final safe = totalSeconds < 0 ? 0 : totalSeconds;
    final minutes = (safe ~/ 60).toString().padLeft(2, '0');
    final seconds = (safe % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }
}
