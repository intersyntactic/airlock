## 0.4.0

- **Breaking:** a sign-in is an account, on is_flight_rules ^0.32.0,
  is_model_vocabulary ^0.10.0, is_conversation_vocabulary ^0.14.0,
  is_web_request_vocabulary ^0.13.0, is_action_vocabulary ^0.4.0,
  is_agent_loop_entries ^0.4.0 and is_account_vocabulary ^0.2.0 in place
  of is_sign_in_vocabulary. A call's settings are a `ModelAndAccount`,
  `NoModelDriverForSignIn` is `NoModelDriverForAccount`, and a post's
  grant names `asAccount`.
- On the wire, the fields those packages write change with them: call
  settings write `account` where they wrote `signIn`, a post's grant
  `asAccount`, and a web request's or fetch's `account`. A decision
  written by 0.3.0 is refused.

## 0.3.0

- **Breaking:** on is_trajectory_os_user_vocabulary ^0.4.0 and
  is_driver_unit_take_loop ^0.9.0, so a file or program driver is named
  for its driver user, `<agency>-file-driver-suit-<n>`, and a suit is
  `<agency>-suit-<n>` or `root`. Also on is_flight_rules ^0.30.0,
  is_action_vocabulary ^0.3.0, is_agent_loop_entries ^0.3.0 and
  is_file_request_vocabulary ^0.9.0, the same round's releases.

## 0.2.0

- **Breaking:** `readForDriver(body, driver)` takes the `Driver` alone.
  `DecisionReader`, `SuitDriverWornBy`, `DriverSharedBySuits` and
  `NotForThisWearing` are removed, so a read is `ForThisDriver` or
  `NotForThisDriver`. is_logbook 0.17.2 refuses a take of an allow to a
  suit's driver unless that suit is assigned to the allow's trajectory, so
  a driver no longer filters by assignment, and a driver on 0.2.0 deploys
  with that logbook. A driver that filtered skipped an allow it had taken
  before its suit was assigned to another trajectory, and the proposal it
  was running never got its outcome.

## 0.1.0

- The flight director's decision on a proposed action, its refusal of an
  entry it did not decide, and its rulings on a call settings choice, as
  entries of their own kinds, `flight-director-decision-on-action`,
  `flight-director-allowed-call-settings-choice`,
  `flight-director-refused-call-settings-choice` and
  `flight-director-withdrew-call-settings-choice`.
- `readForDriver` decides who a decision is for from its head before
  reading the rest, and takes the driver from `is_driver_unit_take_loop`.
- An allowed post holds a `GrantToPostAsWebRequests`, so it can't hold a
  post through a driver.
- An allowed run names the file it starts: `AllowedRun.of` takes the
  `ProgramsFolder` the program is started from, and `AllowedRun.file` is
  that folder and the proposal's program name, an `AbsoluteProgramPath`
  recorded as the run's `file`. A recorded run whose file is not the one
  its program names is refused. The program driver runs that file as
  given, with no PATH search.
- `Suit` comes from `is_trajectory_os_user_vocabulary`, and `Args`,
  `ProgramsFolder` and `AbsoluteProgramPath` from
  `is_program_request_vocabulary` 0.7.1.
- `readForDriver` takes a `DecisionReader`: a `SuitDriverWornBy` for a
  file or program driver, naming the trajectory now wearing its suit, or a
  `DriverSharedBySuits` for the web driver or a model driver, which serve
  every suit. An allow to a suit's driver decided on any other trajectory
  is `NotForThisWearing`: it was decided under that wearing's terms, such
  as its network, so it is never carried out in another.
- Holds only the entries and how they are read and built. Each allow and
  deny is built through its case's `of`, `GrantedWebRequests.of` and
  `GrantedFetch.of` bind requests to their rules, a decision is built by
  `FlightDirectorDecisionOnAction.answering` and a refusal by
  `notAProposal`, `decidingFailed` or `onTrajectoryNeverDecided`, each from
  the stored bytes of the entry it answers, whose id it works out itself.
  How the flight director decides is no longer here.
- Takes `is_driver_unit_take_loop` ^0.8.0, where a program driver's
  serving entry names the `ProgramsFolder` it reads its programs from.
