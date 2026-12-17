import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:checked_json/checked_json.dart' show JsonObject, JsonValue;
import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show AskTheModelAction, ReadAction;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show
        ActionProposedByAgentLoop,
        ModelRequestFromPieces,
        ModelRequestPiece,
        ProposedForAnIntent;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        BodyFieldName,
        PinnedBodyFields,
        PostEndpoint,
        PostsUnderWebAddress,
        PostsWithPinnedBodyFields;
import 'package:is_docking_station_entries/is_docking_station_entries.dart'
    show
        CallSettingsChosen,
        DeliveryItem,
        DockingStationEntryKind,
        OperatorName,
        TrajectoryClosedByOperator,
        encodeDecision;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show FileDriver, ModelDriver;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        DecisionBody,
        DenyHead,
        Kind,
        RefusalWithoutDetail,
        RefusedWithoutDetail,
        SenderWritableKind,
        UserId,
        WriteRefusal;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show ActorId, EntryId, MissionId, PersonName, RuleName, TrajectoryId;
import 'package:is_relayed_event_vocabulary/is_relayed_event_vocabulary.dart'
    show ChosenInDialog;
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart'
    show AddressPrefix, Origin, PathPrefix, WebPath;
import 'package:test/test.dart';

import 'fake_ids.dart';
import 'fixtures.dart';
import 'logbook_service_harness.dart';

/// Every [skippedMalformedEntryKind] line in [harness]'s logbook so far,
/// the same `<kind>\n<previous>\n<body>` reading [_awaitAnswer] uses for
/// [Kind.outcomeOfProposedAction].
List<String> _skippedEntryLines(Directory journalDir) =>
    [
          for (final bytes in _entries(journalDir))
            utf8.decode(bytes, allowMalformed: true),
        ]
        .where((text) => text.startsWith('${skippedMalformedEntryKind.name}\n'))
        .toList();

/// Stores [entry] in the logbook through [writer], so the logbook holds
/// the very bytes a test then hands [runFlightDirectorService] in an order of
/// its own choosing: the logbook accepts a decision only on an entry it
/// stores.
Future<ObjectId> _store(LogbookWriter writer, Entry entry) async {
  final recorded = entry.recorded;
  final bodyStart = recorded.indexOf(0x0A, recorded.indexOf(0x0A) + 1) + 1;
  return _written(
    await writer.write(
      Kind.parse(entry.kind.name)!,
      Uint8List.sublistView(recorded, bodyStart),
      previous: entry.previous,
    ),
  );
}

/// The bytes of every entry the harness's logbook holds, in order.
List<Uint8List> _entries(Directory journalDir) {
  final bytes = File('${journalDir.path}/entries').readAsBytesSync();
  return [
    for (var i = 0; i + 96 <= bytes.length; i += 96)
      _object(journalDir, Uint8List.sublistView(bytes, i + 64, i + 96)),
  ];
}

Uint8List _object(Directory journalDir, Uint8List digest) {
  final id = ObjectId.fromDigest(digest)!;
  final file = File(
    '${journalDir.path}/objects/${id.hex.substring(0, 2)}/${id.hex.substring(2)}',
  );
  return file.readAsBytesSync();
}

/// [write]'s id, or fails the test with its refusal. [AlreadyRecorded]
/// counts as written, same as [LogbookClient.send] treats it.
ObjectId _written(WriteResult result) => switch (result) {
  Written(:final entry) || AlreadyRecorded(:final entry) => entry,
  WriteRefused(:final why) => throw StateError('refused: $why'),
  _ => throw StateError('not written: $result'),
};

/// This process's own real uid: the one the logbook service's socket
/// actually sees from a write this process makes, whatever `uidOf` says.
final _realUid = int.parse(
  Process.runSync('id', ['-u']).stdout.toString().trim(),
);

/// The account [_callSettingsChooser] names, under the person
/// [_callSettingsPerson] on a `rules-version`'s own people list: the
/// chooser every call-settings-chosen test here uses.
const _callSettingsChooser = 'teams:nick-account';
const _callSettingsPerson = 'nick';

/// A rules table whose one [MayChooseCallSettings] row, named [row], lets
/// [_callSettingsPerson] (`who: anyone` when [anyone] is true) choose any
/// model and effort under `nick-claude-team` anywhere.
Map<String, Object?> _rulesVersionWithChooseCallSettingsRow({
  String row = 'nick-may-choose',
  bool anyone = false,
}) => rulesTableJson(
  people: {
    _callSettingsPerson: [_callSettingsChooser],
  },
  rules: [
    {
      'name': row,
      'who': anyone ? 'anyone' : {'person': _callSettingsPerson},
      'where': 'anywhere',
      'allows': {
        'kind': 'chooseCallSettings',
        'account': 'nick-claude-team',
        'models': 'any',
        'effort': 'any',
      },
    },
  ],
);

/// A rules table whose people list names [_callSettingsPerson], but which
/// has no row at all: [ChoiceAllowed] can never be reached for them, only
/// [NoRowCoversChoice].
final _rulesVersionWithPersonButNoRow = rulesTableJson(
  people: {
    _callSettingsPerson: [_callSettingsChooser],
  },
);

/// One `call-settings-chosen` entry: [chooser] chose
/// `nick-claude-team`/`claude-opus-5-5` at [effort], in the relayed event
/// [event].
Entry _callSettingsChosenEntry({
  required DeliveryItem event,
  String chooser = _callSettingsChooser,
  Effort effort = Effort.medium,
}) => logbookEntry(
  DockingStationEntryKind.callSettingsChosen,
  null,
  jsonBody(
    CallSettingsChosen(
      event: event,
      chooser: ActorId.parse(chooser)!,
      settings: ModelAndAccount(
        account: Account.parse('nick-claude-team')!,
        model: ModelName.parse('claude-opus-5-5')!,
      ),
      effort: effort,
      how: const ChosenInDialog(),
    ).toJson(),
  ),
);

/// The flight director's allow of [choice] on [trajectory] at [effort], as
/// a prior run would have written it.
Entry _allowedChoiceEntry(
  TrajectoryId trajectory,
  Entry choice, {
  Effort effort = Effort.medium,
}) => logbookEntry(
  FlightDirectorAllowedCallSettingsChoice.kind,
  null,
  jsonBody(
    FlightDirectorAllowedCallSettingsChoice(
      trajectoryId: trajectory,
      choice: choice.entryId,
      chooser: ActorId.parse(_callSettingsChooser)!,
      person: PersonName.parse(_callSettingsPerson)!,
      row: RuleName.parse('nick-may-choose')!,
      rules: fakeEntryId(utf8.encode('fake rules version')),
      settings: ModelAndAccount(
        account: Account.parse('nick-claude-team')!,
        model: ModelName.parse('claude-opus-5-5')!,
      ),
      effortChosen: effort,
    ).toJson(),
  ),
);

/// A trajectory's makeup, fixed at admission: no programs, no tools.
JsonObject get _makeup => makeupJson(programs: const []);

/// Writes the rules version, the docking station's admission and the deck
/// chief's assignment through [writer], under [makeup] (no programs by
/// default) and [rulesVersion] (granting nothing by default). The
/// admission is the [position]th event of [delivery]. Returns the
/// trajectory's id, the admission's event, and the assigned entry's hash:
/// the chain's tip so far, for whatever is written on it next.
Future<({TrajectoryId trajectory, DeliveryItem event, ObjectId assigned})>
_admitAndAssign(
  LogbookWriter writer, {
  JsonObject? makeup,
  Map<String, Object?>? rulesVersion,
  int suit = 1,
  int loopUser = 1,
  String delivery = 'fake delivery',
  int position = 0,
}) async {
  await _store(
    writer,
    logbookEntry(
      DockingStationEntryKind.rulesVersion,
      null,
      jsonBody(rulesVersion ?? rulesTableJson()),
    ),
  );
  final (:entry, :trajectory, :mission, :event) = admittedStartingTrajectory(
    delivery: delivery,
    position: position,
    makeup: makeup ?? _makeup,
  );
  await _store(writer, entry);
  final assigned = await _store(
    writer,
    assignedEntry(
      trajectory,
      mission,
      suit: suitNumbered(suit),
      loopUser: loopUserNumbered(loopUser),
    ),
  );
  return (trajectory: trajectory, event: event, assigned: assigned);
}

/// Writes an admitted and assigned trajectory, then a proposal on its chain
/// whose place is not a place, through [writer]. Returns the proposal's
/// id.
Future<EntryId> _proposeUnreadable(LogbookWriter writer) async {
  final (:trajectory, event: _, :assigned) = await _admitAndAssign(writer);
  final proposal = logbookEntry(
    ActionProposedByAgentLoop.kind,
    assigned,
    jsonBody({'action': 'read', 'place': 1, 'input': 'a.txt'}),
    trajectory: trajectory,
  );
  await _store(writer, proposal);
  return proposal.entryId;
}

/// [proposedId]'s answer, if any of [harness]'s entries already carry one;
/// waits up to [timeout] (polling every 20ms), rather than for a listener
/// end `runFlightDirectorService` never reaches.
Future<({EntryId proposed, JsonValue result})?> _awaitAnswer(
  LogbookServiceHarness harness,
  EntryId proposedId, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final kind = Kind.outcomeOfProposedAction.name;
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    for (final bytes in _entries(harness.journalDir)) {
      final text = utf8.decode(bytes, allowMalformed: true);
      if (!text.startsWith('$kind\n')) continue;
      final body = text.substring(text.indexOf('\n', kind.length + 1) + 1);
      final decoded = readOutcomeOfProposedAction(body);
      if (decoded != null && decoded.proposed.hex == proposedId.hex) {
        return decoded;
      }
    }
  }
  return null;
}

/// [json], a read's outcome, read back.
Outcome<Object> _readOutcome(JsonValue json) =>
    ReadAction(RelativePath.parse('a.txt')!).outcomeFromJson(json);

/// Writes an admitted and assigned trajectory, then a read of `a.txt` at
/// the place `[0, 0, n]` on its chain, through [writer]. Returns the
/// proposal's id.
Future<EntryId> _proposeReadAtRealPlace(
  LogbookWriter writer,
  int n, {
  JsonObject? makeup,
  Map<String, Object?>? rulesVersion,
  int suit = 1,
  String delivery = 'fake delivery',
}) async {
  final (:trajectory, event: _, :assigned) = await _admitAndAssign(
    writer,
    makeup: makeup,
    rulesVersion: rulesVersion,
    suit: suit,
    delivery: delivery,
  );
  final proposal = proposalEntry(
    assigned,
    trajectory,
    place: ProposedForAnIntent.at(0, 0, n),
  );
  await _store(writer, proposal);
  return proposal.entryId;
}

/// Every decision the flight director kept in [journalDir] so far, read
/// back as it reads its own history; a refusal of an undecided entry is
/// left out.
List<FlightDirectorDecisionOnAction> _decisionsIn(Directory journalDir) => [
  for (final bytes in _entries(journalDir))
    if (utf8
        .decode(bytes, allowMalformed: true)
        .startsWith('${FlightDirectorDecisionOnAction.kind.name}\n'))
      if (FlightDirectorDecisionEntry.readFromHistory(_afterHeader(bytes))
          case final FlightDirectorDecisionOnAction decision)
        decision,
];

/// [bytes], an entry as the logbook stores it, after its
/// `<kind>\n<previous>\n` header.
Uint8List _afterHeader(Uint8List bytes) {
  final first = bytes.indexOf(0x0a);
  return Uint8List.sublistView(bytes, bytes.indexOf(0x0a, first + 1) + 1);
}

/// Every [kind] entry's own body, decoded, in [journalDir] so far, for a
/// kind whose body is a JSON object.
List<JsonObject> _entriesOfKind(Directory journalDir, Kind kind) =>
    [
      for (final bytes in _entries(journalDir))
        utf8.decode(bytes, allowMalformed: true),
    ].where((text) => text.startsWith('${kind.name}\n')).map((text) {
      final start = text.indexOf('{');
      return JsonObject.decode(text.substring(start));
    }).toList();

/// Polls [read] every 20ms until it answers non-null, or fails the test
/// after [timeout]: for a value a closure captures as a side effect of
/// [runFlightDirectorService] reading an entry, with no logbook write of its own
/// to poll for.
Future<T> _awaitValue<T extends Object>(
  T? Function() read, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    final value = read();
    if (value != null) return value;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('value never arrived within $timeout');
}

/// The ruling for every action no test here proposes: these tests propose
/// only reads.
const _notProposedHere = Refuse(RefusedByRules('no test here proposes this'));

ReadRuling _grantRead(RelativePath _) => const GrantRead(by: null);
ModelCallRuling _refuseModelCall(AskTheModelAction _) => _notProposedHere;
ModelDriver? _noModelDriver(Account _) => null;
void _sayNothing(String _) {}

/// [runFlightDirectorService] writing to [harness]'s logbook and, unless
/// [subscribe] says otherwise, reading the kinds production reads
/// ([kindsTheFlightDirectorReads]): every read granted unless [onRead] says
/// otherwise, and every model call refused unless [onModelCall] says
/// otherwise. [now] dates each allow's `validUntil`, and [startTimer] is
/// what an expiry waits on. It drains only when [drainOn] fires.
Future<void> _runService(
  LogbookServiceHarness harness, {
  Stream<Subscribed> Function()? subscribe,
  EntryIndex? entryIndex,
  ReadRuling Function(RelativePath path) onRead = _grantRead,
  ModelCallRuling Function(AskTheModelAction action) onModelCall =
      _refuseModelCall,
  ModelDriver? Function(Account account) modelDriverOf = _noModelDriver,
  bool proposalsEnabled = true,
  void Function(String line) say = _sayNothing,
  Future<void> Function(FlightDirectorRefusalOfUndecidedEntry refusal)?
  writeRefusal,
  void Function(
    TrajectoryId trajectory,
    TrajectoryAddress? at,
    TrajectoryMakeup makeup,
    EntryId admission,
    PostEndpoint? postEndpoint,
  )?
  onTrajectoryStarted,
  void Function(TrajectoryId trajectory, CallChoiceDecision decision)?
  onCallSettingsChosen,
  void Function(RulesVersion? version)? onRulesVersion,
  Stream<void>? drainOn,
  SendsToTheLogbook? sends,
  Duration allowValidFor = const Duration(minutes: 5),
  DateTime Function() now = DateTime.now,
  Timer Function(Duration wait, void Function() then) startTimer = Timer.new,
}) {
  final index = entryIndex ?? EntryIndex();
  final writer = FlightDirectorEntryWriter(
    sends ?? LogbookClient(harness.socketPath),
  );
  return runFlightDirectorService(
    subscribe:
        subscribe ??
        () =>
            LogbookReader(harness.readSocketPath!)
                .subscribe(kinds: kindsTheFlightDirectorReads),
    writer: writer,
    proposalsEnabled: proposalsEnabled,
    entryIndex: index,
    writeRefusal: writeRefusal ?? writer.writeRefusal,
    writeLogbookEntry: writer.writeLogbookEntry,
    writeOutcomeExtending: writer.writeOutcomeExtending,
    writeAllowedCallSettingsChoice: writer.writeAllowedCallSettingsChoice,
    writeRefusedCallSettingsChoice: writer.writeRefusedCallSettingsChoice,
    say: say,
    onTrajectoryStarted: onTrajectoryStarted,
    onCallSettingsChosen: onCallSettingsChosen,
    onRulesVersion: onRulesVersion,
    agency: testAgency,
    modelDriverOf: modelDriverOf,
    onRead: (_, path) => onRead(path),
    onWrite: (_, _) => _notProposedHere,
    onRun: (_, _, _) => _notProposedHere,
    onWebRequests: (_, _) => _notProposedHere,
    onFetch: (_, _) => _notProposedHere,
    onModelCall: (_, action, _) => onModelCall(action),
    onPost: (_, _) => _notProposedHere,
    drainOn: drainOn ?? StreamController<void>().stream,
    allowValidFor: allowValidFor,
    now: now,
    startTimer: startTimer,
  );
}

/// One run of the service over the whole backlog: caught up, given a
/// moment to act on what it decided, then drained to a stop. Calling it
/// twice is a true restart, not two services racing, so a count taken in
/// [onRead] after the second call is of what that run did.
///
/// Count read rulings, not journal entries, to catch a re-decide: a deny
/// decided again has byte-identical bytes, which the logbook answers as
/// AlreadyRecorded rather than as a new entry.
Future<void> _runOnceAndDrain(
  LogbookServiceHarness harness, {
  required ReadRuling Function(RelativePath path) onRead,
  bool proposalsEnabled = true,
  Duration allowValidFor = const Duration(minutes: 5),
  DateTime Function() now = DateTime.now,
  Timer Function(Duration wait, void Function() then) startTimer = Timer.new,
}) async {
  final caughtUp = Completer<void>();
  final drain = StreamController<void>();
  final serviceDone = _runService(
    harness,
    onRead: onRead,
    proposalsEnabled: proposalsEnabled,
    allowValidFor: allowValidFor,
    now: now,
    startTimer: startTimer,
    say: (line) {
      if (line.contains('flight director: live') && !caughtUp.isCompleted) {
        caughtUp.complete();
      }
    },
    drainOn: drain.stream,
  );
  await caughtUp.future.timeout(
    const Duration(seconds: 2),
    onTimeout: () => fail('service never reported caught up'),
  );
  // A moment for a (buggy) re-decide to land before draining.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  drain.add(null);
  await drain.close();
  await serviceDone.timeout(
    const Duration(seconds: 2),
    onTimeout: () => fail('service did not drain to a stop'),
  );
}

/// Sends every entry but an outcome, where it stops as the process would
/// if it died between a decision and its outcome.
final class _StopsBeforeAnyOutcome implements SendsToTheLogbook {
  const _StopsBeforeAnyOutcome(this._logbook);

  final SendsToTheLogbook _logbook;

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) {
    if (kind == Kind.outcomeOfProposedAction) {
      throw StateError('stopped before writing the outcome');
    }
    return _logbook.send(kind, body, previous: previous);
  }
}

/// Sends every entry but an outcome, which it refuses as the sender table
/// would refuse every outcome from this user.
final class _RefusesOutcomes implements SendsToTheLogbook {
  const _RefusesOutcomes(this._logbook);

  final SendsToTheLogbook _logbook;

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) {
    if (kind == Kind.outcomeOfProposedAction) {
      throw const LogbookRefused(
        RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
      );
    }
    return _logbook.send(kind, body, previous: previous);
  }
}

/// Sends every entry on to [_logbook], adding each refusal it meets to
/// [refusals] before passing it on.
final class _NotesRefusals implements SendsToTheLogbook {
  _NotesRefusals(this._logbook);

  final SendsToTheLogbook _logbook;
  final refusals = <WriteRefusal>[];

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    try {
      return await _logbook.send(kind, body, previous: previous);
    } on LogbookRefused catch (e) {
      refusals.add(e.refusal);
      rethrow;
    }
  }
}

/// A `writeRefusal` that adds each refusal to [refusals] instead of
/// writing it: for entries a test hands the service without storing them,
/// since the logbook refuses any decision on an entry it never stored.
Future<void> Function(FlightDirectorRefusalOfUndecidedEntry refusal)
_recordInto(List<FlightDirectorRefusalOfUndecidedEntry> refusals) =>
    (refusal) async => refusals.add(refusal);

/// The operator's close of [trajectory], in [mission], for `test`.
Entry _closedByOperator(TrajectoryId trajectory, MissionId mission) {
  final (kind, body) = encodeDecision(
    TrajectoryClosedByOperator(
      trajectory: trajectory,
      mission: mission,
      operator: OperatorName.parse('nick')!,
      reason: 'test',
    ),
  );
  return logbookEntry(kind, null, body);
}

void main() {
  late LogbookServiceHarness harness;
  // The logbook's own clock, which decides `not-yet`: the system clock
  // unless a test steers it.
  late DateTime Function() logbookNow;

  setUp(() async {
    logbookNow = DateTime.now;
    harness = await LogbookServiceHarness.start(
      now: () => logbookNow(),
      [
        for (final kind in [
          DockingStationEntryKind.rulesVersion,
          DockingStationEntryKind.eventAdmittedToMission,
          DockingStationEntryKind.callSettingsChosen,
          Kind.usersAssignedToTrajectory,
          ActionProposedByAgentLoop.kind,
          FlightDirectorDecisionOnAction.kind,
          Kind.outcomeOfProposedAction,
          skippedMalformedEntryKind,
          Kind.trajectoryClosed,
          ModelRequestFromPieces.kind,
          ModelRequestPiece.kind,
          FlightDirectorAllowedCallSettingsChoice.kind,
          FlightDirectorRefusedCallSettingsChoice.kind,
        ])
          kind.name,
      ],
      withReadSocket: true,
      // The loop user must resolve to this test process's own real uid:
      // the logbook's chain-ownership check compares the loop user it
      // wrote against the socket's real peer uid, which nothing in this
      // process can spoof, so a made-up uid for it would make every write
      // past the assigned entry 'not-owner'. A suit only needs to differ
      // from it.
      uidOf: (user) => switch (user) {
        _ when user == loopUserNumbered(1).name => UserId.parse(_realUid),
        _ when user == suitNumbered(1).name => UserId.parse(_realUid + 1),
        _ when user == suitNumbered(2).name => UserId.parse(_realUid + 2),
        // Only the second trajectory's loop user, on whose chain nothing
        // is written.
        _ when user == loopUserNumbered(2).name => UserId.parse(_realUid + 3),
        _ => null,
      },
    );
  });

  tearDown(() async {
    await harness.stop();
  });

  test(
    'builds a trajectory from admitted+assigned and answers a proposed read',
    () async {
      final proposedId = await _proposeReadAtRealPlace(
        LogbookWriter(harness.socketPath),
        0,
      );

      unawaited(_runService(harness, allowValidFor: Duration.zero));

      final answer = await _awaitAnswer(harness, proposedId);
      expect(answer, isNotNull, reason: 'no answer within 2s');
      // Granted, then expired: no driver takes it in these tests.
      expect(_readOutcome(answer!.result), isA<NothingRan>());
    },
  );

  test('an unreadable proposal on a stored trajectory is refused with an '
      'answer the logbook accepts', () async {
    final proposedId = await _proposeUnreadable(
      LogbookWriter(harness.socketPath),
    );
    final said = <String>[];
    var ruled = 0;

    final serviceDone = _runService(
      harness,
      say: said.add,
      onRead: (_) {
        ruled++;
        return const GrantRead(by: null);
      },
    );

    final answer = await _awaitAnswer(harness, proposedId);
    expect(
      answer,
      isNotNull,
      reason: 'no answer within 2s; the service said: $said',
    );
    expect(_readOutcome(answer!.result), isA<NothingRan>());
    expect(
      ruled,
      0,
      reason:
          'refused as unreadable, never decided and answered for another '
          'reason',
    );
    expect(said, anyElement(contains('proposal unreadable')));
    // The service is still running: the refusal did not end it.
    var ended = false;
    unawaited(serviceDone.whenComplete(() => ended = true));
    await Future<void>.delayed(Duration.zero);
    expect(ended, isFalse);
  });

  test('a restart after an allow was kept, with nothing extending it, '
      'expires it once its validUntil has passed, and never decides it '
      'again', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
    );
    var decided = 0;
    ReadRuling countAndGrant(RelativePath _) {
      decided++;
      return const GrantRead(by: null);
    }

    // Decided ten minutes ago, so its five-minute allow has expired by the
    // logbook's own clock; this run's clock says five minutes remain, so
    // its expiry is still waiting when the service stops.
    await _runOnceAndDrain(
      harness,
      onRead: countAndGrant,
      now: () => DateTime.now().subtract(const Duration(minutes: 10)),
    );
    expect(decided, 1);
    expect(await _awaitAnswer(harness, proposedId), isNull);

    // The logbook keeps one decision per proposal, and an allow decided
    // again has a new valid-until, so a second decision would be refused.
    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(decided, 1);
    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'the restart never expired the allow');
    expect(
      _readOutcome(answer!.result),
      isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
    );
  });

  test('a drain cancels every expiry still waiting, so no timer keeps the '
      'process alive after the service returns', () async {
    await _proposeReadAtRealPlace(LogbookWriter(harness.socketPath), 0);
    final started = <Timer>[];

    await _runOnceAndDrain(
      harness,
      onRead: (_) => const GrantRead(by: null),
      startTimer: (wait, then) {
        final timer = Timer(wait, then);
        started.add(timer);
        return timer;
      },
    );

    expect(started, isNotEmpty, reason: 'the allow armed no expiry');
    expect(started.where((timer) => timer.isActive), isEmpty);
  });

  test(
    'an allow on a trajectory closed before it was written is answered by '
    'a deny with the reason, so the loop waiting on it is answered',
    () async {
      final writer = LogbookWriter(harness.socketPath);
      await _store(writer, rulesVersionEntry());
      final (:entry, :trajectory, :mission, event: _) =
          admittedStartingTrajectory(makeup: _makeup);
      await _store(writer, entry);
      final assigned = await _store(writer, assignedEntry(trajectory, mission));
      final proposal = proposalEntry(assigned, trajectory);
      await _store(writer, proposal);
      await _store(writer, _closedByOperator(trajectory, mission));

      await _runOnceAndDrain(harness, onRead: _grantRead);

      final answer = await _awaitAnswer(harness, proposal.entryId);
      expect(answer, isNotNull, reason: 'the loop must get an outcome');
      final outcome = _readOutcome(answer!.result);
      expect(outcome, isA<NothingRan>());
      expect((outcome as NothingRan).why, contains('its trajectory closed'));
    },
  );

  test('an outcome answers the proposal its chain extends, not the one its '
      'body names', () async {
    final writer = LogbookWriter(harness.socketPath);
    final answeredByChain = await _proposeReadAtRealPlace(writer, 0);
    final second = proposalEntry(
      ObjectId.parse(answeredByChain.hex)!,
      null,
      action: ReadAction(RelativePath.parse('b.txt')!),
      place: ProposedForAnIntent.at(0, 0, 1),
    );
    await _store(writer, second);
    final namedInBody = second.entryId;
    final denyEntry = _written(
      await writer.write(
        FlightDirectorDecisionOnAction.kind,
        DecisionBody(
          ObjectId.parse(answeredByChain.hex)!,
          DenyHead.deny,
          Uint8List(0),
        ).encode(),
      ),
    );
    await writer.write(
      Kind.outcomeOfProposedAction,
      utf8.encode(
        jsonEncode(
          outcomeOfProposedActionToJson(
            namedInBody,
            const NothingRan('names another proposal').toJson((_) => null),
          ),
        ),
      ),
      previous: denyEntry,
    );
    var decided = 0;
    ReadRuling countAndGrant(RelativePath _) {
      decided++;
      return const GrantRead(by: null);
    }

    await _runOnceAndDrain(harness, onRead: countAndGrant);

    expect(
      decided,
      1,
      reason:
          'the proposal the body named has no outcome on its own chain, '
          'so it is still decided',
    );
  });

  test('a refusal of every outcome, met expiring an allow decided before '
      'a restart, stops the service instead of leaving the loop waiting '
      'quietly', () async {
    await _proposeReadAtRealPlace(LogbookWriter(harness.socketPath), 0);
    await expectLater(
      _runService(
        harness,
        sends: _StopsBeforeAnyOutcome(LogbookClient(harness.socketPath)),
        allowValidFor: Duration.zero,
      ),
      throwsA(isA<StateError>()),
    );

    await expectLater(
      _runService(
        harness,
        sends: _RefusesOutcomes(LogbookClient(harness.socketPath)),
      ).timeout(const Duration(seconds: 2)),
      throwsA(isA<LogbookRefused>()),
    );
  });

  test('an allow no driver takes is answered NothingRan once its '
      'validUntil has passed, by the logbook\'s own clock', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
    );

    unawaited(_runService(harness, allowValidFor: Duration.zero));

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'the untaken allow was never expired');
    expect(
      _readOutcome(answer!.result),
      isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
    );
  });

  group('an untaken allow\'s expiry, against the logbook\'s own clock', () {
    // The flight director's clock, which every fake timer moves on.
    late DateTime clock;
    late _NotesRefusals sends;
    late List<Duration> sleeps;

    setUp(() {
      clock = DateTime.now().toUtc();
      sends = _NotesRefusals(LogbookClient(harness.socketPath));
      sleeps = [];
    });

    Future<({EntryId proposed, JsonValue result})?> expiryOf(
      EntryId proposedId,
    ) {
      unawaited(
        _runService(
          harness,
          sends: sends,
          now: () => clock,
          startTimer: (wait, then) {
            sleeps.add(wait);
            clock = clock.add(wait);
            return Timer(Duration.zero, then);
          },
        ),
      );
      return _awaitAnswer(harness, proposedId);
    }

    test('is written strictly after validUntil, so a logbook on the same '
        'clock keeps it at the first try', () async {
      logbookNow = () => clock;
      final proposedId = await _proposeReadAtRealPlace(
        LogbookWriter(harness.socketPath),
        0,
      );

      final answer = await expiryOf(proposedId);

      expect(answer, isNotNull, reason: 'never expired');
      expect(
        _readOutcome(answer!.result),
        isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
      );
      // validUntil is kept to the millisecond, so the wait is five minutes
      // less what that cut, plus the one millisecond past it.
      expect(sleeps.first, greaterThan(const Duration(minutes: 5)));
      expect(
        sleeps.first,
        lessThanOrEqualTo(const Duration(minutes: 5, milliseconds: 1)),
      );
      expect(
        sends.refusals,
        isEmpty,
        reason: 'at validUntil itself the logbook still says not-yet',
      );
    });

    test('is written again after not-yet while the logbook\'s clock lags, '
        'until it keeps it', () async {
      logbookNow = () => clock.subtract(const Duration(seconds: 10));
      final proposedId = await _proposeReadAtRealPlace(
        LogbookWriter(harness.socketPath),
        0,
      );

      final answer = await expiryOf(proposedId);

      expect(answer, isNotNull, reason: 'a not-yet stopped the expiry');
      expect(
        _readOutcome(answer!.result),
        isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
      );
      expect(sends.refusals, isNotEmpty);
      expect(
        sends.refusals,
        everyElement(
          isA<RefusedWithoutDetail>().having(
            (r) => r.reason,
            'reason',
            RefusalWithoutDetail.notYet,
          ),
        ),
      );
    });
  });

  test('a proposal already answered by an outcome-of-proposed-action entry '
      'is not decided again on restart', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
    );
    var decided = 0;
    ReadRuling countAndGrant(RelativePath _) {
      decided++;
      return const GrantRead(by: null);
    }

    await _runOnceAndDrain(
      harness,
      onRead: countAndGrant,
      allowValidFor: Duration.zero,
    );
    expect(decided, 1);
    final answer = await _awaitAnswer(harness, proposedId);
    expect(_readOutcome(answer!.result), isA<NothingRan>());

    await _runOnceAndDrain(harness, onRead: countAndGrant);
    expect(
      decided,
      1,
      reason:
          'answered must count an outcome entry, or a restart decides '
          'the same proposal again',
    );
  });

  test('an allowed read is addressed to the file driver of its own '
      'trajectory\'s suit, not one fixed suit', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
      suit: 2,
    );

    unawaited(_runService(harness));

    final decision = await _awaitValue(
      () =>
          _decisionsIn(harness.journalDir)
              .where((d) => d.proposed == proposedId)
              .firstOrNull,
    );
    expect(
      decision.decision,
      isA<AllowedRead>().having(
        (read) => read.driver,
        'driver',
        FileDriver(FileDriverUser.of(suitNumbered(2))),
      ),
    );
  });

  test('reads a rules-version entry with a web-requests row as rules, never '
      'skipping it, and still decides a proposal under it', () async {
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
      rulesVersion: rulesTableJson(
        rules: [
          MayMakeWebRequests(
            name: RuleName.parse('web-row')!,
            where: const Anywhere(),
            grant: GrantToMakeWebRequests(
              ToAddressesUnder(
                AddressPrefix.of(
                  Origin.parse('https://smba.trafficmanager.net')!,
                  PathPrefix.parse('/')!,
                ),
              ),
              const GoesAsNobody(),
              keeps: const KeepsWholeBody(),
            ),
          ).toJson(),
        ],
      ),
    );

    unawaited(_runService(harness, allowValidFor: Duration.zero));

    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'no answer within 2s');
    // Granted, then expired with no driver to take it: never fail-closed
    // for lack of rules.
    expect(
      _readOutcome(answer!.result),
      isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
    );
    expect(
      _skippedEntryLines(harness.journalDir),
      isEmpty,
      reason: 'the rules-version entry should have read as rules, not skipped',
    );
  });

  test('proposalsEnabled: false ignores a proposed entry outright', () async {
    // A real place, so with the gate open this would be decided and
    // answered: the missing answer is the gate's doing alone.
    final proposedId = await _proposeReadAtRealPlace(
      LogbookWriter(harness.socketPath),
      0,
    );

    await _runOnceAndDrain(
      harness,
      onRead: _grantRead,
      proposalsEnabled: false,
    );
    expect(
      await _awaitAnswer(
        harness,
        proposedId,
        timeout: const Duration(milliseconds: 100),
      ),
      isNull,
      reason: 'the run has drained, so no answer is late: the gate held',
    );

    // The same backlog with the gate open is answered, so the place is
    // real and the gate alone kept it unanswered above.
    await _runOnceAndDrain(
      harness,
      onRead: _grantRead,
      allowValidFor: Duration.zero,
    );
    expect(await _awaitAnswer(harness, proposedId), isNotNull);
  });

  test(
    'an admitted entry with unreadable makeup is skipped, not crashed, and '
    'the proposed entry it starves of makeup is fail-closed-rejected',
    () async {
      // Not a makeup: readForTrajectoryFollowers reads the admission as
      // UnreadableForTrajectoryFollowers.
      final (entry: admitted, :trajectory, :mission, event: _) =
          admittedStartingTrajectory(makeup: JsonObject.of({}));
      final assigned = assignedEntry(trajectory, mission);
      final proposed = proposalEntry(assigned.id, trajectory);
      final refusals = <FlightDirectorRefusalOfUndecidedEntry>[];
      unawaited(
        _runService(
          harness,
          subscribe: () => Stream.fromIterable([
            rulesVersionEntry(),
            admitted,
            assigned,
            proposed,
            const CaughtUp(null),
          ]),
          writeRefusal: _recordInto(refusals),
        ),
      );

      // Refused because its trajectory will never have rules, not
      // crash-looped: the proposal is still answered.
      await _awaitValue(() => refusals.isEmpty ? null : refusals);
      expect(
        refusals.single,
        FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
          proposed.recorded,
          TrajectoryNeverDecided.admissionUnreadable,
        ),
      );

      // The unreadable admitted entry itself was logged, not thrown past.
      expect(_skippedEntryLines(harness.journalDir), isNotEmpty);
    },
  );

  test('a proposed entry with invalid UTF-8 bytes is fail-closed-rejected, '
      'not crashed: a loop user may write any bytes under its own kind, and '
      'consider() decoded them before ActionProposedByAgentLoop.read ever '
      'got a chance to refuse them cleanly', () async {
    final (entry: admitted, :trajectory, :mission, event: _) =
        admittedStartingTrajectory(makeup: _makeup);
    final assigned = assignedEntry(trajectory, mission);
    final malformedProposed = logbookEntry(
      ActionProposedByAgentLoop.kind,
      assigned.id,
      Uint8List.fromList([0xFF, 0xFE, 0x00]),
      trajectory: trajectory,
    );

    final refusals = <FlightDirectorRefusalOfUndecidedEntry>[];
    unawaited(
      _runService(
        harness,
        subscribe: () => Stream.fromIterable([
          rulesVersionEntry(),
          admitted,
          assigned,
          malformedProposed,
          const CaughtUp(null),
        ]),
        writeRefusal: _recordInto(refusals),
      ),
    );

    // Refused, not crash-looped: the service survived reading it.
    await _awaitValue(() => refusals.isEmpty ? null : refusals);
    expect(refusals.single.entry, malformedProposed.entryId);
    expect(refusals.single.why, isA<NotAProposal>());
  });

  test('an outcome-of-proposed-action entry with invalid UTF-8 bytes is '
      'skipped, not crashed: a loop user may write any bytes under its own '
      'kind, and utf8.decode throws on them before '
      'readOutcomeOfProposedAction ever sees the JSON', () async {
    final trajectory = fakeTrajectoryId(
      utf8.encode('fake trajectory for malformed result'),
    );
    // Extends the first decision the service reads, so the service finds
    // the proposal it answers by its chain and goes on to decode the body.
    Entry? malformedResult;
    final entryIndex = EntryIndex();
    Object? died;
    unawaited(
      _runService(
        harness,
        subscribe: () async* {
          await for (final item in LogbookReader(
            harness.readSocketPath!,
          ).subscribe(kinds: kindsTheFlightDirectorReads)) {
            yield item;
            if (malformedResult != null) continue;
            if (item case Entry(:final kind, :final id)
                when kind == FlightDirectorDecisionOnAction.kind) {
              yield malformedResult = logbookEntry(
                Kind.outcomeOfProposedAction,
                id,
                Uint8List.fromList([0xFF, 0xFE, 0x00]),
                trajectory: trajectory,
              );
            }
          }
        },
        entryIndex: entryIndex,
      ).catchError((Object e) => died = e),
    );

    await _proposeReadAtRealPlace(LogbookWriter(harness.socketPath), 0);
    await _awaitValue(() => malformedResult);
    // A moment for the service to read the malformed result after it.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(died, isNull, reason: 'service died on the malformed result');

    // Indexed even though its body couldn't be decoded: entryIndex still
    // knows this entry's trajectory.
    expect(entryIndex.trajectoryOf(malformedResult!.id), trajectory);
  });

  test('a malformed users-assigned-to-trajectory entry is skipped, not '
      'crashed, and the service keeps serving other trajectories', () async {
    // Not an assignment: no `suit`.
    final malformedAssigned = logbookEntry(
      Kind.usersAssignedToTrajectory,
      null,
      jsonBody({
        'trajectory': fakeTrajectoryId(utf8.encode('fake trajectory')).hex,
        'mission': fakeMissionId(utf8.encode('fake mission')).hex,
        'loopUser': loopUserNumbered(1).name,
      }),
    );

    // The one malformed entry first, then the real subscription, so a
    // well-formed trajectory proposed afterward through the real writer
    // reaches this same running service, proving it's still alive.
    unawaited(
      _runService(
        harness,
        subscribe: () async* {
          yield malformedAssigned;
          yield* LogbookReader(harness.readSocketPath!)
              .subscribe(kinds: kindsTheFlightDirectorReads);
        },
        allowValidFor: Duration.zero,
      ),
    );

    final writer = LogbookWriter(harness.socketPath);
    final proposedId = await _proposeReadAtRealPlace(writer, 0);
    final answer = await _awaitAnswer(harness, proposedId);
    expect(answer, isNotNull, reason: 'service died after the skip');

    expect(_skippedEntryLines(harness.journalDir), isNotEmpty);
  });

  for (final (name, endpoint) in <(String, PostEndpoint)>[
    (
      'a web address (Teams)',
      PostsUnderWebAddress(
        AddressPrefix.of(
          Origin.parse('https://smba.trafficmanager.net')!,
          PathPrefix.parse('/v3/conversations/c/activities/')!,
        ),
      ),
    ),
    (
      'pinned body fields (a Slack channel), never narrowed to a web '
          'address',
      PostsWithPinnedBodyFields.at(
        origin: Origin.parse('https://slack.com')!,
        path: WebPath.parse('/api/chat.postMessage')!,
        pinned: PinnedBodyFields.pinning({
          BodyFieldName.parse('channel')!: 'C1234567',
        }, textField: BodyFieldName.parse('text')!)!,
      )!,
    ),
  ]) {
    test('passes a trajectory\'s own post endpoint from its admitted entry '
        'to onTrajectoryStarted: $name', () async {
      final (entry: admitted, :trajectory, mission: _, event: _) =
          admittedStartingTrajectory(makeup: _makeup, postEndpoint: endpoint);

      final started = Completer<(TrajectoryId, PostEndpoint?)>();
      unawaited(
        _runService(
          harness,
          subscribe: () => Stream.fromIterable([
            rulesVersionEntry(),
            admitted,
            const CaughtUp(null),
          ]),
          onTrajectoryStarted:
              (trajectory, at, makeup, admission, postEndpoint) {
                if (!started.isCompleted) {
                  started.complete((trajectory, postEndpoint));
                }
              },
        ),
      );

      final (gotTrajectory, gotPostEndpoint) = await started.future.timeout(
        const Duration(seconds: 2),
      );
      expect(gotTrajectory, trajectory);
      expect(gotPostEndpoint, endpoint);
    });
  }

  test('a proposal arriving before its trajectory has rules or suit is held, '
      'not refused, and decided for real once they arrive late', () async {
    final rulesVersion = rulesVersionEntry();
    final (entry: admitted, :trajectory, :mission, event: _) =
        admittedStartingTrajectory(makeup: _makeup);
    final assigned = assignedEntry(trajectory, mission);
    final proposed = proposalEntry(assigned.id, trajectory);

    // Stored in the order the logbook needs, then handed to the service
    // in the order this test is about.
    final writer = LogbookWriter(harness.socketPath);
    for (final entry in [rulesVersion, admitted, assigned, proposed]) {
      await _store(writer, entry);
    }

    unawaited(
      _runService(
        harness,
        // The suit arrives, then the proposal, with no makeup yet. A
        // service that refused a proposal with no rules would answer it
        // here, before the admitted entry carrying its makeup arrived.
        subscribe: () async* {
          yield rulesVersion;
          yield assigned;
          yield proposed;
          yield const CaughtUp(null);
          await Future<void>.delayed(const Duration(milliseconds: 300));
          yield admitted;
          // Open, as a live subscription stays, so the allow's expiry is
          // still read off the loop.
          await Completer<void>().future;
        },
        allowValidFor: Duration.zero,
      ),
    );

    final early = await _awaitAnswer(
      harness,
      proposed.entryId,
      timeout: const Duration(milliseconds: 150),
    );
    expect(early, isNull, reason: 'held, not yet answered while no rules');

    final answer = await _awaitAnswer(harness, proposed.entryId);
    expect(answer, isNotNull, reason: 'no answer after rules arrived late');
    // Decided for real, then expired with no driver to take it: never
    // refused for having no rules or suit.
    expect(
      _readOutcome(answer!.result),
      isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
    );
  });

  test('a trajectory that closes before it ever got rules or suit refuses '
      'what it was holding, rather than leaving it waiting forever', () async {
    final trajectory = fakeTrajectoryId(
      utf8.encode('fake trajectory that never gets rules'),
    );
    final mission = fakeMissionId(utf8.encode('fake mission'));
    final assigned = assignedEntry(trajectory, mission);
    final proposed = _proposalNotAPlace(assigned.id, trajectory);
    final closed = _closedByOperator(trajectory, mission);

    // A trajectory that was never admitted can't be stored, so the
    // refusal is recorded here rather than written.
    final refusals = <FlightDirectorRefusalOfUndecidedEntry>[];
    unawaited(
      _runService(
        harness,
        // No admitted entry ever arrives for this trajectory: its suit
        // is known, its rules never are, and then it closes.
        subscribe: () async* {
          yield assigned;
          yield proposed;
          yield const CaughtUp(null);
          await Future<void>.delayed(const Duration(milliseconds: 150));
          yield closed;
        },
        writeRefusal: _recordInto(refusals),
      ),
    );

    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(refusals, isEmpty, reason: 'held, not yet refused before closure');

    await _awaitValue(() => refusals.isEmpty ? null : refusals);
    expect(
      refusals.single,
      FlightDirectorRefusalOfUndecidedEntry.onTrajectoryNeverDecided(
        proposed.recorded,
        TrajectoryNeverDecided.closedBeforeRulesAndSuit,
      ),
    );
  });

  test('a call-settings-chosen entry a MayChooseCallSettings row covers is '
      'allowed: written as an allowed-call-settings-choice entry naming the '
      'row/person/rules/settings, and onCallSettingsChosen fires with the '
      'trajectory and the same decision', () async {
    final writer = LogbookWriter(harness.socketPath);
    final (:trajectory, :event, assigned: _) = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
      delivery: 'cs-allowed-event',
    );
    await _store(writer, _callSettingsChosenEntry(event: event));

    TrajectoryId? firedTrajectory;
    CallChoiceDecision? firedDecision;
    unawaited(
      _runService(
        harness,
        onCallSettingsChosen: (trajectory, decision) {
          firedTrajectory = trajectory;
          firedDecision = decision;
        },
      ),
    );

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        FlightDirectorAllowedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final allowed = FlightDirectorAllowedCallSettingsChoice.fromJson(written);
    expect(allowed.trajectoryId, trajectory);
    expect(allowed.chooser, ActorId.parse(_callSettingsChooser));
    expect(allowed.person, PersonName.parse(_callSettingsPerson));
    expect(allowed.row, RuleName.parse('nick-may-choose'));
    expect(allowed.settings.account, Account.parse('nick-claude-team'));
    expect(allowed.settings.model, ModelName.parse('claude-opus-5-5'));
    expect(allowed.effortChosen, Effort.medium);
    expect(
      _entriesOfKind(
        harness.journalDir,
        FlightDirectorRefusedCallSettingsChoice.kind,
      ),
      isEmpty,
    );

    await _awaitValue(() => firedTrajectory);
    expect(firedTrajectory, trajectory);
    expect(firedDecision!.allowed.row, RuleName.parse('nick-may-choose'));
  });

  test('a call-settings-chosen entry is judged for the trajectory its own '
      'event was admitted onto, when one delivery holds two events that '
      'started two trajectories', () async {
    final writer = LogbookWriter(harness.socketPath);
    final first = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
      delivery: 'one delivery, two events',
    );
    final second = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
      delivery: 'one delivery, two events',
      position: 1,
      suit: 2,
      loopUser: 2,
    );
    expect(second.event.entry, first.event.entry);
    expect(second.trajectory, isNot(first.trajectory));
    // One choice in each event: a lookup by the delivery alone would put
    // both on the trajectory admitted last.
    final choiceInFirst = _callSettingsChosenEntry(
      event: first.event,
      effort: Effort.low,
    );
    final choiceInSecond = _callSettingsChosenEntry(
      event: second.event,
      effort: Effort.high,
    );
    await _store(writer, choiceInFirst);
    await _store(writer, choiceInSecond);

    unawaited(_runService(harness));

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        FlightDirectorAllowedCallSettingsChoice.kind,
      );
      return entries.length < 2 ? null : entries;
    });
    // A moment for a third, wrong judgment to land before asserting there
    // wasn't one.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final trajectoryOfChoice = {
      for (final json in _entriesOfKind(
        harness.journalDir,
        FlightDirectorAllowedCallSettingsChoice.kind,
      ))
        FlightDirectorAllowedCallSettingsChoice.fromJson(json)
            .choice: FlightDirectorAllowedCallSettingsChoice.fromJson(json)
            .trajectoryId,
    };
    expect(written, hasLength(2));
    expect(trajectoryOfChoice, {
      choiceInFirst.entryId: first.trajectory,
      choiceInSecond.entryId: second.trajectory,
    });
  });

  test('a call-settings-chosen entry whose chooser resolves to no one on the '
      'rules version\'s people list is refused as ChooserIsOnNoList, writes '
      'no allowed choice, and never fires onCallSettingsChosen', () async {
    final writer = LogbookWriter(harness.socketPath);
    final (:trajectory, :event, assigned: _) = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
      delivery: 'cs-no-list-event',
    );
    await _store(
      writer,
      _callSettingsChosenEntry(event: event, chooser: 'teams:unknown-account'),
    );

    var onCallSettingsChosenCalled = false;
    unawaited(
      _runService(
        harness,
        onCallSettingsChosen: (trajectory, decision) {
          onCallSettingsChosenCalled = true;
        },
      ),
    );

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        FlightDirectorRefusedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final refused = FlightDirectorRefusedCallSettingsChoice.fromJson(written);
    expect(refused.trajectoryId, trajectory);
    expect(refused.chooser, ActorId.parse('teams:unknown-account'));
    expect(refused.reason, isA<ChooserIsOnNoList>());
    expect(
      _entriesOfKind(
        harness.journalDir,
        FlightDirectorAllowedCallSettingsChoice.kind,
      ),
      isEmpty,
    );
    expect(onCallSettingsChosenCalled, isFalse);
  });

  test('a call-settings-chosen entry whose chooser is on the people list, but '
      'whose rules version has no row covering the settings, is refused as '
      'NoRowLetsPersonChoose', () async {
    final writer = LogbookWriter(harness.socketPath);
    final (:trajectory, :event, assigned: _) = await _admitAndAssign(
      writer,
      rulesVersion: _rulesVersionWithPersonButNoRow,
      delivery: 'cs-no-row-event',
    );
    await _store(writer, _callSettingsChosenEntry(event: event));

    unawaited(_runService(harness));

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        FlightDirectorRefusedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final refused = FlightDirectorRefusedCallSettingsChoice.fromJson(written);
    expect(refused.trajectoryId, trajectory);
    expect(
      refused.reason,
      isA<NoRowLetsPersonChoose>().having(
        (r) => r.person,
        'person',
        PersonName.parse(_callSettingsPerson),
      ),
    );
    expect(
      _entriesOfKind(
        harness.journalDir,
        FlightDirectorAllowedCallSettingsChoice.kind,
      ),
      isEmpty,
    );
  });

  test('a call-settings-chosen entry read before any rules-version is '
      'refused as NoRulesEntry: the one judging branch that never calls '
      'choiceUnderRules at all, since there is no rules version to judge '
      'against', () async {
    final (
      entry: admitted,
      :trajectory,
      :mission,
      :event,
    ) = admittedStartingTrajectory(
      delivery: 'cs-norules-event',
      makeup: _makeup,
    );
    final assigned = assignedEntry(trajectory, mission);
    final choice = _callSettingsChosenEntry(event: event);

    unawaited(
      _runService(
        harness,
        subscribe: () => Stream.fromIterable([
          admitted,
          assigned,
          choice,
          const CaughtUp(null),
        ]),
      ),
    );

    final written = await _awaitValue(() {
      final entries = _entriesOfKind(
        harness.journalDir,
        FlightDirectorRefusedCallSettingsChoice.kind,
      );
      return entries.isEmpty ? null : entries.single;
    });
    final refused = FlightDirectorRefusedCallSettingsChoice.fromJson(written);
    expect(refused.trajectoryId, trajectory);
    expect(refused.reason, isA<NoRulesEntry>());
  });

  for (final live in [false, true]) {
    test('a call-settings-chosen entry written before its event\'s admission '
        'is held, and judged once the admission arrives '
        '(${live ? 'live' : 'in the backlog'})', () async {
      final writer = LogbookWriter(harness.socketPath);
      const delivery = 'cs-admitted-after-choice';
      final event = DeliveryItem(ObjectId.of(utf8.encode(delivery)), 0);
      Future<void> writeChoice() =>
          _store(writer, _callSettingsChosenEntry(event: event));
      final said = <String>[];
      if (live) {
        final caughtUp = Completer<void>();
        unawaited(
          _runService(
            harness,
            say: (line) {
              said.add(line);
              if (line.contains('flight director: live') &&
                  !caughtUp.isCompleted) {
                caughtUp.complete();
              }
            },
          ),
        );
        await caughtUp.future;
        await writeChoice();
        await _awaitValue(
          () => said.any((line) => line.contains('held until it has one'))
              ? true
              : null,
        );
      } else {
        await writeChoice();
      }
      final (:trajectory, event: _, assigned: _) = await _admitAndAssign(
        writer,
        rulesVersion: _rulesVersionWithChooseCallSettingsRow(),
        delivery: delivery,
      );
      if (!live) unawaited(_runService(harness, say: said.add));

      final written = await _awaitValue(() {
        final entries = _entriesOfKind(
          harness.journalDir,
          FlightDirectorAllowedCallSettingsChoice.kind,
        );
        return entries.isEmpty ? null : entries.single;
      });
      expect(
        FlightDirectorAllowedCallSettingsChoice.fromJson(written).trajectoryId,
        trajectory,
      );
      expect(said, anyElement(contains('held until it has one')));
    });
  }

  test('a call-settings-chosen entry whose judgment is later in the backlog '
      '(the shape a restart reads) is never judged again: a fabricated '
      'judgment pins the rebuild itself, rather than relying on the '
      'write\'s own content-addressing to mask a re-judge', () async {
    final (entry: admitted, :trajectory, :mission, :event) =
        admittedStartingTrajectory(delivery: 'cs-twice-event', makeup: _makeup);
    final assigned = assignedEntry(trajectory, mission);
    final choice = _callSettingsChosenEntry(event: event);

    // A fabricated echo of the judgment [choice] would get: exactly the
    // shape judgedChoices rebuilds from, a prior run's own decision,
    // already in the backlog, read back before the duplicate [choice]
    // below.
    final echoAllowed = _allowedChoiceEntry(trajectory, choice);

    final sayLines = <String>[];
    unawaited(
      _runService(
        harness,
        // [echoAllowed] stands for a prior run's judgment of [choice],
        // after it in logbook order, as a restart reads it. [choice]
        // arriving again live, after the backlog, is skipped too.
        subscribe: () => Stream.fromIterable([
          logbookEntry(
            DockingStationEntryKind.rulesVersion,
            null,
            jsonBody(_rulesVersionWithChooseCallSettingsRow()),
          ),
          admitted,
          assigned,
          choice,
          echoAllowed,
          const CaughtUp(null),
          choice,
        ]),
        say: sayLines.add,
      ),
    );

    await _awaitValue(
      () => sayLines.where((l) => l.contains('already judged')).length == 2
          ? true
          : null,
    );
    // A moment for a buggy re-judge to land before asserting there
    // wasn't one.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(
      _entriesOfKind(
        harness.journalDir,
        FlightDirectorAllowedCallSettingsChoice.kind,
      ),
      isEmpty,
      reason:
          'the backlog already holds a judgment of this choice, so this '
          'run judges it neither from the backlog nor live',
    );
  });

  test('an unreadable rules version withdraws the one before it', () async {
    final seen = <RulesVersion?>[];
    unawaited(
      _runService(
        harness,
        subscribe: () => Stream.fromIterable([
          logbookEntry(
            DockingStationEntryKind.rulesVersion,
            null,
            jsonBody(_rulesVersionWithChooseCallSettingsRow()),
          ),
          logbookEntry(
            DockingStationEntryKind.rulesVersion,
            null,
            jsonBody({'not': 'rules'}),
          ),
          const CaughtUp(null),
        ]),
        onRulesVersion: seen.add,
      ),
    );

    await _awaitValue(() => seen.length == 2 ? seen : null);
    expect(seen.first, isNotNull);
    expect(
      seen.last,
      isNull,
      reason: 'a version that cannot be read may be a withdrawal',
    );
  });

  test('an older choice judged after a newer one was allowed does not '
      'displace it', () async {
    final (entry: admitted, :trajectory, mission: _, :event) =
        admittedStartingTrajectory(delivery: 'cs-order-event', makeup: _makeup);
    final older = _callSettingsChosenEntry(event: event, effort: Effort.low);
    final newer = _callSettingsChosenEntry(event: event, effort: Effort.high);
    final newerJudged = _allowedChoiceEntry(
      trajectory,
      newer,
      effort: Effort.high,
    );
    final noted = <EntryId>[];
    // The stream ends after CaughtUp, so the service returns once it has
    // acted on all of it.
    await _runService(
      harness,
      subscribe: () => Stream.fromIterable([
        logbookEntry(
          DockingStationEntryKind.rulesVersion,
          null,
          jsonBody(_rulesVersionWithChooseCallSettingsRow()),
        ),
        admitted,
        older,
        newer,
        newerJudged,
        const CaughtUp(null),
      ]),
      onCallSettingsChosen: (_, decision) => noted.add(decision.allowed.choice),
    );

    final judged = _entriesOfKind(
      harness.journalDir,
      FlightDirectorAllowedCallSettingsChoice.kind,
    );
    expect(
      judged,
      hasLength(1),
      reason:
          'only the older choice is judged by this run: the newer one '
          'already has its judgment in the backlog',
    );
    expect(judged.single.string('choice'), older.id.hex);
    expect(
      noted.last,
      newer.entryId,
      reason: 'the older choice was judged last, but it must not be in force',
    );
  });
}

/// A proposal on [trajectory]'s chain, extending [previous], whose place
/// is not a place, so it never reads as a proposal.
Entry _proposalNotAPlace(ObjectId previous, TrajectoryId trajectory) =>
    logbookEntry(
      ActionProposedByAgentLoop.kind,
      previous,
      jsonBody({'action': 'read', 'place': 1, 'input': 'a.txt'}),
      trajectory: trajectory,
    );
