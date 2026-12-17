/// Fake ids for test fixtures: bytes that never went through a real
/// logbook write, given the same sha256 id space a real entry's bytes
/// would get (is_node_vocabulary has no raw-bytes `EntryId.of` /
/// `TrajectoryId.of` / `MissionId.of` factories in favour of `.parse` on
/// an already-hashed hex string).
library;

import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart'
    show EntryId, MissionId, TrajectoryId;

EntryId fakeEntryId(Uint8List bytes) => EntryId.parse(ObjectId.of(bytes).hex)!;

TrajectoryId fakeTrajectoryId(Uint8List bytes) =>
    TrajectoryId.parse(ObjectId.of(bytes).hex)!;

MissionId fakeMissionId(Uint8List bytes) =>
    MissionId.parse(ObjectId.of(bytes).hex)!;
