/// Fake ids for test fixtures: bytes that never went through a real
/// logbook write, given the same sha256 id space a real entry's bytes
/// would get (is_shapes 0.7.0 dropped the raw-bytes `EntryId.of` /
/// `TrajectoryId.of` / `MissionId.of` factories in favour of `.parse` on
/// an already-hashed hex string).
library;

import 'dart:typed_data';

import 'package:is_airlock/is_airlock.dart' show EntryId, TrajectoryId;
import 'package:is_logbook_client/is_logbook_client.dart' show ObjectId;
import 'package:is_shapes/is_shapes.dart' show MissionId;

EntryId fakeEntryId(Uint8List bytes) => EntryId.parse(ObjectId.of(bytes).hex)!;

TrajectoryId fakeTrajectoryId(Uint8List bytes) =>
    TrajectoryId.parse(ObjectId.of(bytes).hex)!;

MissionId fakeMissionId(Uint8List bytes) =>
    MissionId.parse(ObjectId.of(bytes).hex)!;
