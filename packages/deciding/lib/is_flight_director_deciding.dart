/// How the flight director decides a proposed action: it reads the stored
/// proposal with what it holds about the proposal's trajectory, asks the one
/// ruling for the proposal's kind, and builds the allow or the deny from the
/// proposal's own action, through the entries' factories.
///
/// The entries it writes are in `is_flight_director_entries`; this is the
/// flight director's own code and is never published.
library;

export 'src/deciding.dart';
