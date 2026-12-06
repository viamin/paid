# frozen_string_literal: true

module NativeQueueSpecHelpers
  def native_dispatch_id(run, host: "local")
    return unless run.native_queue_run?

    TechnicalPrerequisites::ExecutionAdmission.dispatch(agent_run: run, host:) if run.reload.status == "queued"
    run.external_metadata.dig(TechnicalPrerequisites::ExecutionAdmission::DISPATCH_KEY, "id")
  end
end
