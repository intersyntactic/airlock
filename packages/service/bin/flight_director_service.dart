/// The flight director as its own service: subscribes to the logbook, builds a
/// [Trajectory] per path from its `event-admitted-to-mission` and
/// `users-assigned-to-trajectory` entries, and reacts to each `proposed`
/// entry on a trajectory's own chain.
///
/// There is no listener here for a loop to dial: a loop only ever proposes
/// through the logbook.
///
/// Environment:
///   AGENCY                              the agency this flight director
///                               decides for, as its OS users are named
///                               (`hart`): root's driver users are named
///                               for it, and another agency's suits are
///                               denied.
///   FLIGHT_DIRECTOR_LOGBOOK_SOCKET      the writer service's Unix socket
///   FLIGHT_DIRECTOR_LOGBOOK_READ_SOCKET the writer service's read/subscribe
///                               socket
///   FLIGHT_DIRECTOR_MODEL_DRIVER_USERS a JSON object's path, account name ->
///     the driver name that account's model driver serves under, as its
///     serving entry writes it: a model call's allow names that driver
///     (`GrantsReaches.modelDriverOf`). Never compared with an OS user.
///   FLIGHT_DIRECTOR_PROPOSALS_ENABLED   `1` or `true` once it is confirmed that
///                               the logbook enforces that a trajectory's
///                               chain takes entries only from its own loop
///                               user; unset or anything else means no
///                               `proposed` entry is acted on — flag only,
///                               no version check.
library;

import 'dart:io';

import 'package:is_account_vocabulary/is_account_vocabulary.dart' show Account;
import 'package:is_flight_director_service/is_flight_director_service.dart';
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show ModelDriver;
import 'package:is_logbook_client/is_logbook_client.dart' show LogbookReader;
import 'package:is_slack_posting/is_slack_posting.dart' show SlackPostRequests;
import 'package:is_teams_posting/is_teams_posting.dart' show TeamsPostRequests;

Future<void> main() async {
  final agency = switch (Platform.environment['AGENCY']) {
    final name? => Agency.parse(name),
    null => null,
  };
  if (agency == null) {
    stderr.writeln(
      'flight director: set AGENCY to the agency this flight director '
      'decides for: a lowercase letter, then lowercase letters and digits, '
      'at most ${Agency.maxLength} in all',
    );
    exitCode = 64;
    return;
  }
  final logbookSocket = Platform.environment['FLIGHT_DIRECTOR_LOGBOOK_SOCKET'];
  final logbookReadSocket =
      Platform.environment['FLIGHT_DIRECTOR_LOGBOOK_READ_SOCKET'];
  final modelDriverUsers =
      Platform.environment['FLIGHT_DIRECTOR_MODEL_DRIVER_USERS'];
  if (logbookSocket == null ||
      logbookReadSocket == null ||
      modelDriverUsers == null) {
    stderr.writeln(
      'flight director: set FLIGHT_DIRECTOR_LOGBOOK_SOCKET, '
      'FLIGHT_DIRECTOR_LOGBOOK_READ_SOCKET and FLIGHT_DIRECTOR_MODEL_DRIVER_USERS',
    );
    exitCode = 64;
    return;
  }
  final Map<Account, ModelDriver> modelDriversByName;
  try {
    modelDriversByName = modelDriversNamedByAccount(
      File(modelDriverUsers).readAsStringSync(),
    );
  } on FormatException catch (e) {
    stderr.writeln(
      'flight director: FLIGHT_DIRECTOR_MODEL_DRIVER_USERS: ${e.message}',
    );
    exitCode = 64;
    return;
  } on FileSystemException catch (e) {
    stderr.writeln(
      'flight director: FLIGHT_DIRECTOR_MODEL_DRIVER_USERS: cannot read '
      '$modelDriverUsers: ${e.message}',
    );
    exitCode = 64;
    return;
  }

  final entryIndex = EntryIndex();
  final grants = GrantsReaches(
    agency: agency,
    modelDriversByAccount: modelDriversByName,
  );
  // One SIGTERM watch for both: the service stops taking new entries, and a
  // write the logbook isn't answering stops retrying. `first` ends the
  // watch, so a second SIGTERM ends the process at once.
  final stopRequested = ProcessSignal.sigterm.watch().first.then((_) {});
  final writer = FlightDirectorEntryWriter(
    LogbookClient(logbookSocket),
    stopRequested: stopRequested,
  );

  final proposalsEnabled = switch (
  // wire-ok: an environment variable, a boundary string
  Platform.environment['FLIGHT_DIRECTOR_PROPOSALS_ENABLED']?.toLowerCase()) {
    '1' || 'true' => true,
    _ => false,
  };
  stderr.writeln(
    'flight director: subscribing to $logbookReadSocket '
    '(proposals ${proposalsEnabled ? 'enabled' : 'disabled'})',
  );
  try {
    await runFlightDirectorService(
      drainOn: stopRequested.asStream(),
      subscribe: () =>
          LogbookReader(logbookReadSocket)
              .subscribe(kinds: kindsTheFlightDirectorReads),
      writer: writer,
      proposalsEnabled: proposalsEnabled,
      entryIndex: entryIndex,
      writeRefusal: writer.writeRefusal,
      writeLogbookEntry: writer.writeLogbookEntry,
      writeOutcomeExtending: writer.writeOutcomeExtending,
      say: stderr.writeln,
      onTrajectoryStarted: (trajectory, at, makeup, admission, postEndpoint) =>
          grants.noteTrajectoryStart(
            trajectory,
            at: at,
            makeup: makeup,
            admission: admission,
            postEndpoint: postEndpoint,
          ),
      onProgramDriverServing: grants.noteProgramDriverServing,
      onProgramDriverStopped: grants.noteProgramDriverStopped,
      onRulesVersion: grants.noteRulesVersion,
      onCallSettingsChosen: grants.noteAllowedCallSettingsChoice,
      writeAllowedCallSettingsChoice: writer.writeAllowedCallSettingsChoice,
      writeRefusedCallSettingsChoice: writer.writeRefusedCallSettingsChoice,
      agency: agency,
      modelDriverOf: grants.modelDriverOf,
      onRead: grants.onRead,
      onWrite: grants.onWrite,
      onRun: grants.onRun,
      onWebRequests: grants.onWebRequests,
      onFetch: grants.onFetch,
      onModelCall: grants.onModelCall,
      onPost: grants.onPost,
      webAddressPosts: const TeamsPostRequests(),
      // Two writers claiming one address must stop the service, not turn
      // pinned-body posts off.
      pinnedBodyPosts:
          PinnedBodyPostWriters.of(const [SlackPostRequests()]) ??
          (throw StateError('two post writers claim one address')),
    );
  } on StoppedBeforeTheLogbookAnswered {
    stderr.writeln(
      'flight director: stopped while the logbook was not answering a '
      'write; the next start answers what it left',
    );
  }
}
