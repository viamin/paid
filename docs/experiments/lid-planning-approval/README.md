# RDR-085 planning validation

This is planning evidence for #6177, not a runtime implementation, policy
activation, or criterion-level delivery closeout for #6158. The baseline is
`030cd82` (resolve its full identity in the run receipt). PR #6159 was already
merged at `3be21740b90a5be7d8e79baa3db943dd06865431`; its Accepted recommendation
is retained without requesting repeat acceptance.

## Verification plan recorded before changes

| Criterion | Smallest credible verification | Evidence boundary |
| --- | --- | --- |
| AC-1: assumptions | Two retained planning walkthroughs and executable revision/state model with explicit expected outcomes | Model checks do not prove usability or production concurrency; retain missing feedback. |
| AC-2: repository precedence | Compare vendored mandatory stops with proposed opt-in overlay; exercise conflict/default cases | No overlay activation or upstream support claim. |
| AC-3: HLD/LLD/EARS | Read each adjacent arrow and map every state case to LID-RUNS-008–013 | Proposed claims remain unchecked; no shipped-behavior claim. |
| AC-4: shared capabilities | Inspect approval, release, conformance and effective-policy entry points; pairwise prior-RDR mapping | Source inspection proves available foundations, not completed integration. |
| AC-5: Final record | Written contradictions, assumption evidence, proof limits, effects and proportionality | A complete record may still conclude Accepted. |
| AC-6: eligibility | Inspect #6158 dependency block and preserve Final/merged-claims prerequisite | Do not close #6158 or remove its guards. |
| AC-7: validation | Focused model tests, docs lint, coherence; dependency and database setup receipts | No production exists; report unavailable devcontainer capabilities. |

Tests are written before the model. This retained experiment is intentionally
outside application code and is not an implementation test for the unchecked
EARS claims. It supplies reproducible planning evidence; #6158 must add actual
service, database-race and surface tests after Final.

## Executed evidence and limitations

Read [the retained walkthroughs](walkthroughs.md) for actual inputs, proposed
artifacts, questions, agent findings and missing feedback. Run the model with:

```sh
node --test docs/experiments/lid-planning-approval/model.test.mjs
```

The first run failed with `ERR_MODULE_NOT_FOUND` before `model.mjs` existed.
After construction, nine tests passed. A second probe exposed same-content
resubmission retaining the old generation. A tenth test failed with `1 !== 2`
before the model was corrected to advance generation; all ten then passed. The model uses symbolic immutable
identities and fixture verdicts, a simulated actor-authorized flag, and serialized
transitions. It does not execute Rails authorization, database races, source
fetching, semantic assessment, overlay negotiation or an actual UI. No model
annotation claims implementation coverage for LID-RUNS-008–013.

The independent LLD probe found that existing approval reads precede the model
lock, exact-head release applies even to editorial changes, and standalone versus
feature delivery-policy identity must remain explicit. Those constraints were
incorporated into the LLD and EARS. This is agent review, not owner sign-off.

Adjacent-arrow review: HLD/LLD are consistent on independent approval timing,
repository adoption and shared authority. LLD/EARS are consistent on stage default
(008), overlay/clarification (009), exact identity and decision races (010), source
drift/materiality/retries (011), shared surfaces/policy ownership (012), and retained
execution controls (013). Implementation coverage remains future work in #6158.

Validation was performed in the isolated Paid agent container, not the repository's
Compose devcontainer: neither `docker` nor `devcontainer` is available. There is
no production environment. The full tested commit and file digests are recorded
in the run-local `tmp/paid-agent-verification.json` after commit; the source baseline
is `030cd82af3785f1eb5f8b419bccaa27b80cf1ee8`.

| Exact command / inspection | Result |
| --- | --- |
| `yarn install --frozen-lockfile` | Passed; environment reported lifecycle scripts ignored. |
| `bundle install` | Temporal native-extension setup incomplete: initially missing Cargo; after temporary Rust/Protobuf installation, missing libclang and a compiler SIGKILL. Focused Rails tests still ran; no claim that the native bridge was validated. |
| `bin/rails db:create db:migrate` | Development primary already existed; cable database unavailable on local socket. No reset or schema load used. |
| `RAILS_ENV=test bin/rails db:create db:migrate` | Passed against provided database; system-catalog ANALYZE permission warnings. No tracked schema change retained. |
| `node --test docs/experiments/lid-planning-approval/model.test.mjs` | Ten passed; planning-model scope only. |
| `bundle exec rspec spec/services/feature_intents/mark_approved_spec.rb spec/services/feature_intents/release_spec.rb` | 11 examples, zero failures, seed 8072. Existing foundations only. |
| `bundle exec rubocop spec/services/feature_intents/mark_approved_spec.rb spec/services/feature_intents/release_spec.rb` | Two files, no offenses. |
| `node_modules/.bin/eslint --no-config-lookup --rule "no-unused-vars:error" --rule "no-undef:error" docs/experiments/lid-planning-approval/model.mjs docs/experiments/lid-planning-approval/model.test.mjs` | Passed. |
| `bin/lint --changed` and explicit experiment Markdown lint | Passed after correcting two Markdown heading ambiguities. Staged check includes new experiment files. |
| `bin/coherence-check.mjs` | Exit zero; five existing reverse orphans (`CREATE-FEATURE-001` through `004`, `FEAT-NAME-001`), 134 uncovered unchecked claims and other repository advisory findings. Not a clean semantic certification. |
| `npm run lint` | Unavailable: no lint script in package.json. Used repository docs lint and explicit ESLint instead; repeated identical invocation supplies no new evidence. |
| `ruff check docs/experiments/lid-planning-approval` | Ruff unavailable; no Python files changed. No Python tests apply. |
| `git diff --check` | Passed. |
| Installed hooks | No configured hooksPath; `.git/hooks` contains sample hooks only. Focused tests were explicitly executed. |
| GitHub proxy | PR #6159 and issues #6158/#6177 read successfully. PR reviews and filtered open-PR lookup denied with HTTP 403, `Endpoint not allowed`. |

Native build retries used temporary, untracked tooling only:

```sh
PATH=/tmp/6177-cargo/bin:$PATH CARGO_HOME=/tmp/6177-cargo RUSTUP_HOME=/tmp/6177-rustup bundle install
PATH=/tmp/6177-cargo/bin:$PATH CARGO_HOME=/tmp/6177-cargo RUSTUP_HOME=/tmp/6177-rustup PROTOC=/tmp/6177-protoc/bin/protoc bundle install
```

The first retry progressed past Cargo and required `protoc`; the second used
Protobuf 29.3 and reached the libclang/SIGKILL failures above. These failures
limit environment setup, not the recorded outcomes of tests actually executed.

No full test suite was run. `package.json` has no test script; the focused Node
runner was invoked directly. Existing feature tests establish the inspected service
contracts only. Native/external consolidated behavior and database race tests are
not implemented or claimed here. The proposed overlay is not activated and no
runtime code or configuration changed.

## Final eligibility and handoff

RDR-085 remains **Accepted**. The unchanged recommendation already has owner
acceptance; it does not need another acceptance request. Its specified practical
review assumption and cross-component handoff review still need inspectable
evidence. The Final record identifies that condition and preserves stage default,
rollback and the ten-completed-review post-mortem trigger.

Issue #6158 remains open with Acceptance dependencies on #6159 and #6177 and a
Final/merged-claims prerequisite. Its body claims a tracking label, but the live
labels inspected were `enhancement` and `P2`. No label or execution state was
changed. Reconcile that stale description through normal controls only after
Final and merged claims. Neither this model nor merging these documents releases
implementation.
