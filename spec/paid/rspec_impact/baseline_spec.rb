# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "zip"
require "fileutils"
require "crystalball/ci"
require_relative "../../../scripts/lib/rspec_impact/plan"

RSpec.describe Paid::RspecImpact::Baseline do
  let(:directory) { Dir.mktmpdir("impact-proof") }
  let(:root) { File.join(directory, "repo") }
  let(:fixture_state) { {} }
  let(:sha) { fixture_state.fetch(:sha) }
  let(:recipe) { Paid::RspecImpact.recipe(root, sha) }
  let(:scope) { %w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/d_spec.rb spec/config/structure_spec.rb] }
  let(:map_dependencies) { {} }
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
        map = Crystalball::ExecutionMap.new(metadata: { commit: source_sha }, example_groups: { "#{file}[1:1]" => map_dependencies.fetch(file, [ "app/#{index.zero? ? 'a' : 'b'}.rb" ]) })
        collection = { source_sha: source_sha, recipe: recipe, collection_id: "41:1", shard_index: index, shard_count: 5, expected_spec_files: scope.sort, passed_example_ids: [ "#{file}[1:1]" ] }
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
      api.define_singleton_method(:download) do |artifact, destination, max_bytes: Paid::RspecImpact::LIMIT|
        Paid::RspecImpact.check(File.size(artifact.fetch("fixture")) <= max_bytes, "artifact_too_large")
        FileUtils.cp(artifact.fetch("fixture"), destination)
      end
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
    Zip::OutputStream.open(path) do |stream|
      files.each do |name, content|
        stream.put_next_entry(name)
        stream.write(content)
      end
    end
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
    artifact = { "id" => 99, "name" => "rspec-impact-baseline", "expired" => false, "size_in_bytes" => File.size(archive),
      "fixture" => archive, "workflow_run" => { "id" => 100 } }
    client.define_singleton_method(:artifacts) { |_id| [ artifact ] }
    client.define_singleton_method(:baseline_artifacts) { [ artifact ] }
    client.define_singleton_method(:publishers) do
      [ { "id" => 100, "run_attempt" => 1, "path" => Paid::RspecImpact::PUBLISHER, "event" => "workflow_run", "head_branch" => "main",
        "status" => "completed", "conclusion" => "success", "repository" => { "full_name" => "viamin/paid" } } ]
    end
    client
  end

  def prepend_baseline(api, source: sha, fingerprint: recipe)
    previous_runs = api.publishers
    previous_artifacts = api.method(:artifacts)
    previous_baselines = api.baseline_artifacts
    files = Dir[File.join(directory, "published", "*.json")].to_h { |path| [ File.basename(path), File.read(path) ] }
    manifest = JSON.parse(files.fetch("manifest.json"))
    manifest.merge!("source_sha" => source, "recipe" => fingerprint, "publisher" => { "id" => 101, "run_attempt" => 1 })
    files["manifest.json"] = JSON.generate(manifest)
    archive = File.join(directory, "newer-baseline.zip")
    zip(archive, files)
    artifact = { "id" => 102, "name" => "rspec-impact-baseline", "expired" => false,
      "size_in_bytes" => File.size(archive), "fixture" => archive, "workflow_run" => { "id" => 101 } }
    newer = previous_runs.first.merge("id" => 101)
    api.define_singleton_method(:publishers) { [ newer, *previous_runs ] }
    api.define_singleton_method(:artifacts) { |id| id == 101 ? [ artifact ] : previous_artifacts.call(id) }
    api.define_singleton_method(:baseline_artifacts) { [ artifact, *previous_baselines ] }
  end

  # @spec TEST-SUITE-055
  it "avoids per-publisher artifact requests when the repository index identifies eligible runs" do
    api = published_client
    previous_runs = api.publishers
    empty_runs = (101..260).map { |id| previous_runs.first.merge("id" => id) }
    api.define_singleton_method(:publishers) { [ *empty_runs, *previous_runs ] }
    expect(api).not_to receive(:artifacts)

    manifest, = described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha)
    expect(manifest.fetch("baseline_artifact_id")).to eq(99)
  end

  # @spec TEST-SUITE-055
  it "avoids publisher discovery when the repository index is empty" do
    api = published_client
    api.define_singleton_method(:baseline_artifacts) { [] }
    expect(api).not_to receive(:publishers)

    expect { described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha) }
      .to raise_error(Paid::RspecImpact::Unavailable, "baseline_unavailable")
  end

  # @spec TEST-SUITE-055
  it "searches indexed baseline artifacts in their newest-first order" do
    api = published_client
    prepend_baseline(api, fingerprint: "f" * 64)
    newer, older = api.baseline_artifacts
    newer_run = api.publishers.first
    older_run = api.publishers.last
    api.define_singleton_method(:publishers) { [ older_run, newer_run ] }
    api.define_singleton_method(:baseline_artifacts) { [ newer, older ] }

    manifest, = described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha)

    expect(manifest).to include("baseline_artifact_id" => 99, "skipped_baselines" => [ {
      "publisher_run_id" => 101, "source_sha" => sha, "reason" => "incompatible_recipe"
    } ])
  end

  # @spec TEST-SUITE-055
  it "bounds the baseline candidate count before downloading another archive" do
    api = published_client
    previous_runs = api.publishers
    artifact = api.baseline_artifacts.first
    invalid_runs = (101..103).map { |id| previous_runs.first.merge("id" => id) }
    indexed = invalid_runs.map { |run| artifact.merge("id" => run.fetch("id") + 1000, "workflow_run" => run.slice("id")) }
    api.define_singleton_method(:publishers) { [ *invalid_runs, *previous_runs ] }
    api.define_singleton_method(:baseline_artifacts) { [ *indexed, artifact ] }
    stub_const("Paid::RspecImpact::Baseline::MAX_CANDIDATES", 2)
    allow(api).to receive(:download).and_call_original

    expect { described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha) }
      .to raise_error(Paid::RspecImpact::Unavailable, "baseline_search_budget_exceeded")
    expect(api).to have_received(:download).exactly(2).times
  end

  # @spec TEST-SUITE-055
  it "charges actual archive bytes rather than the declared metadata size" do
    api = published_client
    prepend_baseline(api, fingerprint: "f" * 64)
    newer, older = api.baseline_artifacts
    budget = File.size(newer.fetch("fixture")) + File.size(older.fetch("fixture")) - 1
    newer["size_in_bytes"] = 1
    stub_const("Paid::RspecImpact::Baseline::MAX_SEARCH_BYTES", budget)
    allow(api).to receive(:download).and_call_original

    expect { described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha) }
      .to raise_error(Paid::RspecImpact::Unavailable, "baseline_search_budget_exceeded")
    expect(api).to have_received(:download).once
  end

  # @spec TEST-SUITE-055 TEST-SUITE-033
  it "retains full fallback after an incomplete archive transfer" do
    api = published_client
    prepend_baseline(api, fingerprint: "f" * 64)
    allow(api).to receive(:download).and_wrap_original do |method, artifact, destination, **options|
      raise Paid::RspecImpact::Unavailable, "github_unavailable" if artifact.fetch("id") == 102

      method.call(artifact, destination, **options)
    end

    expect { described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha) }
      .to raise_error(Paid::RspecImpact::Unavailable, "github_unavailable")
    expect(api).to have_received(:download).once
  end

  # @spec TEST-SUITE-055
  it "finds an older compatible baseline when the newest artifact uses another recipe" do
    api = published_client
    prepend_baseline(api, fingerprint: "f" * 64)
    manifest, = described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha)

    expect(manifest).to include("source_sha" => sha, "baseline_artifact_id" => 99)
    expect(manifest.fetch("skipped_baselines")).to include(include("reason" => "incompatible_recipe", "publisher_run_id" => 101))
  end

  # @spec TEST-SUITE-055
  it "skips a newer baseline outside the candidate ancestry without calling it missing history" do
    api = published_client
    write("app/b.rb", "# newer main\n")
    git("add", "--", "app/b.rb")
    git("commit", "-qm", "advance producer")
    prepend_baseline(api, source: git("rev-parse", "HEAD"))
    manifest, = described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha)

    expect(manifest.fetch("baseline_artifact_id")).to eq(99)
    expect(manifest.fetch("skipped_baselines")).to include(include("reason" => "baseline_not_ancestor"))
  end

  # @spec TEST-SUITE-056
  it "publishes a verified main ancestor with the same recipe after main advances" do
    write("app/b.rb", "# advanced main\n")
    git("add", "--", "app/b.rb")
    git("commit", "-qm", "advance main")
    current = git("rev-parse", "HEAD")
    api = client
    api.define_singleton_method(:head) { |_branch| current }
    manifest = described_class.new(root:, client: api, policy:, policy_sha: current)
      .publish(sha:, directory: File.join(directory, "published"), publisher: { "id" => 100, "run_attempt" => 1 })

    expect(manifest).to include("source_sha" => sha, "recipe" => recipe)
  end

  # @spec TEST-SUITE-056
  it "retains an immutable full proof when main advances during publication" do
    api = client
    write("app/b.rb", "# later main\n")
    git("add", "--", "app/b.rb")
    git("commit", "-qm", "later main")
    current = git("rev-parse", "HEAD")
    reads = 0
    original = sha
    api.define_singleton_method(:head) { |_branch| (reads += 1) == 1 ? original : current }
    manifest = baseline.publish(sha:, directory: File.join(directory, "published"), publisher: { "id" => 100, "run_attempt" => 1 })

    expect(manifest.fetch("source_sha")).to eq(sha)
  end

  # @spec TEST-SUITE-055
  it "prefers the newest compatible trusted ancestor" do
    api = published_client
    prepend_baseline(api)
    manifest, = described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha)

    expect(manifest).to include("baseline_artifact_id" => 102, "skipped_baselines" => [])
  end

  # @spec TEST-SUITE-055 TEST-SUITE-033
  it "rejects corrupt newer maps and independently verifies an older baseline" do
    api = published_client
    prepend_baseline(api)
    files = Dir[File.join(directory, "published", "*.json")].to_h { |path| [ File.basename(path), File.read(path) ] }
    manifest = JSON.parse(files.fetch("manifest.json"))
    manifest["publisher"] = { "id" => 101, "run_attempt" => 1 }
    files["manifest.json"] = JSON.generate(manifest)
    files["map-0.json"] = "{}"
    zip(api.artifacts(101).first.fetch("fixture"), files)

    manifest, = described_class.new(root:, client: api, policy:, policy_sha: sha)
      .fetch(directory: File.join(directory, "consumer"), candidate: sha)
    expect(manifest.fetch("baseline_artifact_id")).to eq(99)
    expect(manifest.fetch("skipped_baselines")).to include(include("reason" => "artifact_digest_mismatch"))
  end

  # @spec TEST-SUITE-055 TEST-SUITE-032
  it "rejects an unverified newer producer and independently verifies an older baseline" do
    api = published_client
    write("app/b.rb", "# not yet fully verified main\n")
    git("add", "--", "app/b.rb")
    git("commit", "-qm", "newer producer")
    candidate = git("rev-parse", "HEAD")
    prepend_baseline(api, source: candidate)
    manifest, = described_class.new(root:, client: api, policy:, policy_sha: candidate)
      .fetch(directory: File.join(directory, "consumer"), candidate:)

    expect(manifest.fetch("baseline_artifact_id")).to eq(99)
    expect(manifest.fetch("skipped_baselines")).to include(include("reason" => "full_workflow_unverified"))
  end

  # @spec TEST-SUITE-056
  it "does not publish an older producer under a changed collection recipe" do
    api = client
    write(".github/workflows/ci.yml", "# changed collection recipe\n")
    git("add", "--", ".github/workflows/ci.yml")
    git("commit", "-qm", "change recipe")
    current = git("rev-parse", "HEAD")
    api.define_singleton_method(:head) { |_branch| current }

    expect { described_class.new(root:, client: api, policy:, policy_sha: current)
      .publish(sha:, directory: File.join(directory, "unverified"), publisher: { "id" => 100, "run_attempt" => 1 }) }
      .to raise_error(Paid::RspecImpact::Unavailable, "incompatible_recipe")
    expect(File).not_to exist(File.join(directory, "unverified", "manifest.json"))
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
    expect(paths.size).to eq(5)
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
    it "retains full execution when the default branch advances after the tested merge" do
      api, context = selective_candidate
      tested_merge = git("rev-parse", "HEAD")
      write("app/a.rb", "# advanced main\n")
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "advance main")
      advanced = git("rev-parse", "HEAD")
      api.define_singleton_method(:head) { |_branch| advanced }
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: tested_merge, context:).call

      expect(plan).to include("status" => "fallback", "execution_scope" => "full", "full_verification_required" => true)
      expect(plan.fetch("reasons")).to include("candidate_context_mismatch")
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

  # @spec TEST-SUITE-057
  it "selects mapped Ruby changes with their audited intent documents and structural contracts" do
    api = published_client
    write("app/a.rb", "# implementation change\n")
    write("docs/intent/example/example-specs.md", "# Updated intent\n")
    git("add", "--", "app/a.rb", "docs/intent/example/example-specs.md")
    git("commit", "-qm", "implementation and intent")
    plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "selected", "spec_files" => %w[spec/a_spec.rb spec/config/structure_spec.rb])
    expect(plan.fetch("changed_paths")).to include("docs/intent/example/example-specs.md")
    expect(plan.fetch("known_inputs")).to eq([ "docs/intent/example/example-specs.md" ])
  end

  { "an intent-only change" => "# Design\n", "an empty intent document" => "" }.each do |description, content|
    # @spec TEST-SUITE-057
    it "keeps structural contracts for #{description}" do
      api = published_client
      write("docs/intent/example/example-design.md", content)
      git("add", "--", "docs/intent/example/example-design.md")
      git("commit", "-qm", "intent change")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/config/structure_spec.rb" ])
    end
  end

  [ "docs/intent/example/plan with spaces.md", "docs/intent/example/plan[abc].md" ].each do |path|
    # @spec TEST-SUITE-057 TEST-SUITE-034
    it "preserves a literal intent document path: #{path}" do
      api = published_client
      write(path, "# Intent\n")
      git("add", "--", path)
      git("commit", "-qm", "literal document path")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/config/structure_spec.rb" ],
        "known_inputs" => [ path ])
    end
  end

  # @spec TEST-SUITE-057
  it "keeps structural contracts when an audited intent document is deleted" do
    write("docs/intent/example/example-specs.md", "# Previous intent\n")
    git("add", "--", "docs/intent/example/example-specs.md")
    git("commit", "-qm", "document baseline")
    fixture_state[:sha] = git("rev-parse", "HEAD")
    api = published_client
    git("rm", "--", "docs/intent/example/example-specs.md")
    git("commit", "-qm", "remove document")
    plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "selected", "spec_files" => [ "spec/config/structure_spec.rb" ])
  end

  %w[docs/rdrs/RDR-001-example.md docs/guides/operator-guide.md docs/PRODUCTION_CONFIG.md docs/api/schema.md].each do |path|
    # @spec TEST-SUITE-057
    it "keeps always-run readers for documentation Markdown outside intent: #{path}" do
      api = published_client
      write(path, "# Documentation\n")
      git("add", "--", path)
      git("commit", "-qm", "documentation change")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/config/structure_spec.rb" ],
        "known_inputs" => [ path ])
    end
  end

  %w[docs/intent/example/settings.yml docs/api/openapi.yaml README.md app/views/README.md config/settings.yml].each do |path|
    # @spec TEST-SUITE-057
    it "retains full scope for unreviewed document or configuration inputs: #{path}" do
      api = published_client
      write(path, "unknown input\n")
      git("add", "--", path)
      git("commit", "-qm", "unknown input")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "execution_scope" => "full", "reasons" => [ "conservative_input" ])
    end
  end

  %w[.devcontainer/devcontainer.json .github/workflows/codeql.yml .github/workflows/release-please.yaml package.json yarn.lock].each do |path|
    # @spec TEST-SUITE-057
    it "keeps always-run readers for an audited non-code input: #{path}" do
      api = published_client
      write(path, "{}\n")
      git("add", "--", path)
      git("commit", "-qm", "audited non-code change")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/config/structure_spec.rb" ], "known_inputs" => [ path ])
    end
  end

  # @spec TEST-SUITE-057
  it "keeps an executable development-container script as an audited input" do
    api = published_client
    write(".devcontainer/post-create.sh", "#!/bin/sh\necho ready\n")
    git("add", "--", ".devcontainer/post-create.sh")
    git("update-index", "--chmod=+x", ".devcontainer/post-create.sh")
    git("commit", "-qm", "devcontainer script")
    plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "selected", "known_inputs" => [ ".devcontainer/post-create.sh" ])
  end

  {
    "a required verification workflow" => { ".github/workflows/system_tests.yml" => "name: system\n" },
    "a workflow called by a required workflow" => { ".github/workflows/system_tests.yml" => "jobs:\n  system:\n    uses: ./.github/workflows/reusable-setup.yml\n",
                                                    ".github/workflows/reusable-setup.yml" => "on: workflow_call\n" },
    "a composite action" => { ".github/actions/setup/action.yml" => "runs:\n  using: composite\n" },
    "a nested workflow path" => { ".github/workflows/archive/old.yml" => "name: old\n" }
  }.each do |description, files|
    # @spec TEST-SUITE-057
    it "retains full scope for #{description}" do
      files.each { |path, content| write(path, content) }
      git("add", "--", *files.keys)
      git("commit", "-qm", "workflow baseline")
      fixture_state[:sha] = git("rev-parse", "HEAD")
      api = published_client
      changed = files.keys.last
      write(changed, "#{files.fetch(changed)}# changed\n")
      git("add", "--", changed)
      git("commit", "-qm", "workflow change")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "execution_scope" => "full", "reasons" => [ "conservative_input" ])
    end
  end

  # @spec TEST-SUITE-057
  it "retains full scope for a symlinked development-container file" do
    api = published_client
    FileUtils.mkdir_p(File.join(root, ".devcontainer"))
    File.symlink("../app/a.rb", File.join(root, ".devcontainer/linked.rb"))
    git("add", "--", ".devcontainer/linked.rb")
    git("commit", "-qm", "symlinked devcontainer file")
    plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "fallback", "execution_scope" => "full")
  end

  %w[executable oversized binary nul symlink].each do |kind|
    # @spec TEST-SUITE-057
    it "retains full scope for an unsafe intent document: #{kind}" do
      api = published_client
      path = "docs/intent/example/example-specs.md"
      content = { "oversized" => "x" * (1024 * 1024 + 1), "binary" => "\xFF", "nul" => "#\0" }.fetch(kind, "# Intent\n")
      write(path, content)
      if kind == "symlink"
        File.unlink(File.join(root, path))
        File.symlink("../../../outside", File.join(root, path))
      end
      git("add", "--", path)
      git("update-index", "--chmod=+x", path) if kind == "executable"
      git("commit", "-qm", "unsafe document")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "execution_scope" => "full", "reasons" => [ "conservative_input" ])
    end
  end

  # @spec TEST-SUITE-057
  it "retains full scope when a baseline intent document was redirected" do
    path = "docs/intent/example/example-specs.md"
    write(path, "# placeholder\n")
    File.unlink(File.join(root, path))
    File.symlink("../../../outside", File.join(root, path))
    git("add", "--", path)
    git("commit", "-qm", "redirected baseline input")
    fixture_state[:sha] = git("rev-parse", "HEAD")
    api = published_client
    File.unlink(File.join(root, path))
    write(path, "# ordinary document\n")
    git("add", "--", path)
    git("commit", "-qm", "replace redirected document")
    plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

    expect(plan).to include("status" => "fallback", "reasons" => [ "conservative_input" ])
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

  describe "constant inventory" do
    let(:static_constants) do
      <<~'RUBY'
        # frozen_string_literal: true

        module Parent
          DEFAULT = "default"
        end

        class Child < Parent
          NAME = "worker"
          LABELS = %w[alpha beta].freeze
          LIMITS = { retries: 3, window: 5.minutes, cap: 2.megabytes }.freeze
          SECONDS = 60 * 60
          RANGE = (1..10)
          PATTERN = /\Aworker-\d+\z/
          COMBINED = Regexp.union("a", PATTERN)
          GREETING = "hello #{NAME}"
          ALIASED = ::Parent::DEFAULT
          MEMBERS = Set.new(LABELS)
          ORDER = Arel.sql("created_at DESC")
          RULES = <<~TEXT.squish
            Keep the body stable.
          TEXT
          WORDS = "a b".split(" ")
          Result = Data.define(:status, :reason) do
            def ok? = status == "ok"
          end
          Pair = Struct.new(:left, :right, keyword_init: true)

          def value = 1
        end
      RUBY
    end

    def plan_for_change(path, before_source, after_source)
      write(path, before_source)
      git("add", "--", path)
      git("commit", "-qm", "constant inventory baseline")
      fixture_state[:sha] = git("rev-parse", "HEAD")
      api = published_client
      write(path, after_source)
      git("add", "--", path)
      git("commit", "-qm", "constant inventory change")
      Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call
    end

    # @spec TEST-SUITE-035
    it "keeps method-only edits eligible when every constant is unchanged and statically evaluable" do
      plan = plan_for_change("app/a.rb", static_constants, static_constants.sub("def value = 1", "def value = 2"))

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb", "spec/config/structure_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "keeps method-only edits eligible with absolute core factory receivers" do
      source = <<~RUBY
        Profile = ::Data.define(:name)
        Pair = ::Struct.new(:left, :right)
        MEMBERS = ::Set.new(%w[a])
        PATTERN = ::Regexp.new("a")
        UNION = ::Regexp.union("a", "b")
        ESCAPED = ::Regexp.escape("a")
        QUERY = ::Arel.sql("SELECT 1")

        def value = 1
      RUBY
      plan = plan_for_change("app/a.rb", source, source.sub("def value = 1", "def value = 2"))

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb", "spec/config/structure_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "keeps method-only edits eligible when the file reads its constant only through read-only methods" do
      source = <<~'RUBY'
        LABELS = %w[alpha beta]
        LIMITS = { retries: 3 }
        Result = Data.define(:status) do
          def ok? = status == "ok"
        end

        def value = 1

        def valid?(label) = LABELS.include?(label)

        def limit = LIMITS.fetch(:retries)

        def default = LIMITS[:retries]

        def names = LABELS.map(&:upcase)

        def build(status) = Result.new(status:)

        def joined = LABELS.join(", ")
      RUBY
      plan = plan_for_change("app/a.rb", source, source.sub("def value = 1", "def value = 2"))

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb", "spec/config/structure_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "keeps method-only edits eligible when iteration blocks and element reads only read the constant" do
      source = <<~'RUBY'
        WORDS = %w[alpha beta]
        def names = WORDS.map { |word| word.upcase }
        def first = WORDS[0].to_sym
        def snapshot = WORDS.dup
      RUBY
      plan = plan_for_change("app/a.rb", source, source.sub("def first = WORDS[0].to_sym", "def first = WORDS[1].to_sym"))

      expect(plan).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb", "spec/config/structure_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a constant is mutated after its assignment" do
      plan = plan_for_change("app/a.rb", 'DEFAULTS = { "retries" => 1 }
DEFAULTS["retries"] = 5
', 'DEFAULTS = { "retries" => 1 }
DEFAULTS["retries"] = 9
')

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "retains full scope for a method-only edit in a file that mutates its constant" do
      source = 'DEFAULTS = { "retries" => 1 }
DEFAULTS["retries"] = 5

def value = 1
'
      plan = plan_for_change("app/a.rb", source, source.sub("def value = 1", "def value = 2"))

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a load-time call mutates a constant inside a method" do
      plan = plan_for_change("app/a.rb", 'DEFAULTS = {}

def seed
  DEFAULTS["retries"] = 5
end

seed

def value = 1
', 'DEFAULTS = {}

def seed
  DEFAULTS["retries"] = 9
end

seed

def value = 1
')

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a load-time call passes a constant to a mutating required parameter" do
      plan = plan_for_change("app/a.rb", 'DEFAULTS = {}

def seed(value)
  value[:retries] = 1
end

seed(DEFAULTS)
', 'DEFAULTS = {}

def seed(value)
  value[:retries] = 2
end

seed(DEFAULTS)
')

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end

    {
      "singleton-class method called implicitly" => <<~RUBY,
        class Foo
          DEFAULTS = {}

          class << self
            def seed(value)
              value[:retries] = 1
            end
          end

          seed(DEFAULTS)
        end
      RUBY
      "explicit-receiver method and call" => <<~RUBY,
        class Foo
          DEFAULTS = {}

          def self.seed(value)
            value[:retries] = 1
          end

          self.seed(DEFAULTS)
        end
      RUBY
      "explicit-receiver method called implicitly" => <<~RUBY,
        class Foo
          DEFAULTS = {}

          def self.seed(value)
            value[:retries] = 1
          end

          seed(DEFAULTS)
        end
      RUBY
      "qualified call inside its class" => <<~RUBY,
        class Foo
          DEFAULTS = {}

          def self.seed(value)
            value[:retries] = 1
          end

          Foo.seed(DEFAULTS)
        end
      RUBY
      "qualified call after its class" => <<~RUBY,
        class Foo
          DEFAULTS = {}

          def self.seed(value)
            value[:retries] = 1
          end
        end

        Foo.seed(Foo::DEFAULTS)
      RUBY
      "singleton class and qualified call" => <<~RUBY
        class Foo
          DEFAULTS = {}
        end

        class << Foo
          def seed(value)
            value[:retries] = 1
          end
        end

        Foo.seed(Foo::DEFAULTS)
      RUBY
    }.each do |description, source|
      # @spec TEST-SUITE-035
      it "retains full scope when a #{description}" do
        plan = plan_for_change("app/a.rb", source, source.sub("value[:retries] = 1", "value[:retries] = 2"))

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort,
          "reasons" => [ "constant_defining_ruby_input" ])
      end
    end

    {
      "optional positional parameter" => [ "value = {}", "seed(DEFAULTS)" ],
      "required keyword parameter" => [ "value:", "seed(value: DEFAULTS)" ],
      "optional keyword parameter" => [ "value: {}", "seed(value: DEFAULTS)" ]
    }.each do |description, (parameter, invocation)|
      # @spec TEST-SUITE-035
      it "retains full scope when a load-time call overrides a mutating #{description}" do
        source = <<~RUBY
          DEFAULTS = {}

          def seed(#{parameter})
            value[:retries] = 1
          end

          #{invocation}
        RUBY
        plan = plan_for_change("app/a.rb", source, source.sub("value[:retries] = 1", "value[:retries] = 2"))

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort,
          "reasons" => [ "constant_defining_ruby_input" ])
      end
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a method mutates a constant element through a read" do
      plan = plan_for_change("app/a.rb", 'WORDS = ["alpha"]
def m = WORDS[0].upcase!
', 'WORDS = ["alpha"]
def m = WORDS[0].sub!("a", "b")
')

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a method mutates a constant through an iteration block" do
      plan = plan_for_change("app/a.rb", 'WORDS = ["alpha"]
def m = WORDS.each { |word| word.upcase! }
', 'WORDS = ["alpha"]
def m = WORDS.each { |word| word.concat(" ") }
')

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end

    {
      "direct target" => "|(item)| normalize(item)",
      "nested target" => "|(_item, (nested))| normalize(nested)",
      "rest target" => "|(_item, *rest)| normalize(rest)"
    }.each do |description, block|
      # @spec TEST-SUITE-035
      it "retains full scope when a changed method mutates a destructured block #{description}" do
        source = <<~RUBY
          ITEMS = [["a", ["b"]]]
          def normalize(value) = value.clear
          ITEMS.each { #{block} }
        RUBY
        plan = plan_for_change("app/a.rb", source, source.sub("value.clear", 'value.replace("b")'))

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort,
          "reasons" => [ "constant_defining_ruby_input" ])
        expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
      end
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a method mutates a constant through a local alias" do
      plan = plan_for_change("app/a.rb", 'DEFAULTS = {}
def seed
  d = DEFAULTS
  d["retries"] = 5
end
', 'DEFAULTS = {}
def seed
  d = DEFAULTS
  d["retries"] = 9
end
')

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
    end

    {
      "indexed write" => [ 'DEFAULTS = {}', 'DEFAULTS["retries"] = 5' ],
      "indexed operator write" => [ "DEFAULTS = {}", "DEFAULTS[\"retries\"] += 1" ],
      "attribute write" => [ "DEFAULTS = {}", "DEFAULTS.timeout = 5" ],
      "mutating method" => [ "DEFAULTS = {}", "DEFAULTS.merge!(retries: 5)" ],
      "set-ambiguous merge" => [ "MEMBERS = Set.new(%w[a])", "MEMBERS.merge(%w[b])" ],
      "appended element" => [ "NAMES = %w[a]", 'NAMES << "worker"' ],
      "custom class method" => [ "Result = Data.define(:status)", "Result.parse(\"ok\")" ],
      "element mutation through a read" => [ 'WORDS = ["alpha"]', 'WORDS[0].upcase!' ],
      "nested element write" => [ 'DEFAULTS = { "a" => {} }', 'DEFAULTS["a"]["retries"] = 5' ],
      "iteration block mutation" => [ "WORDS = %w[alpha]", 'WORDS.each { |word| word.upcase! }' ],
      "symbol-to-proc mutation" => [ "WORDS = %w[alpha]", "WORDS.each(&:upcase!)" ],
      "numbered parameter mutation" => [ "WORDS = %w[alpha]", "WORDS.each { _1.upcase! }" ],
      "for index mutation" => [ "WORDS = %w[alpha]", 'for word in WORDS; word.concat("!"); end' ],
      "local alias mutation" => [ 'DEFAULTS = {}', 'd = DEFAULTS; d["retries"] = 5' ],
      "nested namespace mutation" => [ "DEFAULTS = {}", "module Demo\n  DEFAULTS[:retries] = 5\nend" ]
    }.each do |description, (assignment, mutation)|
      # @spec TEST-SUITE-035
      it "retains full scope for a constant mutated after assignment: #{description}" do
        before_source = "#{assignment}\n#{mutation}\n\ndef value = 1\n"
        plan = plan_for_change("app/a.rb", before_source, before_source.sub("def value = 1", "def value = 2"))

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      end
    end

    # @spec TEST-SUITE-035
    it "retains full scope when unchanged constants depend on a project-computed constant" do
      write("app/a.rb", "class Helper\n  VALUE = Parent::DEFAULT\n  LABEL = Parent::DEFAULT.to_s\n  def self.compute = 1\nend\n")
      write("app/b.rb", "class Parent\n  DEFAULT = Helper.compute\nend\n")
      git("add", "--", "app/a.rb", "app/b.rb")
      git("commit", "-qm", "cross-file constant baseline")
      fixture_state[:sha] = git("rev-parse", "HEAD")
      api = published_client
      write("app/a.rb", "class Helper\n  VALUE = Parent::DEFAULT\n  LABEL = Parent::DEFAULT.to_s\n  def self.compute = 2\nend\n")
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "change constant helper")

      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort,
        "reasons" => [ "constant_defining_ruby_input" ])
    end

    {
      "project method call" => "TIMEOUT = Settings.claimed_timeout",
      "block" => "BOTS = %w[a b].flat_map { |name| [ name ] }",
      "block argument" => "BOTS = %w[a b].map(&:upcase)",
      "source line" => "LINE = __LINE__",
      "dynamic constant path" => "VALUE = settings::DEFAULT",
      "conditional write" => "SETTING ||= 1",
      "compound write" => "COUNT += 1",
      "multiple targets" => "FIRST, SECOND = 1, 2",
      "chained assignment" => "FIRST = SECOND = 1",
      "dynamic interpolation" => "LABEL = \"worker-\#{Process.pid}\"",
      "instance variable interpolation" => "LABEL = \"worker-\#@name\"",
      "shell command" => "REVISION = `git rev-parse HEAD`",
      "splat" => "ALL = [ *OTHER ]",
      "factory block with class-body call" => "Result = Data.define(:status) { include Comparable }",
      "factory block with parameters" => "Result = Data.define(:status) { |klass| def ok? = true }",
      "unknown factory" => "Client = Service.new(:status)",
      "class method named like a pure method" => "NAMES = Child.join(\"a\")",
      "class receiver conversion" => "NAME = Child.to_s"
    }.each do |description, constant|
      # @spec TEST-SUITE-035
      it "retains full scope for an unchanged constant that is not statically evaluable: #{description}" do
        before_source = "class Child\n  #{constant}\n  def value = 1\nend\n"
        plan = plan_for_change("app/a.rb", before_source, before_source.sub("def value = 1", "def value = 2"))

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
        expect(plan.fetch("raw_prediction")).to include("status" => "selected", "spec_files" => [ "spec/a_spec.rb" ])
      end
    end

    {
      "re-valued constant" => [ "SETTING = 1\n", "SETTING = 2\n" ],
      "renamed constant" => [ "SETTING = 1\n", "OTHER_SETTING = 1\n" ],
      "moved constant" => [ "module First\n  SETTING = 1\nend\nmodule Second; end\n", "module First; end\nmodule Second\n  SETTING = 1\nend\n" ],
      "reordered assignments" => [ "A = 1\nB = A + 1\n", "B = A + 1\nA = 1\n" ],
      "conditional write at top level" => [ "FLAG = true\nSETTING = 1 if FLAG\n", "FLAG = true\nSETTING = 1 if OTHER\n" ],
      "conditional write in a class body" => [ "class Child\n  FLAG = true\n  SETTING = 1 if FLAG\nend\n",
        "class Child\n  FLAG = true\n  SETTING = 1 if OTHER\nend\n" ],
      "edited heredoc body" => [ "RULES = <<~TEXT.strip\n  first\nTEXT\n", "RULES = <<~TEXT.strip\n  second\nTEXT\n" ],
      "edited factory method" => [ "Result = Data.define(:status) do\n  def ok? = true\nend\n", "Result = Data.define(:status) do\n  def ok? = false\nend\n" ],
      "toggled frozen string literal" => [ "# frozen_string_literal: true\nNAME = \"worker\"\n", "# frozen_string_literal: false\nNAME = \"worker\"\n" ],
      "added shareable constant value" => [ "NAMES = [ \"worker\" ]\n", "# shareable_constant_value: literal\nNAMES = [ \"worker\" ]\n" ],
      "moved shareable constant value" => [ "NAMES = [ \"worker\" ]\n# shareable_constant_value: literal\nOTHERS = [ \"bot\" ]\n",
        "# shareable_constant_value: literal\nNAMES = [ \"worker\" ]\nOTHERS = [ \"bot\" ]\n" ],
      "added constant" => [ "def value = 1\n", "SETTING = 1\ndef value = 1\n" ]
    }.each do |description, (before_source, after_source)|
      # @spec TEST-SUITE-035
      it "retains full scope when the constant inventory changes: #{description}" do
        plan = plan_for_change("app/a.rb", before_source, after_source)

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
      end
    end

    # @spec TEST-SUITE-035
    it "retains full scope when a file containing constants is deleted" do
      write("app/a.rb", "SETTING = 1\n")
      git("add", "--", "app/a.rb")
      git("commit", "-qm", "constant baseline")
      fixture_state[:sha] = git("rev-parse", "HEAD")
      api = published_client
      git("rm", "-q", "--", "app/a.rb")
      git("commit", "-qm", "delete constant file")
      plan = Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "constant_defining_ruby_input" ])
    end
  end

  describe "mapped templates, test support and routing" do
    let(:map_dependencies) do
      { "spec/b_spec.rb" => [ "app/b.rb", "app/views/items/show.html.erb" ],
        "spec/c_spec.rb" => [ "app/b.rb", "spec/support/item_helpers.rb", "app/services/link_builder.rb" ] }
    end
    let(:support) do
      <<~RUBY
        module ItemHelpers
          def item_label(item) = item.name
        end

        RSpec.configure { |config| config.include ItemHelpers }
      RUBY
    end

    def commit_baseline(files)
      files.each { |path, content| write(path, content) }
      git("add", "--", *files.keys)
      git("commit", "-qm", "mapped input baseline")
      fixture_state[:sha] = git("rev-parse", "HEAD")
      published_client
    end

    def plan_after(api, files)
      files.each { |path, content| write(path, content) }
      git("add", "--", *files.keys)
      git("commit", "-qm", "mapped input change")
      Paid::RspecImpact::Plan.new(root:, client: api, candidate: git("rev-parse", "HEAD")).call
    end

    # @spec TEST-SUITE-060
    it "selects the specs that rendered a changed ERB template" do
      api = commit_baseline("app/views/items/show.html.erb" => "<p><%= item.name %></p>\n")
      plan = plan_after(api, "app/views/items/show.html.erb" => "<p><%= item.title %></p>\n")

      expect(plan).to include("status" => "selected", "spec_files" => %w[spec/b_spec.rb spec/config/structure_spec.rb])
    end

    # @spec TEST-SUITE-060
    it "falls back for a template without recorded dependencies" do
      api = published_client
      plan = plan_after(api, "app/views/items/new_panel.html.erb" => "<p>New</p>\n")

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "unknown_inputs" ])
    end

    # @spec TEST-SUITE-060 TEST-SUITE-035
    it "selects the specs that called a changed test-support helper method" do
      api = commit_baseline("spec/support/item_helpers.rb" => support)
      plan = plan_after(api, "spec/support/item_helpers.rb" => support.sub("item.name", "item.title"))

      expect(plan).to include("status" => "selected", "spec_files" => %w[spec/c_spec.rb spec/config/structure_spec.rb])
    end

    {
      "changed configuration" => [ "config.include ItemHelpers", "config.include ItemHelpers, type: :request" ],
      "changed shared example registration" => [ "RSpec.configure", "RSpec.shared_examples(\"an item\") { it { is_expected.to be_valid } }\nRSpec.configure" ]
    }.each do |description, (before, after)|
      # @spec TEST-SUITE-060 TEST-SUITE-035
      it "retains full scope for a load-time test-support change: #{description}" do
        api = commit_baseline("spec/support/item_helpers.rb" => support)
        plan = plan_after(api, "spec/support/item_helpers.rb" => support.sub(before, after))

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "ruby_binding_changed" ])
      end
    end

    # @spec TEST-SUITE-035
    it "retains full scope for a changed top-level call in application Ruby" do
      api = commit_baseline("app/b.rb" => "require \"json\"\n\nclass B\n  def value = 1\nend\n")
      plan = plan_after(api, "app/b.rb" => "require \"set\"\n\nclass B\n  def value = 1\nend\n")

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "ruby_binding_changed" ])
    end

    {
      "top-level compound write" => [ "Settings.defaults[\"retries\"] += 1\n\nclass B\n  def value = 1\nend\n",
        "Settings.defaults[\"retries\"] += 2\n\nclass B\n  def value = 1\nend\n" ],
      "top-level or write" => [ "Settings.defaults[\"retries\"] ||= 1\n\nclass B\n  def value = 1\nend\n",
        "Settings.defaults[\"retries\"] ||= 2\n\nclass B\n  def value = 1\nend\n" ],
      "class-body compound write" => [ "class B\n  Settings.defaults[\"retries\"] += 1\n\n  def value = 1\nend\n",
        "class B\n  Settings.defaults[\"retries\"] += 2\n\n  def value = 1\nend\n" ]
    }.each do |description, (before_source, after_source)|
      # @spec TEST-SUITE-035
      it "retains full scope for a changed load-time write in application Ruby: #{description}" do
        api = commit_baseline("app/b.rb" => before_source)
        plan = plan_after(api, "app/b.rb" => after_source)

        expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "ruby_binding_changed" ])
      end
    end

    # @spec TEST-SUITE-035
    it "keeps a method-only edit eligible in a file with a load-time write" do
      source = "Settings.defaults[\"retries\"] += 1\n\nclass B\n  def value = 1\nend\n"
      api = commit_baseline("app/b.rb" => source)
      plan = plan_after(api, "app/b.rb" => source.sub("def value = 1", "def value = 2"))

      expect(plan).to include("status" => "selected",
        "spec_files" => %w[spec/b_spec.rb spec/c_spec.rb spec/config/structure_spec.rb spec/d_spec.rb])
    end

    # @spec TEST-SUITE-035
    it "keeps changed spec files with top-level calls eligible" do
      api = commit_baseline("spec/a_spec.rb" => "RSpec.describe A do\n  it { expect(1).to eq(1) }\nend\n")
      plan = plan_after(api, "spec/a_spec.rb" => "RSpec.describe A do\n  it { expect(2).to eq(2) }\nend\n")

      expect(plan).to include("status" => "selected", "spec_files" => %w[spec/a_spec.rb spec/config/structure_spec.rb])
    end

    # @spec TEST-SUITE-060
    it "retains full scope for factories and other non-support test files" do
      api = published_client
      plan = plan_after(api, "spec/fixtures/items.json" => "{}\n")

      expect(plan).to include("status" => "fallback", "spec_files" => scope.sort, "reasons" => [ "conservative_input" ])
    end

    context "with routing consumers" do
      let(:scope) { %w[spec/a_spec.rb spec/b_spec.rb spec/c_spec.rb spec/requests/items_spec.rb spec/config/structure_spec.rb] }

      def routes = "Rails.application.routes.draw do\n  resources :items\nend\n"

      def link_builder = "class LinkBuilder\n  include Rails.application.routes.url_helpers\n\n  def call(item) = item_path(item)\nend\n"

      { "config/routes.rb" => "config/routes.rb", "a drawn route file" => "config/routes/admin.rb" }.each do |description, path|
        # @spec TEST-SUITE-061
        it "selects web specs and url-helper consumers for #{description}" do
          api = commit_baseline(path => routes, "app/services/link_builder.rb" => link_builder)
          plan = plan_after(api, path => routes.sub("resources :items", "resources :items, only: :show"))

          expect(plan).to include("status" => "selected", "routing_inputs" => [ path ],
            "spec_files" => %w[spec/c_spec.rb spec/config/structure_spec.rb spec/requests/items_spec.rb])
        end
      end

      # @spec TEST-SUITE-061
      it "keeps prediction for other changes alongside a routing change" do
        api = commit_baseline("config/routes.rb" => routes, "app/services/link_builder.rb" => link_builder)
        plan = plan_after(api, "config/routes.rb" => routes.sub("items", "products"), "app/a.rb" => "# implementation change\n")

        expect(plan).to include("status" => "selected",
          "spec_files" => %w[spec/a_spec.rb spec/c_spec.rb spec/config/structure_spec.rb spec/requests/items_spec.rb])
      end
    end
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
    baseline_revision = git("rev-parse", "HEAD")
    paths.each { |path| write(path, "SETTING = 'original'\n") }
    git("add", "--", *paths)
    git("commit", "-qm", "literal Ruby paths")
    revisions = [ baseline_revision, git("rev-parse", "HEAD") ]

    paths.each do |path|
      expect(Paid::RspecImpact::RubyInputs.fallback_reason(root: root, revisions: revisions, paths: [ path ])).to eq("constant_defining_ruby_input"), path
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
  it "does not publish after main diverges from the trusted evaluator" do
    moved = git("commit-tree", "#{sha}^{tree}", "-m", "unrelated main")
    client.define_singleton_method(:head) { |_branch| moved }
    expect { baseline.publish(sha: sha, directory: File.join(directory, "unverified"), publisher: { "id" => 100, "run_attempt" => 1 }) }
      .to raise_error(Paid::RspecImpact::Unavailable, "producer_not_on_main")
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
    files = { "manifest.json" => "{}" }
    files["manifest.copy"] = "{}" if kind == "duplicate"
    files["dir/other.json"] = "{}" if kind == "backslash"
    zip(archive, files)
    bytes = File.binread(archive)
    central = bytes.index("PK\x01\x02".b)
    # Patch the central directory after writing so RubyZip cannot normalize
    # the invalid metadata or replace a duplicate while building the fixture.
    case kind
    when "symlink"
      bytes[central + 38, 4] = [ 0o120777 << 16 ].pack("V")
    when "duplicate"
      bytes.gsub!("manifest.copy", "manifest.json")
    when "oversized"
      bytes[central + 24, 4] = [ Paid::RspecImpact::LIMIT + 1 ].pack("V")
    when "backslash"
      bytes.gsub!("dir/other.json") { "dir\\other.json" }
    when "bad_crc"
      bytes[central + 16, 4] = [ 0 ].pack("V")
    when "too_many_entries"
      end_record = bytes.rindex("PK\x05\x06".b)
      bytes[end_record + 8, 4] = [ 10_001, 10_001 ].pack("vv")
    when "truncated"
      bytes = bytes.byteslice(0, central)
    end
    File.binwrite(archive, bytes)
    archive
  end

  %w[symlink duplicate oversized backslash bad_crc too_many_entries truncated].each do |kind|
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
