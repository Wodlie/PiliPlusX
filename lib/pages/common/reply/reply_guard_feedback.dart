/// Builds the feedback layer's per-account entry points from a live account.
///
/// Every builder here answers null instead of degrading into a fallback store.
/// The guard box (GStorage.contentGuard) is the only namespace these records may
/// live in: falling back to the discardable localCache would put a user's ledger
/// into a box that is cleared whenever the cache is, and it would split the same
/// account's feedback across two boxes depending on how the launch went.
///
/// A fresh instance per call is intentional. These objects are thin wrappers over
/// the box, so caching them would buy nothing and could hand a new account's
/// session an old account's scope.
library;

import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/feedback/reply_feedback_sink.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope_adapter.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';

/// Feedback recorder of [account], or null when nothing may be written.
///
/// Null means "guard degraded": either the box never opened, or the account has
/// no scope yet (NoAccount has no cookie jar, so scopeOf throws for it). Both
/// read the same way on purpose — a caller cannot act on the difference, and a
/// caller that ignores it gets the right behaviour for free.
FeedbackRecorder? contentGuardFeedbackRecorder(Account account) {
  final store = _storeOfGuard();
  if (store == null) {
    return null;
  }
  final scope = _scopeOf(account);
  if (scope == null) {
    return null;
  }
  return FeedbackRecorder(store: store, account: scope);
}

/// Profile repository of [account], or null under the same conditions as
/// [contentGuardFeedbackRecorder].
ProfileRepository? contentGuardProfileRepository(Account account) {
  final store = _storeOfGuard();
  if (store == null) {
    return null;
  }
  final scope = _scopeOf(account);
  if (scope == null) {
    return null;
  }
  return ProfileRepository(store: store, account: scope);
}

/// Rule card repository of [account], or null under the same conditions as
/// [contentGuardFeedbackRecorder].
RuleCardRepository? contentGuardRuleCardRepository(Account account) {
  final store = _storeOfGuard();
  if (store == null) {
    return null;
  }
  final scope = _scopeOf(account);
  if (scope == null) {
    return null;
  }
  return RuleCardRepository(store: store, account: scope);
}

/// Tap-driven writer that records a like or a dislike, and nothing wider.
///
/// Exists because the like button's two handlers need exactly this object: they
/// must not be handed a recorder they could build a rule from, and a sink holds
/// no derived state at all — a like calibrates stance, so it produces no profile
/// atom here.
ReplyFeedbackSink? contentGuardFeedbackSink(Account account) {
  final recorder = contentGuardFeedbackRecorder(account);
  if (recorder == null) {
    return null;
  }
  final scope = _scopeOf(account);
  if (scope == null) {
    return null;
  }
  return ReplyFeedbackSink(recorder: recorder, scope: scope);
}

/// The guard's own box, or null when it is not open.
KeyValueStore? _storeOfGuard() {
  final box = GStorage.contentGuard;
  return box == null ? null : HiveKeyValueStore(box);
}

/// Scope of [account], or null when it cannot be scoped yet.
AccountScope? _scopeOf(Account account) {
  try {
    return scopeOf(account);
  } on Object {
    return null;
  }
}
