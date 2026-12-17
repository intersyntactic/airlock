import 'dart:convert';
import 'dart:typed_data';

import 'package:is_action_vocabulary/is_action_vocabulary.dart'
    show ModelRequestEntryId;
import 'package:is_agent_loop_entries/is_agent_loop_entries.dart'
    show ModelRequestFromPieces, ModelRequestPiece, TextFromPieces;
import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_conversation_vocabulary/is_conversation_vocabulary.dart'
    show
        AddressInExternalSystem,
        GrantToPostThroughDriver,
        PostsThroughDriverToAddress,
        PostText;
import 'package:is_driver_unit_take_loop/is_driver_unit_take_loop.dart'
    show Driver, FileDriver, ModelDriver, ProgramDriver, WebDriver;
import 'package:is_flight_director_entries/is_flight_director_entries.dart'
    show DecisionReader, DriverSharedBySuits, SuitDriverWornBy;
import 'package:is_flight_rules/is_flight_rules.dart' show AllowedByRow;
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart';
import 'package:is_model_vocabulary/is_model_vocabulary.dart'
    show ModelAndSignIn, ModelName, ModelSignInName;
import 'package:is_node_vocabulary/is_node_vocabulary.dart';
import 'package:is_node_vocabulary/testing.dart';
import 'package:is_web_request_vocabulary/is_web_request_vocabulary.dart';
import 'package:is_sign_in_vocabulary/is_sign_in_vocabulary.dart';
import 'package:is_web_address_vocabulary/is_web_address_vocabulary.dart';

final hart = SignIn.parse('hart-bot')!;

/// An allow's address: the driver `web-driver`, takeable until a fixed
/// instant.
final addressed = AllowHead(
  DriverName.parse('web-driver')!,
  DateTime.utc(2026, 12, 5, 12),
  reads: const {},
);

/// An entry of [kind] holding [body], as the logbook stores it: its kind,
/// the entry before it (named by [previous]), then the body.
Uint8List storedEntry(Kind kind, String body, {String previous = 'before'}) =>
    utf8.encode('$kind\n${fixtureEntryId(previous).hex}\n$body');

/// [stored]'s id, as the logbook names it: the sha256 of its bytes.
EntryId idOfStored(Uint8List stored) =>
    EntryId.parse(ObjectId.of(stored).hex)!; // same digest

/// A model request piece holding [text], after the entry named [previous].
Uint8List pieceSaying(String text, {String previous = 'before'}) => storedEntry(
  ModelRequestPiece.kind,
  jsonEncode(ModelRequestPiece.of(text)!.toJson()),
  previous: previous,
);

/// A model request naming [systemPrompt] and [request], piece entries as
/// stored, each text's sha256 that of [systemPromptText] and
/// [requestText], stored as [kind] (a model request when null); and the
/// call that names it.
({ModelRequestEntryId call, Uint8List request}) requestNaming({
  required List<Uint8List> systemPrompt,
  required String systemPromptText,
  required List<Uint8List> request,
  required String requestText,
  SenderWritableKind? kind,
}) {
  TextFromPieces textOf(List<Uint8List> pieces, String text) =>
      TextFromPieces.of(
        pieces: [for (final piece in pieces) idOfStored(piece)],
        sha256: ObjectId.of(utf8.encode(text)),
      )!;
  final stored = storedEntry(
    kind ?? ModelRequestFromPieces.kind,
    jsonEncode(
      ModelRequestFromPieces(
        systemPrompt: textOf(systemPrompt, systemPromptText),
        request: textOf(request, requestText),
      ).toJson(),
    ),
  );
  return (
    call: ModelRequestEntryId(request: idOfStored(stored)),
    request: stored,
  );
}

/// A model request whose system prompt is [systemPrompt] and whose request
/// is [request], one piece entry per string, all stored as the logbook
/// stores them: the call, every entry (the request first), and each text's
/// piece ids in order.
({
  ModelRequestEntryId call,
  List<Uint8List> entries,
  List<EntryId> systemPromptPieces,
  List<EntryId> requestPieces,
})
modelRequestOf(List<String> systemPrompt, List<String> request) {
  List<Uint8List> piecesOf(String part, List<String> texts) => [
    for (final (i, text) in texts.indexed)
      pieceSaying(text, previous: '$part piece $i'),
  ];
  final systemPromptPieces = piecesOf('system prompt', systemPrompt);
  final requestPieces = piecesOf('request', request);
  final named = requestNaming(
    systemPrompt: systemPromptPieces,
    systemPromptText: systemPrompt.join(),
    request: requestPieces,
    requestText: request.join(),
  );
  return (
    call: named.call,
    entries: [named.request, ...systemPromptPieces, ...requestPieces],
    systemPromptPieces: [for (final p in systemPromptPieces) idOfStored(p)],
    requestPieces: [for (final p in requestPieces) idOfStored(p)],
  );
}

final rules = fixtureEntryId('a rules version');
final byRow = AllowedByRow(RuleName.parse('everyone-sonnet')!, rules: rules);
final sonnet = ModelAndSignIn(
  signIn: ModelSignInName.parse('nick-claude-team')!,
  model: ModelName.parse('claude-sonnet-5-5')!,
);
final ownWhatsApp = PostsThroughDriverToAddress(
  AddressInExternalSystem.parse('whatsapp:61400000000@s.whatsapp.net')!,
);

/// A post to [ownWhatsApp] as [hart], drawn as one piece.
final postToWhatsApp = GrantToPostThroughDriver.of(
  ownWhatsApp,
  asSignIn: hart,
  pieces: [PostText.parse('done')!],
)!;
final teams = Origin.parse('https://smba.trafficmanager.net')!;
final conversation = WebPath.parse('/v3/conversations/c/activities')!;

/// [steps] as a JSON path: a string a key, an int a position.
JsonPath jsonPathOf(List<Object> steps) => JsonPath([
  for (final step in steps)
    switch (step) {
      final String name => JsonKey(JsonFieldName.parse(name)!),
      final int index => JsonIndex.of(index)!,
      _ => throw ArgumentError.value(step, 'step'),
    },
]);

/// How Teams' posts are read: every 4xx a refusal, the id at `id`.
final teamsReadingRule = CreationReadingRule.of(
  refusingStatuses: [
    for (var code = 400; code < 500; code++) RefusingStatus.parse(code)!,
  ],
  createdAt: jsonPathOf(['id']),
)!;

/// How Slack's posts are read: only 429 a refusal, a 2xx `"ok": false`
/// a refusal only for `channel_not_found` or `not_in_channel`, the id at
/// `ts`.
final slackReadingRule = CreationReadingRule.of(
  refusingStatuses: [RefusingStatus.parse(429)!],
  okField: OkField(
    jsonPathOf(['ok']),
    reason: ReasonField(
      jsonPathOf(['error']),
      refusedWhen: [
        SiteReason.parse('channel_not_found')!,
        SiteReason.parse('not_in_channel')!,
      ],
    ),
  ),
  createdAt: jsonPathOf(['ts']),
)!;

TrajectoryId idOf(String startedBy) =>
    TrajectoryId.startedBy(fixtureEntryId(startedBy));

/// The body of a Teams message saying [text].
String teamsMessageOf(String text) =>
    jsonEncode({'type': 'message', 'text': text});

/// A POST of the Teams message [text] to [conversation] as [hart], as a tool
/// builds one.
ProposedRequest teamsPost(String text) => ProposedRequest.change(
  teams,
  method: ChangingMethod.post,
  path: conversation,
  signIn: hart,
  body: RequestBody(teamsMessageOf(text), ContentType.json),
);

/// [driver] as the reader it is: a suit's driver read during the wearing
/// by [wornBy], or a driver every suit shares.
DecisionReader readerOf(Driver driver, {required TrajectoryId wornBy}) =>
    switch (driver) {
      final FileDriver d => SuitDriverWornBy.file(d, wornBy: wornBy),
      final ProgramDriver d => SuitDriverWornBy.program(d, wornBy: wornBy),
      final WebDriver d => DriverSharedBySuits.web(d),
      final ModelDriver d => DriverSharedBySuits.model(d),
    };
