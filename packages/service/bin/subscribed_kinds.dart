/// Prints the logbook kinds the flight director subscribes to: `flight-director` followed
/// by each kind, sorted, space-separated.
///
///     dart run bin/subscribed_kinds.dart
///
/// The kinds come from [kindsTheFlightDirectorReads], the same set
/// [runFlightDirectorService] subscribes with, so a logbook `reads:` grant checked
/// against this output covers what it asks for. The logbook refuses a
/// subscription naming any kind it doesn't grant.
library;

import 'dart:io';

import 'package:is_flight_director_service/is_flight_director_service.dart';

void main() {
  final names = [for (final kind in kindsTheFlightDirectorReads) kind.name]
    ..sort();
  stdout.writeln(['flight-director', ...names].join(' '));
}
