# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "fileutils"
require "crystalball/ci"
require_relative "../../../scripts/lib/rspec_impact/plan"

RSpec.describe Paid::RspecImpact::Baseline do
  let(:directory) { Dir.mktmpdir("impact-proof") }
  let(:root) { File.join(directory, "repo") }
  let(:fixture_state) { {} }
  let(:sha) { fixture_state.fetch(:sha) }
  let(:recipe) { Paid::RspecImpact.recipe(root, sha) }
  let(:scope) { %w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb spec/e_spec.rb spec/config/structure_spec.rb] }
  let(:policy) do
    Paid::RspecImpact::Policy.new("mode" => "shadow", "max_age_seconds" => 604_800,
      "required_workflows" => { ".github/workflows/ci.yml" => [ "test" ], ".github/workflows/system_tests.yml" => [ "system" ] },
      "always_run" => [ "spec/config/**/*_spec.rb" ], "source_inspection_audit_complete" => false)
  end
  let(:client) do
      source_sha = sha
      runs = policy.workflows.keys.each_with_index.map do |path, index|
        { "id" => 41 + index, "run_attempt" => 1, "path" => path, "head_sha" => source_sha, "head_branch" => "main",
          "event" => "push", "repository" => { "full_name" => "viamin/paid" }, "status" => "completed", "conclusion" => "success" }
      end
      artifacts = scope.each_with_index.map do |file, index|
        map = Crystalball::ExecutionMap.new(metadata: { commit: source_sha }, example_groups: { "#{file}[1:1]" => [ "app/#{index.zero? ? 'a' : 'b'}.rb" ] })
        collection = { source_sha: source_sha, recipe: recipe, collection_id: "41:1", shard_index: index, shard_count: 6, expected_spec_files: scope.sort, passed_example_ids: [ "#{file}[1:1]" ] }
        json_path = File.join(directory, "source-#{index}.json")
        Crystalball::CI::MapArtifact.write(path: json_path, map: map, collection: collection, executed_spec_files: [ file ])
        archive = File.join(directory, "source-#{index}.zip")
        zip(archive, "tmp/rspec-impact-map-#{index}.json" => File.read(json_path))
        { "id" => index + 1, "name" => "rspec-shard-#{index}", "expired" => false, "size_in_bytes" => File.size(archive), "fixture" => archive }
      end
      api = Object.new
      api.define_singleton_method(:repo) { "viamin/paid" }
      api.define_singleton_method(:repository) { { "default_branch" => "main" } }
      api.define_singleton_method(:head) { |_branch| source_sha }
      api.define_singleton_method(:runs) { |_source| runs }
      api.define_singleton_method(:jobs) { |run| [ { "name" => run.fetch("id") == 41 ? "test" : "system", "status" => "completed", "conclusion" => "success" } ] }
      api.define_singleton_method(:artifacts) { |_id| artifacts }
      api.define_singleton_method(:download) { |artifact, destination| FileUtils.cp(artifact.fetch("fixture"), destination) }
      api
  end

  around do |example|
    FileUtils.mkdir_p(root)
    setup_repository
    example.run
  ensure
    FileUtils.remove_entry(directory)
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("RSPEC_IMPACT_DISABLED").and_return("0")
    allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return(nil)
  end

  def git(*args)
    out, error, status = Open3.capture3("git", "-C", root, *args)
    raise error unless status.success?

    out.strip
  end

  def write(path, content)
    absolute = File.join(root, path)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.write(absolute, content)
  end

  def setup_repository
    git("init", "-q", "-b", "main")
    git("config", "user.name", "Impact fixture")
    git("config", "user.email", "fixture@example.invalid")
    (scope + %w[app/a.rb app/b.rb Gemfile.lock .tool-versions .rspec .github/workflows/ci.yml
      .github/workflows/test-impact-baseline.yml scripts/lib/rspec_shards.rb scripts/lib/rspec_impact.rb spec/spec_helper.rb spec/rails_helper.rb
      spec/support/spec_coverage_decision.rb bin/rspec-shard bin/rspec-impact bin/prepare-test-bundle]).each { |path| write(path, "# fixture\n") }
    write(Paid::RspecImpact::POLICY_PATH, JSON.generate(policy.data))
    git("add", "--", *scope, "app/a.rb", "app/b.rb", "Gemfile.lock", ".tool-versions", ".rspec", ".github", "scripts", "spec/spec_helper.rb", "spec/rails_helper.rb", "spec/support/spec_coverage_decision.rb", "bin/rspec-shard", "bin/rspec-impact", "bin/prepare-test-bundle")
    git("commit", "-qm", "baseline fixture")
    fixture_state[:sha] = git("rev-parse", "HEAD")
  end

  def zip(path, files)
    input = JSON.generate(files)
    code = "import json,sys,zipfile; z=zipfile.ZipFile(sys.argv[1],'w',zipfile.ZIP_DEFLATED); [z.writestr(k,v) for k,v in json.load(sys.stdin).items()]; z.close()"
    _out, error, status = Open3.capture3("python3", "-I", "-c", code, path, stdin_data: input)
    raise error unless status.success?
  end


  def baseline
    described_class.new(root: root, client: client, policy: policy, policy_sha: sha)
  end

  def published_client
    published_directory = File.join(directory, "published")
    baseline.publish(sha: sha, directory: published_directory, publisher: { "id" => 100, "run_attempt" => 1 })
    files = Dir[File.join(published_directory, "*.json")].to_h { |path| [ File.basename(path), File.read(path) ] }
    archive = File.join(directory, "baseline.zip")
    zip(archive, files)
    artifact = { "id" => 99, "name" => "rspec-impact-baseline", "expired" => false, "size_in_bytes" => File.size(archive), "fixture" => archive }
    client.define_singleton_method(:artifacts) { |_id| [ artifact ] }
    client.define_singleton_method(:publishers) do
      [ { "id" => 100, "run_attempt" => 1, "path" => Paid::RspecImpact::PUBLISHER, "event" => "workflow_run", "head_branch" => "main",
        "status" => "completed", "conclusion" => "success", "repository" => { "full_name" => "viamin/paid" } } ]
    end
    client
  end

  # @spec TEST-SUITE-042 TEST-SUITE-034
  it "invalidates the collection recipe when only the impact CLI changes" do
    previous = recipe
    write("bin/rspec-impact", "# changed export contract\n")
    git("add", "--", "bin/rspec-impact")
    git("commit", "-qm", "change impact CLI")

    expect(Paid::RspecImpact.recipe(root, git("rev-parse", "HEAD"))).not_to eq(previous)
  end

  # @spec TEST-SUITE-045
  it "invalidates the collection recipe when bundle preparation changes" do
    previous = recipe
    write("bin/prepare-test-bundle", "# changed cache preparation\n")
    git("add", "--", "bin/prepare-test-bundle")
    git("commit", "-qm", "change bundle preparation")

    expect(Paid::RspecImpact.recipe(root, git("rev-parse", "HEAD"))).not_to eq(previous)
  end

  # @spec TEST-SUITE-040
  it "invalidates the collection recipe when only the coverage startup decision changes" do
    previous = recipe
    write("spec/support/spec_coverage_decision.rb", "# changed coverage startup\n")
    git("add", "--", "spec/support/spec_coverage_decision.rb")
    git("commit", "-qm", "change coverage startup")

    expect(Paid::RspecImpact.recipe(root, git("rev-parse", "HEAD"))).not_to eq(previous)
  end

  # @spec TEST-SUITE-042 TEST-SUITE-032 TEST-SUITE-033
  it "publishes only complete verified maps and consumes their immutable proof" do
    api = published_client
    manifest, paths = described_class.new(root: root, client: api, policy: policy, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"))
    expect(manifest).to include("source_sha" => sha, "collection_id" => "41:1", "baseline_artifact_id" => 99)
    expect(paths.size).to eq(6)
    expect(Dir[File.join(directory, "published", "*.zip")]).to be_empty
  end

  # @spec TEST-SUITE-047 MAIN-CI-009
  it "forces full recovery verification before fetching a prediction" do
    allow(ENV).to receive(:[]).with("RSPEC_IMPACT_FORCE_FULL").and_return("true")
    result = Paid::RspecImpact::Plan.new(root: root, client: client, candidate: sha).call
    expect(result).to include("status" => "fallback", "execution_scope" => "full",
      "reasons" => [ "full_verification_requested" ])
  end

  # @spec TEST-SUITE-034 TEST-SUITE-035 TEST-SUITE-036
  it "selects the cumulative committed change and always-run contracts while keeping full execution required" do
    api = published_client
    write("app/a.rb", "# changed source\n")
    git("add", "--", "app/a.rb")
    git("commit", "-qm", "source change")
    write("spec/new_spec.rb", "# new spec\n")
    git("add", "--", "spec/new_spec.rb")
    git("commit", "-qm", "new spec")
    plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call
    expect(plan).to include("status" => "selected", "full_verification_required" => true,
      "spec_files" => [ "spec/a_spec.rb", "spec/config/structure_spec.rb", "spec/new_spec.rb" ])
    expect(plan.fetch("rollout_blockers")).to include("source_inspection_audit_incomplete")
    expect(plan.fetch("planning_seconds")).to be >= 0
  end

  context "when selective policy has reviewed acceptance" do
    let(:policy) do
      super().then do |shadow|
        Paid::RspecImpact::Policy.new(shadow.data.merge("mode" => "selective", "source_inspection_audit_complete" => true,
          "selective_acceptance" => { "decision" => "go", "shadow_revision" => "a" * 40, "recovery_revision" => "b" * 40,
            "recovery_mode" => "manual", "evidence" => "docs/trial.md" }))
      end
    end

    before do
      allow(ENV).to receive(:[]).with("PAID_TIA_SELECTIVE_ENABLED").and_return("true")
    end

    def selective_candidate(advance_main: false)
      api = published_client
      base = sha
      if advance_main
        write("app/a.rb", "# advanced main\n")
        git("add", "--", "app/a.rb")
        git("commit", "-qm", "advance main")
        base = git("rev-parse", "HEAD")
        api.define_singleton_method(:head) { |_branch| base }
      end
      git("checkout", "-qb", "candidate")
      write("app/a.rb", "# changed source\n")
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "source change")
      head = git("rev-parse", "HEAD")
      git("checkout", "-q", "main")
      git("merge", "--no-ff", "-qm", "tested integration", "candidate")
      api.define_singleton_method(:pull_request) { |_number| { "head" => { "sha" => head }, "base" => { "sha" => base, "ref" => "main" } } }
      context = { "event_name" => "pull_request", "pr_number" => "1", "pr_head_sha" => head, "base_sha" => base, "base_ref" => "main",
        "run_id" => "51", "attempt" => "1" }
      [ api, context ]
    end

    # @spec TEST-SUITE-047
    it "authorizes only the exact tested merge and current PR identity" do
      api, context = selective_candidate
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:).call

      expect(plan).to include("status" => "selected", "full_verification_required" => false, "rollout_blockers" => [])
      expect(plan.fetch("spec_files")).to eq(%w[spec/a_spec.rb spec/config/structure_spec.rb])
    end

    # @spec TEST-SUITE-047
    it "selects the cumulative delta when main advances beyond the compatible verified baseline" do
      api, context = selective_candidate(advance_main: true)
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:).call

      expect(plan).to include("status" => "selected", "baseline_sha" => sha, "full_verification_required" => false)
      expect(plan.fetch("context").fetch("base_sha")).not_to eq(sha)
      expect(plan.fetch("spec_files")).to eq(%w[spec/a_spec.rb spec/config/structure_spec.rb])
    end

    # @spec TEST-SUITE-047
    it "retains full execution when the PR target branch is unavailable" do
      api, context = selective_candidate
      api.define_singleton_method(:pull_request) do |_number|
        { "head" => { "sha" => context.fetch("pr_head_sha") }, "base" => { "sha" => "f" * 40 } }
      end
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "full_verification_required" => true)
      expect(plan.fetch("reasons")).to include("candidate_context_mismatch")
    end

    # @spec TEST-SUITE-047 MAIN-CI-009
    it "accepts a historical PR base SHA when the tested merge parent is current main" do
      api, context = selective_candidate
      api.define_singleton_method(:pull_request) do |_number|
        { "head" => { "sha" => context.fetch("pr_head_sha") }, "base" => { "sha" => "f" * 40, "ref" => "main" } }
      end
      result = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:).call
      expect(result).to include("status" => "selected", "full_verification_required" => false)
    end

    # @spec TEST-SUITE-047
    it "retains full execution when a PR is retargeted away from the default branch at the same SHA" do
      api, context = selective_candidate
      api.define_singleton_method(:pull_request) do |_number|
        { "head" => { "sha" => context.fetch("pr_head_sha") }, "base" => { "sha" => context.fetch("base_sha"), "ref" => "release" } }
      end
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:).call

      expect(plan).to include("status" => "fallback", "full_verification_required" => true)
      expect(plan.fetch("reasons")).to include("candidate_context_mismatch")
    end

    # @spec TEST-SUITE-047 TEST-SUITE-048
    it "retains full execution without the separate repository opt-in" do
      api, context = selective_candidate
      allow(ENV).to receive(:[]).with("PAID_TIA_SELECTIVE_ENABLED").and_return(nil)
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "full_verification_required" => true)
      expect(plan.fetch("reasons")).to include("selective_disabled")
    end

    # @spec TEST-SUITE-047
    it "rejects a PR head that was not tested as the expected integration commit" do
      api, context = selective_candidate
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: context.fetch("pr_head_sha"), context:).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "full_verification_required" => true)
      expect(plan.fetch("reasons")).to include("candidate_context_mismatch")
    end

    # @spec TEST-SUITE-047 TEST-SUITE-048
    it "does not retain authorization when reusing a planner after the kill switch changes" do
      api, context = selective_candidate
      planner = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD"), context:)
      expect(planner.call.fetch("full_verification_required")).to be(false)
      allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return("true")

      expect(planner.call).to include("status" => "fallback", "full_verification_required" => true)
    end
  end

  # @spec TEST-SUITE-035
  it "records full fallback for shared setup even when Ruby coverage has a narrower raw proposal" do
    api = published_client
    write("spec/factories/projects.rb", "# fixture change\n")
    git("add", "--", "spec/factories/projects.rb")
    git("commit", "-qm", "shared setup")
    plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call
    expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "conservative_input" ])
    expect(plan.fetch("raw_prediction")).to be_a(Hash)
  end

  # @spec TEST-SUITE-035
  it "uses full scope for constant-defining Ruby inputs despite a narrower coverage proposal" do
    api = published_client
    [ "SETTING = 'changed'\n", "Configuration::SETTING = 'changed'\n", "FIRST, SECOND = 1, 2\n" ].each do |source|
      write("app/a.rb", source)
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "constant input")
      plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end
  end

  # @spec TEST-SUITE-035
  it "retains full scope for shared constants declared in a changed spec" do
    api = published_client
    write("spec/a_spec.rb", "SHARED_SETTING = 'changed'\n")
    git("add", "--", "spec/a_spec.rb")
    git("commit", "-qm", "shared spec constant")
    plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
  end

  # @spec TEST-SUITE-035
  it "retains full scope when a constant definition is removed" do
    write("app/a.rb", "SETTING = 'original'\n")
    git("add", "--", "app/a.rb")
    git("commit", "-qm", "constant baseline")
    fixture_state[:sha] = git("rev-parse", "HEAD")
    api = published_client
    write("app/a.rb", "def value = 'changed'\n")
    git("add", "--", "app/a.rb")
    git("commit", "-qm", "remove constant")

    plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
  end

  [
    [ "superclass", "class Child < Parent; end\n", "class Child < Other; end\n" ],
    [ "module name", "module Original; end\n", "module Replacement; end\n" ],
    [ "namespace", "module First; class Child; end; end; module Second; end\n", "module First; end; module Second; class Child; end; end\n" ],
    [ "removed class", "class Child; end\n", "# removed class\n" ],
    [ "new override", "class Child < Parent; end\n", "class Child < Parent; def self.value = 2; end\n" ],
    [ "mixin", "class Child; include First; end\n", "class Child; include Second; end\n" ]
  ].each do |change, before_source, after_source|
    # @spec TEST-SUITE-035
    it "retains full scope when class bindings change: #{change}" do
      write("app/a.rb", before_source)
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "binding baseline")
      fixture_state[:sha] = git("rev-parse", "HEAD")
      api = published_client
      write("app/a.rb", after_source)
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "binding change")

      plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "ruby_binding_changed" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end
  end

  # @spec TEST-SUITE-035
  it "keeps method-only class edits eligible for prediction" do
    write("app/a.rb", "class Child < Parent; def value = 1; end\n")
    git("add", "--", "app/a.rb")
    git("commit", "-qm", "class baseline")
    fixture_state[:sha] = git("rev-parse", "HEAD")
    api = published_client
    write("app/a.rb", "class Child < Parent; def value = 2; end\n")
    git("add", "--", "app/a.rb")
    git("commit", "-qm", "method-only change")

    plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb", "spec/config/structure_spec.rb" ])
  end

  # @spec TEST-SUITE-035
  it "falls back when a mapped Ruby source cannot be safely parsed within the input budget" do
    api = published_client
    { "def broken(\n" => "unparsed_ruby", "#" + "x" * (1024 * 1024) => "ruby_source_too_large" }.each do |source, reason|
      write("app/a.rb", source)
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "unavailable Ruby classification")
      plan = Paid::RspecImpact::Plan.new(root: root, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ reason ])
    end
  end

  # @spec TEST-SUITE-034 TEST-SUITE-035
  it "classifies literal committed Ruby paths containing spaces, tabs or glob characters" do
    paths = [ "app/space name.rb", "app/tab\tname.rb", "app/name[abc].rb" ]
    paths.each { |path| write(path, "SETTING = 'original'\n") }
    git("add", "--", *paths)
    git("commit", "-qm", "literal Ruby paths")

    paths.each do |path|
      expect(Paid::RspecImpact::RubyInputs.fallback_reason(root: root, revisions: [ git("rev-parse", "HEAD") ], paths: [ path ])).to eq("constant_defining_ruby_input"), path
    end
  end

  # @spec TEST-SUITE-038
  it "honors the kill switch before reading provider evidence" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("PAID_TIA_DISABLED").and_return("true")
    expect(client).not_to receive(:repository)
    plan = Paid::RspecImpact::Plan.new(root: root, client: client, candidate: sha).call
    expect(plan).to include("status" => "fallback", "reasons" => [ "disabled" ], "spec_files" => scope.sort,
      "full_verification_required" => true)
  end

  # @spec TEST-SUITE-032 TEST-SUITE-035
  it "refuses producer maps that omit a tracked eligible spec" do
    write("spec/unreported_spec.rb", "# independent inventory\n")
    git("add", "--", "spec/unreported_spec.rb")
    git("commit", "-qm", "inventory divergence")
    fixture_state[:sha] = git("rev-parse", "HEAD")
    expect { baseline.publish(sha: sha, directory: File.join(directory, "incomplete"), publisher: { "id" => 100, "run_attempt" => 1 }) }
      .to raise_error(Crystalball::CI::InvalidEvidence, "incompatible_inventory")
    expect(File).not_to exist(File.join(directory, "incomplete", "manifest.json"))
  end

  # @spec TEST-SUITE-032
  it "rejects PR-produced artifacts even when they use the baseline artifact name" do
    api = published_client
    api.define_singleton_method(:publishers) { [ { "id" => 100, "path" => Paid::RspecImpact::PUBLISHER, "event" => "pull_request" } ] }
    expect { described_class.new(root: root, client: api, policy: policy, policy_sha: sha).fetch(directory: File.join(directory, "consumer")) }
      .to raise_error(Paid::RspecImpact::Unavailable, "baseline_unavailable")
  end

  # @spec TEST-SUITE-032
  it "rejects a baseline left over from an earlier publisher attempt" do
    api = published_client
    current = api.publishers.first.merge("run_attempt" => 2)
    api.define_singleton_method(:publishers) { [ current ] }
    expect { described_class.new(root: root, client: api, policy: policy, policy_sha: sha).fetch(directory: File.join(directory, "consumer")) }
      .to raise_error(Paid::RspecImpact::Unavailable, "publisher_attempt_changed")
  end

  # @spec TEST-SUITE-032
  it "does not publish after main moves during verification" do
    moved = "b" * 40
    client.define_singleton_method(:head) { |_branch| moved }
    expect { baseline.publish(sha: sha, directory: File.join(directory, "unverified"), publisher: { "id" => 100, "run_attempt" => 1 }) }
      .to raise_error(Paid::RspecImpact::Unavailable, "main_moved")
    expect(File).not_to exist(File.join(directory, "unverified", "manifest.json"))
  end

  # @spec TEST-SUITE-033
  it "refuses traversal entries without writing outside its owned destination" do
    archive = File.join(directory, "hostile.zip")
    zip(archive, "../escape.json" => "{}", "manifest.json" => "{}")
    artifact = { "id" => 99, "expired" => false, "size_in_bytes" => File.size(archive), "fixture" => archive }
    expect { baseline.extract(artifact, "manifest.json", File.join(directory, "output.json"), directory) }
      .to raise_error(Paid::RspecImpact::Unavailable, "invalid_archive")
    expect(File).not_to exist(File.join(directory, "output.json"))
  end

  # @spec TEST-SUITE-033
  it "rejects tampered map bytes even when their JSON structure remains valid" do
    api = published_client
    files = Dir[File.join(directory, "published", "*.json")].to_h { |path| [ File.basename(path), File.read(path) ] }
    map = JSON.parse(files.fetch("map-0.json"))
    map.fetch("spec_dependencies").each_value { |dependencies| dependencies << "app/tampered.rb" }
    files["map-0.json"] = JSON.generate(map)
    zip(api.artifacts(100).first.fetch("fixture"), files)
    expect { described_class.new(root: root, client: api, policy: policy, policy_sha: sha).fetch(directory: File.join(directory, "consumer")) }
      .to raise_error(Paid::RspecImpact::Unavailable, "artifact_digest_mismatch")
  end

  def hostile_archive(kind)
    archive = File.join(directory, "hostile.zip")
      code = <<~PYTHON
        import stat,struct,sys,zipfile
        path,kind=sys.argv[1:]
        with zipfile.ZipFile(path,'w') as z:
            entry=zipfile.ZipInfo('manifest.json')
            if kind=='symlink':
                entry.create_system=3
                entry.external_attr=(stat.S_IFLNK|0o777)<<16
            z.writestr(entry,'{}')
            if kind=='duplicate': z.writestr('manifest.json','{}')
        if kind=='oversized':
            data=bytearray(open(path,'rb').read())
            offset=data.index(b'PK\\x01\\x02')
            struct.pack_into('<I',data,offset+24,64*1024*1024+1)
            open(path,'wb').write(data)
      PYTHON
      _out, error, status = Open3.capture3("python3", "-I", "-c", code, archive, kind)
      expect(status).to be_success, error
    archive
  end

  %w[symlink duplicate oversized].each do |kind|
    # @spec TEST-SUITE-033
    it "rejects #{kind} archive entries before writing JSON" do
      archive = hostile_archive(kind)
      artifact = { "id" => 99, "expired" => false, "size_in_bytes" => File.size(archive), "fixture" => archive }
      expect { baseline.extract(artifact, "manifest.json", File.join(directory, "output.json"), directory) }
        .to raise_error(Paid::RspecImpact::Unavailable, "invalid_archive")
      expect(File).not_to exist(File.join(directory, "output.json"))
    end
  end
end
