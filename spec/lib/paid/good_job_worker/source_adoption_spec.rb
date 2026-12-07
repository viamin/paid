# frozen_string_literal: true

require "rails_helper"
require "json"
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
end
