/// Which trajectory's chain each logbook entry is on, by id, built as
/// entries go by on the subscription: the service stamps each entry with
/// the trajectory that owns its chain, so nothing here walks a chain or
/// asks the logbook again.
library;

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_node_vocabulary/is_node_vocabulary.dart' show TrajectoryId;

/// Each logbook entry's trajectory, by id.
final class EntryIndex {
  final _trajectoryOf = <ObjectId, TrajectoryId?>{};

  /// The trajectory whose chain [id] is on, if it is on one at all.
  TrajectoryId? trajectoryOf(ObjectId id) => _trajectoryOf[id];

  /// Indexes [id] (this entry's own id) under [trajectory], the service's
  /// own stamp: null when no trajectory owns the entry's chain.
  void add(ObjectId id, {required TrajectoryId? trajectory}) {
    _trajectoryOf[id] = trajectory;
  }
}
