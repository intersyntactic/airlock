import 'package:is_action_vocabulary/is_action_vocabulary.dart';
import 'package:is_flight_rules/is_flight_rules.dart' as rules;

/// What [action] would do to the world, as far as its input says: the
/// [rules.Reach] the flight rules decide. The one place an action becomes a
/// reach, so a change to either side is made here alone.
rules.Reach reachOfAction(Action<Object> action) => switch (action) {
  ReadAction(:final path) => rules.Reads(path),
  ReadBytesAction(:final path) => rules.Reads(path, as: rules.ReadsAs.bytes),
  WriteAction(:final file) => rules.Writes(file),
  RunAction(:final program, :final args) => rules.Runs(program, args),
  MakeWebRequestsAction(:final requests) => rules.MakesWebRequests(requests),
  FetchAction(:final fetch) => rules.FetchesFromWeb(fetch),
  PostAction(:final content) => rules.PostsToTrajectoryConversation(content),
  AskTheModelAction(:final requestEntry) => rules.CallsTheModel(
    rules.ModelRequestEntryId(request: requestEntry.request),
  ),
};
