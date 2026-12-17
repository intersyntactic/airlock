# is_flight_director_entries

The logbook entries only the flight director writes, as types and their
JSON:

- `FlightDirectorDecisionOnAction`, its decision on one proposed action: an
  allow of the case for the action (`AllowedRead`, `AllowedReadBytes`,
  `AllowedWrite`, `AllowedRun`, `AllowedWebRequests`, `AllowedFetch`,
  `AllowedModelCall`, `AllowedPost`), each addressed to one driver until a
  deadline, or a `Deny` holding the action and why.
- `FlightDirectorRefusalOfUndecidedEntry`, its deny on an entry it did not
  decide.
- `FlightDirectorAllowedCallSettingsChoice`,
  `FlightDirectorRefusedCallSettingsChoice` and
  `FlightDirectorWithdrewCallSettingsChoice`, its rulings on a person's
  choice of model, sign-in and effort.

## For a driver

The flight director service in this repo writes these kinds from the release
that moves it onto this package. Until then it writes is_airlock_api's
kinds, so a driver moves to this package in the same release as the service.

A driver reads each decision entry with
`FlightDirectorDecisionOnAction.readForDriver(body, driver)`, handing it its
own driver from `is_driver_unit_take_loop`. Who an entry is for is read from
the entry's head before anything else, so an entry for another driver is
`NotForThisDriver` however the rest of it reads; one for this driver that
does not read throws a `FormatException`.

A driver's tests write real decision bytes through the writer side:
`ProposalToDecide.read` on a stored proposal, then
`ProposalToDecide.decided` with a ruling per kind (`GrantRead`, `GrantRun`,
`GrantPost`, `Refuse`, ...), then `toEntryBody()`.

## What comes from elsewhere

None of these is exported here; import them from their own packages.

| What | Package |
| --- | --- |
| The proposal, its place, the model request and its pieces | `is_agent_loop_entries` |
| The actions and `ModelRequestEntryId` | `is_action_vocabulary` |
| Reach, `AllowedBy`, `DenialReason`, `WhatAnActionChanges`, `ChoiceRefusal` | `is_flight_rules` |
| A post's grant, its endpoint and its writers | `is_conversation_vocabulary` |
| Web requests, fetches and their grants | `is_web_request_vocabulary` |
| Outcomes and the outcome entry's body | `is_outcome_vocabulary` |
| The drivers an allow is addressed to | `is_driver_unit_take_loop` |
