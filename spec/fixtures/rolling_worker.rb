# frozen_string_literal: true

require "digest"
require ENV.fetch("ADMISSION_LIBRARY")

admission = Paid::WorkerAdmission
role = ENV.fetch("TEMPORAL_WORKER_MODE")
marker = ENV.fetch("MARKER")
pool = ENV.fetch("POOL")
revision = ENV.fetch("REVISION")
original = ENV.fetch("GENERATION") == "old"
profiles = { role => admission::PROFILE_FIELDS.to_h { |key| [ key, 2 ] } }
worker = admission.boot_identity(workspace: Dir.pwd, revision:, profiles:, readiness_file: marker, slot_pool_directory: pool,
  slot_pool_identity: JSON.parse(ENV.fetch("POOL_IDENTITY")), service_identity: "b" * 64,
  deployment_revision: "development:#{revision}:#{Digest::SHA256.hexdigest('')}")

File.open(admission.lock_path(marker), "r+") do |gate|
  File.open(File.join(pool, "#{role}-activity-0.lock"), "r+") do |lease|
    gate.flock(File::LOCK_SH) if original && (role == "agent" || ENV["HOLD_BOTH"] == "1")
    lease.flock(File::LOCK_EX) if original && role == "agent"
    unless original
      admission.write_json(admission.request_path(marker), "kind" => "standby", "boot_id" => worker.fetch("boot_id"))
    end
    admission.write_json(marker, "pid" => Process.pid, "revision" => revision, "admission" => worker)
    loop do
      gate.flock(File::LOCK_UN) if File.exist?("release") || (role == "agent" && File.exist?("release-agent"))
      sleep 0.01
    end
  end
end
