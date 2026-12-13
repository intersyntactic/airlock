/// The airlock as its own service: subscribes to the logbook, builds a
/// [Trajectory] per path from its `event-admitted-to-mission` and
/// `users-assigned-to-trajectory` entries, and reacts to each `proposed`
/// entry on a trajectory's own chain.
///
/// "The airlock has no door of its own" (is_airlock_api 0.7.1): there is no
/// listener here for a loop to dial. A loop only ever proposes through the
/// logbook.
///
/// Environment:
///   AIRLOCK_LOGBOOK_SOCKET      the writer service's Unix socket
///   AIRLOCK_LOGBOOK_READ_SOCKET the writer service's read/subscribe
///                               socket
///   AIRLOCK_MODEL_DRIVER_SOCKETS a JSON object's path, sign-in name ->
///     `{"socket": ..., "user": ...}` — read only for its `user` field,
///     each sign-in's model driver identity (`GrantsReaches.modelDriverOf`),
///     never dialed: the airlock calls no driver's socket itself.
///   AIRLOCK_PROPOSALS_ENABLED   `1` or `true` once infra-5e has confirmed
///                               the logbook enforces that a trajectory's
///                               chain takes entries only from its own loop
///                               user; unset or anything else means no
///                               `proposed` entry is acted on — flag only,
///                               no version check.
library;

import 'dart:io';

import 'package:is_airlock/is_airlock.dart';
import 'package:is_logbook_client/is_logbook_client.dart' show LogbookReader;
import 'package:is_teams_module/is_teams_module.dart' show TeamsReplyRequests;

Future<void> main() async {
  final logbookSocket = Platform.environment['AIRLOCK_LOGBOOK_SOCKET'];
  final logbookReadSocket = Platform.environment['AIRLOCK_LOGBOOK_READ_SOCKET'];
  final modelDriverSockets =
      Platform.environment['AIRLOCK_MODEL_DRIVER_SOCKETS'];
  if (logbookSocket == null ||
      logbookReadSocket == null ||
      modelDriverSockets == null) {
    stderr.writeln(
      'airlock service: set AIRLOCK_LOGBOOK_SOCKET, '
      'AIRLOCK_LOGBOOK_READ_SOCKET and AIRLOCK_MODEL_DRIVER_SOCKETS',
    );
    exitCode = 64;
    return;
  }
  final Map<ModelSignInName, ModelDriver> modelDriversByName;
  try {
    modelDriversByName = modelDriversNamedBySignIn(
      File(modelDriverSockets).readAsStringSync(),
    );
  } on FormatException catch (e) {
    stderr.writeln(
      'airlock service: AIRLOCK_MODEL_DRIVER_SOCKETS: ${e.message}',
    );
    exitCode = 64;
    return;
  } on FileSystemException catch (e) {
    stderr.writeln(
      'airlock service: AIRLOCK_MODEL_DRIVER_SOCKETS: cannot read '
      '$modelDriverSockets: ${e.message}',
    );
    exitCode = 64;
    return;
  }

  final entryIndex = EntryIndex();
  final grants = GrantsReaches(modelDriversBySignIn: modelDriversByName);
  // One SIGTERM watch for both: the service stops taking new entries, and a
  // write the logbook isn't answering stops retrying. `first` ends the
  // watch, so a second SIGTERM ends the process at once.
  final stopRequested = ProcessSignal.sigterm.watch().first.then((_) {});
  final airlock = Airlock(
    LogbookClient(logbookSocket),
    entryOn: entryIndex.entryOn,
    stopRequested: stopRequested,
  );

  final proposalsEnabled = switch (
  // wire-ok: an environment variable, a boundary string
  Platform.environment['AIRLOCK_PROPOSALS_ENABLED']?.toLowerCase()) {
    '1' || 'true' => true,
    _ => false,
  };
  stderr.writeln(
    'airlock service: subscribing to $logbookReadSocket '
    '(proposals ${proposalsEnabled ? 'enabled' : 'disabled'})',
  );
  try {
    await runAirlockService(
      drainOn: stopRequested.asStream(),
      subscribe: () =>
          LogbookReader(logbookReadSocket)
              .subscribe(kinds: kindsTheAirlockReads),
      airlock: airlock,
      // The airlock reaches no driver yet: an allowed action is decided and
      // written, and nothing carries it out until dispatch through the
      // logbook is built.
      driversFor: (suit) =>
          (files: null, programs: null, web: null, model: null),
      proposalsEnabled: proposalsEnabled,
      entryIndex: entryIndex,
      writeRefusal: airlock.writeRefusal,
      writeLogbookEntry: airlock.writeLogbookEntry,
      writeOutcomeExtending: airlock.writeOutcomeExtending,
      say: stderr.writeln,
      onTrajectoryStarted: (trajectory, at, makeup, admission, replyEndpoint) =>
          grants.noteTrajectoryStart(
            trajectory,
            at: at,
            makeup: makeup,
            admission: admission,
            replyEndpoint: replyEndpoint,
          ),
      onRulesVersion: grants.noteRulesVersion,
      onCallSettingsChosen: grants.noteAllowedCallSettingsChoice,
      writeAllowedCallSettingsChoice: airlock.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: airlock.writeRefusedCallSettingsChoice,
      modelDriverOf: grants.modelDriverOf,
      onRead: grants.onRead,
      onWrite: grants.onWrite,
      onStart: grants.onStart,
      onWebRequests: grants.onWebRequests,
      onFetch: grants.onFetch,
      onModelCall: grants.onModelCall,
      onReply: grants.onReply,
      webAddressReplies: const TeamsReplyRequests(),
      // No writer wired for pinned-body replies yet: when one is, build its
      // collection as `PinnedBodyReplyWriters.of(writers) ?? (throw
      // StateError('two reply writers claim one address'))` — a collision
      // must stop the service, not silently turn pinned replies off.
    );
  } on StoppedBeforeTheLogbookAnswered {
    stderr.writeln(
      'airlock service: stopped while the logbook was not answering a '
      'write; the next start answers what it left',
    );
  }
}
