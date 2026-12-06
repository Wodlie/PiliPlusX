/// ContentGuard lifecycle for one root comment list.
///
/// Holds this list's [ContentGuardOwner], the [ContentGuardLease] its bridge is
/// bound to, and the presentation state. One owner per list, never shared: the
/// ledger key is (account, comment id), so a shared owner would attribute one
/// list's verdicts to another's rows.
///
/// ## Disabled is the old path
///
/// With `Pref.contentGuardEnabled` false, [syncContentGuard] builds nothing, no
/// evaluation runs and no ledger write happens. The projection stays null, the
/// views render exactly as before, and the transport keeps its default
/// `retainBlockedReplies: false`.
///
/// ## Generation is owned by the owner, not by the bridge
///
/// [ReplyGuardBridge.beginList] bumps the pipeline generation. A lease captured
/// before that bump would fail `isCurrent` forever, so every replacement calls
/// [ContentGuardOwner.adoptCurrentGeneration] with the exact generation the
/// bridge just minted. The lease is never re-stamped onto an old result: a result
/// carries the generation it was computed under and the bridge compares it.
///
/// ## Attribution starts false
///
/// [CommentInput.countsAsViolation] is the caller's claim that a row may count
/// against its author, and the bridge trusts it only until a real decision lands.
/// It therefore starts **false** for every row. `ReplyGrpc.isClientBlocked` is
/// the wrong source for it: that map is the legacy *reason* cache — any reason,
/// including "keyword hit" and "user level too low" — and using it would make
/// every collapsed row an author violation and let the bridge pick a suggestion
/// anchor before the pipeline had judged anything. Attribution comes from the
/// applied decision and from nowhere else.
///
/// ## One policy facts object per build
///
/// The controller registers rows and the widgets render them; both derive the
/// payload revision through [replyGuardVersionOfReply] over the facts returned by
/// [guardPolicyFacts]. One instance serves the whole list build, so the two
/// sides cannot straddle a settings change and leave every row pending.
library;

import 'dart:async';

import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show ReplyInfo;
import 'package:PiliPlus/grpc/reply.dart' show ReplyGrpc;
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/pages/common/reply/reply_controller.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_live_policy.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/feedback/reply_feedback_sink.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope_adapter.dart';
import 'package:PiliPlus/services/content_guard/model/content_context.dart';
import 'package:PiliPlus/services/content_guard/model/content_types.dart';
import 'package:PiliPlus/services/content_guard/model/guard_content.dart';
import 'package:PiliPlus/services/content_guard/model/media_ref.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_reply_batch_plan.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_reply_filter_operator.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/owner/content_guard_owner.dart';
import 'package:PiliPlus/services/content_guard/policy/rule_schema.dart';
import 'package:PiliPlus/services/content_guard/presenter/presenter.dart';
import 'package:PiliPlus/services/content_guard/rules/rule_card_repository.dart';
import 'package:PiliPlus/services/content_guard/source/ai_verdict_source.dart';
import 'package:PiliPlus/services/content_guard/slice/content_guard_pipeline.dart'
    show PipelineResult;
import 'package:PiliPlus/services/content_guard/source/static_reply_source.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_box_move.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/services/content_guard/suggestion/suggestion_anchor.dart';
import 'package:PiliPlus/services/content_guard/suggestion/suggestion_policy.dart';
import 'package:PiliPlus/services/content_guard/violation/violation.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:get/get.dart';

mixin ReplyGuardListMixin<R> on ReplyController<R> {
  ContentGuardOwner? _owner;

  /// Static verdicts captured from the authoritative legacy filter.
  ///
  /// Keyed by content id and shared by reference with the source closure: a
  /// replacement clears the map instead of replacing it, because a new map would
  /// leave the closure reading the old one and every operator would answer
  /// `unknown` forever.
  final Map<String, StaticReplySnapshot> _guardSnapshots =
      <String, StaticReplySnapshot>{};
  ContentGuardLease? _lease;
  bool _guardSuggestionsEnabled = false;
  int _guardThreshold = 0;
  int _guardWindowDays = 0;
  String _guardFilterRevision = '';
  bool _guardAiEnabled = false;
  bool _guardAiOptIn = false;
  String _guardAiEndpoint = '';
  String _guardAiModel = '';

  /// Card document fingerprint the live assembly was built from.
  ///
  /// A user card is part of the rule set, so editing one has to be able to
  /// rebuild the assembly. Without this term a saved card would sit in storage
  /// doing nothing until the page happened to be re-entered, which reads as
  /// "the feature is broken" rather than as "it applies later".
  String? _guardCardsRaw;
  ReplyGuardListState<ReplyInfo>? _guardState;
  Worker? _guardWorker;
  AccountScope? _boundAccount;

  // --- AI batch judging (slice 1C-3) -----------------------------------------

  /// Transport the AI pass sends through, or null.
  ///
  /// Null is the default and the only production value in this slice: with no
  /// transport [aiGuardEnabled] is false, not one line of the AI path runs, and
  /// the list behaves exactly as it did before this slice.
  AiVerdictTransport? get aiVerdictTransport => null;

  /// Model id this list judges with; empty while no transport is wired.
  String get aiModelId => '';

  /// Title text of the subject this list belongs to, or null.
  ///
  /// Null is both this mixin's default and the honest answer for the list types
  /// that have no subject of their own (the main reply list, the dynamics list).
  /// A caller that already holds the title supplies it; nothing is fetched here
  /// to obtain one, because judging a comment never justifies another request.
  String? get aiMediaTitle => null;

  /// Bounded description text of the same subject, or null.
  ///
  /// Same contract as [aiMediaTitle]: read from data the page already loaded, or
  /// absent. The batch clamps it, so a long description costs a documented
  /// truncation rather than an unbounded payload.
  String? get aiMediaSummary => null;

  /// Whether the AI pass may run for this list at all.
  ///
  /// Every gate must hold: the feature itself, the user's explicit opt-in, a
  /// transport, a model id and a configured endpoint. Opt-in defaults to false
  /// and the endpoint to empty, so a user who never filled these in cannot have
  /// a comment body leave the device — an upgrade alone must not start sending.
  ///
  /// [aiModelId] stays a controller-owned getter (see 1C-5b): reading
  /// `Pref.contentGuardAiModel` here as well would give one value two sources,
  /// and the list would judge with a model the owner was never rebuilt for.
  bool get aiGuardEnabled =>
      Pref.contentGuardEnabled &&
      Pref.contentGuardAiEnabled &&
      aiVerdictTransport != null &&
      aiModelId.isNotEmpty &&
      Pref.contentGuardAiEndpoint.isNotEmpty;

  /// Pulse incremented every time an AI verdict lands on a row of this list.
  ///
  /// The views subscribe to this instead of calling `loadingState.refresh()`: a
  /// refresh re-enters `ever -> _onGuardCommit -> evaluateGuardRows`, which would
  /// feed the AI back-fill straight back into the static pass.
  final RxInt guardAiRevision = 0.obs;

  /// Stable code of the last failed batch; never the transport's own message.
  String? guardAiLastFailureCode;

  /// The batch whose results may still land, or null.
  ///
  /// Compared by identity: a retire, a close, a replaced list or a new schedule
  /// clears it, and a callback that finds another token drops its result.
  Object? _aiBatchToken;

  StreamSubscription<AiCallResult>? _aiSubscription;

  /// Completes when the batch in flight stops reaching this list.
  ///
  /// A cancelled subscription never delivers `onDone`, so a queue waiting for its
  /// batch to end would otherwise wait forever for a batch it aborted on purpose.
  Completer<void>? _aiBatchDone;

  /// Whether this list's AI queue is already driving a batch.
  ///
  /// The queue is the single-flight guard: a schedule arriving while it runs
  /// adds candidates to the next plan instead of cancelling the request already
  /// on the wire.
  bool _aiQueueRunning = false;

  /// Set by a schedule that arrived while the queue was running.
  ///
  /// Turns that call into one more look at the list after the current plan runs
  /// out, instead of a second concurrent queue.
  bool _aiQueueWake = false;

  /// Whether the batch in flight reported an [AiCallFailure].
  ///
  /// A failure is a stream ITEM, not an exception (see the operator), so it can
  /// only be detected here.
  bool _aiBatchFailed = false;

  /// List revision the send budget below describes.
  int _aiBudgetGeneration = -1;

  /// How many rows this list revision may send in total, and how many it has.
  ///
  /// Taken from the list on screen (one batch per `maxRowsPerBatch` worth of
  /// rows, rounded up), never from a fixed batch count, and it grows only when
  /// the list itself grows — a redraw of the same revision cannot raise it.
  ///
  /// This is a ceiling, not a prediction. A page of 20 eligible roots has a
  /// budget of 24, and the queue stops after `12 + 8` only because there are no
  /// more candidates left to plan — not because the budget ran out.
  int _aiRowsBudget = 0;
  int _aiRowsSent = 0;

  /// Payload revision each row was put in a batch for.
  ///
  /// Keyed by content id and version: the same text is never sent twice, while a
  /// row whose text moved counts as a different row.
  final Map<String, String> _guardAiScheduledVersions = <String, String>{};

  /// Serializes the back-fill chain.
  ///
  /// One verdict is applied before the next is looked at, so a late result of the
  /// same row cannot overwrite what an earlier one already wrote.
  Future<void> _aiSerialChain = Future<void>.value();

  /// Display index per content id, rebuilt on every commit.
  ///
  /// The anchor scan sorts by [CommentInput.stableOrderKey], so that key must be
  /// the order the list is **displayed** in — otherwise "two contiguous comments"
  /// would mean two adjacent ids rather than two adjacent rows, and a card would
  /// render under a comment that is not first in its on-screen run.
  ///
  /// A position, not a timestamp: the root list is server-ordered (hot or by
  /// time) and client-sorted only for pinned rows, so creation time is not the
  /// display order. Indices are stable within one list revision because a fetch
  /// either replaces the list (a new revision) or appends to its tail.
  Map<String, String> _guardOrderKeys = <String, String>{};

  /// Display key of [row] in the list committed right now.
  String _guardOrderKeyOf(ReplyInfo row) =>
      _guardOrderKeys[row.id.toString()] ?? row.id.toString().padLeft(20, '0');

  void _reindexOrder(List<ReplyInfo> rows) {
    _guardOrderKeys = <String, String>{
      for (var index = 0; index < rows.length; index++)
        rows[index].id.toString(): index.toString().padLeft(8, '0'),
    };
  }

  /// The policy facts the current list build derives every row's revision from.
  ///
  /// Re-read on each commit and on each rebuild, never per row: one object makes
  /// the controller and the widgets agree by construction, and keeps the digest
  /// cost per build instead of per row. Null while the guard is inactive.
  ReplyGuardPolicyFacts? _guardPolicyFacts;

  /// Facts the views must pass to [replyGuardVersionOfReply] for this list.
  ///
  /// Non-null exactly while a live lease exists, so a widget can fall back to a
  /// fresh read only when the guard is inactive — and then no revision it derives
  /// can be compared against a projection, because there is none.
  ReplyGuardPolicyFacts? get guardPolicyFacts => _guardPolicyFacts;

  /// Suggestions currently renderable, by anchor node id.
  final RxMap<String, BlacklistSuggestion> guardSuggestions =
      <String, BlacklistSuggestion>{}.obs;

  /// Projection the views render, or null when the guard is inactive.
  ReplyGuardProjection? get contentGuardProjection => _guardState?.projection;

  ReplyGuardBridge? get contentGuardBridge => _guardState?.bridge;

  /// The live lease, or null.
  ///
  /// `isCurrent` alone is not enough: it only proves the owner has not been
  /// invalidated. A guest, a different account, or a disabled feature must also
  /// read as "no lease" here, otherwise a stale scope could still write into the
  /// ledger after the user switched account or turned the feature off.
  ContentGuardLease? get contentGuardLease {
    final lease = _lease;
    if (lease == null || !lease.isCurrent) return null;
    if (!Pref.contentGuardEnabled) return null;
    final account = contentGuardRequestScope;
    if (account == null || account != _boundAccount) return null;
    return lease;
  }

  bool get isContentGuardActive => contentGuardLease != null;

  /// Whether the transport must retain statically-filtered rows for this list.
  ///
  /// True only while the feature is enabled AND this list holds a live lease for
  /// a stable, non-guest account. Default false keeps the old transport path, so
  /// the five static filters still remove rows exactly as they did before.
  bool get contentGuardRetainFilteredRows =>
      Pref.contentGuardEnabled && isContentGuardActive;

  /// Scope of the account the CURRENT request runs under.
  ///
  /// Taken from the session that will actually fetch, never from `Accounts.main`
  /// at result time: an account switch between request and completion must not
  /// let one account's verdict be written into another account's ledger.
  AccountScope? get contentGuardRequestScope {
    final account = rootRequestAccount;
    if (account == null || account is NoAccount) return null;
    try {
      return scopeOf(account);
    } on Object {
      return null;
    }
  }

  /// The account this list's next request will run under, or null when unbound.
  ///
  /// Declared abstract: [RootReplyController] implements it from the fetch
  /// session, and a mixin default of null would shadow that.
  Account? get rootRequestAccount;

  ContentSurface get guardSurface => ContentSurface.rootComments;

  /// Keeps statically-filtered rows for the guard, and only for it.
  ///
  /// Overrides the plain-false getter on the root controller. When the feature is
  /// off - or no live lease exists - this reads false and the transport removes
  /// the rows exactly as before, so the default path is byte-identical.
  // No `@override`: this overrides [RootReplyController.retainBlockedReplies]
  // at the application site, but this mixin's own `on` type is [ReplyController],
  // which does not declare it — so the annotation would be judged against the
  // wrong supertype. The getter itself is the one the fetch reads.
  bool get retainBlockedReplies => contentGuardRetainFilteredRows;

  /// Reconciles the guard with the current settings and account.
  ///
  /// Called at the start of every replacing fetch, so a settings change or an
  /// account switch takes effect on the next refresh rather than on a timer.
  /// Returns true when a live lease exists afterwards.
  Future<bool> syncContentGuard() async {
    // Refreshed before every early return: the row widgets read it while they
    // build, and a stale object would make them derive a revision the controller
    // never registered.
    _guardPolicyFacts = replyGuardLivePolicyFacts();
    if (!Pref.contentGuardEnabled) {
      _retireGuard();
      return false;
    }
    final guardBox = GStorage.contentGuard;
    // An open box is NOT a ready namespace: a move interrupted mid-copy leaves the
    // target holding only part of the ledger, and counting on it would quietly
    // under-report violations (an author never reaches the suggestion threshold
    // instead of being suggested). Only a finished move enables the guard; anything
    // else degrades to the pre-ContentGuard static display and never writes into
    // localCache, which is the discardable cache this slice moved the ledger out of.
    if (guardBox == null ||
        !ContentGuardBoxMove.isReady(HiveKeyValueStore(guardBox))) {
      _retireGuard();
      return false;
    }
    final account = contentGuardRequestScope;
    if (account == null) {
      _retireGuard();
      return false;
    }
    final owner = _owner ??= ContentGuardOwner();
    final current = owner.current;
    final filterRevision = _guardPolicyFacts!.revision;
    final suggestionsEnabled = Pref.contentGuardSuggestionsEnabled;
    final threshold = Pref.contentGuardSuggestionThreshold;
    final windowDays = Pref.contentGuardSuggestionWindowDays;
    // The AI settings are read here, not inside the rebuild: the same values
    // decide both whether the owner gets the AI rules and whether the assembly
    // may be kept, and reading them twice could straddle the change.
    final aiEnabled = aiGuardEnabled;
    final aiOptIn = Pref.contentGuardAiEnabled;
    final aiEndpoint = Pref.contentGuardAiEndpoint;
    final aiModel = Pref.contentGuardAiModel;
    // Read here so it can take part in the reuse decision below. Cheap by
    // design: this is the stored string, not a decode of the card list.
    final cardsRaw = RuleCardRepository(
      store: HiveKeyValueStore(guardBox),
      account: account,
    ).rawDocument();
    // Same account, live lease AND unchanged settings: keep the assembly and its
    // durable state. Comparing the settings is not optional — the threshold and
    // window decide whether a card may render at all, and the filter revision
    // decides whether a verdict still applies, so a user who changes any of them
    // must see the effect on the next refresh rather than on a restart.
    //
    // The four AI terms are here for the same reason and a sharper one: the AI
    // rules are attached to the owner's rule set only while [aiGuardEnabled],
    // so a flip of any gate has to rebuild. Keeping the old assembly would leave
    // the presence of those two rules decided by whichever timing the last
    // rebuild happened to fall on.
    if (current != null &&
        _boundAccount == account &&
        _guardFilterRevision == filterRevision &&
        _guardSuggestionsEnabled == suggestionsEnabled &&
        _guardThreshold == threshold &&
        _guardWindowDays == windowDays &&
        _guardAiEnabled == aiEnabled &&
        _guardAiOptIn == aiOptIn &&
        _guardAiEndpoint == aiEndpoint &&
        _guardAiModel == aiModel &&
        _guardCardsRaw == cardsRaw) {
      return true;
    }
    final source = StaticReplySource(
      // Reads the LIVE map. Capturing the local `snapshots` copy instead would
      // make every operator see a missing snapshot and answer unknown forever,
      // which is exactly the collapse/count path never firing.
      lookup: (content) => _guardSnapshots[content.contentId],
    );
    final ContentGuardLease? lease;
    // Cards are read HERE, into the rule set the owner freezes for the life of
    // the lease, so a verdict already computed under the old set is never
    // reinterpreted. Their *content* is part of the reuse decision above, so a
    // card saved or edited takes effect on the next refresh rather than
    // mid-list: the refresh compares the document and rebuilds when it moved.
    //
    // An unreadable document contributes nothing, exactly as an empty one does;
    // the static rules above are always present, so `rules` stays non-empty and
    // the owner's hard requirement holds either way.
    final userCards = RuleCardRepository(
      store: HiveKeyValueStore.fromAccessor(() => GStorage.contentGuard!),
      account: account,
    ).read().cards;
    try {
      lease = await owner.rebuild(
        ContentGuardOwnerConfig(
          store: HiveKeyValueStore.fromAccessor(() => GStorage.contentGuard!),
          account: account,
          source: source,
          rules: [
            ...source.createRules(),
            // Attached only while AI is enabled: with no transport the tags can
            // never exist, so the off-path rule set stays byte-identical to
            // before. Without these two rules the tags the back-fill passes in
            // would be read by nothing and every verdict would recompute the
            // static presentation and be dropped as an unchanged row.
            if (aiEnabled) ...const AiVerdictSource().createRules(),
            // Last, so a user card can never reorder the built-in rules above:
            // their relative order decides which one wins a tie. The schema
            // version comes from RuleSchema, never a literal, because this rule
            // is decoded by the rest of the policy layer.
            ...userCards.map(
              (card) => card.toRuleDefinition(
                schemaVersion: RuleSchema.currentSchemaVersion,
              ),
            ),
          ],
          featureEnabled: Pref.contentGuardEnabled,
          suggestionsEnabled: Pref.contentGuardSuggestionsEnabled,
          suggestionPolicy: SuggestionPolicy(
            threshold: Pref.contentGuardSuggestionThreshold,
            windowDays: Pref.contentGuardSuggestionWindowDays,
          ),
        ),
      );
    } on Object {
      _retireGuard();
      return false;
    }
    if (lease == null || isClosed) {
      _retireGuard();
      return false;
    }
    _lease = lease;
    _boundAccount = account;
    // A new owner/bridge means a new list: every snapshot belongs to the previous
    // revision. The map is CLEARED, never replaced, because the source closure
    // and captureGuardSnapshot must keep sharing this one instance.
    _guardSnapshots.clear();
    _guardFilterRevision = filterRevision;
    _guardSuggestionsEnabled = suggestionsEnabled;
    _guardThreshold = threshold;
    _guardWindowDays = windowDays;
    _guardAiEnabled = aiEnabled;
    _guardAiOptIn = aiOptIn;
    _guardAiEndpoint = aiEndpoint;
    _guardAiModel = aiModel;
    _guardCardsRaw = cardsRaw;
    // A rebuild here means another account or another list revision: the batch
    // in flight judged rows of the previous one.
    _cancelAiSubscription();
    // The rebuilt pipeline restarts generation at 0, so its first commit mints
    // generation 1 - the same number the previous list may already have spent.
    // The budget and the per-row marks are both keyed by that number, so they
    // must start over with the new pipeline or the new list would look already
    // sent (and, once the old budget was spent, would never send again).
    _aiBudgetGeneration = -1;
    _aiRowsBudget = 0;
    _aiRowsSent = 0;
    _guardAiScheduledVersions.clear();
    _guardState = ReplyGuardListState<ReplyInfo>(
      bridge: ReplyGuardBridge(
        account: account,
        surface: guardSurface,
        pipeline: lease.service.pipeline,
      ),
      inputOf: guardInputOf,
    );
    _guardWorker ??= ever<LoadingState<List<ReplyInfo>?>>(
      loadingState,
      _onGuardCommit,
    );
    return true;
  }

  void _retireGuard() {
    // Every early return of syncContentGuard lands here, so this is the one place
    // that has to cancel: no AI result may outlive the list it was sent for.
    _cancelAiSubscription();
    _guardWorker?.dispose();
    _guardWorker = null;
    _owner?.close();
    _owner = null;
    _lease = null;
    _boundAccount = null;
    _guardState?.reset();
    _guardState = null;
    _guardPolicyFacts = null;
    _guardFilterRevision = '';
    _guardAiEnabled = false;
    _guardAiOptIn = false;
    _guardAiEndpoint = '';
    _guardAiModel = '';
    _guardCardsRaw = null;
    _guardSnapshots.clear();
    _guardOrderKeys = <String, String>{};
    _guardAiScheduledVersions.clear();
    // The next owner starts at generation 0 again, so a budget left over from a
    // list that reached generation 1 would otherwise collide with its first
    // commit exactly as a leftover mark would.
    _aiBudgetGeneration = -1;
    _aiRowsBudget = 0;
    _aiRowsSent = 0;
    guardSuggestions.clear();
  }

  void _onGuardCommit(LoadingState<List<ReplyInfo>?> state) {
    final guard = _guardState;
    // The PRE-bump lease reference, taken before commit(): commit() calls
    // beginList(), which advances the pipeline generation, and a lease read
    // after that would already fail isCurrent. adoptCurrentGeneration needs the
    // exact reference that bound this bridge.
    final boundLease = _lease;
    if (guard == null || boundLease == null) return;
    final rows = state.dataOrNull;
    if (rows == null) return;
    // A settings change between two commits is a new policy revision, and a
    // revision the facts do not reflect would make every registered row pending.
    _guardPolicyFacts ??= replyGuardLivePolicyFacts();
    // Order keys BEFORE commit: registration reads them to build the anchor scan's
    // sort key.
    _reindexOrder(rows);
    final replaced = guard.commit(rows);
    _syncLeaseGeneration(boundLease);
    // A replaced list is a new generation, and a batch scheduled for the previous
    // one is about rows that no longer exist: cancel rather than let it ride until
    // the next schedule notices.
    if (replaced) _cancelAiSubscription();
    _refreshSuggestionCards();
    // Evaluate what is not yet decided. Detached on purpose: the listener runs
    // during a state notification and must not turn into a second fetch.
    if (Pref.contentGuardEnabled) {
      unawaited(evaluateGuardRows());
    }
  }

  /// Re-synchronizes the lease after the bridge minted a new generation.
  ///
  /// Without this the lease would be permanently stale: the bridge bumps the
  /// pipeline, so the lease captured before the bump fails every `isCurrent`.
  void _syncLeaseGeneration(ContentGuardLease lease) {
    final owner = _owner;
    if (owner == null) return;
    final generation = lease.service.pipeline.generation;
    try {
      _lease = owner.adoptCurrentGeneration(lease, generation: generation);
    } on Object {
      _lease = null;
    }
  }

  /// Re-reads renderable suggestions from durable state.
  ///
  /// Always re-read, never cached: another list may have accepted or rejected
  /// the same author, and a cached decision would keep showing a card that is
  /// no longer valid.
  void _refreshSuggestionCards() {
    final lease = contentGuardLease;
    final projection = _guardState?.projection;
    guardSuggestions.clear();
    if (lease == null || projection == null) return;
    if (!lease.suggestionsEnabled) return;
    final machine = lease.service.suggestions;
    final decisions = machine.applyTo(projection.anchors);
    for (final decision in decisions) {
      final suggestion = decision.suggestion;
      if (!decision.shouldRender || suggestion == null) continue;
      guardSuggestions[decision.anchor.nodeId] = suggestion;
    }
  }

  /// The suggestion card that belongs at [index], or null.
  ///
  /// Read by the views through an `Obx` so a card appears, disappears or moves
  /// as soon as [guardSuggestions] changes — accept, reject, a settings change or
  /// another list's decision all land here.
  BlacklistSuggestion? guardSuggestionAt(int index) {
    final projection = _guardState?.projection;
    if (projection == null) return null;
    if (index < 0 || index >= projection.length) return null;
    return guardSuggestions[projection.nodeIdFor(index)];
  }

  /// The anchor a card at [index] acts on, or null when none renders there.
  SuggestionAnchor? guardSuggestionAnchorAt(int index) {
    final projection = _guardState?.projection;
    if (projection == null) return null;
    if (index < 0 || index >= projection.length) return null;
    return projection.anchors.anchorAtNode(projection.nodeIdFor(index));
  }

  /// Evaluates every registered row that has no current verdict.
  ///
  /// Deduplicated by list generation plus payload version, so a redraw cannot
  /// re-evaluate a row whose verdict is already current.
  Future<void> evaluateGuardRows() async {
    final lease = contentGuardLease;
    final guard = _guardState;
    if (lease == null || guard == null) return;
    if (!Pref.contentGuardEnabled) return;
    final rows = guard.rows;
    if (rows == null) return;
    final generation = guard.generation;
    // Capture the static verdict for every CURRENT root row before judging any
    // of them: the source operator reads this map, and a row without a snapshot
    // answers unknown rather than being collapsed or counted.
    for (final row in rows) {
      captureGuardSnapshot(row);
    }
    final results = <ReplyDecision>[];
    for (final row in rows) {
      if (isClosed || generation != guard.generation) break;
      final input = guardInputOf(row);
      if (guard.isDecided(input.contentId, input.contentVersion)) continue;
      final content = guardContentOf(row);
      final result = await _owner?.evaluate(content);
      if (result == null) continue;
      // Promote a qualified candidate to visible. Without this the machine
      // never renders a card: a candidate is only a record until presented.
      await _lease?.presentSuggestion(result);
      // Re-validate: presentation is async, and the lease may have been
      // retired (account switch, disable, refresh) while it ran.
      final liveLease = contentGuardLease;
      if (liveLease == null || !liveLease.accepts(result)) continue;
      results.add(
        ReplyDecision.fromPipelineResult(
          result,
          contentVersion: input.contentVersion,
        ),
      );
    }
    if (isClosed || generation != guard.generation) return;
    if (results.isNotEmpty) {
      // NOTE: `apply` re-registers the whole list through `guardInputOf`, which
      // now returns a fresh version (the local blacklist moved the facts), so a
      // refused verdict stays pending instead of being relabelled. That is the
      // mechanism the accept path relies on to re-judge the author's other rows.
      final report = guard.apply(results);
      if (report.applied > 0) {
        _refreshSuggestionCards();
        loadingState.refresh();
      }
    }
    // AI judging starts only here, after any static results have landed: a batch
    // built from rows the static pass has not decided yet would judge a list
    // state that does not exist, and its verdicts would be refused anyway.
    // Scheduling with no new static result is allowed while the last batch did
    // not fail: the per-row marks still dedupe, and an explicit re-evaluation
    // must be able to pick up rows whose marks an interrupted batch released.
    // After a failure the empty pass stays closed so the queue cannot be
    // re-entered by an otherwise idle refresh (that is the "no retry loop"
    // rule); a fresh static result still schedules normally.
    if (results.isNotEmpty || (!_aiBatchFailed && aiGuardEnabled)) {
      unawaited(_scheduleAiVerdicts());
    }
  }

  /// Starts AI judging for the rows of this list.
  ///
  /// Detached and never awaited by the caller: the point is that the list stays
  /// usable while the model answers.
  ///
  /// A call that arrives while the queue is running does not cancel anything and
  /// does not queue a second request: it only asks the running loop to look at
  /// the list again. That single rule is what lets an append and a streaming
  /// batch coexist — the appended rows become candidates of the NEXT plan, and
  /// the batch already on the wire is left to finish.
  Future<void> _scheduleAiVerdicts() async {
    // The single gate every AI path passes through. With no transport - the
    // production state of this slice - this returns before building anything.
    if (!aiGuardEnabled) return;
    final transport = aiVerdictTransport;
    final guard = _guardState;
    final lease = contentGuardLease;
    if (transport == null || guard == null || lease == null) return;
    if (isClosed) return;
    if (guard.rows == null) return;
    await _runAiBatchQueue();
  }

  /// Drives one batch at a time until the list has nothing left to send.
  ///
  /// Batches never overlap: [_sendNextAiBatch] returns only after the batch's
  /// stream ended AND the apply chain drained, so the next plan is built on a
  /// list that already holds every verdict the previous batch produced.
  Future<void> _runAiBatchQueue() async {
    if (_aiQueueRunning) {
      // Not a cancellation and not a second request: a schedule arriving while
      // the queue runs means rows may have been added since the running loop last
      // planned, so it is asked to look at the list once more. Dropping the call
      // instead would lose exactly the appended row this pass exists for.
      _aiQueueWake = true;
      return;
    }
    _aiQueueRunning = true;
    try {
      do {
        _aiQueueWake = false;
        while (!isClosed && await _sendNextAiBatch()) {}
        // A schedule that raced the failure may have set the wake flag; a
        // failed batch still ends this pass, never loops back into the endpoint.
      } while (_aiQueueWake && !isClosed && !_aiBatchFailed);
    } finally {
      _aiQueueRunning = false;
    }
  }

  /// Builds, sends and drains one batch. Returns whether another one may follow.
  ///
  /// False is "this queue is finished", not an error: nothing was plannable, so
  /// re-planning the same list would produce the same empty plan. A failed batch
  /// answers false too — the failure item is data, and rows it did not answer for
  /// are re-judged by the next schedule, never by a retry loop here.
  Future<bool> _sendNextAiBatch() async {
    // Re-read on every batch: the user may close the AI switch, or the whole
    // feature, while a batch is streaming and before the next one is built.
    if (!Pref.contentGuardEnabled || !Pref.contentGuardAiEnabled) return false;
    if (isClosed) return false;
    final transport = aiVerdictTransport;
    final modelId = aiModelId;
    final guard = _guardState;
    final lease = contentGuardLease;
    if (transport == null ||
        modelId.isEmpty ||
        guard == null ||
        lease == null) {
      return false;
    }
    final rows = guard.rows;
    if (rows == null) return false;
    final generation = guard.generation;

    final versions = <String, String>{};
    final threads = <AiPlanThread>[];
    for (final row in rows) {
      final input = guardInputOf(row);
      final text = row.content.message;
      // The batch payload does not collapse its text, so a blank body would
      // reach the model as a real row. Dropped here, never by the planner.
      if (text.trim().isEmpty) continue;
      // Only a statically decided row has a verdict to refine.
      if (!guard.isDecided(input.contentId, input.contentVersion)) continue;
      // Deduplicated within ONE list revision: a row already sent in a batch of
      // this generation is not sent again. The mark carries the generation
      // because a replacement drops every stored presentation (beginList bumps
      // the store, and bumpGeneration discards the rows it supersedes), so a
      // judgement's lifetime is exactly one generation - once it moves, the row
      // must be re-judged or it would keep a verdict whose presentation is gone.
      final String mark = generation.toString() + '|' + input.contentVersion;
      if (_guardAiScheduledVersions[input.contentId] == mark) continue;
      versions[input.contentId] = input.contentVersion;
      threads.add(
        AiPlanThread(
          rootKey: input.contentId,
          rootText: text,
          rootLike: row.hasLike() ? row.like.toInt() : null,
          rootReplyCount: row.hasCount() ? row.count.toInt() : null,
        ),
      );
    }
    if (threads.isEmpty) return false;

    // Budget is a property of the list revision, not of this loop: for a page of
    // 20 eligible roots it is 24 (one batch per twelve rows, rounded up), so the
    // queue stops after 12 + 8 because it runs out of candidates, not because it
    // runs out of budget. A redraw of the same revision cannot raise either
    // number; only a longer list can, and only by its own growth.
    final int budget = AiBatchPlan.rowsBudgetFor(rows.length);
    if (_aiBudgetGeneration != generation) {
      _aiBudgetGeneration = generation;
      _aiRowsBudget = budget;
      _aiRowsSent = 0;
    } else if (budget > _aiRowsBudget) {
      _aiRowsBudget = budget;
    }
    // Same unit and same condition [AiBatchPlan.nextStep] applies internally
    // (`rowsBudgetFor(...) - sentRows < 1`). Restated here so the spent budget is
    // visible at the one place that owns it, and so a future change that loosens
    // the planner cannot turn this loop into an unbounded sender.
    if (_aiRowsSent >= _aiRowsBudget) return false;

    // Batch size is the planner's decision, never a size helper: a helper that
    // floors at 1 would turn an empty plan into a one-row batch and then trip the
    // request's non-empty assertion.
    final plan = AiBatchPlan.nextStep(
      threads,
      rowsInList: rows.length,
      sentRows: _aiRowsSent,
    ).plan;
    if (plan.rows.isEmpty) return false;
    final token = Object();
    _aiBatchToken = token;
    // Stamped BEFORE the request, so a row is never planned twice while the
    // batch carrying it is still on the wire. The marks are also kept beside
    // the unanswered set: a released mark must be the one this batch stamped,
    // never a newer mark another schedule has since written.
    final scheduledMarks = <String, String>{};
    for (final key in plan.keyOfRow.values) {
      final version = versions[key];
      if (version != null) {
        // The read side of this map is the row loop above.
        final mark = generation.toString() + '|' + version;
        _guardAiScheduledVersions[key] = mark;
        scheduledMarks[key] = mark;
      }
    }
    _aiRowsSent += plan.rows.length;

    final request = AiBatchRequest(
      rows: plan.rows,
      mediaTitle: aiMediaTitle,
      mediaSummary: aiMediaSummary,
      stance: _aiStanceSummary(),
    );
    final operator = AiReplyFilterOperator(
      transport: transport,
      modelId: modelId,
    );
    final done = Completer<void>();
    _aiBatchDone = done;
    _aiBatchFailed = false;
    // The rows this batch has not answered for yet. A verdict removes its own
    // key as it arrives; anything left when the stream ends was never judged.
    final unanswered = <String>{...plan.keyOfRow.values};
    // Re-read on every emit: the list may have been recycled between the
    // schedule and this chunk.
    bool isActive() =>
        !isClosed &&
        identical(contentGuardLease, lease) &&
        guard.generation == generation &&
        Pref.contentGuardEnabled &&
        Pref.contentGuardAiEnabled;
    StreamSubscription<AiCallResult>? subscription;
    subscription = operator
        .streamVerdicts(
          request,
          expectedRowIds: plan.keyOfRow.keys.toSet(),
          isActive: isActive,
        )
        .listen(
          (item) {
            if (item is AiCallFailure) {
              _aiBatchFailed = true;
            } else if (item case AiCallVerdict(:final verdict)) {
              final key = plan.keyOfRow[verdict.rowId];
              if (key != null) unanswered.remove(key);
            }
            // Serialized: a verdict is applied before the next one is read, so a
            // late result for the same row cannot overwrite an earlier one.
            //
            // The chain is kept healthy on purpose: a rejected entry would make
            // EVERY later apply skip, and this queue now awaits the chain, so one
            // bad verdict would also stop the pass for the rest of the revision.
            _aiSerialChain = _aiSerialChain
                .then(
                  (_) => _applyAiVerdict(
                    item,
                    token: token,
                    lease: lease,
                    generation: generation,
                    account: _boundAccount,
                    keyOfRow: plan.keyOfRow,
                    versions: versions,
                  ),
                )
                .catchError((Object _) {});
          },
          onError: (Object _) {
            // An error channel is a failed batch even when no failure item made
            // it through: the queue below must not send another batch in this
            // pass.
            _aiBatchFailed = true;
            _releaseUnansweredAiMarks(unanswered, scheduledMarks);
            _finishAiBatch(subscription, done);
          },
          onDone: () {
            // Two endings must not keep the marks of rows they never judged:
            // the stream closed because `isActive()` turned false (the AI
            // switch was turned off mid-batch), or a failure item ended the
            // batch. A normal completion while still active keeps them, which
            // is what makes an append of the same revision skip already
            // planned rows.
            if (_aiBatchFailed || !isActive()) {
              _releaseUnansweredAiMarks(unanswered, scheduledMarks);
            }
            _finishAiBatch(subscription, done);
          },
        );
    // A listen() that settled synchronously has already cleared the completer:
    // keeping its dead subscription would leave the cancel path cancelling a
    // stream nobody is waiting for.
    if (!done.isCompleted) _aiSubscription = subscription;
    await done.future;
    // Waiting for the stream is not enough: the last verdict may still be
    // sitting on the apply chain, and the next plan must see the row it writes.
    await _aiSerialChain;
    // A failed batch ends this queue for the revision. The stream callback
    // released the marks of the rows it never answered for, so a later explicit
    // schedule may re-judge them; no retry loop here, which is what keeps a
    // broken endpoint from being asked again and again in one pass.
    if (_aiBatchFailed) return false;
    // The batch may have ended because the list moved under it: a replacement, an
    // account switch, the AI switch closing or the page closing all cancel it and
    // all release the wait above. Continuing would send a batch for a list that
    // no longer exists - the new revision schedules its own pass.
    if (isClosed) return false;
    if (!identical(contentGuardLease, lease)) return false;
    if (guard.generation != generation) return false;
    return true;
  }

  /// Stance summary to send with the batch, or null when it cannot be read.
  ///
  /// Read once per batch, never per row: the summary is a property of the
  /// account, so a per-row read would cost one box scan per row for one answer.
  /// Synchronous on purpose — [ProfileRepository.stanceSummary] is synchronous,
  /// and awaiting here would open an async window between the decision to send
  /// and the rows it sends.
  ///
  /// Null means **unknown**, not "this user has no stance": the transport then
  /// omits the field, and a model can tell an absent field from an empty string.
  /// Every failed read therefore degrades to null — a corrupt profile must never
  /// be able to stop the static pass's rows from being judged.
  ///
  /// The summary is user-authored text and is never printed or logged here.
  String? _aiStanceSummary() {
    final guardBox = GStorage.contentGuard;
    final bound = _boundAccount;
    if (guardBox == null || bound == null) return null;
    try {
      return ProfileRepository(
        store: HiveKeyValueStore(guardBox),
        account: bound,
      ).stanceSummary(maxRunes: AiBatchRequest.stanceMaxLength);
    } on Object {
      return null;
    }
  }

  /// Releases the "already scheduled" marks of rows a batch never answered for.
  ///
  /// Only the exact mark this batch stamped is removed: a newer schedule may
  /// have written a fresh mark for the same key, and removing that one would
  /// make the row plannable twice in one revision.
  void _releaseUnansweredAiMarks(
    Set<String> unanswered,
    Map<String, String> scheduledMarks,
  ) {
    for (final key in unanswered) {
      final mark = scheduledMarks[key];
      if (mark != null && _guardAiScheduledVersions[key] == mark) {
        _guardAiScheduledVersions.remove(key);
      }
    }
  }

  /// Ends this batch's turn: forgets the subscription and releases the queue.
  ///
  /// The token is NOT cleared here: a result already queued on the serial chain
  /// still belongs to this batch and must be allowed to land.
  ///
  /// Both `onDone` and `onError` land here. A failed batch is not retried by
  /// this queue: it ends the pass. The rows it never answered for already had
  /// their marks released by the callback, so the next explicit schedule can
  /// re-judge them instead of being suppressed for the whole generation.
  void _finishAiBatch(
    StreamSubscription<AiCallResult>? subscription,
    Completer<void> done,
  ) {
    if (identical(_aiSubscription, subscription)) _aiSubscription = null;
    // Only its OWN batch's wait is released: a late callback from a subscription
    // that was cancelled or superseded must not wake the batch in flight. Keyed
    // by the completer rather than by the subscription because this can run
    // before [_aiSubscription] is assigned, when listen() settles immediately.
    if (!identical(_aiBatchDone, done)) return;
    _aiBatchDone = null;
    if (!done.isCompleted) done.complete();
  }

  /// Releases whoever is waiting for the batch in flight to stop reaching this
  /// list. Called by the cancel path, which never sees an `onDone`.
  void _completeAiBatchWait() {
    final done = _aiBatchDone;
    _aiBatchDone = null;
    if (done == null || done.isCompleted) return;
    done.complete();
  }

  /// Cancels the batch in flight. Every caller that invalidates the list uses
  /// this; the token is cleared first so a queued callback drops out.
  void _cancelAiSubscription() {
    _aiBatchToken = null;
    final subscription = _aiSubscription;
    _aiSubscription = null;
    // A cancelled subscription never delivers onDone, so the queue waiting for it
    // must be released here or it would hold this list's AI pass forever.
    _completeAiBatchWait();
    // Nothing was in flight: the per-row marks still describe rows that were
    // never judged, so they must survive - clearing unconditionally would make
    // the dedupe in _scheduleAiVerdicts dead code, because every schedule calls
    // this first.
    if (subscription == null) return;
    // A cancelled batch never judged its rows, so their marks go with it.
    _guardAiScheduledVersions.clear();
    unawaited(subscription.cancel());
  }

  /// Applies one AI result, or drops it.
  ///
  /// Nothing here throws: the consumer is a page, and a stream item is not a
  /// place an exception may cross.
  Future<void> _applyAiVerdict(
    AiCallResult item, {
    required Object token,
    required ContentGuardLease lease,
    required int generation,
    required AccountScope? account,
    required Map<String, String> keyOfRow,
    required Map<String, String> versions,
  }) async {
    if (item case AiCallFailure(:final errorCode)) {
      // Only the code is kept - never the transport's message - and nothing is
      // rolled back: the failure is about the rows with no verdict, not about
      // the ones already written.
      guardAiLastFailureCode = errorCode;
      return;
    }
    if (item is! AiCallVerdict) return;
    final verdict = item.verdict;
    // The batch index is emission order and addresses nothing: the local key map
    // is the only correct way back to a content id.
    final contentId = keyOfRow[verdict.rowId];
    if (contentId == null) return;
    final version = versions[contentId];
    if (version == null) return;
    // allow and any low-confidence verdict contribute no tag, so they carry no
    // signal at all and are dropped before an evaluation is spent on them.
    final newTags = AiVerdictSource.inputTagsFor(
      verdict: verdict.verdict,
      confidence: verdict.confidence,
    );
    if (newTags.isEmpty) return;
    if (!_aiStillValid(
      token: token,
      lease: lease,
      generation: generation,
      account: account,
    )) {
      return;
    }
    final row = _aiTargetRow(contentId, version);
    final owner = _owner;
    final guard = _guardState;
    if (row == null || owner == null || guard == null) return;
    final content = guardContentOf(row, tags: newTags);
    // recordLedger: false - an AI signal is display evidence and must never
    // become accounting against the author.
    final result = await owner.evaluate(content, recordLedger: false);
    if (result == null) return;
    // Re-checked AFTER the await: the account, the list or the row may have
    // moved while the pass ran, and each of those makes this an answer about a
    // list that no longer exists.
    if (!_aiStillValid(
      token: token,
      lease: lease,
      generation: generation,
      account: account,
    )) {
      return;
    }
    if (_aiTargetRow(contentId, version) == null) return;
    final liveLease = contentGuardLease;
    if (liveLease == null || !liveLease.accepts(result)) return;
    final report = guard.apply(<ReplyDecision>[
      ReplyDecision.fromPipelineResult(result, contentVersion: version),
    ]);
    if (report.applied == 0) return;
    // A revision pulse, never a list refresh: a refresh would re-enter the
    // commit listener and feed this back-fill into the static pass.
    guardAiRevision.value++;
  }

  /// The registered row an AI verdict may target, or null.
  ///
  /// Null covers every reason the row is no longer writable: it left the list,
  /// or its payload revision moved since the batch was scheduled.
  ReplyInfo? _aiTargetRow(String contentId, String scheduledVersion) {
    final guard = _guardState;
    final rows = guard?.rows;
    if (guard == null || rows == null) return null;
    final index = rows.indexWhere((row) => row.id.toString() == contentId);
    if (index < 0) return null;
    final row = rows[index];
    if (guardInputOf(row).contentVersion != scheduledVersion) return null;
    return row;
  }

  /// Whether the identities captured at schedule time still hold.
  bool _aiStillValid({
    required Object token,
    required ContentGuardLease lease,
    required int generation,
    required AccountScope? account,
  }) {
    if (isClosed) return false;
    if (!identical(_aiBatchToken, token)) return false;
    if (!Pref.contentGuardEnabled) return false;
    if (!identical(contentGuardLease, lease)) return false;
    final guard = _guardState;
    if (guard == null || guard.generation != generation) return false;
    final boundAccount = _boundAccount;
    if (boundAccount == null || boundAccount != account) return false;
    return true;
  }

  /// Records a static snapshot for [row] from the authoritative legacy verdict.
  ///
  /// The five filters are NOT reimplemented here: the snapshot carries only the
  /// fact that the existing filter already decided, and the source operator maps
  /// it. An unmapped reason stays `unknown` — never `clear`.
  void captureGuardSnapshot(ReplyInfo row) {
    final guard = _guardState;
    if (guard == null) return;
    final input = guardInputOf(row);
    // Always overwritten for the version being captured: a comment that was
    // edited, whose like count crossed an exemption threshold, or whose filter
    // settings changed is a NEW version, and keeping the previous snapshot would
    // let a stale static verdict outlive the facts it judged.
    _guardSnapshots[input.contentId] = StaticReplySnapshot.fromHits(
      commentId: input.contentId,
      authorUid: input.authorUid,
      contentVersion: input.contentVersion,
      requestScopeId: _boundAccount?.id ?? '',
      hits: ReplyGrpc.collectBlockReasonHits(row),
    );
  }

  /// True while a card decision is in flight, so a double click cannot run
  /// two writes for one anchor.
  bool _decidingSuggestion = false;

  bool get isDecidingSuggestion => _decidingSuggestion;

  /// Accepts the suggestion rendered at [anchor]: adds the author to the LOCAL
  /// blacklist only, never the platform blacklist.
  Future<bool> acceptGuardSuggestion(SuggestionAnchor anchor) =>
      _decideGuardSuggestion(anchor, accept: true);

  /// Rejects the suggestion at [anchor]; unlike a snooze it does not come back.
  Future<bool> rejectGuardSuggestion(SuggestionAnchor anchor) =>
      _decideGuardSuggestion(anchor, accept: false);

  /// Shared accept/reject path.
  ///
  /// Validates against the ANCHOR, not a cached suggestion: the anchor is what
  /// the card was drawn for, and the machine's current state is re-read so a
  /// card another list already decided cannot be decided again here.
  Future<bool> _decideGuardSuggestion(
    SuggestionAnchor anchor, {
    required bool accept,
  }) async {
    if (_decidingSuggestion) return false;
    final lease = contentGuardLease;
    final guard = _guardState;
    if (lease == null || guard == null) return false;
    if (!Pref.contentGuardEnabled || !Pref.contentGuardSuggestionsEnabled) {
      return false;
    }
    // The account must still be the one this list was built for.
    final account = contentGuardRequestScope;
    if (account == null || account != _boundAccount) return false;
    // The anchor must still be a visible candidate for THIS list revision.
    final projection = guard.projection;
    if (projection == null) return false;
    final decisions = lease.service.suggestions.applyTo(projection.anchors);
    // Resolve the CURRENT anchor and compare every identity field, not just the
    // node id: a refresh can reuse a node id for a different author or slot, and
    // acting on the caller's stale object would then decide the wrong person.
    final live = decisions.where(
      (item) =>
          item.shouldRender &&
          item.anchor.nodeId == anchor.nodeId &&
          item.anchor.authorUid == anchor.authorUid &&
          item.anchor.contentId == anchor.contentId &&
          // Account and surface live on the RUN key, not on the anchor: an
          // anchor is one run of one author, and its scope is the run's.
          item.anchor.runKey.accountScopeId == anchor.runKey.accountScopeId &&
          item.anchor.runKey.surface == anchor.runKey.surface &&
          item.anchor.stableOrderKey == anchor.stableOrderKey,
    );
    if (live.isEmpty) return false;
    final resolved = live.first.anchor;
    final clickLease = lease;
    final clickGuard = guard;
    final clickGeneration = projection.generation;
    final clickFacts = _guardPolicyFacts;
    _decidingSuggestion = true;
    try {
      final result = accept
          ? await lease.service.suggestions.acceptAnchor(
              resolved,
              decidedBy: 'page',
            )
          : await lease.service.suggestions.rejectAnchor(
              resolved,
              decidedBy: 'page',
            );
      if (result == null) return false;
      // Re-validate AFTER the await: the account may have switched or the
      // feature been disabled while the write was in flight.
      if (!Pref.contentGuardEnabled || !Pref.contentGuardSuggestionsEnabled) {
        return false;
      }
      final nowAccount = contentGuardRequestScope;
      if (nowAccount == null || nowAccount != _boundAccount) return false;
      // The SAME lease, guard and list generation as the click: a refresh, or an
      // account A -> B -> A round trip, produces a new lease/generation, and a
      // non-null lease alone would happily accept the write into the new list.
      if (!identical(contentGuardLease, clickLease)) return false;
      if (!identical(_guardState, clickGuard)) return false;
      if (clickGuard.projection?.generation != clickGeneration) return false;
      if (!identical(_guardPolicyFacts, clickFacts)) return false;
      if (accept) {
        final mid = int.tryParse(anchor.authorUid);
        if (mid == null || mid <= 0) return false;
        // Local blacklist only. `Pref.setBlackMid` mutates `GlobalData().blackMids`
        // in place, which is a static-filter input, so this also moves every
        // row's revision for that author.
        Pref.setBlackMid(mid);
        // Only after the local block landed. The target is the AUTHOR, not the
        // reply the card was drawn for: accepting a suggestion is a stance on
        // the person. Not awaited, so a ledger write cannot fail the accept.
        //
        // Built from _boundAccount rather than through
        // contentGuardFeedbackSink(Account): this list is scoped to a
        // verified AccountScope, and re-deriving a scope from a live Account
        // would decide the write twice.
        final store = GStorage.contentGuard;
        final bound = _boundAccount;
        if (store != null && bound != null) {
          // The comment the card was drawn for, resolved from the list this
          // action was validated against. Without it the stored block event has
          // no target text, and `selectStanceEvidence` drops every textless
          // event, so an accepted suggestion could never teach the profile.
          String? commentText;
          final rows = clickGuard.rows;
          if (rows != null) {
            for (final row in rows) {
              if (row.id.toString() == resolved.contentId) {
                commentText = row.content.message;
                break;
              }
            }
          }
          unawaited(
            ReplyFeedbackSink(
              recorder: FeedbackRecorder(
                store: HiveKeyValueStore(store),
                account: bound,
              ),
              scope: bound,
            ).onAuthorBlocked(
              authorId: anchor.authorUid,
              commentText: commentText,
            ),
          );
        }
        // The local blacklist is now a filter input for this author's rows, so
        // re-derive the facts before re-judging them: their old verdicts and
        // their old static snapshots were computed for a configuration that no
        // longer exists.
        _guardPolicyFacts = replyGuardLivePolicyFacts();
        // Only an accept changes a filter input. A reject leaves the verdicts
        // exactly as they are, so re-judging would rewrite the whole list for
        // nothing.
        await _rejudgeAuthorRows(anchor.authorUid);
      }
      _refreshSuggestionCards();
      loadingState.refresh();
      return true;
    } finally {
      _decidingSuggestion = false;
    }
  }

  /// Re-judges every registered row of [authorUid] under the current policy.
  ///
  /// Accepting a suggestion adds the author to the local blacklist, which is one
  /// of the facts the static filter reads. Without this the author's other rows
  /// would keep their pre-accept verdicts: `isDecided` compares a version that
  /// no longer matches, so they would render as pending forever instead of
  /// becoming collapsed rows, and their suggestion anchors would survive a card
  /// the user already acted on.
  ///
  /// Rows of other authors are left exactly as they are — a decision about one
  /// author must not invalidate every other row in the list.
  Future<void> _rejudgeAuthorRows(String authorUid) async {
    final guard = _guardState;
    final owner = _owner;
    if (guard == null || owner == null) return;
    final rows = guard.rows;
    if (rows == null) return;
    _reindexOrder(rows);
    final generation = guard.generation;
    final results = <ReplyDecision>[];
    for (final row in rows) {
      if (isClosed || generation != guard.generation) break;
      if (row.mid.toString() != authorUid) continue;
      // Re-capture FIRST: the snapshot must describe the same revision the
      // content below is evaluated as, or the source operator answers with an
      // identity mismatch.
      captureGuardSnapshot(row);
      final input = guardInputOf(row);
      final result = await owner.evaluate(guardContentOf(row));
      if (result == null) continue;
      final liveLease = contentGuardLease;
      if (liveLease == null || !liveLease.accepts(result)) continue;
      results.add(
        ReplyDecision.fromPipelineResult(
          result,
          contentVersion: input.contentVersion,
        ),
      );
    }
    if (results.isEmpty || isClosed || generation != guard.generation) return;
    // Register the whole list again so the new revisions are what the bridge
    // compares against, then apply: only same-author rows carry new results, so
    // every other row's stored verdict survives by identity.
    guard.commit(rows);
    guard.apply(results);
  }

  /// [GuardContent] a row is evaluated as.
  ///
  /// [tags] are the extra rule inputs this evaluation should see. The default is
  /// empty, which is what every pre-existing caller passes and therefore keeps
  /// the static pass byte-identical; the AI path passes the tags its verdict
  /// maps to, which is the only way that signal reaches the rule set.
  GuardContent guardContentOf(ReplyInfo row, {List<String> tags = const []}) {
    final account = _boundAccount;
    if (account == null) {
      throw StateError('ContentGuard content built without a bound account');
    }
    final content = row.content;
    final input = guardInputOf(row);
    return GuardContent(
      contentId: input.contentId,
      contentType: ContentType.comment,
      surface: guardSurface,
      occurrenceKey: input.contentId,
      authorUid: input.authorUid,
      parentId: null,
      text: content.message,
      title: null,
      tags: tags,
      media: <MediaRef>[
        for (final picture in content.pictures)
          if ((picture.imgSrc ?? '').isNotEmpty)
            MediaRef(
              id: picture.imgSrc!,
              type: MediaType.image,
              url: picture.imgSrc!,
              width: picture.imgWidth.toInt(),
              height: picture.imgHeight.toInt(),
            ),
        if (row.member.face.isNotEmpty)
          MediaRef(
            id: row.mid.toString(),
            type: MediaType.avatar,
            url: row.member.face,
          ),
      ],
      account: account,
      context: ContentContext(
        threadId: input.threadId,
        videoId: oid.toString(),
      ),
      contentVersion: input.contentVersion,
    );
  }

  /// The [CommentInput] a row is registered with.
  ///
  /// The payload revision is [replyGuardVersionOfReply] over this list's facts —
  /// the SAME call the row widget makes. Deriving it here independently (a local
  /// digest, a concatenation, a second settings read) is how the controller and
  /// the widget drift apart, and the symptom is silent: every row renders as
  /// pending forever because the two revisions never compare equal.
  ///
  /// `countsAsViolation` is deliberately **false**: attribution is a statement
  /// the pipeline makes, and the bridge reads it from the applied decision. The
  /// legacy reason map is not an attribution source — it holds "keyword hit" and
  /// "level too low" as readily as a genuine violation, and using it here would
  /// let a card anchor on an unjudged row.
  ///
  /// `isHiddenPlaceholder` is likewise false: the caller does not know yet
  /// whether this row will be collapsed, and the bridge derives the placeholder
  /// flag from the applied decision.
  CommentInput guardInputOf(ReplyInfo row) {
    final facts = _guardPolicyFacts ?? replyGuardLivePolicyFacts();
    _guardPolicyFacts = facts;
    return CommentInput(
      contentId: row.id.toString(),
      contentVersion: replyGuardVersionOfReply(row, facts),
      stableOrderKey: _guardOrderKeyOf(row),
      authorUid: row.mid.toString(),
    );
  }

  @override
  Future<void> queryData([bool isRefresh = true]) async {
    // Reconcile before the fetch, not after: the transport reads
    // [retainBlockedReplies] while the request is being built, and a settings
    // change or account switch must decide that request rather than the next.
    if (isRefresh) {
      await syncContentGuard();
    }
    await super.queryData(isRefresh);
  }

  @override
  void onClose() {
    _retireGuard();
    super.onClose();
  }
}
