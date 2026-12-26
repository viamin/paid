# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "open3"
require "rbconfig"
require_relative "../../bin/lib/worker_admission"

module WorkerAdmissionControllerHelpers
  Admission = Paid::WorkerAdmission
  attr_reader :root, :paths, :live, :expected
  TARGET = "b" * 40
  ORIGINAL = "a" * 40
  SCRIPT = File.expand_path("../../bin/lib/worker_admission.rb", __dir__)

  def setup_cohort
    @root = Dir.mktmpdir("admission")
    @paths = %w[agent poll].to_h { |role| [ role, File.join(@root, role) ] }
    @live = { 11 => 101, 12 => 102 }
    @expected = { "agent" => identity(11), "poll" => identity(12) }
    @drains = []
    @permits = []
    @expected.each { |role, worker| marker(role, worker.fetch("pid")) }
  end

  def cleanup_cohort
    @drains.each(&:close)
    @permits.each { |permit| permit.close unless permit.closed? }
    FileUtils.remove_entry(@root)
  end

  def identity(pid)
    { "pid" => pid, "start_ticks" => @live.fetch(pid) }
  end

  def marker(role, pid, revision: ORIGINAL, roles: [ role ])
    profile = Admission::PROFILE_FIELDS.to_h { |key| [ key, 4 ] }
    admission = {
      "protocol" => 1, "scope" => Admission::SCOPE, "pid" => pid,
      "process_start_ticks" => @live.fetch(pid), "workspace" => @root,
      "revision" => revision, "boot_id" => SecureRandom.uuid,
      "profiles" => roles.to_h { |name| [ name, profile ] }
    }
    write_json(@paths.fetch(role), "pid" => pid, "revision" => revision, "admission" => admission)
  end

  def read_json(path) = Admission.read_json(path)
  def write_json(path, value) = Admission.write_json(path, value)
  def requests = @paths.values.uniq.map { |path| Admission.request_path(path) }

  def drain(stopped: false, gates: nil)
    ticks = ->(pid) { @live.fetch(pid) { raise Errno::ESRCH } }
    reader = ->(pid) { { "start_ticks" => ticks.call(pid), "workspace" => @root } }
    controller = Admission::Drain.new(@root, @paths, TARGET, stopped ? {} : @expected,
      identity_reader: reader, original_process_reader: ticks, stopped: stopped, gate_paths: gates)
    @drains << controller
    controller
  end

  def replace(role, pid, revision: TARGET, retain: false)
    old = @expected.fetch(role).fetch("pid")
    @live[pid] = pid + 200
    @expected[role] = identity(pid)
    marker(role, pid, revision: revision)
    @live.delete(old) unless retain || @expected.values.any? { |worker| worker["pid"] == old }
  end

  def replace_both
    replace("agent", 21)
    replace("poll", 22)
  end

  def reserve(role)
    permit = File.open(Admission.lock_path(@paths.fetch(role)), File::RDWR | File::CREAT, 0o600)
    raise "fixture lock unavailable" unless permit.flock(File::LOCK_SH | File::LOCK_NB)

    @permits << permit
    permit
  end

  def acknowledged
    controller = drain
    controller.acquire(1)
    controller
  end

  def interrupted
    controller = acknowledged
    controller.close
    controller
  end

  def command
    args = [ RbConfig.ruby, SCRIPT, "--workspace", @root, "--target-revision", TARGET, "--timeout", "1" ]
    @paths.each do |role, path|
      worker = @expected.fetch(role)
      args.concat([ "--role", "#{role}=#{path}", "--process", "#{role}=#{worker.fetch('pid')}:#{worker.fetch('start_ticks')}" ])
    end
    args
  end
end
