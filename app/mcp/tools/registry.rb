# frozen_string_literal: true

module Tools
  module Registry
    TOOL_CLASSES = [
      "Tools::ListProjects",
      "Tools::GetOnboardingStatus",
      "Tools::ListRunners",
      "Tools::GetAccountCapabilities",
      "Tools::GetProductDocs",
      "Tools::GetProject",
      "Tools::GetProjectDelegation",
      "Tools::GetProjectAutomationPhases",
      "Tools::GetProjectIssues",
      "Tools::GetProjectPullRequests",
      "Tools::UpdateProjectSettings",
      "Tools::RevokeContinuationGrant",
      "Tools::ExtendContinuationGrant",
      "Tools::UpdateIssueControlState",
      "Tools::UpdateTechnicalMergeBlocker",
      "Tools::TriggerAgentRun",
      "Tools::ManageReviewDependencyImage",
      "Tools::GetReviewDependencyImages",
      "Tools::StartMaintenanceRun",
      "Tools::TriggerReadinessBootstrap",
      "Tools::RequestIssueContinuation",
      "Tools::PrioritizeCodingRetry",
      "Tools::PrioritizeFirstImplementation",
      "Tools::RequestAcceptanceAudit",
      "Tools::RequestLayeredVerificationAudit",
      "Tools::ManageSharedDeliveryEvidence",
      "Tools::ManageDesignDelivery",
      "Tools::RecordOperatorAcceptanceReport",
      "Tools::ListLayeredVerificationReviewPackages",
      "Tools::GetLayeredVerificationReviewPackage",
      "Tools::ApproveLayeredVerificationReviewPackage",
      "Tools::ResolveVerifiedLayeredVerificationFinding",
      "Tools::StartCycleAnalysis",
      "Tools::RepairCycleAnalysis",
      "Tools::ResolveIssueCloseout",
      "Tools::ResolveReopenReview",
      "Tools::GetAgentRun",
      "Tools::ListAgentRuns",
      "Tools::CancelAgentRun",
      "Tools::RetrySourceClosure",
      "Tools::ReassessConflictRepairScope",
      "Tools::ManageFeatureIntent",
      "Tools::PublishHeldIssue",
      "Tools::CloneProject",
      "Tools::RecordChangeIntent",
      "Tools::GetInboxChatContext",
      "Tools::ListInboxEntries",
      "Tools::GetInboxEntry",
      "Tools::GetIssueDetails",
      "Tools::GetPullRequestDetails",
      "Tools::SubmitClarifyingAnswers",
      "Tools::SaveClarifyingAnswer",
      "Tools::StartChatInvestigation",
      "Tools::CancelChatInvestigation",
      "Tools::PresentChatDiagram",
      "Tools::ListExplicitPreferences",
      "Tools::SaveExplicitPreference",
      "Tools::RecordOutcomeFeedback",
      "Tools::WithdrawOutcomeFeedback",
      "Tools::ChallengeFacetAssessment",
      "Tools::DeleteExplicitPreference",
      "Tools::CreateIssue",
      "Tools::EditIssue",
      "Tools::SetLabels",
      "Tools::SearchCode",
      "Tools::SearchIssues",
      "Tools::SearchIntents",
      "Tools::ReadRepoFile",
      "Tools::ListRepoTree",
      "Tools::GrepRepo",
      "Tools::GrepWorkspace",
      "Tools::WriteRepoFile",
      "Tools::ApplyPatch",
      "Tools::GitDiff",
      "Tools::GitStatus",
      "Tools::GitBranchCreate",
      "Tools::ProposePullRequest",
      "Tools::RunShell",
      "Tools::GetIntent",
      "Tools::KnowledgeMap",
      "Tools::KnowledgeBrowse",
      "Tools::KnowledgeSearch",
      "Tools::KnowledgeGet",
      "Tools::ListAccountMemberships",
      "Tools::InviteAccountMember",
      "Tools::UpdateAccountMembership",
      "Tools::RemoveAccountMembership",
      "Tools::GetUserSettings",
      "Tools::UpdateUserSettings",
      "Tools::GetTenantSettings",
      "Tools::UpdateTenantSettings",
      "Tools::ListConfigurationProfiles",
      "Tools::PlanConfigurationProfile",
      "Tools::ApplyConfigurationProfile",
      "Tools::ListProviderApiKeys",
      "Tools::CreateProviderApiKey",
      "Tools::CreateRunner",
      "Tools::CreateTrackerConfiguration",
      "Tools::CreateProject",
      "Tools::CompleteOnboardingStep",
      "Tools::UpdateProviderApiKey",
      "Tools::RemoveProviderApiKey",
      "Tools::ListMcpServerDefinitions",
      "Tools::CreateMcpServerDefinition",
      "Tools::UpdateMcpServerDefinition",
      "Tools::RemoveMcpServerDefinition",
      "Tools::VerifyAppleProject",
      "Tools::GetAppleVerification",
      "Tools::CaptureAppleScreenshot",
      "Tools::StopAppleVerification"
    ].freeze

    class << self
      def tools_for(session:, user:)
        available_chat_tool_classes_for(user:, session:) +
          operator_chat_tool_classes_for(user:, session:)
      end

      def dispatch(name:, arguments:, user:, session:, agent_run: nil)
        dispatch_via_registry(
          registry_for(name),
          name:,
          arguments:,
          user:,
          session:,
          agent_run:
        )
      end

      def dispatch_read_only(name:, arguments:, user:, session:, agent_run: nil)
        tool_class = dispatchable_read_only_tools_for(session:, user:).find { |klass| klass.tool_name == name }
        raise ArgumentError, "Unknown tool: #{name}" unless tool_class
        raise ArgumentError, "Tool arguments must be a JSON object" unless arguments.is_a?(Hash)

        instantiate_tool(tool_class, user:, session:, agent_run:).dispatch(**arguments.symbolize_keys)
      end

      def find(name)
        tool_hash[name] || OperatorTools::Registry.find(name)
      end

      def definitions_for(user:)
        definitions_for_classes(available_tool_classes_for(user:)) +
          OperatorTools::Registry.definitions_for(user:)
      end

      def read_only_definitions_for(user:)
        definitions_for_classes(read_only_tool_classes_for(user:)) +
          OperatorTools::Registry.read_only_definitions_for(user:)
      end

      def mcp_definitions_for(user:, session: nil, agent_run: nil)
        mcp_tools_for(session:, user:, agent_run:).map do |klass|
          mcp_definition_for(klass, session:)
        end
      end

      # Tools advertised to the chat agent loop. Includes write tools so the
      # model can *propose* them, but strips the per-tool `confirmed` argument
      # so confirmation always originates from the human approver, never the
      # model itself. See RDR-028.
      def chat_definitions_for(user:, session: nil)
        # @spec CHAT-API-003
        # @spec CHAT-API-013
        tools_for(session:, user:).map { |klass| chat_definition_for(klass, session:) }
      end

      def dispatch_mcp(name:, arguments:, user:, session:, agent_run: nil)
        ensure_mcp_container_ready(name:, session:)
        return mcp_container_unavailable(name:, session:) if container_tool_unready?(name:, session:)

        dispatch_via_registry(
          registry_for(name),
          name:,
          arguments:,
          user:,
          session:,
          agent_run:,
          mcp: true
        )
      end

      def write_tool?(name)
        find(name)&.write_operation? ? true : false
      end

      def requires_container?(name)
        find(name)&.requires_container? ? true : false
      end

      def post_dispatch_confirmation?(name)
        find(name)&.confirmation_mode == :post_dispatch
      end

      # Whether the per-session auto-approve toggle may dispatch this tool
      # without a manual confirmation. Delegates to each tool's own
      # +auto_approve_eligible?+ declaration (issue #3270).
      # @spec CHAT-TOOL-CONFIRMATION-002
      def auto_approve_eligible?(name)
        find(name)&.auto_approve_eligible? ? true : false
      end

      def resolve_confirmation(name:, decision:, pending_result:, user:, session:)
        registry = registry_for(name)
        raise ArgumentError, "Unknown tool: #{name}" unless registry

        registry.resolve_confirmation(name:, decision:, pending_result:, user:, session:)
      end

      def all
        tool_hash.values + OperatorTools::Registry.all
      end

      private

      def tool_hash
        @tool_hash ||= TOOL_CLASSES.each_with_object({}) do |class_name, hash|
          klass = class_name.constantize
          hash[klass.tool_name] = klass
        end
      end

      def tool_available_to?(klass, user:)
        klass.available_to?(user:)
      end

      def available_tool_classes_for(user:)
        tool_hash.values.select { |klass| tool_available_to?(klass, user:) }
      end

      def available_chat_tool_classes_for(user:, session:)
        tool_hash.values.select { |klass| klass.available_for_chat?(user:, session:) }
      end

      def operator_chat_tool_classes_for(user:, session:)
        OperatorTools::Registry.all.select { |klass| klass.available_for_chat?(user:, session:) }
      end

      def read_only_tool_classes_for(user:)
        available_tool_classes_for(user:).reject(&:write_operation?)
      end

      def read_only_tools_for(session:, user:)
        tools_for(session:, user:).reject(&:write_operation?)
      end

      def mcp_tools_for(session:, user:, agent_run:)
        tools_for(session:, user:).select do |klass|
          klass.mcp_available? && (!klass.requires_agent_run? || agent_run.present?)
        end
      end

      def dispatchable_read_only_tools_for(session:, user:)
        (read_only_tool_classes_for(user:) + read_only_tools_for(session:, user:)).uniq
      end

      def definitions_for_classes(tool_classes)
        tool_classes.map(&:definition)
      end

      def mcp_definition_for(klass, session:)
        definition = klass.definition
        return definition unless mcp_container_unavailable_definition?(klass:, session:)

        definition.merge(
          annotations: {
            temporaryUnavailable: true,
            availability: {
              type: "container_capability",
              state: session.container_capability,
              retryable: session.container_capability.in?(%w[pending provisioning]),
              message: Containers::CapabilityMessages.unavailable_for(session.container_capability),
              expectedBehavior: mcp_expected_behavior(session.container_capability)
            }
          }
        )
      end

      def chat_definition_for(klass, session:)
        definition = klass.definition.merge(description: klass.description_for(session:))
        return definition unless klass.write_operation?

        schema = definition[:inputSchema]
        return definition unless schema.is_a?(Hash)

        stripped_schema = schema.deep_dup
        stripped_schema[:properties]&.delete(:confirmed)
        stripped_schema[:required] = Array(stripped_schema[:required]).reject { |field| field.to_s == "confirmed" }

        definition.merge(inputSchema: stripped_schema)
      end

      def registry_for(name)
        return self if tool_hash.key?(name)
        return OperatorTools::Registry if OperatorTools::Registry.find(name)

        nil
      end

      def dispatch_via_registry(registry, name:, arguments:, user:, session:, agent_run: nil, mcp: false)
        raise ArgumentError, "Unknown tool: #{name}" unless registry

        if mcp
          return dispatch_own_mcp(name:, arguments:, user:, session:, agent_run:) if registry == self

          return registry.dispatch_read_only(name:, arguments:, user:, session:)
        end

        registry == self ? dispatch_own(name:, arguments:, user:, session:, agent_run:) : registry.dispatch(name:, arguments:, user:, session:)
      end

      def dispatch_own(name:, arguments:, user:, session:, agent_run: nil)
        tool_class = tool_hash[name]
        raise ArgumentError, "Unknown tool: #{name}" unless tool_class
        raise ArgumentError, "Tool arguments must be a JSON object" unless arguments.is_a?(Hash)

        instantiate_tool(tool_class, user:, session:, agent_run:).dispatch(**arguments.symbolize_keys)
      end

      def dispatch_own_read_only(name:, arguments:, user:, session:, agent_run: nil)
        tool_class = read_only_tools_for(session:, user:).find { |klass| klass.tool_name == name }
        raise ArgumentError, "Unknown tool: #{name}" unless tool_class
        raise ArgumentError, "Tool arguments must be a JSON object" unless arguments.is_a?(Hash)

        instantiate_tool(tool_class, user:, session:, agent_run:).dispatch(**arguments.symbolize_keys)
      end

      def dispatch_own_mcp(name:, arguments:, user:, session:, agent_run:)
        tool_class = mcp_tools_for(session:, user:, agent_run:).find { |klass| klass.tool_name == name }
        raise ArgumentError, "Unknown tool: #{name}" unless tool_class
        raise ArgumentError, "Tool arguments must be a JSON object" unless arguments.is_a?(Hash)

        instantiate_tool(tool_class, user:, session:, agent_run:).dispatch(**arguments.symbolize_keys)
      end

      def instantiate_tool(tool_class, user:, session:, agent_run:)
        return tool_class.new(user:, session:) unless agent_run

        tool_class.new(user:, session:, agent_run:)
      end

      def container_tool_unready?(name:, session:)
        requires_container?(name) && !session&.container_ready?
      end

      # Provisions the workspace container when this request wins the
      # none/stopped -> pending transition. When a container is already
      # pending/provisioning the request returns promptly instead of blocking
      # the synchronous MCP tools/call worker; the client retries the call
      # after the tools/list_changed notification emitted on the
      # provisioning -> ready transition (see HandleCapabilityTransition).
      def ensure_mcp_container_ready(name:, session:)
        return unless requires_container?(name)
        return unless session

        provision_mcp_container(session:) if won_container_provision_request?(session)
      end

      # Returns true only when this request won the none/stopped -> pending
      # transition. When a concurrent request already moved the session out of
      # none/stopped, request_container_provision! returns false and the caller
      # returns a retryable unavailable result instead of racing the in-flight
      # provisioning.
      def won_container_provision_request?(session)
        return false unless session.inline_only? || session.container_stopped?

        session.request_container_provision!
      end

      def provision_mcp_container(session:)
        ChatSessions::ProvisionWorkspace.call(chat_session: session)
        session.reload
      rescue StandardError => error
        log_mcp_container_provision_failure(session:, error:)
        session.reload
      end

      def log_mcp_container_provision_failure(session:, error:)
        Rails.logger.warn(
          message: "mcp.tool_container_provision_failed",
          chat_session_id: session.id,
          error: error.message,
          error_class: error.class.name
        )
      end

      def mcp_container_unavailable_definition?(klass:, session:)
        klass.requires_container? && !session&.container_ready?
      end

      def mcp_container_unavailable(name:, session:)
        capability = session&.container_capability || "none"

        {
          status: "error",
          error: "container_unavailable",
          message: Containers::CapabilityMessages.unavailable_for(capability),
          container_capability: capability,
          retryable: capability.in?(%w[pending provisioning])
        }
      end

      def mcp_expected_behavior(capability)
        case capability
        when "none", "stopped"
          "invoking_triggers_lazy_provisioning"
        when "pending", "provisioning"
          "invoking_returns_retryable_unavailable"
        else
          "invoking_returns_container_unavailable"
        end
      end
    end
  end
end
