# frozen_string_literal: true

# @spec AUTO-MERGE-015
ActiveSupport.on_load(:good_job_process) do
  before_save do
    next unless state.is_a?(Hash)

    snapshot = state.stringify_keys
    next unless snapshot["pid"] == ::Process.pid && snapshot["hostname"] == ::Socket.gethostname
    next unless GoodJob::Capsule.instances.any? { |capsule| capsule.tracker.process_id == id }

    self.state = snapshot.merge(
      ConflictRepairs::ScopeRecoveryConsumers::CAPABILITY_KEY => ConflictRepairs::ScopeRecoveryConsumers.capability
    )
  end
end
