# frozen_string_literal: true

module ReviewDependencyImages
  # @spec CONTAINER-RUNTIME-068 CONTAINER-RUNTIME-081
  class RecoverCheckout
    def self.call(...) = new(...).call

    def initialize(run:, rejected_selection: nil, rejected_container_id: nil)
      @run = run
      @rejected_selection = rejected_selection
      @rejected_container_id = rejected_container_id
    end

    def call
      return false unless checkpoint || @rejected_selection

      AgentRun.connection_pool.with_connection do |connection|
        key = "paid:prepared-review-checkout-fallback:#{@run.id}"
        locked = connection.uncached { connection.select_value(AgentRun.sanitize_sql_array([ "SELECT pg_try_advisory_lock(hashtextextended(?, 0))", key ])) }
        raise Containers::Provision::ProvisionError, "Prepared checkout recovery is already active" unless locked

        @run.reload
        admit_fallback! unless checkpoint
        return false unless checkpoint

        verify_pending_recovery!
        return true if checkpoint["replacement_container_id"] == @run.container_id && @run.container_id.present?

        if @run.container_id.blank? || @run.container_id == checkpoint.fetch("rejected_container_id")
          result = @run.provision_execution_environment(restart_provisioning_cycle: true, container_host: checkpoint.fetch("container_host"))
          raise Containers::Provision::ProvisionError, "Ordinary review environment replacement failed" unless result&.success?
        end

        @run.with_lock do
          verify_pending_recovery!
          raise Selection::UnavailableError, "Rejected prepared environment was not replaced" if @run.container_id.blank? || @run.container_id == checkpoint.fetch("rejected_container_id")
          raise Selection::UnavailableError, "Review replacement host changed" unless @run.container_host == checkpoint.fetch("container_host")

          state = @run.external_metadata.fetch(AutomaticSelection::KEY)
          @run.update!(external_metadata: @run.external_metadata.merge(AutomaticSelection::KEY => state.merge(
            "checkout_fallback" => checkpoint.merge("replacement_container_id" => @run.container_id)
          )))
        end
        true
      ensure
        connection.execute(AgentRun.sanitize_sql_array([ "SELECT pg_advisory_unlock(hashtextextended(?, 0))", key ])) if locked
      end
    end

    private

    def checkpoint
      state = @run.external_metadata.to_h[AutomaticSelection::KEY]
      state["checkout_fallback"] if state.is_a?(Hash) && state["version"] == 1 && state["status"] == "fallback" && state["reason"] == "checkout_verification_failed"
    end

    def before_execution?
      @run.goal == "review" && @run.trigger_type == "automatic" && @run.source_pull_request_number.present? &&
        @run.running? && @run.started_at.blank? && @run.review_posted_at.blank? &&
        !@run.agent_run_phases.where(phase_key: "run_agent").exists?
    end

    def admit_fallback!
      @run.with_lock do
        return unless before_execution? && @run.worktree_path == "/workspace"
        return unless @rejected_selection.is_a?(Hash) && @rejected_selection["selection_mode"] == "automatic"
        return unless @run.external_metadata[Selection::KEY] == @rejected_selection && @run.container_id.present? && @run.container_id == @rejected_container_id
        return unless @run.container_host.present? && @run.expected_remote_head_sha.to_s.match?(/\A[0-9a-f]{40}\z/)

        state = @run.external_metadata.to_h[AutomaticSelection::KEY]
        return unless state.is_a?(Hash) && state["version"] == 1 && state["status"] == "selected"

        @run.update!(external_metadata: @run.external_metadata.except(Selection::KEY).merge(
          AutomaticSelection::KEY => state.merge("status" => "fallback", "reason" => "checkout_verification_failed",
            "checkout_fallback" => { "rejected_container_id" => @run.container_id, "container_host" => @run.container_host, "head_sha" => @run.expected_remote_head_sha })
        ))
      end
    end

    def verify_pending_recovery!
      unless before_execution? && @run.worktree_path == "/workspace" && @run.external_metadata[Selection::KEY].blank? && @run.expected_remote_head_sha == checkpoint.fetch("head_sha")
        raise Selection::UnavailableError, "Prepared checkout recovery authority changed"
      end
      if checkpoint["replacement_container_id"].present? && (@run.container_id != checkpoint["replacement_container_id"] || @run.container_host != checkpoint["container_host"])
        raise Selection::UnavailableError, "Ordinary review replacement identity changed"
      end
    end
  end
end
