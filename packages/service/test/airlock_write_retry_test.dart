import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart' show ReadAction;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart'
    show
        Kind,
        RefusalWithoutDetail,
        RefusedDecidedAgain,
        RefusedMissionEnded,
        RefusedTrajectoryClosed,
        RefusedUnknown,
        RefusedWithoutDetail,
        SenderWritableKind;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, TrajectoryId;
import 'package:test/test.dart';

import 'fixtures.dart';

/// A [SendsToTheLogbook] that runs [_script] one entry per call — an
/// [Exception] to throw, or an id to return — so a test can make a
/// specific call transiently fail without a real logbook.
final class _ScriptedLogbook implements SendsToTheLogbook {
  _ScriptedLogbook(this._script);

  final List<Object> _script;
  var calls = 0;

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    calls++;
    final next = _script.removeAt(0);
    if (next is Exception) throw next;
    return next as ObjectId;
  }
}

/// A [_ScriptedLogbook] that also keeps every entry it was asked to send.
final class _RecordingLogbook extends _ScriptedLogbook {
  _RecordingLogbook(super._script);

  final sent =
      <({SenderWritableKind kind, Uint8List body, ObjectId? previous})>[];

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) {
    sent.add((kind: kind, body: body, previous: previous));
    return super.send(kind, body, previous: previous);
  }
}

ObjectId _id(String seed) => ObjectId.of(Uint8List.fromList(seed.codeUnits));

Never _unexpected(Object? _) =>
    throw StateError('only a read is proposed here');

/// A refused read, decided the one way a decision is made: [Airlock.answerDeny]
/// only needs a deny [Airlock.writeDecision] already kept.
final _readAction = ReadAction(RelativePath.parse('notes.txt')!);

final _storedRequest = proposalEntry(
  _id('assigned'),
  null,
  action: _readAction,
).recorded;

final TrajectoryOnRecord _record = (
  id: TrajectoryId.startedBy(EntryId.parse(_id('trajectory').hex)!),
  suit: suitNumbered(1),
  post: null,
);

FlightDirectorDecisionOnAction _decided({
  ReadRuling ruling = const Refuse(RefusedByRules('test')),
}) {
  return switch (ProposalToDecide.read(_storedRequest, _record)) {
    final ProposalToDecide proposal => proposal.decided(
      agency: testAgency,
      validUntil: DateTime.utc(2100),
      blocked: const <BlockingEntry>{},
      modelDriverOf: (_) => null,
      onRead: (_) => ruling,
      onWrite: _unexpected,
      onRun: _unexpected,
      onWebRequests: _unexpected,
      onFetch: _unexpected,
      onModelCall: _unexpected,
      onPost: _unexpected,
    ),
    NotAProposalToDecide(:final why) => throw StateError(why),
  };
}

final _decision = _decided();

/// The entry [written] was kept as; a refusal fails the test.
ObjectId _kept(DecisionWrite written) => switch (written) {
  DecisionKept(:final entry) => entry,
  DecisionRefused(:final reason) => throw StateError(reason.why),
};

/// The kept deny [written] is; anything else fails the test.
DenyKept _denied(DecisionWrite written) => switch (written) {
  final DenyKept denied => denied,
  _ => throw StateError('expected a kept deny'),
};

void main() {
  group('Airlock.answerDeny, retrying a failed write', () {
    test('retries a LogbookFailed write with backoff until it succeeds, '
        'without ever throwing', () async {
      final sleeps = <Duration>[];
      final logbook = _ScriptedLogbook([
        _id('decision'), // writeDecision's own send
        const LogbookFailed('socket unreachable'),
        const LogbookFailed('socket unreachable'),
        _id('result'), // the retry that finally lands
      ]);
      final airlock = Airlock(
        logbook,
        sleep: (duration) async => sleeps.add(duration),
      );

      await airlock.answerDeny(_denied(await airlock.writeDecision(_decision)));

      expect(logbook.calls, 4);
      expect(sleeps.length, 2);
      expect(sleeps[1] > sleeps[0], isTrue, reason: 'backoff should grow');
    });

    test(
      'a refusal of every result is never retried, and propagates at once',
      () async {
        final sleeps = <Duration>[];
        final logbook = _ScriptedLogbook([
          _id('decision'),
          const LogbookRefused(
            RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
          ),
        ]);
        final airlock = Airlock(
          logbook,
          sleep: (duration) async => sleeps.add(duration),
        );

        final denied = _denied(await airlock.writeDecision(_decision));

        await expectLater(
          airlock.answerDeny(denied),
          throwsA(isA<LogbookRefused>()),
        );
        expect(logbook.calls, 2);
        expect(sleeps, isEmpty);
      },
    );

    test('a reason too large to keep is answered by a small outcome in its '
        'place, extending the same decision', () async {
      final logbook = _RecordingLogbook([
        _id('decision'),
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        ),
        _id('small outcome'),
      ]);
      final airlock = Airlock(logbook);

      final kept = await airlock.answerDeny(
        _denied(await airlock.writeDecision(_decision)),
      );

      expect(kept, isNull, reason: 'the deny reason itself was not kept');
      expect(logbook.sent, hasLength(3));
      final instead = logbook.sent.last;
      expect(instead.previous, _id('decision'));
      final outcome = readOutcomeOfProposedAction(utf8.decode(instead.body));
      expect(_readAction.outcomeFromJson(outcome!.result), isA<NothingRan>());
    });

    test('returns false when another outcome answered first', () async {
      final logbook = _ScriptedLogbook([
        _id('decision'),
        LogbookNotTip(_id('decision')),
      ]);
      final airlock = Airlock(logbook);
      final denied = _denied(await airlock.writeDecision(_decision));
      expect(await airlock.answerDeny(denied), isNull);
    });
  });

  group('Airlock.writeOutcomeExtending, expiring an untaken allow', () {
    test(
      'answers an untaken allow NothingRan, extending its decision',
      () async {
        final logbook = _RecordingLogbook([_id('decision'), _id('expired')]);
        final decision = _decided(ruling: const GrantRead(by: null));
        final airlock = Airlock(logbook);

        final kept = _kept(await airlock.writeDecision(decision));
        expect(
          await airlock.writeOutcomeExtending(
            proposed: decision.proposed,
            extending: kept,
            result: allowExpired,
          ),
          isTrue,
        );

        final expired = logbook.sent.last;
        expect(expired.kind, Kind.outcomeOfProposedAction);
        expect(expired.previous, _id('decision'));
        final outcome = readOutcomeOfProposedAction(utf8.decode(expired.body));
        expect(outcome!.proposed, decision.proposed);
        expect(
          _readAction.outcomeFromJson(outcome.result),
          isA<NothingRan>().having((n) => n.why, 'why', allowExpired.why),
        );
      },
    );

    test('rethrows not-yet as too early, and writes the same expiry when '
        'called again', () async {
      final logbook = _RecordingLogbook([
        _id('decision'),
        const LogbookRefused(RefusedWithoutDetail(RefusalWithoutDetail.notYet)),
        _id('expired'),
      ]);
      final decision = _decided(ruling: const GrantRead(by: null));
      final airlock = Airlock(logbook);
      final kept = _kept(await airlock.writeDecision(decision));
      Future<bool> expire() => airlock.writeOutcomeExtending(
        proposed: decision.proposed,
        extending: kept,
        result: allowExpired,
      );

      await expectLater(
        expire(),
        throwsA(
          isA<LogbookRefused>().having(
            (e) => e.reach,
            'reach',
            RefusalReach.tooEarly,
          ),
        ),
      );
      expect(await expire(), isTrue);
      expect(logbook.sent[2].previous, _id('decision'));
      expect(logbook.sent[2].body, logbook.sent[1].body);
    });
  });

  group('Airlock.writeDecision, refused', () {
    Airlock airlockAnswering(Object answer) =>
        Airlock(_ScriptedLogbook([answer]));

    for (final (refusal, notKept) in [
      (RefusedDecidedAgain(_id('proposal')), DecisionNotKept.decidedElsewhere),
      (RefusedMissionEnded(_id('mission')), DecisionNotKept.missionEnded),
      (
        RefusedTrajectoryClosed(_id('trajectory')),
        DecisionNotKept.trajectoryClosed,
      ),
      (
        const RefusedWithoutDetail(RefusalWithoutDetail.parentUnowned),
        DecisionNotKept.noTrajectory,
      ),
      (
        const RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        DecisionNotKept.bytesRefused,
      ),
    ]) {
      test('returns ${notKept.name} for ${refusal.why.split(' ').first} '
          'rather than throwing', () async {
        final returned = await airlockAnswering(LogbookRefused(refusal))
            .writeDecision(_decision);
        expect(
          returned,
          isA<DecisionRefused>().having((r) => r.reason, 'reason', notKept),
        );
      });
    }

    test('throws any other refusal: it is wrong for every proposal, not '
        'just this one', () async {
      await expectLater(
        airlockAnswering(
          const LogbookRefused(
            RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
          ),
        ).writeDecision(_decision),
        throwsA(isA<LogbookRefused>()),
      );
    });
  });

  group('Airlock.writeOutcomeExtending', () {
    test('retries a failed write until it lands: a dark logbook is not an '
        'answer from elsewhere', () async {
      final sleeps = <Duration>[];
      final logbook = _ScriptedLogbook([
        const LogbookFailed('socket unreachable'),
        _id('outcome'),
      ]);
      await Airlock(
        logbook,
        sleep: (duration) async => sleeps.add(duration),
      ).writeOutcomeExtending(
        proposed: EntryId.parse(_id('proposal').hex)!,
        extending: _id('decision'),
        result: const NothingRan('test'),
      );
      expect(logbook.calls, 2);
      expect(sleeps, hasLength(1));
    });

    test('returns false at once when another outcome landed first', () async {
      final logbook = _ScriptedLogbook([LogbookNotTip(_id('decision'))]);
      final answered = await Airlock(logbook, sleep: (duration) async {})
          .writeOutcomeExtending(
            proposed: EntryId.parse(_id('proposal').hex)!,
            extending: _id('decision'),
            result: const NothingRan('test'),
          );
      expect(answered, isFalse);
      expect(logbook.calls, 1);
    });

    test(
      'throws a refusal of every outcome, never reading it as answered: '
      'the loop would wait either way, and a stopped service says why',
      () async {
        final logbook = _ScriptedLogbook([
          const LogbookRefused(
            RefusedWithoutDetail(RefusalWithoutDetail.notOwner),
          ),
        ]);
        await expectLater(
          Airlock(logbook, sleep: (duration) async {}).writeOutcomeExtending(
            proposed: EntryId.parse(_id('proposal').hex)!,
            extending: _id('decision'),
            result: const NothingRan('test'),
          ),
          throwsA(isA<LogbookRefused>()),
        );
        expect(logbook.calls, 1);
      },
    );
  });

  group('Airlock.writeRefusal', () {
    test(
      'writes no outcome when the entry was already decided elsewhere',
      () async {
        final logbook = _ScriptedLogbook([
          LogbookRefused(RefusedDecidedAgain(_id('proposal'))),
        ]);
        final proposal = switch (ProposalToDecide.read(
          _storedRequest,
          _record,
        )) {
          final ProposalToDecide proposal => proposal,
          NotAProposalToDecide(:final why) => throw StateError(why),
        };
        await Airlock(logbook).writeRefusal(proposal.refusedAsDecidingFailed());
        expect(logbook.calls, 1);
      },
    );

    test('sends a deny whose write failed again until it lands, then its '
        'outcome', () async {
      final sleeps = <Duration>[];
      final logbook = _RecordingLogbook([
        const LogbookFailed('socket unreachable'),
        _id('deny'),
        _id('outcome'),
      ]);
      final proposal = switch (ProposalToDecide.read(_storedRequest, _record)) {
        final ProposalToDecide proposal => proposal,
        NotAProposalToDecide(:final why) => throw StateError(why),
      };
      await Airlock(
        logbook,
        sleep: (duration) async => sleeps.add(duration),
      ).writeRefusal(proposal.refusedAsDecidingFailed());

      expect(sleeps, hasLength(1));
      expect(logbook.sent, hasLength(3));
      expect(logbook.sent.last.kind, Kind.outcomeOfProposedAction);
      expect(logbook.sent.last.previous, _id('deny'));
    });
  });

  group('LogbookRefused.reach', () {
    test('places the refusals each write answers differently', () {
      expect(
        LogbookRefused(RefusedDecidedAgain(_id('p'))).reach,
        RefusalReach.answeredElsewhere,
      );
      expect(
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.parentUnowned),
        ).reach,
        RefusalReach.noTrajectory,
      );
      expect(
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.tooLarge),
        ).reach,
        RefusalReach.theseBytes,
      );
      expect(
        const LogbookRefused(
          RefusedWithoutDetail(RefusalWithoutDetail.kindMayNotFollow),
        ).reach,
        RefusalReach.everyWriteLikeIt,
      );
      expect(
        LogbookRefused(RefusedUnknown(_id('parent'))).reach,
        RefusalReach.everyWriteLikeIt,
        reason: 'different bytes cannot name an entry the logbook lacks',
      );
    });
  });

  group('Airlock.writeDecision, retrying a failed write', () {
    test('retries a LogbookFailed write until it lands, and records it for '
        'the result to extend', () async {
      final sleeps = <Duration>[];
      final logbook = _RecordingLogbook([
        const LogbookFailed('socket unreachable'),
        _id('decision'),
        _id('result'),
      ]);
      final airlock = Airlock(
        logbook,
        sleep: (duration) async => sleeps.add(duration),
      );

      final written = await airlock.writeDecision(_decision);
      expect(
        written,
        isA<DecisionKept>().having((k) => k.entry, 'entry', _id('decision')),
      );
      await airlock.answerDeny(_denied(written));

      expect(sleeps, hasLength(1));
      expect(logbook.sent[1].kind, FlightDirectorDecisionOnAction.kind);
      expect(logbook.sent[2].previous, _id('decision'));
    });
  });

  group('a stop requested while a write waits to retry', () {
    final allowedRead = _decided(ruling: const GrantRead(by: null));
    // Each retry loop the Airlock has: the decision's, the outcome's, and
    // an untaken allow's expiry. [answered] is how many sends succeed first.
    final writes =
        <
          ({
            String name,
            int answered,
            Future<Object?> Function(Airlock airlock) write,
          })
        >[
          (
            name: 'writeDecision',
            answered: 0,
            write: (airlock) => airlock.writeDecision(_decision),
          ),
          (
            name: 'answerDeny',
            answered: 1,
            write: (airlock) async => airlock.answerDeny(
              _denied(await airlock.writeDecision(_decision)),
            ),
          ),
          (
            name: 'an expiry',
            answered: 1,
            write: (airlock) async {
              final kept = _kept(await airlock.writeDecision(allowedRead));
              return airlock.writeOutcomeExtending(
                proposed: allowedRead.proposed,
                extending: kept,
                result: allowExpired,
              );
            },
          ),
        ];

    for (final (:name, :answered, :write) in writes) {
      test(
        '$name gives up its backoff and throws, sending nothing more',
        () async {
          final logbook = _DarkAfter(answered);
          final asleep = Completer<void>();
          final stop = Completer<void>();
          final airlock = Airlock(
            logbook,
            // A backoff that never ends: only the stop can end the wait.
            sleep: (duration) {
              if (!asleep.isCompleted) asleep.complete();
              return Completer<void>().future;
            },
            stopRequested: stop.future,
          );

          final writing = write(airlock);
          await asleep.future;
          stop.complete();

          await expectLater(
            writing,
            throwsA(isA<StoppedBeforeTheLogbookAnswered>()),
          );
          expect(logbook.calls, answered + 1);
        },
      );

      test('$name, failing after the stop, throws without waiting', () async {
        final logbook = _DarkAfter(answered);
        final stop = Completer<void>()..complete();
        final airlock = Airlock(
          logbook,
          // Throws rather than returning, so a write that waits anyway
          // fails here instead of retrying forever.
          sleep: (duration) => throw StateError('waited after the stop'),
          stopRequested: stop.future,
        );
        await stop.future;

        await expectLater(
          write(airlock),
          throwsA(isA<StoppedBeforeTheLogbookAnswered>()),
        );
        expect(
          logbook.calls,
          answered + 1,
          reason: 'a write already in hand is still sent once',
        );
      });
    }
  });
}

/// A [SendsToTheLogbook] that keeps the first [_answered] entries, then
/// fails every write after them, as a logbook that went dark would.
final class _DarkAfter implements SendsToTheLogbook {
  _DarkAfter(this._answered);

  final int _answered;
  var calls = 0;

  @override
  Future<ObjectId> send(
    SenderWritableKind kind,
    Uint8List body, {
    ObjectId? previous,
  }) async {
    calls++;
    if (calls <= _answered) return _id('kept $calls');
    throw const LogbookFailed('socket unreachable');
  }
}
