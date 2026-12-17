/// The flight director: [runFlightDirectorService] decides each proposal
/// with `is_flight_director_deciding`, and [FlightDirectorEntryWriter]
/// writes the `is_flight_director_entries` it decides to `is_logbook`'s one
/// writer over a [LogbookClient].
///
/// A trajectory's decisions and outcomes are its own. What the rules allow
/// is the caller's to say, one ruling per kind of reach, handed to
/// [runFlightDirectorService]; [FlightDirectorEntryWriter] only writes what was decided.
///
/// Sending a prompt to a model is not the flight director's job: the agent loop
/// writes each turn to the logbook itself, and a model call's bytes are
/// written by whatever sends them, not by this package.
///
/// Nor does this package hold the logbook itself: `is_logbook`'s
/// one writer does, for every sender, and this is one of its senders.
///
/// Nor does it witness arrivals: an incoming event is written to the
/// logbook by whoever puts it there, not by the flight director. A tool's effect is
/// the flight director's whole concern.
library;

// A caller can't run the flight director without writing its rulings, which take a
// Reach and return a Grant or a Refuse, so these types are part of this
// package's interface in practice, not just its own. Dart
// only lets a caller import its own direct dependencies, and these
// packages are pinned here for reasons specific to this repo (see
// pubspec.yaml); re-exporting them keeps a caller from having to repeat
// that pin itself, with the two drifting apart if it ever changes here.
export 'package:is_flight_director_deciding/is_flight_director_deciding.dart';
export 'package:is_flight_director_entries/is_flight_director_entries.dart';
export 'package:is_flight_rules/is_flight_rules.dart';
export 'package:is_file_request_vocabulary/is_file_request_vocabulary.dart'
    hide ServiceResult;
export 'package:is_model_vocabulary/is_model_vocabulary.dart';
export 'package:is_outcome_vocabulary/is_outcome_vocabulary.dart';
export 'package:is_program_request_vocabulary/is_program_request_vocabulary.dart';
export 'package:is_relative_path_vocabulary/is_relative_path_vocabulary.dart';
export 'package:is_trajectory_os_user_vocabulary/is_trajectory_os_user_vocabulary.dart';
export 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';

export 'src/flight_director.dart';
export 'src/decide_reach.dart';
export 'src/entry_index.dart';
export 'src/logbook_client.dart';
export 'src/model_driver_routing.dart';
export 'src/trajectory.dart';
