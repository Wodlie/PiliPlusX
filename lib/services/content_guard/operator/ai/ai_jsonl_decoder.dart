/// Turns a raw incremental text stream into validated [AiRowVerdict] rows.
///
/// Pure Dart, and the only place chunking is understood: the transport hands
/// over arbitrary slices (one JSON object may arrive split across N chunks, one
/// chunk may carry several objects), and everything else in the judging path
/// only ever sees complete, validated rows.
///
/// ## Why a line protocol at all
///
/// The request asks for one JSON object per line, so a newline is the only
/// framing the decoder can trust. It never inspects braces, never accumulates
/// the whole response and never re-emits raw model text.
///
/// ## Failure policy
///
/// Every malformed input is *skipped*, never thrown and never logged: a broken
/// line, an unmapped row id, a duplicate row id and an unknown category all end
/// as "no verdict for that row", which the caller treats as unresolved (never
/// as a pass). A transport error is the one thing forwarded, because the
/// operator turns it into an explicit failure instead of a silent allow.
library;

import 'dart:async';
import 'dart:convert';

import 'package:PiliPlus/services/content_guard/operator/ai/ai_verdict.dart';

/// Decodes a JSONL stream of verdict rows.
final class AiJsonlDecoder {
  const AiJsonlDecoder({this.maxLineChars = 8192});

  /// Longest single line this decoder will buffer, in characters.
  ///
  /// A model that forgets a newline would otherwise grow the buffer until the
  /// response ends. Past this limit the line is abandoned unread and the
  /// decoder waits for the next newline, so one runaway object can never cost
  /// more memory than [maxLineChars] and cannot corrupt later rows.
  final int maxLineChars;

  /// Consumes [chunks] and emits one [AiRowVerdict] per accepted row.
  ///
  /// Only [expectedRowIds] are ever bound: a verdict carrying any other id is
  /// dropped instead of reinterpreted, so model output can never address a row
  /// this batch did not create. The first accepted verdict for a row wins; a
  /// later duplicate is ignored.
  ///
  /// Single-subscription. Cancelling the returned stream stops the source and
  /// suppresses every later emit.
  Stream<AiRowVerdict> decode(
    Stream<String> chunks, {
    required Set<String> expectedRowIds,
  }) {
    final StringBuffer partial = StringBuffer();
    var partialChars = 0;

    /// Set while the current (oversized) line is being skipped up to the next
    /// newline.
    var discardingLine = false;
    final Set<String> accepted = <String>{};
    StreamSubscription<String>? subscription;
    var cancelled = false;

    late final StreamController<AiRowVerdict> controller;

    void resetPartial() {
      partial.clear();
      partialChars = 0;
    }

    void accept(String line) {
      if (cancelled || controller.isClosed) return;
      final String trimmed = line.trim();
      if (trimmed.isEmpty) return;
      // Models habitually wrap the payload in a markdown fence; the fence lines
      // are transport noise, not rows.
      if (trimmed.startsWith('```')) return;

      Object? decoded;
      try {
        decoded = jsonDecode(trimmed);
      } on Object {
        // Malformed input is skipped, never thrown: one bad line must not abort
        // a batch that still contains good rows.
        return;
      }
      if (decoded is! Map<String, dynamic>) return;

      final String? rowId =
          _readString(decoded, 'rowId') ?? _readString(decoded, 'row_id');
      if (rowId == null || !expectedRowIds.contains(rowId)) return;
      if (!accepted.contains(rowId)) {
        final AiVerdict? verdict = aiVerdictByWireName(
          _readString(decoded, 'verdict'),
        );
        final AiConfidence? confidence = aiConfidenceByWireName(
          _readString(decoded, 'confidence'),
        );
        // A row without a mapped verdict or confidence is not a verdict at all:
        // defaulting either would invent a judgement the model never made.
        if (verdict != null && confidence != null) {
          final AiRowVerdict? rowVerdict = AiRowVerdict.create(
            rowId: rowId,
            verdict: verdict,
            confidence: confidence,
            category: _readString(decoded, 'category'),
            reason: _readString(decoded, 'reason'),
          );
          if (rowVerdict != null) {
            accepted.add(rowId);
            controller.add(rowVerdict);
          }
        }
      }
    }

    /// Consumes the text before one newline and, when it is a complete line,
    /// parses it. The newline itself is the only framing signal.
    void finishLine(String segment) {
      if (discardingLine) {
        discardingLine = false;
        resetPartial();
        return;
      }
      partial.write(segment);
      partialChars += segment.length;
      if (partialChars > maxLineChars) {
        resetPartial();
        return;
      }
      final String line = partial.toString();
      resetPartial();
      accept(line);
    }

    /// Buffers text that has no newline after it yet.
    void appendTail(String tail) {
      if (discardingLine || tail.isEmpty) return;
      partial.write(tail);
      partialChars += tail.length;
      if (partialChars > maxLineChars) {
        resetPartial();
        discardingLine = true;
      }
    }

    void feed(String chunk) {
      if (cancelled || controller.isClosed) return;
      var start = 0;
      while (true) {
        final int newlineAt = chunk.indexOf('\n', start);
        if (newlineAt < 0) break;
        finishLine(chunk.substring(start, newlineAt));
        start = newlineAt + 1;
      }
      appendTail(chunk.substring(start));
    }

    /// A stream can end without a trailing newline; the leftover is a line too,
    /// and is parsed exactly once.
    void flushPartial() {
      if (discardingLine || partialChars == 0) {
        resetPartial();
        return;
      }
      final String line = partial.toString();
      resetPartial();
      accept(line);
    }

    controller = StreamController<AiRowVerdict>(
      onListen: () {
        subscription = chunks.listen(
          feed,
          onError: (Object error, StackTrace stackTrace) {
            if (cancelled || controller.isClosed) return;
            controller.addError(error, stackTrace);
            controller.close();
          },
          onDone: () {
            if (cancelled || controller.isClosed) return;
            flushPartial();
            controller.close();
          },
          cancelOnError: true,
        );
      },
      onPause: () {
        subscription?.pause();
      },
      onResume: () {
        subscription?.resume();
      },
      onCancel: () async {
        cancelled = true;
        await subscription?.cancel();
      },
    );

    return controller.stream;
  }

  /// Reads [key] as a string, or null when it is missing or not a string.
  ///
  /// Optional fields (category, reason) degrade to null on a type mismatch; a
  /// required one (rowId, verdict, confidence) rejects the row, which is what
  /// keeps a half-parsed object from becoming an invented judgement.
  static String? _readString(Map<String, dynamic> row, String key) {
    final Object? value = row[key];
    return value is String ? value : null;
  }
}
