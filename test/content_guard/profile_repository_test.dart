import 'dart:convert';
import 'dart:io';

import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/services/content_guard/storage/storage_id_codec.dart';
import 'package:flutter_test/flutter_test.dart';

/// Map-backed [KeyValueStore] that counts writes and deletes.
///
/// The counters are what makes "this call touched nothing" testable: a refused
/// edit has to be observable as an absence of writes, not merely as an
/// unchanged value.
final class _CountingStore implements KeyValueStore {
  _CountingStore([Map<String, Object?>? initial]) {
    if (initial != null) {
      values.addAll(initial);
    }
  }

  final Map<String, Object?> values = <String, Object?>{};
  int puts = 0;
  int deletes = 0;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    puts++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    deletes++;
    values.remove(key);
  }

  @override
  Iterable<String> keys() => values.keys.toList(growable: false);

  @override
  bool containsKey(String key) => values.containsKey(key);
}

/// A clock a test can move. Pass `clock.call` as the repository's `nowMs`.
final class _MutableClock {
  _MutableClock(this.value);

  int value;

  int call() => value;

  void advanceDays(int days) {
    value += days * Duration.millisecondsPerDay;
  }
}

/// One logged-in account, built from a mid alone so no credential material
/// exists anywhere in the fixture.
AccountScope _accountOf(int mid) {
  final durable = AccountScope.durableIdOfMid(mid)!;
  return AccountScope(id: durable, isGuest: false, durableId: durable);
}

final AccountScope _accountA = _accountOf(1001);
final AccountScope _accountB = _accountOf(2002);

const int _t0 = 1700000000000;
const int _day = Duration.millisecondsPerDay;

/// Repeats [unit] [count] times. Dart has no `*` on `String`, and every fixture
/// here needs a sentence of an exact rune length.
String _repeat(String unit, int count) =>
    List<String>.filled(count, unit).join();

ProfileRepository _repo(
  KeyValueStore store, {
  AccountScope? account,
  int Function()? nowMs,
  int maxAtoms = ProfileRepository.defaultMaxAtoms,
  int halfLifeDays = ProfileAtom.defaultHalfLifeDays,
}) => ProfileRepository(
  store: store,
  account: account ?? _accountA,
  nowMs: nowMs ?? () => _t0,
  maxAtoms: maxAtoms,
  halfLifeDays: halfLifeDays,
);

/// The storage key of one atom id, spelled the way the layer spells it.
String _keyOf(String id, {AccountScope? account}) =>
    ContentGuardStorageKeys.entry(
      ProfileRepository.domain,
      (account ?? _accountA).durableId,
      StorageIdCodec.encode(id),
    );

/// A well-formed stored value, so a test can seed rows the API cannot produce.
String _jsonOf({
  required String id,
  required String text,
  ProfilePolarity polarity = ProfilePolarity.against,
  FeedbackKind sourceKind = FeedbackKind.dislike,
  int createdAtMs = _t0,
  int lastSeenMs = _t0,
  int hits = 1,
  bool enabled = true,
  int schemaVersion = ProfileAtom.schemaVersion,
}) => jsonEncode(<String, Object?>{
  ProfileAtom.schemaVersionField: schemaVersion,
  'id': id,
  'text': text,
  'polarity': polarity.wireName,
  'sourceKind': sourceKind.name,
  'createdAtMs': createdAtMs,
  'lastSeenMs': lastSeenMs,
  'hits': hits,
  'enabled': enabled,
});

/// Every import line of a source file, so acceptance 1 is checked from the tree
/// rather than asserted in prose.
List<String> _importsOf(String path) {
  return <String>[
    for (final line in File(path).readAsLinesSync())
      if (line.trimLeft().startsWith('import ')) line.trim(),
  ];
}

void main() {
  group('import audit (acceptance 1)', () {
    const String atomPath =
        'lib/services/content_guard/feedback/profile_atom.dart';
    const String repoPath =
        'lib/services/content_guard/feedback/profile_repository.dart';

    test('both libraries are pure Dart and print-free', () {
      for (final path in <String>[atomPath, repoPath]) {
        final imports = _importsOf(path);
        expect(imports, isNotEmpty, reason: path);
        for (final line in imports) {
          for (final banned in <String>[
            'dart:ui',
            'package:flutter',
            'package:get',
            'hive',
            'dio',
            'grpc',
            'package:intl',
          ]) {
            expect(
              line.contains(banned),
              isFalse,
              reason: path + ' -> ' + line,
            );
          }
          expect(line.startsWith('import'), isTrue, reason: line);
        }
        expect(File(path).readAsStringSync().contains('print('), isFalse);
      }
    });

    test(
      'profile_atom.dart imports only dart:math, dart:convert, feedback',
      () {
        expect(_importsOf(atomPath), <String>[
          "import 'dart:convert';",
          "import 'dart:math';",
          "import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';",
        ]);
      },
    );

    test('profile_repository.dart imports only pure-Dart dependencies', () {
      final imports = _importsOf(repoPath);
      const Set<String> allowed = <String>{
        "import 'dart:convert';",
        "import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart';",
        "import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart';",
        "import 'package:PiliPlus/services/content_guard/model/account_scope.dart';",
        "import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';",
        "import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';",
        "import 'package:PiliPlus/services/content_guard/storage/storage_id_codec.dart';",
      };
      for (final line in imports) {
        expect(allowed.contains(line), isTrue, reason: line);
      }
    });
  });

  group('ProfilePolarity', () {
    test('wire names are stable and byWireName rejects everything else', () {
      expect(ProfilePolarity.against.wireName, 'against');
      expect(ProfilePolarity.inFavor.wireName, 'inFavor');
      expect(ProfilePolarity.byWireName('against'), ProfilePolarity.against);
      expect(ProfilePolarity.byWireName('inFavor'), ProfilePolarity.inFavor);
      // 'for' is a Dart keyword, so it can never be a value or a wire name.
      expect(ProfilePolarity.byWireName('for'), isNull);
      expect(ProfilePolarity.byWireName(null), isNull);
      expect(ProfilePolarity.byWireName(''), isNull);
      expect(ProfilePolarity.values.length, 2);
    });
  });

  group('normalize', () {
    test('collapses whitespace runs and trims', () {
      expect(ProfileRepository.normalize('  a \t\n  b  '), 'a b');
      expect(ProfileRepository.normalize('\n\n'), '');
      expect(
        ProfileAtom.canonicalText('a  b'),
        ProfileRepository.normalize('a b'),
        reason: 'one definition of canonical, shared by both layers',
      );
    });

    test('truncates by rune, never mid-character', () {
      final normalized = ProfileRepository.normalize(_repeat('甲', 130));
      expect(normalized.runes.length, ProfileAtom.textMaxLength);
      // The code point of the character the fixture actually repeats: 甲 is
      // U+7532, not U+4E00 (that is 一), so an expectation on 0x4E00 asserted a
      // character this test never used.
      for (final rune in normalized.runes) {
        expect(rune, 0x7532);
      }
      // An astral character survives whole: rune truncation, not UTF-16.
      final emoji = ProfileRepository.normalize(_repeat('😀', 200));
      expect(emoji.runes.length, ProfileAtom.textMaxLength);
      for (final rune in emoji.runes) {
        expect(rune, 0x1F600);
      }
    });
  });

  group('add() deduplication', () {
    test('same_text_same_polarity_bumps_hits', () async {
      final clock = _MutableClock(_t0);
      final store = _CountingStore();
      final repo = _repo(store, nowMs: clock.call);

      final first = await repo.add(
        text: '刷屏的抽奖评论',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(3);
      final second = await repo.add(
        text: '刷屏的抽奖评论',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.block,
      );

      expect(store.values.length, 1, reason: 'one row, not two');
      expect(second.id, first.id);
      expect(second.hits, 2);
      expect(second.createdAtMs, _t0);
      expect(second.lastSeenMs, clock.value);
      expect(second.sourceKind, FeedbackKind.block);

      // A weaker repeat never demotes the recorded cause.
      final third = await repo.add(
        text: '刷屏的抽奖评论',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(third.hits, 3);
      expect(third.sourceKind, FeedbackKind.block);
      expect(store.values.length, 1);

      final listed = repo.atoms();
      expect(listed.length, 1);
      expect(listed.single.text, '刷屏的抽奖评论');
      expect(listed.single.hits, 3);
    });

    test('re_expressing_revives_a_disabled_atom', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      final atom = await repo.add(
        text: '引战和人身攻击',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      expect(await repo.setEnabled(atom.id, false), isTrue);
      expect(repo.atoms(), isEmpty);

      clock.advanceDays(1);
      final revived = await repo.add(
        text: '引战和人身攻击',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );

      expect(revived.id, atom.id, reason: 'a revival is the same row');
      expect(revived.enabled, isTrue, reason: 're-expressing re-enables it');
      expect(revived.hits, 2);
      expect(revived.sourceKind, FeedbackKind.report);
      expect(repo.atoms().length, 1);
    });

    test('same_text_flipped_polarity_overwrites', () async {
      final clock = _MutableClock(_t0);
      final store = _CountingStore();
      final repo = _repo(store, nowMs: clock.call);

      final first = await repo.add(
        text: '纯表情回复',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      await repo.add(
        text: '纯表情回复',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      clock.advanceDays(1);
      final flipped = await repo.add(
        text: '纯表情回复',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );

      expect(store.values.length, 1, reason: 'still exactly one row');
      expect(flipped.id, first.id);
      expect(flipped.polarity, ProfilePolarity.inFavor);
      expect(flipped.sourceKind, FeedbackKind.like);
      expect(flipped.hits, 1, reason: 'a change of mind restarts the count');
      expect(flipped.lastSeenMs, clock.value);

      final listed = repo.atoms();
      expect(listed.length, 1);
      expect(listed.single.polarity, ProfilePolarity.inFavor);
      expect(listed.single.text, '纯表情回复');
    });

    test('manual_origin_is_sticky_and_survives_edits', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      final first = await repo.add(
        text: '不想看剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.like,
        isManual: true,
      );
      expect(first.isManual, isTrue);
      expect(first.sourceKind, FeedbackKind.like);

      // A later feedback repeat does not demote a hand-written sentence.
      clock.advanceDays(1);
      final repeated = await repo.add(
        text: '不想看剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(repeated.isManual, isTrue);
      expect(repeated.hits, 2);

      // Neither does a change of mind, an edit or disabling it.
      final flipped = await repo.add(
        text: '不想看剧透',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );
      expect(flipped.isManual, isTrue);
      expect(await repo.updateText(first.id, '不想看剧透预告'), isTrue);
      expect(repo.atoms(enabledOnly: false).single.isManual, isTrue);
      expect(await repo.setEnabled(first.id, false), isTrue);
      expect(repo.atoms(enabledOnly: false).single.isManual, isTrue);
    });

    test('ids come from the injected clock and are never reused', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      final a = await repo.add(
        text: '甲',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      final b = await repo.add(
        text: '乙',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(a.id, 'a' + _t0.toString() + '-1');
      expect(b.id, 'a' + _t0.toString() + '-2');
    });
  });

  group('effectiveWeight decay (acceptance 4)', () {
    test('manual_origin_weighs_at_least_a_report', () async {
      final repo = _repo(_CountingStore());
      final manual = await repo.add(
        text: '手动写下的一条',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.like,
        isManual: true,
      );
      final indirectLike = await repo.add(
        text: '点出来的赞',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );
      expect(
        manual.effectiveWeight(_t0),
        greaterThanOrEqualTo(FeedbackKind.report.weight.toDouble()),
        reason: 'a manual sentence is the reader\'s own explicit stance',
      );
      expect(
        manual.effectiveWeight(_t0),
        greaterThan(indirectLike.effectiveWeight(_t0)),
        reason: 'provenance like must not keep it at the weakest weight',
      );
    });

    test('decay_lowers_effective_weight', () {
      final atom = ProfileAtom(
        id: 'a1-1',
        text: '标题党',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
        createdAtMs: _t0,
        lastSeenMs: _t0,
      );
      final fresh = atom.effectiveWeight(_t0);
      expect(fresh, closeTo(FeedbackKind.dislike.weight, 0.0001));

      final halfLifeLater = atom.effectiveWeight(_t0 + 30 * _day);
      expect(halfLifeLater, lessThan(fresh));
      expect(halfLifeLater, closeTo(fresh / 2, 0.0001));

      final muchLater = atom.effectiveWeight(_t0 + 90 * _day);
      expect(muchLater, lessThan(halfLifeLater));
      expect(atom.isStale(_t0), isFalse);
      expect(atom.isStale(_t0 + 400 * _day), isTrue);
    });

    test('repetition strengthens up to a cap', () {
      double weightFor(int hits) => ProfileAtom(
        id: 'a1-1',
        text: '标题党',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
        createdAtMs: _t0,
        lastSeenMs: _t0,
        hits: hits,
      ).effectiveWeight(_t0);

      expect(weightFor(1), closeTo(2.0, 0.0001));
      expect(weightFor(2), closeTo(2.5, 0.0001));
      expect(weightFor(3), closeTo(3.0, 0.0001));
      expect(weightFor(100), closeTo(6.0, 0.0001));
      expect(weightFor(100), weightFor(1000), reason: 'the cap holds');
    });

    test('clock_rollback_never_inflates', () {
      final atom = ProfileAtom(
        id: 'a1-1',
        text: '标题党',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
        createdAtMs: _t0,
        lastSeenMs: _t0,
        hits: 3,
      );
      final atSeen = atom.effectiveWeight(_t0);
      expect(atSeen, closeTo(4 * 1.5, 0.0001));

      // Reading a moment before the sighting must clamp the age to zero, not
      // grow the weight: 4 * 1.5 * 2^1 = 12 is the value a naive formula gives.
      final projected = atom.effectiveWeight(_t0 - 30 * _day);
      expect(projected, closeTo(atSeen, 0.0001));
      expect(projected, lessThanOrEqualTo(atSeen));
      expect(atom.effectiveWeight(_t0 - 1000), closeTo(atSeen, 0.0001));
      for (final back in <int>[1, 24, 365]) {
        final weight = atom.effectiveWeight(_t0 - back * _day);
        expect(weight, greaterThanOrEqualTo(0));
        expect(weight, lessThan(atom.sourceKind.weight * 2));
      }
    });

    test('decay reads lastSeenMs, not createdAtMs', () {
      final atom = ProfileAtom(
        id: 'a1-1',
        text: '标题党',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
        createdAtMs: _t0 - 100 * _day,
        lastSeenMs: _t0,
      );
      expect(atom.effectiveWeight(_t0), closeTo(2.0, 0.0001));
    });

    test('ordering follows the same weight at one clock read', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      await repo.add(
        text: '强的',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      clock.advanceDays(1);
      await repo.add(
        text: '弱的',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );
      final listed = repo.atoms();
      expect(listed.first.text, '强的');
      expect(listed.last.text, '弱的');
    });
  });

  group('updateText', () {
    test('rewrites the sentence without inflating hits', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      final atom = await repo.add(
        text: '广告',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(9);

      expect(await repo.updateText(atom.id, '  软  广 告 '), isTrue);
      final updated = repo.atoms().single;
      expect(updated.text, '软 广 告');
      expect(updated.hits, atom.hits, reason: 'an edit is not a repeat');
      expect(
        updated.lastSeenMs,
        atom.lastSeenMs,
        reason: 'an edit is not a sighting, so decay does not reset',
      );
      expect(updated.createdAtMs, atom.createdAtMs);
      expect(updated.enabled, atom.enabled);
      expect(updated.polarity, atom.polarity);
    });

    test('edit_collision_is_refused', () async {
      final clock = _MutableClock(_t0);
      final store = _CountingStore();
      final repo = _repo(store, nowMs: clock.call);
      final keep = await repo.add(
        text: '剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      clock.advanceDays(1);
      final edited = await repo.add(
        text: '标题党',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      final before = repo.atoms(enabledOnly: false);
      expect(before.length, 2);
      final putsBefore = store.puts;
      final deletesBefore = store.deletes;

      expect(await repo.updateText(edited.id, '剧透'), isFalse);

      // Nothing was written or deleted: both rows are byte-for-byte unchanged.
      expect(store.puts, putsBefore);
      expect(store.deletes, deletesBefore);
      final after = repo.atoms(enabledOnly: false);
      expect(after.length, 2);
      expect(after, before, reason: 'no field of either row moved');
      final byText = <String, ProfileAtom>{
        for (final atom in after) atom.text: atom,
      };
      expect(byText['剧透']!.id, keep.id, reason: 'the kept row is untouched');
      expect(byText['剧透']!.hits, keep.hits);
      expect(byText['标题党']!.id, edited.id);
      expect(byText['标题党']!.hits, edited.hits);
    });

    test('edit_collision_with_a_disabled_twin_is_refused_too', () async {
      final clock = _MutableClock(_t0);
      final store = _CountingStore();
      final repo = _repo(store, nowMs: clock.call);
      final twin = await repo.add(
        text: '剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      await repo.setEnabled(twin.id, false);
      final edited = await repo.add(
        text: '标题党',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      // The hidden row is still the duplicate; an edit must not resurrect it.
      expect(await repo.updateText(edited.id, '剧透'), isFalse);
      expect(repo.atoms(enabledOnly: false).length, 2);
      expect(repo.atoms().single.text, '标题党');
    });

    test('re-normalising to its own text is a no-op success', () async {
      final repo = _repo(_CountingStore());
      final atom = await repo.add(
        text: '剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(await repo.updateText(atom.id, ' 剧透 '), isTrue);
      expect(repo.atoms().length, 1);
      expect(repo.atoms().single.text, '剧透');
    });

    test('unknown id and blank text are refused', () async {
      final repo = _repo(_CountingStore());
      expect(await repo.updateText('missing', '剧透'), isFalse);
      final atom = await repo.add(
        text: '剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(await repo.updateText(atom.id, '   '), isFalse);
      expect(repo.atoms().single.text, '剧透');
    });
  });

  group('stanceSummary', () {
    test('stance_summary_null_when_empty', () async {
      final repo = _repo(_CountingStore());
      expect(repo.stanceSummary(), isNull);
      expect(repo.stanceSummary(maxRunes: 0), isNull);
      final atom = await repo.add(
        text: '只此一条',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      await repo.setEnabled(atom.id, false);
      expect(repo.stanceSummary(), isNull, reason: 'disabled-only is empty');
    });

    test('every_atom_keeps_its_polarity_prefix', () async {
      final repo = _repo(_CountingStore());
      await repo.add(
        text: '剧透',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      await repo.add(
        text: '科普',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );

      final summary = repo.stanceSummary()!;
      // 两个短词单独出现都不带方向；汇总必须补回正负极性。
      expect(summary, contains('${ProfileRepository.againstPrefix}剧透'));
      expect(summary, contains('${ProfileRepository.inFavorPrefix}科普'));
      expect(
        summary,
        isNot(contains('${ProfileRepository.summarySeparator}剧透')),
      );
      expect(
        summary,
        isNot(contains('${ProfileRepository.summarySeparator}科普')),
      );
    });

    test('stance_summary_is_bounded', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      await repo.add(
        text: _repeat('甲', 15),
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(1);
      await repo.add(
        text: _repeat('乙', 15),
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(1);
      await repo.add(
        text: _repeat('丙', 15),
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );

      // 每条 against 前缀「不想要：」占 4 rune，15 字正文合计 19；
      // 19 + 1 + 19 = 39 能放进 40，加上第三条就超了。
      final bounded = repo.stanceSummary(maxRunes: 40)!;
      expect(bounded.runes.length, lessThanOrEqualTo(40));
      final parts = bounded.split(ProfileRepository.summarySeparator);
      expect(parts.length, 2);
      expect(
        parts.first,
        ProfileRepository.againstPrefix + _repeat('丙', 15),
      );
      expect(
        parts.last,
        ProfileRepository.againstPrefix + _repeat('乙', 15),
      );
      expect(bounded.runes.length, 39);
      expect(bounded.contains('甲'), isFalse);

      final full = repo.stanceSummary()!;
      expect(full.split(ProfileRepository.summarySeparator).length, 3);
      expect(
        full,
        ProfileRepository.againstPrefix +
            _repeat('丙', 15) +
            ProfileRepository.summarySeparator +
            ProfileRepository.againstPrefix +
            _repeat('乙', 15) +
            ProfileRepository.summarySeparator +
            ProfileRepository.againstPrefix +
            _repeat('甲', 15),
      );
      expect(full.runes.length, 59);
    });

    test(
      'a bound that fits nothing returns null rather than half a sentence',
      () async {
        final repo = _repo(_CountingStore());
        await repo.add(
          text: _repeat('甲', 15),
          polarity: ProfilePolarity.against,
          sourceKind: FeedbackKind.dislike,
        );
        expect(repo.stanceSummary(maxRunes: 5), isNull);
        // Never a prefix of a stored sentence.
        for (final limit in <int>[1, 5, 14]) {
          expect(repo.stanceSummary(maxRunes: limit), isNull);
        }
      },
    );

    test('exactly the bound is allowed', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call);
      await repo.add(
        text: _repeat('甲', 15),
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(1);
      await repo.add(
        text: _repeat('乙', 15),
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(
        repo.stanceSummary(maxRunes: 39)!.runes.length,
        39,
        reason: 'two prefixed 15-rune sentences plus the separator',
      );
    });
  });

  group('enabled flag (acceptance 7)', () {
    test('disabled_atoms_are_excluded', () async {
      final repo = _repo(_CountingStore());
      final off = await repo.add(
        text: '不喜欢的',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      await repo.add(
        text: '喜欢的',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );
      expect(await repo.setEnabled(off.id, false), isTrue);

      expect(repo.atoms().length, 1);
      expect(repo.atoms().single.text, '喜欢的');
      final summary = repo.stanceSummary()!;
      expect(summary, '${ProfileRepository.inFavorPrefix}喜欢的');
      expect(summary.contains('不喜欢的'), isFalse);

      // The row is hidden, not forgotten.
      expect(repo.atoms(enabledOnly: false).length, 2);
      expect(await repo.setEnabled(off.id, true), isTrue);
      expect(repo.atoms().length, 2);
    });

    test('setEnabled on an unknown id reports false', () async {
      final repo = _repo(_CountingStore());
      expect(await repo.setEnabled('missing', false), isFalse);
    });
  });

  group('capacity (acceptance 8)', () {
    test('capacity_evicts_weakest', () async {
      final clock = _MutableClock(_t0);
      final store = _CountingStore();
      final repo = _repo(store, nowMs: clock.call, maxAtoms: 5);

      // Three weak positives, then five strong negatives; every write is one
      // day later than the previous, so lastSeen orders the rows
      // deterministically and the weak three stay the weakest at every read.
      for (final weak in <String>['弱一', '弱二', '弱三']) {
        await repo.add(
          text: weak,
          polarity: ProfilePolarity.inFavor,
          sourceKind: FeedbackKind.like,
        );
        clock.advanceDays(1);
      }
      for (final strong in <String>['强一', '强二', '强三', '强四', '强五']) {
        await repo.add(
          text: strong,
          polarity: ProfilePolarity.against,
          sourceKind: FeedbackKind.report,
        );
        clock.advanceDays(1);
      }

      final survivors = repo.atoms();
      expect(
        survivors.length,
        repo.maxAtoms,
        reason: 'maxAtoms+3 writes leave exactly maxAtoms rows',
      );
      expect(store.values.length, 5, reason: 'no orphan keys remain');
      final expected = <String>['强一', '强二', '强三', '强四', '强五']..sort();
      expect(
        <String>[for (final atom in survivors) atom.text]..sort(),
        expected,
        reason: 'the three weakest (by effectiveWeight) were evicted',
      );
    });

    test('the most decayed row is evicted first', () async {
      final clock = _MutableClock(_t0);
      final store = _CountingStore();
      final repo = _repo(store, nowMs: clock.call, maxAtoms: 2);
      await repo.add(
        text: '最早',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(1);
      await repo.add(
        text: '中间',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      clock.advanceDays(1);
      await repo.add(
        text: '最新',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      // Same sourceKind for all three, so the only difference is age: the
      // oldest sighting has decayed furthest and is what the cap drops.
      final texts = <String>[for (final atom in repo.atoms()) atom.text];
      expect(texts.length, 2);
      expect(texts.contains('最新'), isTrue);
      expect(texts.contains('中间'), isTrue);
      expect(texts.contains('最早'), isFalse);
    });

    test('a_manual_row_outlives_an_indirect_like', () async {
      final clock = _MutableClock(_t0);
      final repo = _repo(_CountingStore(), nowMs: clock.call, maxAtoms: 1);
      await repo.add(
        text: '间接点出来的赞',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
      );
      clock.advanceDays(1);
      await repo.add(
        text: '手动添加的立场',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.like,
        isManual: true,
      );
      final survivor = repo.atoms().single;
      expect(survivor.text, '手动添加的立场');
      expect(survivor.isManual, isTrue);
    });

    test('a corrupt row is evicted before a readable one', () async {
      final store = _CountingStore();
      final repo = _repo(store, maxAtoms: 1);
      store.values[_keyOf('broken')] = 'not json';
      await repo.add(
        text: '好的',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(store.values.length, 1);
      expect(repo.atoms().single.text, '好的');
    });
  });

  group('remove and clear', () {
    test('remove deletes one row and reports misses', () async {
      final store = _CountingStore();
      final repo = _repo(store);
      final a = await repo.add(
        text: '甲',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      final b = await repo.add(
        text: '乙',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(await repo.remove(a.id), isTrue);
      expect(repo.atoms().single.id, b.id);
      expect(await repo.remove(a.id), isFalse);
      expect(await repo.remove(''), isFalse);
      expect(store.values.length, 1);
    });

    test('clear removes this scope only', () async {
      final store = _CountingStore();
      final repoA = _repo(store);
      final repoB = _repo(store, account: _accountB);
      await repoA.add(
        text: '甲',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      await repoB.add(
        text: '乙',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      store.values[ContentGuardStorageKeys.entry(
            ContentGuardStorageKeys.rules,
            _accountA.durableId,
            'r1',
          )] =
          'rule';

      await repoA.clear();
      expect(repoA.atoms(), isEmpty);
      expect(repoB.atoms().length, 1, reason: 'another account survives');
      expect(
        store.values.length,
        2,
        reason: 'B keeps its atom, and A keeps its rule',
      );
    });
  });

  group('scope isolation (acceptance 9)', () {
    test('foreign_scope_is_rejected', () async {
      final store = _CountingStore();
      final repoA = _repo(store);
      final repoB = _repo(store, account: _accountB);

      final bAtom = await repoB.add(
        text: '乙账号的立场',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
      );
      expect(repoA.atoms(), isEmpty);
      expect(repoA.atoms(enabledOnly: false), isEmpty);
      expect(repoA.stanceSummary(), isNull);

      // Removing B's id through A's repository must miss, never delete.
      expect(await repoA.remove(bAtom.id), isFalse);
      expect(await repoA.updateText(bAtom.id, '改掉他'), isFalse);
      expect(await repoA.setEnabled(bAtom.id, false), isFalse);
      expect(repoB.atoms().single.text, '乙账号的立场');
      expect(repoB.atoms().single.enabled, isTrue);

      // A well-formed profile row under another domain of A's own scope is
      // invisible too: the domain, not the payload, decides membership.
      store.values[ContentGuardStorageKeys.entry(
        ContentGuardStorageKeys.violations,
        _accountA.durableId,
        StorageIdCodec.encode('a1-1'),
      )] = _jsonOf(
        id: 'a1-1',
        text: '别的域里的行',
      );
      expect(repoA.atoms(), isEmpty);
    });

    test('the key spelling carries the encoded id', () async {
      final store = _CountingStore();
      final repo = _repo(store);
      final atom = await repo.add(
        text: '甲',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      final key = store.values.keys.single;
      expect(
        key,
        ContentGuardStorageKeys.entry(
          ProfileRepository.domain,
          _accountA.durableId,
          StorageIdCodec.encode(atom.id),
        ),
      );
      final segment = ContentGuardStorageKeys.idOf(
        ProfileRepository.domain,
        _accountA.durableId,
        key,
      )!;
      expect(StorageIdCodec.decode(segment), atom.id);
    });
  });

  group('bad data (acceptance 9)', () {
    test('bad_json_is_skipped', () async {
      final store = _CountingStore(<String, Object?>{
        // Keys match their payload ids, so each row is actually decoded and
        // rejected on its own contents rather than on a key/payload mismatch.
        _keyOf('not-json'): 'not json at all',
        _keyOf('wrong-version'): _jsonOf(
          id: 'wrong-version',
          text: '旧版本的行',
          schemaVersion: 2,
        ),
        _keyOf('missing-fields'): jsonEncode(<String, Object?>{
          ProfileAtom.schemaVersionField: ProfileAtom.schemaVersion,
          'id': 'missing-fields',
        }),
        _keyOf('unknown-kind'): jsonEncode(<String, Object?>{
          ProfileAtom.schemaVersionField: ProfileAtom.schemaVersion,
          'id': 'unknown-kind',
          'text': '未知来源',
          'polarity': 'against',
          'sourceKind': 'superReport',
          'createdAtMs': _t0,
          'lastSeenMs': _t0,
          'hits': 1,
          'enabled': true,
        }),
        _keyOf('zero-hits'): _jsonOf(
          id: 'zero-hits',
          text: '零次命中',
          hits: 0,
        ),
        // Key says one id, payload says another: corrupt, not an atom.
        _keyOf('a7-1'): _jsonOf(id: 'a7-2', text: '键与行不一致'),
        _keyOf('not-a-string'): 42,
        _keyOf('a8-1'): _jsonOf(id: 'a8-1', text: '好的一行'),
      });
      final repo = _repo(store);
      final listed = repo.atoms();
      expect(listed.length, 1);
      expect(listed.single.id, 'a8-1');
      expect(listed.single.text, '好的一行');
      expect(
        repo.stanceSummary(),
        '${ProfileRepository.againstPrefix}好的一行',
        reason: 'a corrupt row is no poison',
      );
      // The corrupt rows are still keys in the box, so capacity may evict them,
      // but nothing above them was thrown: the profile stays readable.
      expect(repo.atoms(enabledOnly: false).length, 1);
    });

    test('fromJson rejects everything unusable', () {
      expect(ProfileAtom.fromJson(null), isNull);
      expect(ProfileAtom.fromJson(42), isNull);
      expect(ProfileAtom.fromJson('{'), isNull);
      expect(
        ProfileAtom.fromJson(_jsonOf(id: 'a1-1', text: '甲', schemaVersion: 2)),
        isNull,
      );
      expect(
        ProfileAtom.fromJson(
          jsonEncode(<String, Object?>{
            'schemaVersion': 1,
            'id': 'a1-1',
            'text': '甲',
            'polarity': 'for',
            'sourceKind': 'dislike',
            'createdAtMs': _t0,
            'lastSeenMs': _t0,
            'hits': 1,
            'enabled': true,
          }),
        ),
        isNull,
        reason: 'the keyword spelling is not a polarity',
      );
      expect(
        ProfileAtom.fromJson(
          jsonEncode(<String, Object?>{
            'schemaVersion': 1,
            'id': 'a1-1',
            'text': '甲',
            'polarity': 'against',
            'sourceKind': 'dislike',
            'createdAtMs': _t0,
            'lastSeenMs': _t0,
            'hits': 0,
            'enabled': true,
          }),
        ),
        isNull,
        reason: 'hits must be at least 1',
      );
      expect(
        ProfileAtom.fromJson(_jsonOf(id: 'a1-1', text: '   ')),
        isNull,
        reason: 'blank text is not a sentence',
      );
    });

    test('atom json round-trips', () {
      final atom = ProfileAtom(
        id: 'a1-1',
        text: '  剧  透 ',
        polarity: ProfilePolarity.inFavor,
        sourceKind: FeedbackKind.like,
        createdAtMs: _t0,
        lastSeenMs: _t0 + 5,
        hits: 4,
        enabled: false,
        isManual: true,
      );
      expect(atom.text, '剧 透', reason: 'construction normalises the text');
      expect(ProfileAtom.fromJson(atom.toJson()), atom);
      expect(ProfileAtom.fromJson(jsonEncode(atom.toJson())), atom);
    });

    test('an_old_row_without_is_manual_decodes_as_false', () {
      final old = _jsonOf(id: 'a1-1', text: '旧行');
      final atom = ProfileAtom.fromJson(old);
      expect(atom, isNotNull);
      expect(atom!.isManual, isFalse);
      expect(ProfileAtom.fromJson(jsonEncode(atom.toJson())), isNotNull);
    });

    test('a_non_boolean_is_manual_is_corrupt', () {
      expect(
        ProfileAtom.fromJson(
          jsonEncode(<String, Object?>{
            'schemaVersion': 1,
            'id': 'a1-1',
            'text': '甲',
            'polarity': 'against',
            'sourceKind': 'dislike',
            'createdAtMs': _t0,
            'lastSeenMs': _t0,
            'hits': 1,
            'enabled': true,
            'isManual': 'yes',
          }),
        ),
        isNull,
      );
    });
  });

  group('toString (acceptance 10)', () {
    test('toString_hides_text', () {
      final atom = ProfileAtom(
        id: 'a1-1',
        text: '我非常讨厌剧透内容',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.report,
        createdAtMs: _t0,
        lastSeenMs: _t0,
        hits: 3,
      );
      final described = atom.toString();
      expect(described.contains('我非常讨厌剧透内容'), isFalse);
      expect(described.contains('剧'), isFalse);
      expect(described.contains('a1-1'), isTrue);
      expect(described.contains('against'), isTrue);
      expect(described.contains('report'), isTrue);
      expect(described.contains('hits: 3'), isTrue);
      expect(described.contains('hasText: true'), isTrue);
    });
  });

  group('constructor guards', () {
    test('blank text and hits below one are refused', () {
      expect(
        () => ProfileAtom(
          id: 'a1-1',
          text: '   ',
          polarity: ProfilePolarity.against,
          sourceKind: FeedbackKind.dislike,
          createdAtMs: _t0,
          lastSeenMs: _t0,
        ),
        throwsArgumentError,
      );
      expect(
        () => ProfileAtom(
          id: 'a1-1',
          text: '甲',
          polarity: ProfilePolarity.against,
          sourceKind: FeedbackKind.dislike,
          createdAtMs: _t0,
          lastSeenMs: _t0,
          hits: 0,
        ),
        throwsArgumentError,
      );
      expect(() => _repo(_CountingStore(), maxAtoms: 0), throwsArgumentError);
      expect(
        () => _repo(_CountingStore(), halfLifeDays: 0),
        throwsArgumentError,
      );
      final guarded = ProfileAtom(
        id: 'a1-1',
        text: '甲',
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
        createdAtMs: _t0,
        lastSeenMs: _t0,
      );
      expect(
        () => guarded.effectiveWeight(_t0, halfLifeDays: 0),
        throwsArgumentError,
      );
    });

    test('a blank add is refused and long text is bounded', () async {
      final repo = _repo(_CountingStore());
      // add() is async, so the refusal arrives as a rejected future.
      await expectLater(
        repo.add(
          text: '   ',
          polarity: ProfilePolarity.against,
          sourceKind: FeedbackKind.dislike,
        ),
        throwsArgumentError,
      );
      final long = await repo.add(
        text: _repeat('a', 200),
        polarity: ProfilePolarity.against,
        sourceKind: FeedbackKind.dislike,
      );
      expect(long.text.runes.length, ProfileAtom.textMaxLength);
    });
  });
}
