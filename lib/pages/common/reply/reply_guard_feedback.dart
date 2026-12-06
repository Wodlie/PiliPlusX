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

import 'package:PiliPlus/http/content_guard_ai_provider.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/feedback/reply_feedback_sink.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope_adapter.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_draft_transport.dart';
import 'package:PiliPlus/services/content_guard/storage/ai_credentials.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';

/// The one sentence both AI entry points show when the configuration gate is
/// closed.
///
/// It names the endpoint and model because those are the two values every
/// caller needs, and then admits both credential strategies instead of saying
/// "Key" only: a keyless local endpoint is a valid configuration. Keeping it
/// here means the rules page and the profile page cannot drift apart.
const String contentGuardAiUnconfiguredHint =
    '请先在「AI 判定服务配置」里配置端点与模型（以及密钥，或开启端点无需鉴权）';

/// Feedback recorder of [account], or null when nothing may be written.
///
/// Null means "guard degraded": either the box never opened, or the account has
/// no scope yet (NoAccount has no cookie jar, so scopeOf throws for it). Both
/// read the same way on purpose — a caller cannot act on the difference, and a
/// caller that ignores it gets the right behaviour for free.
FeedbackRecorder? contentGuardFeedbackRecorder(
  Account account, {
  KeyValueStore? injectedStore,
}) {
  final store = injectedStore ?? _storeOfGuard();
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
ProfileRepository? contentGuardProfileRepository(
  Account account, {
  KeyValueStore? injectedStore,
}) {
  final store = injectedStore ?? _storeOfGuard();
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
RuleCardRepository? contentGuardRuleCardRepository(
  Account account, {
  KeyValueStore? injectedStore,
}) {
  final store = injectedStore ?? _storeOfGuard();
  if (store == null) {
    return null;
  }
  final scope = _scopeOf(account);
  if (scope == null) {
    return null;
  }
  return RuleCardRepository(store: store, account: scope);
}

/// Rule-draft transport for the settings page's "generate from one sentence"
/// flow, or null when the AI endpoint is not configured.
///
/// The five gates are the same ones `_buildAiTransport()` in
/// `pages/video/reply/controller.dart` applies: the feature switch, a non-empty
/// endpoint, a non-empty model, an open guard box, and a credential — a key, or
/// an endpoint the user declared as needing none. They are
/// duplicated rather than shared on purpose — the reply controller answers a
/// question about a comment list, this one about a one-shot settings action, and
/// a single getter serving both would have to be cached for one caller and not
/// the other.
///
/// **No instance cache here, unlike the reply controller.** That controller
/// rebuilds its provider on every list sync, so caching saves real work; this
/// page builds at most one transport per button press, and a cached instance
/// would pin the credentials it was assembled with. A user who fixes their key
/// in another tab must not have to restart the page for the next click to use
/// it.
RuleDraftTransport? contentGuardRuleDraftTransport() {
  if (!Pref.contentGuardAiEnabled) return null;
  final endpoint = Pref.contentGuardAiEndpoint;
  final model = Pref.contentGuardAiModel;
  if (endpoint.isEmpty || model.isEmpty) return null;
  // Same boundary as the reply controller: a public plaintext endpoint is not
  // a usable destination, even when it was stored by an older build.
  if (!isValidContentGuardAiEndpoint(endpoint)) return null;
  final store = _storeOfGuard();
  if (store == null) return null;
  // The key lives in the dedicated ContentGuard box, not in `Pref`: that box is
  // outside `exportAllSettings`, so a WebDAV backup cannot carry it off the device.
  final key = AiCredentials.read(store);
  // Same judgment as `_buildAiTransport`: a key, or an endpoint the user
  // declared as needing none. A keyless endpoint without that declaration
  // still has nothing to send with.
  final allowNoKey = Pref.contentGuardAiAllowNoKey;
  if (!contentGuardAiCredentialReady(key, allowNoKey: allowNoKey)) return null;
  return ContentGuardAiProvider(
    endpoint: endpoint,
    apiKey: key ?? '',
    model: model,
    allowNoKey: allowNoKey,
  );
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
