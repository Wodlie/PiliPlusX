/// Drives ContentGuard's AI back-fill (slice 1C-3) through a fake transport.
///
/// ## What is under test
///
/// The driver in ReplyGuardListMixin, end to end: a list is committed, the static
/// pass decides its rows, a batch is built and sent, and each verdict the
/// transport streams back is applied (or refused) by the same code the page runs.
/// Nothing here re-implements the driver: the controller is a real
/// RootReplyController subclass, the pipeline is the real ContentGuardService,
/// and the only fake is the network transport.
///
/// ## Why the AI rules matter to these checks
///
/// AiVerdictSource.createRules() must be part of the owner's rule set
/// (reply_guard_mixin.dart attaches it while aiGuardEnabled). Without those two
/// "tags IN [...]" rules the tags _applyAiVerdict passes in reach no rule, every
/// verdict recomputes the static presentation, PresenterStore.putCurrent refuses
/// the identical row and guardAiRevision never moves. Every "applies" assertion
/// below would then fail - which is exactly what makes these checks able to tell
/// a working back-fill from an inert one.
///
/// ## Determinism
///
/// No real timers and no real network. The fake transport hands out a
/// StreamController per batch, so a test decides when (and whether) a batch
/// finishes; the driver's detached passes are driven to completion with
/// pumpEventQueue(). Nothing sleeps and nothing races.
library;

import 'dart:async';
import 'dart:io';

import 'package:PiliPlus/grpc/bilibili/main/community/reply/v1.pb.dart'
    show Content, MainListReply, Member, ReplyInfo;
import 'package:PiliPlus/grpc/reply.dart' show ReplyGrpc;
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/pages/common/reply/reply_controller.dart';
import 'package:PiliPlus/pages/common/reply/reply_guard_mixin.dart';
import 'package:PiliPlus/services/content_guard/feedback/feedback_event.dart'
    show FeedbackEvent, FeedbackKind;
import 'package:PiliPlus/services/content_guard/feedback/feedback_recorder.dart';
import 'package:PiliPlus/services/content_guard/feedback/profile_atom.dart'
    show ProfilePolarity;
import 'package:PiliPlus/services/content_guard/feedback/profile_repository.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope.dart';
import 'package:PiliPlus/services/content_guard/model/account_scope_adapter.dart'
    show scopeOf;
import 'package:PiliPlus/services/content_guard/operator/ai/ai_reply_batch_plan.dart';
import 'package:PiliPlus/services/content_guard/operator/ai/ai_transport.dart';
import 'package:PiliPlus/services/content_guard/source/ai_verdict_source.dart';
import 'package:PiliPlus/services/content_guard/storage/content_guard_storage_keys.dart';
import 'package:PiliPlus/services/content_guard/storage/key_value_store.dart';
import 'package:PiliPlus/utils/accounts.dart' show Accounts;
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart' show Pref;
import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';

import '../support/test_root_reply_controller.dart';

/// Transport double in the shape ai_reply_operator_test.dart established: every
/// call is recorded, and the stream it hands back is driven by the test.
final class _FakeTransport implements AiVerdictTransport {
  final List<AiBatchRequest> calls = <AiBatchRequest>[];
  final List<StreamController<String>> sources = <StreamController<String>>[];

  @override
  Stream<String> streamBatch(AiBatchRequest request) {
    calls.add(request);
    final source = StreamController<String>();
    sources.add(source);
    return source.stream;
  }

  /// Whether the batch at [index] still has a live subscriber.
  ///
  /// This is how a check distinguishes "the driver dropped the item on a
  /// validity test" from "the driver cancelled the batch".
  bool hasSubscriber(int index) => sources[index].hasListener;

  /// Feeds one JSONL line into the batch at [index], then lets the driver settle.
  Future<void> emit(int index, String line) async {
    sources[index].add(line);
    await _settle();
  }

  /// Fails the batch at [index] on its error channel.
  Future<void> fail(int index, Object error) async {
    sources[index].addError(error);
    await _settle();
  }

  /// Ends the batch at [index] normally: the model simply stopped answering.
  ///
  /// A finished batch leaves no in-flight subscription, which is the condition
  /// under which the per-row "already scheduled" marks have to survive.
  Future<void> finish(int index) async {
    if (!sources[index].isClosed) await sources[index].close();
    await _settle();
  }

  Future<void> dispose() async {
    for (final source in sources) {
      if (!source.isClosed) await source.close();
    }
  }
}

/// A controller whose AI wiring is set by the test.
class _GuardedController extends TestRootReplyController
    with ReplyGuardListMixin<MainListReply> {
  _GuardedController({
    required super.oid,
    required super.replyType,
    this.transport,
    this.modelId = 'test-model',
  });

  final AiVerdictTransport? transport;

  @override
  final String modelId;

  @override
  AiVerdictTransport? get aiVerdictTransport => transport;

  @override
  String get aiModelId => modelId;
}

/// A controller that overrides nothing: the production default of this slice.
///
/// Proves the mixin's own defaults (null transport, empty model id) keep the AI
/// pass off, rather than only proving that a test-owned field defaults to null.
class _DefaultAiController extends TestRootReplyController
    with ReplyGuardListMixin<MainListReply> {
  _DefaultAiController({required super.oid, required super.replyType});
}

/// A controller that supplies the subject context a video page has loaded.
class _MediaContextController extends TestRootReplyController
    with ReplyGuardListMixin<MainListReply> {
  _MediaContextController({
    required super.oid,
    required super.replyType,
    required this.transport,
    this.title,
    this.summary,
  });

  final AiVerdictTransport? transport;
  final String? title;
  final String? summary;

  @override
  AiVerdictTransport? get aiVerdictTransport => transport;

  @override
  String get aiModelId => 'test-model';

  @override
  String? get aiMediaTitle => title;

  @override
  String? get aiMediaSummary => summary;
}

/// One root comment.
///
/// like/count are left unset on purpose: the planner then sees "unknown
/// engagement" instead of a zero and promotes no thread, so batch row ids keep
/// list order.
ReplyInfo _reply({required int id, required String message, int mid = 9001}) =>
    ReplyInfo(
      id: Int64(id),
      mid: Int64(mid),
      ctime: Int64(1700000000),
      content: Content()..message = message,
      member: Member()..level = Int64(6),
    );

/// One verdict line in the operator's JSONL wire format.
String _verdictLine(
  String rowId, {
  String verdict = 'block',
  String confidence = 'high',
}) => '{"rowId":"$rowId","verdict":"$verdict","confidence":"$confidence"}\n';

/// Runs the event loop until the driver's detached passes have finished.
Future<void> _settle() async {
  for (var i = 0; i < 12; i++) {
    await pumpEventQueue();
  }
}

/// Commits [rows] as the list on screen, through the public state the page uses.
Future<void> _commit(
  ReplyController<MainListReply> controller,
  List<ReplyInfo> rows,
) async {
  controller.loadingState.value = Success<List<ReplyInfo>?>(rows);
  await _settle();
}

/// Every key/value currently in the dedicated ContentGuard box.
Map<dynamic, dynamic> _guardStoreMap() =>
    Map<dynamic, dynamic>.from(GStorage.contentGuard!.toMap());

/// Asserts the three pref gates of the shared fixture are open.
///
/// Five gates decide whether a batch is built: contentGuardEnabled,
/// contentGuardAiEnabled, a transport, aiModelId and contentGuardAiEndpoint.
/// `bind` supplies the transport and the model id; these three come from setUp.
/// Asserting them keeps the invariant honest - a case whose own subject is a
/// different gate must not be able to pass because a pref was left closed.
void _expectPrefGatesOpen() {
  expect(Pref.contentGuardEnabled, isTrue);
  expect(Pref.contentGuardAiEnabled, isTrue);
  expect(Pref.contentGuardAiEndpoint, isNotEmpty);
}

/// The profile repository of [scope], built the way the mixin builds it.
///
/// Same box and same account scope, never a fabricated one: the namespace the
/// mixin reads is the durable id of the live session account, and a stand-in
/// scope would put the atoms somewhere the batch never looks.
ProfileRepository _profileOf(AccountScope scope) => ProfileRepository(
  store: HiveKeyValueStore(GStorage.contentGuard!),
  account: scope,
);

/// Prefix of the violation namespace, assembled without interpolation.
final String _violationMarker = '.' + ContentGuardStorageKeys.violations + '.';

/// Drops the durable namespace while keeping the box-move marker.
///
/// The marker is what ContentGuardBoxMove.isReady reads; wiping it would make
/// every syncContentGuard() retire instead of binding.
Future<void> _resetGuardStore() async {
  final box = GStorage.contentGuard!;
  final stale = <dynamic>[
    for (final key in box.keys)
      if (key is String &&
          key != ContentGuardStorageKeys.boxMoveMarker &&
          key.startsWith(ContentGuardStorageKeys.root))
        key,
  ];
  for (final key in stale) {
    await box.delete(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('pili_ai_commit_test_');
    debugSetAppSupportDirPath(tempDir.path);
    await GStorage.init();
    expect(
      GStorage.contentGuard,
      isNotNull,
      reason: 'syncContentGuard degrades without the dedicated box',
    );
    // The one-shot move has already finished for this install; every check below
    // depends on the guard accepting the namespace.
    await GStorage.contentGuard!.put(
      ContentGuardStorageKeys.boxMoveMarker,
      ContentGuardStorageKeys.boxMoveDone,
    );
  });

  // Five gates decide whether a batch is built: the feature switch, the AI
  // opt-in, a transport, a model id and an endpoint. Transport and model id are
  // controller state (`_GuardedController` / `bind`); the other three are prefs
  // written here. Opening all three means every case starts out able to build a
  // batch, so a case that expects one is failing on its own subject rather than
  // on a gate nobody meant to close - the vacuity this file had before.
  setUp(() async {
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, true);
    await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, true);
    await GStorage.setting.put(
      SettingBoxKey.contentGuardAiEndpoint,
      'https://ai.example.com/v1',
    );
    await GStorage.setting.put(
      SettingBoxKey.contentGuardSuggestionsEnabled,
      false,
    );
    await _resetGuardStore();
    // The static filter's caches are global; reset them so no check inherits a
    // keyword or goods verdict from another one.
    // These are statics on a namespace class, not members of an instance: a
    // cascade needs a receiver, and `ReplyGrpc` is a type.
    ReplyGrpc.enableFilter = false;
    ReplyGrpc.replyRegExp = RegExp('', caseSensitive: false);
    ReplyGrpc.antiGoodsReply = false;
    ReplyGrpc.minLevelForReply = 0;
    ReplyGrpc.showBlockedReplyBanner = false;
    for (final key in <String>[
      SettingBoxKey.enableAtFilter,
      SettingBoxKey.enableAtFilterPureAt,
      SettingBoxKey.enableAtFilterBodyLength,
      SettingBoxKey.enableAtFilterAtCount,
      SettingBoxKey.enableAtFilterLikeExempt,
    ]) {
      await GStorage.setting.put(key, false);
    }
  });

  tearDownAll(() async {
    await GStorage.close();
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  });

  /// Binds a controller the way a page does, and closes it before the next test.
  _GuardedController bind({
    required String tag,
    AiVerdictTransport? transport,
    String modelId = 'test-model',
  }) {
    final controller = _GuardedController(
      oid: 4321,
      replyType: 1,
      transport: transport,
      modelId: modelId,
    );
    Get.put<_GuardedController>(controller, tag: tag);
    addTearDown(() {
      if (!controller.isClosed) controller.onClose();
    });
    return controller;
  }

  test('ai_disabled_by_default_changes_nothing', () async {
    // This case tests two of the five gates: no transport and an empty model id.
    // The feature switch, the opt-in and the endpoint must therefore be WIDE
    // OPEN, or "nothing happened" would be the pref state talking instead of the
    // missing transport the case is about.
    _expectPrefGatesOpen();
    // (a) The mixin's own default: no transport, no model id. This is the
    // production state of the slice, so it must be the default and not merely a
    // field a test left null.
    final plain = _DefaultAiController(oid: 4321, replyType: 1);
    Get.put<_DefaultAiController>(plain, tag: 'default');
    addTearDown(() {
      if (!plain.isClosed) plain.onClose();
    });
    expect(plain.aiVerdictTransport, isNull);
    expect(plain.aiModelId, isEmpty);
    expect(plain.aiGuardEnabled, isFalse);

    await plain.syncContentGuard();
    await _commit(plain, <ReplyInfo>[_reply(id: 1001, message: 'first body')]);

    // The static pass really ran: the row carries a decision, not a pending
    // placeholder. Without this the empty call list below would prove nothing.
    expect(plain.contentGuardProjection, isNotNull);
    expect(
      plain.contentGuardProjection!.forContentId('1001')!.isAllowed,
      isTrue,
    );
    expect(plain.guardAiRevision.value, 0);
    expect(plain.guardAiLastFailureCode, isNull);

    // (b) A wired transport with an empty model id: the fake is reachable, and
    // is still never called.
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final noModel = bind(tag: 'no-model', transport: fake, modelId: '');
    expect(noModel.aiVerdictTransport, isNotNull);
    expect(noModel.aiGuardEnabled, isFalse);

    await noModel.syncContentGuard();
    await _commit(noModel, <ReplyInfo>[
      _reply(id: 2001, message: 'second body'),
    ]);

    expect(fake.calls, isEmpty);
    expect(fake.sources, isEmpty);
    expect(noModel.guardAiRevision.value, 0);
    expect(noModel.guardAiLastFailureCode, isNull);
  });

  test('empty_plan_sends_nothing', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'empty-plan', transport: fake);
    // Its subject is the blank-body rule, so all five gates must hold - otherwise
    // "nothing sent" would be the closed gate talking, not the blank body.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    // A decided row whose body is blank: the static pass has a verdict for it, so
    // it reaches the scheduler, and the scheduler must drop it there.
    await _commit(controller, <ReplyInfo>[_reply(id: 1001, message: '   ')]);

    expect(
      controller.contentGuardProjection!.forContentId('1001')!.isAllowed,
      isTrue,
      reason: 'the row is decided, so "nothing sent" is the blank-body rule',
    );
    expect(fake.calls, isEmpty);
    expect(fake.sources, isEmpty);
    expect(controller.guardAiRevision.value, 0);
  });

  test('first_verdict_applies_before_stream_done', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'first-verdict', transport: fake);
    // It tests when a verdict lands, so all five gates must hold before a batch
    // exists at all.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 1001, message: 'a sharp comment'),
    ]);

    expect(fake.calls, hasLength(1));
    final before = controller.contentGuardProjection!.forContentId('1001')!;
    expect(before.isAllowed, isTrue);
    expect(controller.guardAiRevision.value, 0);

    // One verdict, and the stream is deliberately left open.
    fake.sources.single.add(_verdictLine('r0'));
    await _settle();

    expect(
      fake.sources.single.isClosed,
      isFalse,
      reason: 'the apply must not wait for the batch to finish',
    );
    expect(fake.hasSubscriber(0), isTrue);
    expect(controller.guardAiRevision.value, 1);

    final after = controller.contentGuardProjection!.forContentId('1001')!;
    expect(after.isCollapsed, isTrue, reason: 'block + high collapses the row');
    expect(after.reasonCodes, contains(AiVerdictSource.collapseReasonCode));
    expect(after.contentVersion, before.contentVersion);
  });

  test('stale_lease_or_edited_row_is_dropped', () async {
    // (a) This half tests the feature switch as a GATE: it closes
    // contentGuardEnabled mid-test and expects the lease to stop answering. Every
    // gate must therefore be open first, and the restore below reopens only that
    // one switch - the opt-in and the endpoint were never touched.
    _expectPrefGatesOpen();
    // (a) The lease is gone before the verdict is emitted.
    final leaseFake = _FakeTransport();
    addTearDown(leaseFake.dispose);
    final leaseController = bind(tag: 'stale-lease', transport: leaseFake);
    expect(leaseController.aiGuardEnabled, isTrue);
    await leaseController.syncContentGuard();
    await _commit(leaseController, <ReplyInfo>[
      _reply(id: 1001, message: 'a sharp comment'),
    ]);

    final leaseBefore = leaseController.contentGuardProjection!.forContentId(
      '1001',
    )!;
    expect(leaseBefore.isAllowed, isTrue);

    // Switching the feature off is the documented way contentGuardLease stops
    // answering: the batch loses its lease while its stream stays open.
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, false);
    expect(leaseController.contentGuardLease, isNull);
    expect(
      leaseFake.hasSubscriber(0),
      isTrue,
      reason: 'the drop must come from the lease, not from a cancel',
    );

    leaseFake.sources.single.add(_verdictLine('r0'));
    await _settle();

    expect(leaseController.guardAiRevision.value, 0);
    expect(leaseController.guardAiLastFailureCode, isNull);
    expect(
      leaseController.contentGuardProjection!.forContentId('1001')!.isAllowed,
      isTrue,
      reason: 'the projection must not move for a verdict that lost its lease',
    );
    await GStorage.setting.put(SettingBoxKey.contentGuardEnabled, true);

    // (b) The row's payload revision moves after the batch was built.
    final editedFake = _FakeTransport();
    addTearDown(editedFake.dispose);
    final editedController = bind(tag: 'edited-row', transport: editedFake);
    // (b) Its subject is the row-version check, so all five gates must hold: a
    // closed gate would drop the verdict for the wrong reason.
    expect(editedController.aiGuardEnabled, isTrue);
    await editedController.syncContentGuard();
    final rows = <ReplyInfo>[_reply(id: 3001, message: 'original body')];
    await _commit(editedController, rows);

    final editedBefore = editedController.contentGuardProjection!.forContentId(
      '3001',
    )!;
    expect(editedBefore.isAllowed, isTrue);

    // An edit after scheduling: the verdict is about text that is no longer on
    // screen, so _aiTargetRow must refuse it. The lease and the subscription are
    // untouched here, which is what isolates this check from (a).
    rows.single.content.message = 'edited body';

    editedFake.sources.single.add(_verdictLine('r0'));
    await _settle();

    expect(
      editedFake.hasSubscriber(0),
      isTrue,
      reason: 'still subscribed: only the row-version check can drop this',
    );
    expect(editedController.guardAiRevision.value, 0);
    expect(
      editedController.contentGuardProjection!.forContentId('3001')!.isAllowed,
      isTrue,
    );
  });

  test('ai_backfill_never_writes_ledger', () async {
    // A goods comment is the one static reason that attributes a violation
    // (StaticReplyAttribution.goods is true), so the static pass writes a ledger
    // entry. A *recording* AI pass would then merge its own reason code into that
    // entry - a structural change, independent of the clock.
    ReplyGrpc.antiGoodsReply = true;
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'ledger', transport: fake);
    // Its subject is the missing ledger write on back-fill, so all five gates
    // must hold - with no batch there is no back-fill to observe.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 4001, message: 'look https://gaoneng.bilibili.com/tetris/1'),
    ]);

    expect(
      controller.contentGuardProjection!.forContentId('4001')!.isCollapsed,
      isTrue,
      reason: 'the attributed static verdict must exist before it is compared',
    );

    final before = _guardStoreMap();
    expect(
      before.keys.where(
        (key) => key.toString().contains(_violationMarker),
      ),
      isNotEmpty,
      reason: 'no ledger entry means there is nothing to show a write against',
    );

    await fake.emit(0, _verdictLine('r0'));

    // Indirect by necessity: the AI pass reaches evaluate through the private
    // owner, so the PipelineResult.violation it returns is not reachable here.
    // What is reachable is the durable namespace, and recordLedger: false must
    // leave every key *and* every value untouched.
    expect(_guardStoreMap(), equals(before));
    expect(controller.guardAiRevision.value, 1);
  });

  test('no_beginlist_no_refresh_on_ai_backfill', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'no-refresh', transport: fake);
    // It tests that a back-fill does not re-enter the commit path, so all five
    // gates must hold before a verdict can land at all.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 5001, message: 'a sharp comment'),
    ]);

    final bridge = controller.contentGuardBridge!;
    final generation = bridge.generation;
    var notifications = 0;
    final worker = ever<LoadingState<List<ReplyInfo>?>>(
      controller.loadingState,
      (_) => notifications++,
    );
    addTearDown(worker.dispose);
    notifications = 0;

    await fake.emit(0, _verdictLine('r0'));

    // The apply landed...
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('5001')!.isCollapsed,
      isTrue,
    );
    // ...without re-entering the commit path: same list state, same generation.
    expect(identical(controller.contentGuardBridge, bridge), isTrue);
    expect(
      bridge.generation,
      generation,
      reason: 'beginList would have advanced the bridge generation',
    );
    expect(
      notifications,
      0,
      reason: 'loadingState.refresh() would have notified the commit listener',
    );
  });

  test('blank_root_text_is_skipped', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'blank-row', transport: fake);
    // Its subject is the per-row blank-body rule, so all five gates must hold:
    // the batch it asserts exists at all only if nothing upstream is closed.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 6001, message: 'kept body'),
      _reply(id: 6002, message: '   '),
    ]);

    expect(fake.calls, hasLength(1));
    final rows = fake.calls.single.rows;
    expect(rows.map((row) => row.text).toList(), <String>['kept body']);
    expect(rows.map((row) => row.rowId).toList(), <String>['r0']);
    expect(rows.every((row) => row.text.trim().isNotEmpty), isTrue);
    expect(controller.guardAiRevision.value, 0);
  });

  test('partial_failure_keeps_applied_rows', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'partial', transport: fake);
    // Its subject is partial failure handling, so all five gates must hold before
    // there is a batch whose stream can fail.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 7001, message: 'first sharp comment'),
      _reply(id: 7002, message: 'second comment'),
    ]);

    expect(fake.calls.single.rows, hasLength(2));

    // The first verdict really lands before the failure is injected.
    await fake.emit(0, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('7001')!.isCollapsed,
      isTrue,
    );
    expect(
      controller.contentGuardProjection!.forContentId('7002')!.isAllowed,
      isTrue,
    );

    await fake.fail(
      0,
      const AiTransportException('transport_down', retryable: false),
    );

    expect(controller.guardAiLastFailureCode, 'transport_down');
    // Nothing is rolled back: the failure is about the rows with no verdict.
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('7001')!.isCollapsed,
      isTrue,
    );
  });

  test('cancel_stops_further_apply', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    const String tag = 'cancel';
    final controller = bind(tag: tag, transport: fake);
    // Its subject is cancellation on close, so all five gates must hold: there
    // must be a live subscription for onClose to cancel.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 8001, message: 'first sharp comment'),
      _reply(id: 8002, message: 'second sharp comment'),
    ]);

    expect(fake.hasSubscriber(0), isTrue);
    await fake.emit(0, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 1);

    // Retiring the list cancels the live batch, through Get's own lifecycle
    // rather than a bare `onClose()`: `Get.delete` runs the controller's
    // `onDelete`, which marks it closed *and* calls onClose exactly once. Calling
    // onClose() directly leaves isClosed false, so the teardown guard above would
    // close it a second time - and a second `scrollController.dispose()` asserts
    // inside CommonController.
    expect(
      Get.delete<_GuardedController>(tag: tag, force: true),
      isTrue,
      reason: 'the controller must still be registered for this to close it',
    );
    await _settle();
    expect(
      fake.hasSubscriber(0),
      isFalse,
      reason: 'onClose must cancel the in-flight batch, not just guard it',
    );

    // Anything the transport still emits afterwards must apply nowhere.
    fake.sources.single.add(_verdictLine('r1'));
    await _settle();
    expect(controller.guardAiRevision.value, 1);
    expect(controller.contentGuardProjection, isNull);
  });

  test('refresh_reschedules_after_cancel', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'refresh', transport: fake);
    // Its subject is a second batch after a cancel, so all five gates must hold
    // for both the first and the re-scheduled batch to exist.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    final rows = <ReplyInfo>[
      _reply(id: 9001, message: 'first sharp comment'),
      _reply(id: 9002, message: 'second comment'),
      _reply(id: 9003, message: 'third comment'),
    ];
    await _commit(controller, rows);

    expect(fake.calls, hasLength(1));
    expect(
      fake.calls.single.rows.map((row) => row.rowId).toList(),
      <String>['r0', 'r1', 'r2'],
    );
    expect(controller.guardAiRevision.value, 0);

    // A pull-to-refresh: the same comments come back in a NEW list instance,
    // which is what a fetch produces and what the state has to observe -
    // Success compares by value and List equality is identity, so re-assigning
    // the identical instance would not even notify the commit listener.
    await _commit(controller, List<ReplyInfo>.of(rows));

    // The replacement cancelled the in-flight batch, so its rows must become
    // schedulable again. Keeping their "already scheduled" marks would leave the
    // pass one-shot for the rest of this controller's life: a second call here is
    // the whole point of this check.
    expect(fake.calls, hasLength(2));
    expect(fake.sources, hasLength(2));
    expect(controller.guardAiRevision.value, 0);
    expect(
      fake.calls.last.rows.map((row) => row.rowId).toList(),
      <String>['r0', 'r1', 'r2'],
    );

    // The re-scheduled batch is a real one: its verdict still lands.
    await fake.emit(1, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('9001')!.isCollapsed,
      isTrue,
    );
  });

  test('a_rebuilt_owner_restarts_budget_and_dedupe_at_generation_one', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'rebuild-generation', transport: fake);
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    final rows = <ReplyInfo>[
      for (var i = 0; i < 20; i++)
        _reply(id: 22000 + i, message: 'root number $i'),
    ];
    await _commit(controller, rows);
    final firstBridge = controller.contentGuardBridge!;
    expect(firstBridge.generation, 1);
    expect(fake.calls, hasLength(1));

    // Spend the whole revision budget (12 + 8) and end both batches, so no
    // subscription is in flight when the owner is rebuilt below. That absence
    // is what exposes the bug: _cancelAiSubscription() clears the per-row marks
    // only when it actually cancels something.
    await fake.finish(0);
    await fake.finish(1);
    expect(fake.calls, hasLength(2));
    expect(fake.calls[0].rows.length + fake.calls[1].rows.length, 20);

    // A model change forces syncContentGuard() through owner.rebuild(). The new
    // pipeline starts at generation 0 again, so its first commit mints exactly
    // the generation the previous list already spent.
    await GStorage.setting.put(
      SettingBoxKey.contentGuardAiModel,
      'another-model',
    );
    addTearDown(
      () => GStorage.setting.delete(SettingBoxKey.contentGuardAiModel),
    );
    expect(await controller.syncContentGuard(), isTrue);
    final rebuiltBridge = controller.contentGuardBridge!;
    expect(
      identical(rebuiltBridge, firstBridge),
      isFalse,
      reason: 'owner.rebuild must replace the guard state',
    );

    await _commit(controller, List<ReplyInfo>.of(rows));
    expect(
      rebuiltBridge.generation,
      1,
      reason:
          'a fresh pipeline restarts at generation 0, so its first commit is 1',
    );

    // The rebuilt list must schedule its rows again despite the repeated
    // generation number: the old marks described a pipeline that no longer
    // exists, and the old budget belonged to the same dead revision.
    expect(
      fake.calls,
      hasLength(3),
      reason: 'the rebuilt list must re-send rows the old generation marked',
    );
    expect(fake.calls[2].rows, hasLength(12));

    // The re-scheduled batch is real: its verdict still lands on the new list.
    await fake.emit(2, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('22000')!.isCollapsed,
      isTrue,
    );

    // Finishing the first new batch must let the tail go out. Without the
    // budget reset, the previous revision's 20 sent rows would count against
    // the same generation number and the queue would stop at 12.
    await fake.finish(2);
    expect(
      fake.calls,
      hasLength(4),
      reason:
          'the rebuilt list must get a fresh 12 + 8 budget, not a spent one',
    );
    expect(fake.calls[3].rows, hasLength(8));
    await fake.finish(3);
  });

  test('append_without_replacement_does_not_resend_judged_rows', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'append', transport: fake);
    // Its subject is the per-row "already scheduled" mark across an append, so all
    // five gates must hold for either batch to be built.
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    final rows = <ReplyInfo>[
      _reply(id: 9101, message: 'first sharp comment'),
      _reply(id: 9102, message: 'second comment'),
    ];
    await _commit(controller, rows);
    expect(fake.calls, hasLength(1));
    expect(fake.calls.single.rows, hasLength(2));

    // A verdict lands, then the batch ends normally. That end is what lets the
    // queue move on and what leaves the controller with no in-flight batch.
    await fake.emit(0, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 1);
    await fake.finish(0);
    expect(fake.hasSubscriber(0), isFalse);

    // Load-more, exactly as CommonListController appends: the SAME list instance
    // grows and the state is refreshed, so ReplyGuardListState.commit sees no
    // replacement and the generation does not move.
    rows.add(_reply(id: 9103, message: 'third comment'));
    controller.loadingState.refresh();
    await _settle();

    // Only the row that was never sent is judged. The two marks survived (nothing
    // was cancelled) and, within one generation, their presentations are still
    // stored - so skipping them is correct, not a lost verdict.
    expect(fake.calls, hasLength(2));
    expect(fake.calls.last.rows, hasLength(1));
    expect(fake.calls.last.rows.single.text, 'third comment');
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('9101')!.isCollapsed,
      isTrue,
      reason: 'the applied verdict survives an append of the same revision',
    );
    expect(
      controller.contentGuardProjection!.forContentId('9102')!.isAllowed,
      isTrue,
    );
  });

  test('a_page_of_twenty_roots_is_sent_as_twelve_plus_eight', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'budget', transport: fake);
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    // Twenty eligible roots: P0-1's cost model, and the shape a real first page
    // has. before this fix exactly ONE batch of 12 was ever sent (and it carried
    // 9 child rows that were then thrown away).
    final rows = <ReplyInfo>[
      for (var i = 0; i < 20; i++)
        _reply(id: 20000 + i, message: 'root number $i'),
    ];
    await _commit(controller, rows);

    // The first batch is in flight and NOT cancelled by anything that follows.
    expect(fake.calls, hasLength(1));
    expect(fake.calls.single.rows, hasLength(12));
    expect(fake.hasSubscriber(0), isTrue);

    // Ending it is what lets the second batch start: the driver never overlaps
    // two batches. Letting the event loop run without finishing the first must
    // therefore leave the call list at one.
    await _settle();
    expect(fake.calls, hasLength(1));

    await fake.finish(0);
    expect(fake.calls, hasLength(2));
    expect(fake.calls.last.rows, hasLength(8));

    // Every root judged exactly once: 12 + 8 distinct texts, no repetition and
    // no gap in the page.
    final sent = <String>[
      for (final call in fake.calls)
        for (final row in call.rows) row.text,
    ];
    expect(sent, hasLength(20));
    expect(sent.toSet(), hasLength(20));
    expect(sent.toSet(), <String>{
      for (var i = 0; i < 20; i++) 'root number $i',
    });

    // The revision's budget is spent and every row carries a mark, so the queue
    // ends instead of asking for a third batch.
    await fake.finish(1);
    await _settle();
    expect(
      fake.calls,
      hasLength(2),
      reason: 'a page of 20 costs exactly 12 + 8, never a third batch',
    );
    expect(fake.calls.first.rows.length + fake.calls.last.rows.length, 20);
  });

  test('a_long_list_sends_one_batch_per_twelve_rows_and_no_more', () async {
    // Regression for a guard stated in the wrong unit: 300 roots have a ROW
    // ceiling of 300, so a batch count compared against it would permit 300
    // batches. The list is finished here in a fixed number of rounds, which is
    // itself the assertion - a runaway sender never reaches the end.
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'long-list', transport: fake);
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    const int rowCount = 300;
    await _commit(controller, <ReplyInfo>[
      for (var i = 0; i < rowCount; i++)
        _reply(id: 30000 + i, message: 'root number $i'),
    ]);

    // Finish batches until the queue stops asking for more. Bounded on purpose:
    // 25 batches is the ceiling, and the loop below allows the empty 26th probe.
    var guard = 0;
    while (guard < 40) {
      if (fake.calls.length <= guard) break;
      await fake.finish(guard);
      guard++;
    }

    expect(fake.calls.length, 25, reason: '300 rows / 12 per batch');
    expect(
      fake.calls.length,
      lessThanOrEqualTo(AiBatchPlan.rowsBudgetFor(rowCount) ~/ 12),
    );
    final sent = <String>[
      for (final call in fake.calls)
        for (final row in call.rows) row.text,
    ];
    expect(sent, hasLength(300));
    expect(sent.toSet(), hasLength(300));
    expect(
      fake.calls.every(
        (AiBatchRequest call) =>
            call.rows.length <= AiBatchRequest.maxRowsPerBatch,
      ),
      isTrue,
    );
    // The queue really ended: nothing is left in flight asking for a 26th batch.
    expect(fake.hasSubscriber(fake.calls.length - 1), isFalse);
  });

  test('a_failed_batch_is_not_retried_and_does_not_loop', () async {
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'no-loop', transport: fake);
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      for (var i = 0; i < 20; i++)
        _reply(id: 21000 + i, message: 'root number $i'),
    ]);

    expect(fake.calls, hasLength(1));

    // A failure mid-batch: the driver records the code, keeps what already
    // landed, and stops. It must NOT re-send the unanswered rows in this pass -
    // a broken endpoint would otherwise be asked again forever.
    await fake.fail(
      0,
      const AiTransportException('transport_down', retryable: false),
    );
    expect(controller.guardAiLastFailureCode, 'transport_down');
    expect(
      fake.calls,
      hasLength(1),
      reason: 'a failed batch must not be retried by the queue',
    );
    expect(fake.hasSubscriber(0), isFalse);

    // Nor does a later idle settle re-enter and send the tail.
    await _settle();
    expect(fake.calls, hasLength(1));
  });

  test('media_context_reaches_the_request_when_the_page_has_it', () async {
    _expectPrefGatesOpen();
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = _MediaContextController(
      oid: 4321,
      replyType: 1,
      transport: fake,
      title: 'a video title',
      summary: 'a video summary',
    );
    Get.put<_MediaContextController>(controller, tag: 'media-present');
    addTearDown(() {
      if (!controller.isClosed) controller.onClose();
    });
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 9501, message: 'a sharp comment'),
    ]);

    expect(fake.calls, hasLength(1));
    expect(fake.calls.single.mediaTitle, 'a video title');
    expect(fake.calls.single.mediaSummary, 'a video summary');
    // The subject text is bounded by the request, not by the caller.
    expect(
      fake.calls.single.mediaTitle!.runes.length,
      lessThanOrEqualTo(AiBatchRequest.mediaTitleMaxLength),
    );
    expect(
      fake.calls.single.mediaSummary!.runes.length,
      lessThanOrEqualTo(AiBatchRequest.mediaSummaryMaxLength),
    );
  });

  test('media_context_is_absent_when_the_page_has_none', () async {
    _expectPrefGatesOpen();
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    // The base mixin's defaults: no title, no summary. The field must be absent,
    // never an empty string - a model can tell "unknown subject" from "no text".
    final controller = bind(tag: 'media-absent', transport: fake);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 9601, message: 'a sharp comment'),
    ]);

    expect(fake.calls, hasLength(1));
    expect(fake.calls.single.mediaTitle, isNull);
    expect(fake.calls.single.mediaSummary, isNull);
  });

  test('batch_carries_the_stance_summary_when_the_profile_has_atoms', () async {
    // Its subject is what a batch carries, so all five gates must hold before
    // there is a batch to inspect.
    _expectPrefGatesOpen();

    // The scope the batch reads: the durable namespace of the live session
    // account, which is what the mixin's _boundAccount holds. Both sides are
    // derived from it rather than each spelling the account id out.
    final scope = scopeOf(Accounts.main);
    final profile = _profileOf(scope);
    await profile.add(
      text: '讨厌剧透',
      polarity: ProfilePolarity.against,
      sourceKind: FeedbackKind.dislike,
    );
    await profile.add(
      text: '喜欢硬核攻略',
      polarity: ProfilePolarity.inFavor,
      sourceKind: FeedbackKind.like,
    );

    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'stance-present', transport: fake);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 9201, message: 'a sharp comment'),
    ]);

    expect(fake.calls, hasLength(1));
    final stance = fake.calls.single.stance;
    expect(
      stance,
      isNotNull,
      reason: 'a profile with atoms must reach the batch, not just the box',
    );
    // The exact value, not merely "something non-empty": a summary built by a
    // helper of this test's own would prove nothing about what the mixin sends.
    expect(stance, _profileOf(scope).stanceSummary());
    expect(stance, isNotEmpty);
    expect(
      stance!.runes.length,
      lessThanOrEqualTo(AiBatchRequest.stanceMaxLength),
    );
    // Both sentences survive, each with its own explicit polarity prefix: the
    // weaker atom is not dropped by a length cut that never had to happen, and
    // a short sentence cannot lose its direction on the way to the model.
    expect(stance, contains('${ProfileRepository.againstPrefix}讨厌剧透'));
    expect(
      stance,
      contains('${ProfileRepository.inFavorPrefix}喜欢硬核攻略'),
    );
  });

  test('batch_omits_stance_when_the_profile_is_empty', () async {
    // Its subject is the empty profile, so all five gates must hold: a closed gate
    // would omit the stance because no batch exists, which is not the claim here.
    _expectPrefGatesOpen();

    // No atom is written at all: an empty profile is the "unknown stance" the
    // field must be absent for, never an empty string.
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'stance-empty', transport: fake);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 9301, message: 'a sharp comment'),
    ]);

    expect(fake.calls, hasLength(1));
    expect(fake.calls.single.stance, isNull);
  });

  test('an_unreadable_profile_does_not_block_the_batch', () async {
    // Its subject is a corrupt profile, so all five gates must hold: without them
    // the batch is absent for an unrelated reason and this would pass vacuously.
    _expectPrefGatesOpen();

    // A row that cannot be decoded sits in this account's profile domain, under
    // a key the repository will scan. It must cost the stance and nothing else:
    // a corrupt profile that stopped the batch would silently stop AI judging
    // for the whole list, and nothing in the UI reports that.
    final scope = scopeOf(Accounts.main);
    await GStorage.contentGuard!.put(
      ContentGuardStorageKeys.entry(
        ProfileRepository.domain,
        scope.durableId,
        'garbage',
      ),
      'garbage',
    );

    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'stance-corrupt', transport: fake);
    await controller.syncContentGuard();
    await _commit(controller, <ReplyInfo>[
      _reply(id: 9401, message: 'a sharp comment'),
    ]);

    expect(
      fake.calls,
      hasLength(1),
      reason: 'the batch must still be sent with an unreadable profile',
    );
    expect(fake.calls.single.stance, isNull);
    expect(fake.calls.single.rows, hasLength(1));
    expect(controller.guardAiLastFailureCode, isNull);
  });

  test('accepting_a_suggestion_records_the_comment_it_came_from', () async {
    // The profile learns from blocked authors through the block event's
    // targetText. Without the comment text the event is filtered out by
    // selectStanceEvidence, so this asserts the text the card was drawn for,
    // not merely that an event was written.
    _expectPrefGatesOpen();
    await GStorage.setting.put(
      SettingBoxKey.contentGuardSuggestionsEnabled,
      true,
    );
    await GStorage.setting.put(
      SettingBoxKey.contentGuardSuggestionThreshold,
      1,
    );
    ReplyGrpc.antiGoodsReply = true;
    addTearDown(() {
      ReplyGrpc.antiGoodsReply = false;
      Pref.removeBlackMid(9001);
    });

    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'suggestion-text', transport: fake);
    await controller.syncContentGuard();
    final lease = controller.contentGuardLease;
    expect(lease, isNotNull);

    // Put a renderable author suggestion in the store before the row is
    // judged. The single goods violation below keeps it at the threshold.
    final machine = lease!.service.suggestions;
    final suggestionId = machine.suggestionIdFor('9001');
    await machine.reconcile(authorUid: '9001', violationCount: 1);
    await machine.present(suggestionId);

    const String body = 'look https://gaoneng.bilibili.com/tetris/1';
    await _commit(controller, <ReplyInfo>[
      ReplyInfo(
        id: Int64(13001),
        mid: Int64(9001),
        ctime: Int64(1700000000),
        content: Content()..message = body,
        member: Member()..level = Int64(6),
      ),
    ]);

    final anchor = controller.guardSuggestionAnchorAt(0);
    expect(
      anchor,
      isNotNull,
      reason: 'the card must be live before it is acted on',
    );
    expect(anchor!.contentId, '13001');
    expect(anchor.authorUid, '9001');
    expect(await controller.acceptGuardSuggestion(anchor), isTrue);

    // The sink write is deliberately unawaited; give it the event loop.
    final recorder = FeedbackRecorder(
      store: HiveKeyValueStore(GStorage.contentGuard!),
      account: scopeOf(Accounts.main),
    );
    List<FeedbackEvent> events = const <FeedbackEvent>[];
    for (var i = 0; i < 50; i++) {
      await pumpEventQueue();
      events = recorder.events();
      if (events.any((event) => event.kind == FeedbackKind.block)) break;
    }
    final blocked = events
        .where(
          (event) =>
              event.kind == FeedbackKind.block && event.targetId == '9001',
        )
        .toList();
    expect(blocked, hasLength(1));
    expect(
      blocked.single.targetText,
      body,
      reason: 'the accepted card must carry the comment it was drawn for',
    );
  });

  test('a_stream_that_dies_when_ai_is_off_releases_only_unanswered_rows', () async {
    // The batch is stamped before the request. If the AI switch closes and the
    // transport simply stops, the unanswered rows used to keep their marks for
    // the whole generation, so a later schedule could never re-judge them.
    final fake = _FakeTransport();
    addTearDown(fake.dispose);
    final controller = bind(tag: 'ai-off', transport: fake);
    expect(controller.aiGuardEnabled, isTrue);
    await controller.syncContentGuard();

    final rows = <ReplyInfo>[
      _reply(id: 14001, message: 'first sharp comment'),
      _reply(id: 14002, message: 'second comment'),
    ];
    await _commit(controller, rows);
    expect(fake.calls, hasLength(1));
    expect(fake.calls.single.rows, hasLength(2));

    // One row really gets a verdict; the other is still unanswered when the
    // gate closes and the stream ends without an error.
    await fake.emit(0, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 1);
    expect(
      controller.contentGuardProjection!.forContentId('14001')!.isCollapsed,
      isTrue,
    );
    await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, false);
    await fake.finish(0);

    // The queue must not send a second batch while the gate is closed.
    expect(fake.calls, hasLength(1));
    expect(fake.hasSubscriber(0), isFalse);

    await GStorage.setting.put(SettingBoxKey.contentGuardAiEnabled, true);
    // Re-evaluating the SAME list in the SAME generation is what the released
    // marks must enable. The answered row stays marked and must not be sent
    // again; the unanswered one must be.
    await controller.evaluateGuardRows();
    await _settle();

    expect(fake.calls, hasLength(2));
    expect(
      fake.calls.last.rows.map((row) => row.text).toList(),
      <String>['second comment'],
      reason: 'only the row that never got a verdict may be re-planned',
    );
    expect(fake.calls.last.rows.single.rowId, 'r0');

    await fake.emit(1, _verdictLine('r0'));
    expect(controller.guardAiRevision.value, 2);
    expect(
      controller.contentGuardProjection!.forContentId('14002')!.isCollapsed,
      isTrue,
    );
  });
}
