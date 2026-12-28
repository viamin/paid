# EARS Specs: Explicit Runner Provisioning

- [x] **RUNNER-PROVISIONING-001** — When a user is created, the system SHALL
  create neither a Runner nor a RunnerCredential.
- [x] **RUNNER-PROVISIONING-002** — When projects, settings, or runner
  resolution are visited or invoked without an eligible runner, the system
  SHALL NOT create a Runner or credential and SHALL surface setup guidance,
  including a link to runner management, for attempted runs.
- [x] **RUNNER-PROVISIONING-003** — When an authorized user completes a Runner
  Login and has no subscription Runner with the login target key, the system
  SHALL show the saved connection and offer an Add Runner form preselected to
  that key and subscription authentication; the user SHALL be able to decline
  setup and return to credential management without creating a Runner, and a
  login callback SHALL NOT create the Runner.
- [x] **RUNNER-PROVISIONING-004** — When that user already owns a compatible
  subscription Runner, the system SHALL offer management of it instead. An
  API-key Runner alone SHALL NOT satisfy this condition.
- [x] **RUNNER-PROVISIONING-005** — When a user disables or removes their last
  Runner, the system SHALL allow the operation and explain that agent runs need
  an enabled runner.
- [x] **RUNNER-PROVISIONING-006** — When no runner is enabled for agent runs,
  the runners UI SHALL explain the impact without provisioning a replacement.
