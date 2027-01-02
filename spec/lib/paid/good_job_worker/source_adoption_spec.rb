# frozen_string_literal: true

require "rails_helper"
require "json"
require "digest"
require "tmpdir"
require "timeout"
require "open3"
require "fileutils"
require_relative "../../../../lib/paid/good_job_worker/source_adoption"
require_relative "../../../fixtures/good_job_source_adoption"

RSpec.describe Paid::GoodJobWorker::SourceAdoption do
  self.use_transactional_tests = false

  # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
  let(:workspace) { Dir.mktmpdir("goodjob-adoption") }
  let(:source) { File.join(workspace, "tmp/dev-worker-generations", "a" * 32, "source") }
  let(:journal) { File.join(workspace, "tmp/dev-worker-generations/current.json") }
  let(:revision) { IO.popen([ "git", "-C", source, "rev-parse", "HEAD" ], &:read).strip }
  let(:capsule) { instance_double(GoodJob::Capsule, shutdown: nil, shutdown?: false) }
  let(:receipt) { { "database" => "current-db-identity", "queues" => "default:1;low_priority:1", "max_threads" => 2 } }
  let(:preflight) { ->(_target) { receipt } }
  let(:replacements) { [] }
  let(:adoption) do
    described_class.new(workspace: workspace, capsule:, current: receipt,
      source: File.join(workspace, "primary"), preflight:,
      replace: ->(target, expected) { replacements << [ target, expected ] })
  end

  before do
    FileUtils.mkdir_p(File.join(source, "lib/paid/good_job_worker"))
    File.write(File.join(source, "lib/paid/good_job_worker/source_adoption.rb"), "# fixture\n")
    system("git", "init", "-q", source, exception: true)
    system("git", "-C", source, "add", "lib/paid/good_job_worker/source_adoption.rb", exception: true)
    system("git", "-C", source, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
      "commit", "-qm", "fixture", exception: true)
    write_journal
  end

  after { FileUtils.remove_entry(workspace) }


  it "waits for native shutdown acknowledgement before replacing the process image" do
    expect(adoption.poll).to eq(:draining)
    expect(capsule).to have_received(:shutdown).with(timeout: nil).once
    3.times { expect(adoption.poll).to eq(:draining) }
    expect(replacements).to be_empty
    allow(capsule).to receive(:shutdown?).and_return(true)
    expect(adoption.poll).to eq(:replaced)
    expect(replacements.dig(0, 0, "source")).to eq(source)
    expect(replacements.dig(0, 1)).to eq(receipt)
  end

  it "leaves the working owner fetching when the preflight database or limits differ" do
    receipt["max_threads"] = 3
    other = { **receipt, "max_threads" => 8 }
    rejecting = described_class.new(workspace: workspace, capsule:, current: receipt,
      source: "primary", preflight: ->(_target) { other }, replace: ->(*) { raise "replaced" })
    expect(rejecting.poll).to eq(:unavailable)
    expect(capsule).not_to have_received(:shutdown)
  end

  it "backs off a failed preflight while the original worker continues serving" do
    calls = 0
    rejecting = described_class.new(workspace:, capsule:, current: receipt, source: "primary",
      preflight: ->(_target) { calls += 1; nil }, replace: ->(*) { raise "replaced" })
    3.times { expect(rejecting.poll).to eq(:unavailable) }
    expect(calls).to eq(1)
    expect(capsule).not_to have_received(:shutdown)
  end

  it "retains the pinned drain when updater observation ends or the journal advances" do
    adoption.poll
    write_journal(phase: "handoff")
    expect(adoption.poll).to eq(:draining)
    expect(capsule).to have_received(:shutdown).once
    allow(capsule).to receive(:shutdown?).and_return(true)
    expect(adoption.poll).to eq(:replaced)
  end

  it "refuses mutated target source after admitted jobs finish" do
    adoption.poll
    File.write(File.join(source, "lib/paid/good_job_worker/source_adoption.rb"), "changed\n")
    allow(capsule).to receive(:shutdown?).and_return(true)
    expect(adoption.poll).to eq(:unavailable)
    expect(adoption).to be_draining
    expect(replacements).to be_empty
  end

  it "rejects malformed or unowned journal inputs without draining" do
    File.write(journal, "{broken")
    expect(adoption.poll).to eq(:unavailable)
    write_journal
    File.chmod(0o666, journal)
    expect(adoption.poll).to eq(:unavailable)
    expect(capsule).not_to have_received(:shutdown)
  end

  it "ignores incomplete handoffs and a generation already loaded by this process" do
    write_journal(phase: "handoff")
    expect(adoption.poll).to eq(:serving)
    write_journal
    current = described_class.new(workspace: workspace, source: source, capsule:,
      current: receipt, preflight:, replace: ->(*) { raise "replaced" })
    expect(current.poll).to eq(:serving)
    expect(capsule).not_to have_received(:shutdown)
  end

  it "rejects a symlinked generation source and missing protocol before preflight" do
    FileUtils.rm_r(source)
    external = File.join(workspace, "elsewhere")
    FileUtils.mkdir_p(external)
    File.symlink(external, source)
    expect(adoption.poll).to eq(:unavailable)
    expect(capsule).not_to have_received(:shutdown)
  end


  it "loads the installed bundle before activating adoption helper dependencies in a fresh Ruby process" do
    root = File.expand_path("../../../..", __dir__)
    FileUtils.mkdir_p([ File.join(source, "bin"), File.join(source, "config"), File.join(source, "app") ])
    File.write(File.join(source, "config/boot.rb"), "require #{File.join(root, 'config/boot').inspect}\n")
    File.symlink(File.join(root, "app/services"), File.join(source, "app/services"))
    helper = File.join(source, "lib/paid/good_job_worker/source_adoption.rb")
    File.unlink(helper)
    File.symlink(File.join(root, "lib/paid/good_job_worker/source_adoption.rb"), helper)
    prefix = File.read(File.join(root, "bin/jobs")).split('require_relative "../config/environment"').first
    File.write(File.join(source, "bin/jobs"), prefix + "\nrequire_relative '../config/boot'\nputs 'boot_ok'\n")
    environment = described_class::BUNDLE_KEYS.to_h { |key| [ key, nil ] }
    output, error, status = Open3.capture3(environment, RbConfig.ruby, "bin/jobs", chdir: source)
    expect(status.success?).to be(true), error
    expect(output).to include("boot_ok")
  end

  context "when the parent environment pins another checkout's lockfile" do
    before do
      revisions = dependency_revisions
      checkout_targeting(parent, revisions.first)
      checkout_targeting(source, revisions.last)
      prepare_target_worker
    end

    def parent
      File.join(workspace, "primary")
    end

    def parent_lockfile
      File.join(parent, "Gemfile.lock")
    end

    def expected
      { **receipt, "database_name" => "paid_development", "cable_database_name" => "paid_cable" }
    end

    def target
      { "source" => source, "revision" => revision }
    end

    # @spec DEVELOPMENT-ENVIRONMENT-UPDATE-021
    it "pairs the target Gemfile and lockfile in the preflight and replacement children" do
      unchanged = checkout_digest(parent, source)
      output, error, status = Open3.capture3(parent_environment, RbConfig.ruby, preflight_parent,
        unsetenv_others: true)
      expect(status.success?).to be(true), error
      expect(JSON.parse(output)).to eq(expected)
      expect(child_record("parent-environment.json").fetch("BUNDLE_LOCKFILE")).to eq(parent_lockfile)
      paired = { "gemfile" => File.join(source, "Gemfile"), "lockfile" => File.join(source, "Gemfile.lock"),
        "dependency" => "second", "error" => nil }
      expect(child_record("preflight-record.json")).to eq(paired)
      _out, error, status = Open3.capture3(parent_environment, RbConfig.ruby, replacement_runner,
        unsetenv_others: true)
      expect(status.success?).to be(true), error
      expect(child_record("replacement-record.json")).to eq(paired)
      expect(checkout_digest(parent, source)).to eq(unchanged)
    end
  end

  context "with native GoodJob capsules" do
    let(:native) { GoodJobSourceAdoptionFixture.new(workspace:, receipt:) }

    after { native.close }

    it "preserves active work and lets only the replacement claim the unchanged queued job" do
      expect(Timeout.timeout(10) { native.started.pop }).to eq(native.first.job_id)
      expect(native.adoption.poll).to eq(:draining)
      sleep 0.1
      expect(native.owner).not_to be_shutdown
      expect(native.started).to be_empty
      expect(native.queued_attributes).to eq(native.queued_before)
      native.release << true
      native.wait_for_old_shutdown
      expect(native.adoption.poll).to eq(:replaced)
      expect(Timeout.timeout(10) { native.started.pop }).to eq(native.second.job_id)
      native.wait_for_second_completion
      expect(GoodJob::Job.where(id: native.job_ids).pluck(:error)).to eq([ nil, nil ])
      expect(GoodJob::Execution.where(active_job_id: native.job_ids).count).to eq(2)
    end
  end

  def write_journal(phase: "adopted")
    File.write(journal, JSON.generate(phase:, generation: "a" * 32, target: revision, source: source))
    File.chmod(0o600, journal)
  end

  def dependency_revisions
    directory = File.join(workspace, "dependency")
    library = File.join(directory, "lib/adoption_dependency.rb")
    FileUtils.mkdir_p(File.dirname(library))
    File.write(File.join(directory, "adoption_dependency.gemspec"), <<~GEMSPEC)
      Gem::Specification.new do |specification|
        specification.name = "adoption_dependency"
        specification.version = "1.0.0"
        specification.author = "Fixture"
        specification.summary = "fixture"
        specification.files = ["lib/adoption_dependency.rb"]
        specification.required_ruby_version = ">= 2.0"
      end
    GEMSPEC
    system("git", "init", "-q", directory, exception: true)
    system("git", "-C", directory, "add", "adoption_dependency.gemspec", exception: true)
    %w[first second].map do |revision|
      File.write(library, %(ADOPTION_DEPENDENCY_REVISION = #{revision.inspect}\n))
      system("git", "-C", directory, "add", "lib/adoption_dependency.rb", exception: true)
      system("git", "-C", directory, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
        "commit", "-qm", revision, exception: true)
      IO.popen([ "git", "-C", directory, "rev-parse", "HEAD" ], &:read).strip
    end
  end

  def checkout_targeting(directory, revision)
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, "Gemfile"),
      %(gem "adoption_dependency", git: #{File.join(workspace, "dependency").inspect}, ref: #{revision.inspect}\n))
    lock_bundle(directory)
  end

  def prepare_target_worker
    FileUtils.mkdir_p(File.join(source, "bin"))
    bundler_lib = File.join(Gem::Specification.find_by_name("bundler").full_gem_path, "lib")
    File.write(File.join(source, "bin/jobs"), <<~RUBY)
      require "json"
      dependency = error = nil
      begin
        $LOAD_PATH.unshift(#{bundler_lib.inspect})
        require "bundler/setup"
        require "adoption_dependency"
        dependency = ADOPTION_DEPENDENCY_REVISION
      rescue StandardError => exception
        error = exception.class.name
      end
      record = { "gemfile" => ENV["BUNDLE_GEMFILE"], "lockfile" => ENV["BUNDLE_LOCKFILE"],
        "dependency" => dependency, "error" => error }
      name = ARGV.include?("--adoption-preflight") ? "preflight-record.json" : "replacement-record.json"
      File.write(File.join(ENV.fetch("PAID_DEV_UPDATE_WORKSPACE"), name), JSON.generate(record))
      exit(dependency ? 0 : 1)
    RUBY
  end

  def lock_bundle(directory)
    environment = described_class::BUNDLE_KEYS.to_h { |key| [ key, nil ] }
      .merge("BUNDLE_FROZEN" => nil, "BUNDLE_DEPLOYMENT" => nil, "BUNDLER_VERSION" => Bundler::VERSION,
        "BUNDLE_GEMFILE" => File.join(directory, "Gemfile"), "BUNDLE_PATH" => File.join(workspace, "bundle"),
        "BUNDLE_APP_CONFIG" => File.join(workspace, "bundle-config"))
    _out, error, status = Open3.capture3(environment, "bundle", "lock", chdir: directory)
    raise "bundle lock failed in #{directory}: #{error}" unless status.success?
  end

  def parent_environment
    { "BUNDLE_LOCKFILE" => parent_lockfile, "BUNDLE_FROZEN" => "true",
      "BUNDLE_PATH" => File.join(workspace, "bundle"),
      "BUNDLE_APP_CONFIG" => File.join(workspace, "bundle-config"),
      "PATH" => ENV.fetch("PATH"), "HOME" => ENV.fetch("HOME") }
  end

  def preflight_parent
    probe = File.join(workspace, "preflight_parent.rb")
    File.write(probe, <<~RUBY)
      require "json"
      require #{File.expand_path("../../../../lib/paid/good_job_worker/source_adoption", __dir__).inspect}
      result = Paid::GoodJobWorker::SourceAdoption.preflight(#{target.inspect},
        current: #{expected.inspect}, workspace: #{workspace.inspect})
      File.write(#{File.join(workspace, "parent-environment.json").inspect},
        JSON.generate(ENV.to_h.slice("BUNDLE_LOCKFILE", "BUNDLE_FROZEN", "BUNDLE_PATH", "BUNDLE_APP_CONFIG")))
      puts JSON.generate(result)
    RUBY
    probe
  end

  def replacement_runner
    runner = File.join(workspace, "replacement_runner.rb")
    File.write(runner, <<~RUBY)
      require #{File.expand_path("../../../../lib/paid/good_job_worker/source_adoption", __dir__).inspect}
      Paid::GoodJobWorker::SourceAdoption.replace_process(#{target.inspect},
        expected: #{expected.inspect}, workspace: #{workspace.inspect})
    RUBY
    runner
  end

  def child_record(name)
    JSON.parse(File.read(File.join(workspace, name)))
  end

  def checkout_digest(*directories)
    directories.flat_map { |directory| Dir[File.join(directory, "**", "*")] }
      .select { |path| File.file?(path) }.sort
      .to_h { |path| [ path, Digest::SHA256.file(path).hexdigest ] }
  end
end
