# frozen_string_literal: true

# Presents the explicit next step after a Runner Login. A login saves an
# account credential; it never creates a user runner on its own.
module RunnerLoginSetupOffer
  private

  # @spec RUNNER-PROVISIONING-003 RUNNER-PROVISIONING-004
  def load_runner_setup_offer(session)
    @connected_runner_credential = session.runner_credential
    @compatible_subscription_runner = current_user.runners.kept_only.subscription
      .find_by(runner_key: session.target_runner_key)
  end
end
