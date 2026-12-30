# Temporal JSON 3 qualification — #5415

Status: **partial research; published SDK compatibility remains unmet**.
No operating pins or runtime behavior change in this contribution. Keep #5415
open and do not infer #5326 acceptance from these checks.

## Criterion plan and results

The plan was recorded before adding checks in
`tmp/sdk-json3-5415/verification-plan.md` (run 38844). This record preserves the
reviewable plan and results independently of that disposable directory.

| Criterion | Smallest credible verification | Result |
| --- | --- | --- |
| AC-1: supported published path | Checksummed published metadata, isolated Bundler resolution, upstream converter/API review | 1.13.0 still excludes JSON 3; release path below remains open |
| AC-2: preserve contracts/pins | Compare operating Gemfile and lockfile against starting revision | Unchanged; current operating JSON 2/source pin is distinct from this issue's JSON 3 target |
| AC-3: dependency/converter and runtime evidence | API positive/negative checks, published resolution, normal client/Paid converter load, then owner-selected server matrix | Five JSON/MultiJson checks pass; published resolution fails; native application test cannot load; matrix not run |
| AC-4: existing owners | Read #5326/#5358 and deliver bounded handoff through paid-automation | Issues inspected; handoff tool unavailable; no coordination completion claimed |

## Exact environment and artifacts

Inspected on 2026-12-29 in the isolated agent workspace, run 38844:
Ruby `3.4.13` revision `48857d6f2e`, `x86_64-linux`, Bundler `4.0.14`.
Paid starting revision: `030cd82af3785f1eb5f8b419bccaa27b80cf1ee8`.
The host/base-image digest was not exposed or verified; this is not #5358
selected-runner acceptance.

| Input | SHA-256 |
| --- | --- |
| [temporalio-1.12.0-aarch64-linux.gem](https://rubygems.org/downloads/temporalio-1.12.0-aarch64-linux.gem) | `9ec9b8be1310b755ba62146ddee2a8e6415310fecf582faba700c6f7b8184d08` |
| [temporalio-1.13.0-x86_64-linux.gem](https://rubygems.org/downloads/temporalio-1.13.0-x86_64-linux.gem) | `f09845d1e55afc6db489648a30b91eeb3df2d7e795ba7e90c2578a0636a0ddb8` |
| [json-3.1.0.gem](https://rubygems.org/downloads/json-3.1.0.gem) | `3ce7ccf8fde58960177a3a756c31f292a4c1e1dedee884547096a5b0604e3bd8` |
| Operating `Gemfile` | `523c911898427eb4a574f0a555719c3486187b0309df920d033bf88d8888a15a` |
| Operating `Gemfile.lock` | `8b74a262a08f3ddc4456bb736ca3d0b8aed49a513014ab392e6149a9751f200d` |

Both downloaded SDK gemspecs declare runtime `json < 3`,
`google-protobuf >= 3.25.0`, and `logger >= 0`.
The [RubyGems version listing](https://rubygems.org/api/v1/versions/temporalio.json)
reported 1.13.0 as the newest release, published December 8, 2026.
The aarch64 1.12 artifact was inspected as data, not loaded on this x86_64 host.

`incompatible.Gemfile` is a minimal, derived dependency conflict reproducer,
not the full application Gemfile. `bundle lock` with that manifest exited 6;
[resolution.txt](resolution.txt) retains the resolver output. This is a new online
resolver observation, not a rerun of the original offline F3 acceptance attempt.

`api.Gemfile` and its lock select published JSON 3.1.0, MultiJson 1.21.2 and
RSpec in a separate bundle. [json_api_spec.rb](json_api_spec.rb) checks keyword
option behavior, the positional-call rejection, ordinary treatment of object
addition tags, and MultiJson keyword forwarding. All five examples passed;
[json-api-result.txt](json-api-result.txt) retains their output. These checks
exercise JSON/MultiJson directly. They do **not** load or qualify a Temporal SDK.
The rejected positional parse call exposes the API defect before any repair.

LID mode is Full, version 1.3.0. The HLD's dependency isolation and truthful
coverage boundaries remain unchanged. The toolchain LLD now records the open
published-release qualification gap as unchecked `TOOLCHAIN-PIN-056`;
`TEMPORAL-ORCHESTRATION-011` continues to own the Paid converter's behavior.
The experiment checks precede any upstream implementation; no production
implementation or containing-release acceptance is claimed. These adjacent
contracts are consistent: API checks are partial evidence, not runtime adoption.

## Reproduction

Run in an isolated agent container. The recipe copies manifests to a disposable
directory so no operating lockfile or installed gem metadata is modified.
The API check uses its own RSpec configuration because it is independent of
Rails and Paid's operating bundle, which currently requires JSON 2.

```bash
qualification_dir=$(mktemp -d)
cp docs/experiments/temporal-json3/api.Gemfile "$qualification_dir/Gemfile"
cp docs/experiments/temporal-json3/api.Gemfile.lock "$qualification_dir/Gemfile.lock"
BUNDLE_GEMFILE="$qualification_dir/Gemfile" BUNDLE_PATH="$qualification_dir/bundle" bundle install
BUNDLE_GEMFILE="$qualification_dir/Gemfile" BUNDLE_PATH="$qualification_dir/bundle" \
  bundle exec rspec --options /dev/null docs/experiments/temporal-json3/json_api_spec.rb
cp docs/experiments/temporal-json3/incompatible.Gemfile "$qualification_dir/incompatible.Gemfile"
BUNDLE_GEMFILE="$qualification_dir/incompatible.Gemfile" bundle lock
# Expected resolver exit: 6. Retain output before removing this owned directory.
rm -r "$qualification_dir"
```

A resolver failure must stop SDK loading and server qualification. When an actual
containing release exists, derive a full Paid candidate manifest with the target
JSON/MultiJson requirements and that published SDK, retaining all other pins.
Record the exact diff, manifest hashes, lockfile, platform, artifact checksums,
commands, exits and cleanup. A minimal three-gem resolution alone cannot qualify
the application's complete graph.

## Upstream contribution and release path

The [v1.13.0 JSONPlain converter](https://github.com/temporalio/sdk-ruby/blob/v1.13.0/temporalio/lib/temporalio/converters/payload_converter/json_plain.rb)
passes parser/generator option hashes positionally in both workflow and ordinary
branches. JSON 3.1's parser accepts keyword options; its generator still accepts
an options hash. The parser failure is therefore concrete, not inferred from
the SDK's dependency cap alone.

There is a second, semantic boundary. The published JSON 3.1 changelog records
removal of `create_additions` and recommends an explicit custom serializer.
The [SDK converter tests](https://github.com/temporalio/sdk-ruby/blob/v1.13.0/temporalio/test/converters/payload_converter_test.rb)
expect Time and ActiveRecord additions to round-trip, and the composite and
JSONPlain constructors default to `create_additions: true`. Merely widening
`json < 3`, or changing four calls to keyword forwarding, does not establish a
compatible default converter. No metadata edit or private bridge was attempted.

Reviewable upstream work package (unpublished, not implemented here):

1. Start from an immutable upstream SDK revision. Add failing-first converter
   cases under JSON 3.1 and supported JSON 2: nonempty parse/generate options,
   Unicode, null/binary/protobuf precedence, nesting errors and invalid JSON.
   Run both ordinary client conversion and durable-workflow conversion with
   the scheduler boundary intact. Keep the existing additions expectations as
   explicit migration cases rather than deleting them to obtain green tests.
2. Forward keyword options in both branches of `JSONPlain#to_payload` and
   `#from_payload`. Preserve the existing durable-scheduler exclusion.
3. Have upstream select and document its additions migration contract. A
   candidate is a versioned, explicit serializer for legacy histories with
   applications supplying their approved types; ordinary JSON 3 payloads remain
   data. A dependency-cap-only patch is insufficient, and silent restoration of
   arbitrary class dispatch would violate Paid's converter contract. The SDK's
   backwards compatibility decision belongs upstream, not to this experiment.
4. Add migration tests for existing Time/ActiveRecord histories and explicit
   failures for unsupported legacy options. Align the public constructor
   defaults, documentation, type signatures, examples and dependency bounds
   with the selected contract. Run the SDK's supported Ruby/platform matrix.
5. After separately authorized upstream submission/review, require a published
   release whose checksummed gem metadata permits JSON `~> 3.1`. Record the
   containing commit and release; a source branch or merged upstream PR is not
   a published dependency path. Nothing in this record authorizes publication.
6. In an isolated full Paid candidate bundle, prove Bundler resolution, normal
   `require "temporalio/client"`, actual default-converter behavior and the
   Paid converter's round trips with additions disabled. Do not connect a
   client merely to prove library loading. Then coordinate with #5326 for its
   actual finite-attempt SDK/server matrix using #5358's accepted environment.
   Quiescence and operating adoption require their own evidence/authority.

## Retained Paid converter regression

The retired PR #5527 was not merged. Its exact source remains
[7bfcdd30a4a427fd317917b5e9ab283e00761881](https://github.com/viamin/paid/blob/7bfcdd30a4a427fd317917b5e9ab283e00761881/spec/lib/paid/temporal_data_converter_spec.rb).
The test addition was recovered through the authenticated PR-files endpoint;
the contents endpoint was denied with HTTP 403 `Endpoint not allowed`.
The original six-file archive was not available in this checkout and was not
modified. The unique regression is preserved below for the normal converter
suite once its supported native dependency is available. Its current intent
anchor is `TEMPORAL-ORCHESTRATION-011`; the retired patch's `018` annotation
must not be carried forward blindly.

```ruby
it "does not enable JSON object additions for json/plain payloads" do
  payload = Temporalio::Api::Common::V1::Payload.new(
    metadata: { "encoding" => "json/plain" },
    data: '{"json_class":"String","raw":["unsafe"]}'
  )

  expect(described_class.new.from_payload(payload)).to eq(
    "json_class" => "String",
    "raw" => [ "unsafe" ]
  )
end
```

This is retained test source, not a claimed passing Paid converter regression.
The API check above additionally uses a class with a `json_create` trap so it
would detect object construction if additions were inadvertently restored.

## Setup, limitations and owner handoff

- `bundle install`: failed building the unchanged source-pinned SDK because
  `cargo` is missing. `bin/install-temporal-build-tools` exited 127 because
  libclang provisioning requires unavailable `sudo`. No bridge was substituted.
- `yarn install --frozen-lockfile`: succeeded. No JavaScript dependency changed.
- `bundle exec rails db:create db:migrate`: could not create the separately
  configured development cable database via a local socket. Retried with
  `RAILS_ENV=test` against the provided database: succeeded. No database reset,
  schema load, manual schema edit or destructive cleanup was performed.
- `bundle exec rspec spec/lib/paid/temporal_data_converter_spec.rb`: exited 1
  while loading the missing `temporalio_bridge`; zero examples executed.
  This is an environment failure, not a converter verdict.
- Full suite and SDK/server cases: not run. No workers, namespaces, provider
  attempts, grants, rollout settings or operating services were created/changed.
- No installed git hooks were active; `.git/hooks` contained sample files only.
  Checks were run explicitly. Paid publishes commits; this run does not push.
- `bundle exec rubocop docs/experiments/temporal-json3/json_api_spec.rb
  docs/experiments/temporal-json3/api.Gemfile
  docs/experiments/temporal-json3/incompatible.Gemfile`: passed, three files.
- `yarn exec markdownlint docs/experiments/temporal-json3/README.md
  docs/intent/toolchain-pin-management/toolchain-pin-management-design.md
  docs/intent/toolchain-pin-management/toolchain-pin-management-specs.md`:
  passed. `bin/coherence-check.mjs`: exit 0 with existing advisory gaps,
  including five unrelated reverse-orphan IDs; not a clean global LID audit.
- `npm run lint`: unavailable (no lint script); the duplicate requested command
  was not repeated. `ruff check .`: unavailable (Ruff not installed). No
  JavaScript or Python behavior changed, so their unscoped test runners were
  not run. The explicit isolated RSpec command above covers the added checks.

Authenticated reads found #5326 open and #5358 closed. Closure of #5358 alone
is not proof this agent image has its capability. The original issue's 1.12/F3
resolver failure, native-load-only observation and failed quiescence histories
remain intact; this record supersedes none of them. The current source-pinned
1.12 recipe and JSON 2 do not fulfill the JSON 3 acceptance target.

Handoff for the existing paid-automation owner: retain #5415 as open, select
and review the upstream additions migration/release path, then provision the
supported build capability and run the full candidate resolution/client checks
before #5326's matrix. No paid-automation or `update_technical_merge_blocker`
tool is exposed in this run, so no successful dispatch or structured blocker
write is claimed. No human-review label is needed for this technical gap.
Do not add a new prerequisite declaration to #5326 from this record.

Raw logs/downloads remain under `tmp/sdk-json3-5415/` for inspection. Disposable
extracted sources and the API bundle are removed after recording checksums and
results. Dependency setup for the agent workspace remains available for later
checks. No running SDK/server resources require cleanup.
