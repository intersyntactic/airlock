/// The logbook entries only the flight director writes: its decision on
/// each proposed action ([FlightDirectorDecisionOnAction]), its refusal of
/// an entry it did not decide, and its rulings on a person's call settings
/// choice.
///
/// A driver reads its allows with
/// [FlightDirectorDecisionOnAction.readForDriver], handing it the take
/// loop's driver. The writer side, [ProposalToDecide.read], the rulings and
/// [ProposalToDecide.decided], is public, so a driver's tests write real
/// decision bytes through it.
///
/// What it decides on comes from elsewhere: the proposal and model request
/// from `is_agent_loop_entries`, the action from `is_action_vocabulary`,
/// what let it through, why it was denied and what it changes from
/// `is_flight_rules`, a post's grant from `is_conversation_vocabulary`, and
/// the drivers from `is_driver_unit_take_loop`. None of their names is
/// exported here.
library;

export 'src/entries.dart';
