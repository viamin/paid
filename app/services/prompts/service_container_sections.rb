# frozen_string_literal: true

module Prompts
  # Shared prompt sections for service container availability.
  # Included by both BuildForIssue and BuildForPr to provide
  # consistent database/infrastructure guardrails across all agent prompts.
  module ServiceContainerSections
    PromptBlockRender = Data.define(:content, :prompt_version, :slug) do
      def prompt_provenance
        {
          slug: prompt_version&.prompt&.slug || slug,
          prompt_id: prompt_version&.prompt_id,
          prompt_version_id: prompt_version&.id,
          version_number: prompt_version&.version,
          source: prompt_version.present? ? "versioned" : "fallback"
        }
      end
    end

    SectionRender = Data.define(:content, :prompt_blocks)
    DatabaseCapability = Data.define(:state) do
      def provisioned? = state == :provisioned
      def unavailable? = state == :unavailable
      def configured? = state == :configured
      def unknown? = state == :unknown
    end

    RUBY_DB_SETUP_SLUG = "service_environment.setup.ruby_db"
    FRAMEWORK_DB_SETUP_SLUG = "service_environment.setup.framework_db"
    NO_DB_SETUP_SLUG = "service_environment.setup.no_db"
    AVAILABLE_SERVICES_INTRO_SLUG = "service_environment.available_services_intro"
    SCHEMA_WORKFLOW_RUBY_SLUG = "service_environment.schema_workflow_ruby"
    ENVIRONMENT_CONSTRAINTS_NO_DB_SLUG = "service_environment.environment_constraints_no_db"
    NEUTRAL_SERVICE_ENVIRONMENT = <<~SECTION.freeze
      # Service Environment

      Follow the repository's own database and service configuration. No external database capability is claimed for this run.
    SECTION

    # Public module method: returns the indented database setup instruction
    # line that goes between the install-deps step and the analyze step in
    # the issue prompt. Used by both BuildForIssue and CreateAgentRunActivity
    # so the prompt template can carry a {{setup_database_instruction}} slot.
    def self.setup_database_instruction_for(project:, agent_run: nil)
      has_db = database_capability(project:, agent_run:).provisioned?
      language = Prompts::LanguageCommands.detected_language(project)
      render_database_instruction(has_db: has_db, language: language, project: project)
    end

    # Single source of truth for "does this run actually have a database
    # service container available?". The prompt and the pre-commit hook
    # MUST agree on this answer; otherwise the agent gets contradictory
    # instructions (no database available vs. "fix all test failures").
    #
    # When +agent_run+ is present, this consults THAT set — the services
    # provisioned for that exact run — rather than the project's generic
    # configured container list, which may include a postgres container the
    # project owner configured but did not actually provision for this run.
    # An empty list is therefore authoritative: no service was provisioned.
    #
    # When +agent_run+ is nil, this falls back to the project's configured
    # service containers (a pre-prompt-build check before a run exists).
    # @spec POLYGLOT-TEST-011
    # @spec QUALITY-LOOPS-004
    def self.has_database_container?(project:, agent_run: nil)
      available_service_containers(project:, agent_run:).any? { |sc| sc.image.to_s.include?("postgres") }
    end

    # @spec POLYGLOT-TEST-014
    def self.database_capability(project:, agent_run: nil)
      return DatabaseCapability.new(:unknown) unless project
      return DatabaseCapability.new(planned_database_service?(project) ? :configured : :unknown) unless agent_run

      return DatabaseCapability.new(:provisioned) if provisioned_database?(agent_run)

      DatabaseCapability.new(planned_database_service?(project) ? :unavailable : :unknown)
    end

    def self.planned_database_service?(project)
      project.service_containers.any? { |container| container.image.to_s.include?("postgres") }
    end
    private_class_method :planned_database_service?

    def self.provisioned_database?(agent_run)
      snapshot = agent_run.service_declaration_snapshot if agent_run.respond_to?(:service_declaration_snapshot)
      return false unless snapshot.is_a?(Hash)
      return false unless Array(snapshot["container_ids"]).map(&:to_i).sort == Array(agent_run.service_container_ids).map(&:to_i).sort

      Array(snapshot["declarations"]).any? { |declaration| declaration["type"].to_s == "database" }
    end
    private_class_method :provisioned_database?

    def self.available_service_containers(project:, agent_run: nil)
      return [] unless project

      ids = provisioned_run_container_ids(agent_run)
      return ServiceContainer.where(id: ids, status: "running").to_a unless ids.nil?

      running_project_service_containers(project)
    end

    def self.provisioned_run_container_ids(agent_run)
      return nil unless agent_run

      ids = extract_run_container_ids(agent_run)
      snapshot = agent_run.service_declaration_snapshot if agent_run.respond_to?(:service_declaration_snapshot)
      return [] unless snapshot.is_a?(Hash)
      return [] unless Array(snapshot["container_ids"]).map(&:to_i) == ids

      declarations = Array(snapshot["declarations"])
      return [] unless declarations.size == ids.size

      ids.zip(declarations).filter_map { |id, declaration| id if declaration.is_a?(Hash) }
    end
    private_class_method :provisioned_run_container_ids

    def self.running_project_service_containers(project)
      containers = project.service_containers
      return containers.running.to_a if containers.respond_to?(:running)

      containers.to_a.select { |container| !container.respond_to?(:running?) || container.running? }
    end
    private_class_method :running_project_service_containers

    def self.extract_run_container_ids(agent_run)
      return nil unless agent_run

      ids = agent_run.service_container_ids if agent_run.respond_to?(:service_container_ids)
      return [] if ids.blank?

      Array(ids).map(&:to_i).reject(&:zero?)
    end
    private_class_method :extract_run_container_ids

    def self.build_database_instruction(has_db:, language:)
      if has_db
        if language == "ruby"
          "   Run `bin/rails db:prepare` to set up the database (`DATABASE_URL` will be configured for you)."
        else
          "   A database service will be available via the `DATABASE_URL` environment variable." \
          " Use your framework's standard command to create and migrate the database schema."
        end
      else
        "   Do NOT run `bin/setup`, `db:prepare`, or `db:migrate` — no database is available in this environment."
      end
    end

    def self.available_services_intro
      "The following services are configured for this project and will be available in the agent environment:"
    end

    def self.schema_workflow_ruby
      <<~SECTION

        # Database Schema Workflow

        When you need a schema change:

        - Use `bin/rails generate migration <Name>` to create the migration file.
          Never write a migration file by hand.
        - Run `bin/rails db:migrate` so the change executes against Postgres and
          `db/schema.rb` is regenerated by Rails. Never edit `db/schema.rb` by hand
          to match a new migration — running the migration is what catches
          `strong_migrations` violations (unsafe index adds, blocking column
          rewrites, etc.) and keeps the schema dump in sync.
        - Make migrations safe to rerun after a partial failure. Use defensive
          guards such as `table_exists?`, `column_exists?`, and `index_exists?`
          where rerunning against a partially changed database could otherwise fail.
        - Commit the migration file and the regenerated `db/schema.rb` together.
      SECTION
    end

    def self.environment_constraints_no_db
      <<~SECTION
        You are running in an isolated container WITHOUT database services.
        Do NOT attempt to install PostgreSQL, Redis, or any other infrastructure service.
        Do NOT run `bin/setup`, `bin/rails db:prepare`, `bin/rails db:migrate`, or `initdb`.

        If a task requires database access and none is available:
        - Implement the code changes and write tests that use mocks, factories, or other
          techniques that do not require a real database connection.
        - Do NOT attempt to start or provision your own database server.
        - If the default test command or pre-commit hook fails because it cannot reach the
          database, run whatever subset of tests can pass without a database and clearly
          explain in your final answer which tests could not be run due to missing services.
      SECTION
    end

    def self.service_environment_section_for(project:, agent_run: nil, include_setup_instruction: true)
      service_environment_section_render_for(
        project: project,
        agent_run: agent_run,
        include_setup_instruction: include_setup_instruction
      ).content
    end

    def self.service_environment_section_render_for(project:, agent_run: nil, include_setup_instruction: true)
      capability = database_capability(project:, agent_run:)
      containers = agent_run ? available_service_containers(project:, agent_run:) : []
      has_db = capability.provisioned?
      language = Prompts::LanguageCommands.detected_language(project)

      sections = []
      prompt_blocks = []

      sections << NEUTRAL_SERVICE_ENVIRONMENT if capability.unknown?

      if include_setup_instruction && !capability.unknown?
        database_instruction = if capability.configured?
          "   A database service is configured for this project, but setup has not confirmed it for this run. Do not assume `DATABASE_URL` is available."
        else
          render_database_instruction_result(has_db:, language:, project:)
        end
        prompt_blocks << database_instruction.prompt_provenance if database_instruction.respond_to?(:prompt_provenance)
        content = database_instruction.respond_to?(:content) ? database_instruction.content : database_instruction
        sections << "# Service Environment\n\n#{content}\n" if content.present?
      end

      if containers.any?
        lines = containers.map { |sc| service_description(sc) }
        services_intro = render_available_services_intro_result(project: project)
        prompt_blocks << services_intro.prompt_provenance
        sections << <<~SECTION

          # Available Services

          #{services_intro.content}
          #{lines.join("\n")}

          Do NOT install or build these services from source.
          Use the provided environment variables to connect.
        SECTION
      end

      if has_db && language == "ruby"
        schema_workflow = render_schema_workflow_ruby_result(project: project)
        prompt_blocks << schema_workflow.prompt_provenance
        sections << schema_workflow.content
      end

      if capability.unavailable?
        environment_constraints = render_environment_constraints_no_db_result(project: project)
        prompt_blocks << environment_constraints.prompt_provenance
        sections << <<~SECTION

          # Environment Constraints

          #{environment_constraints.content}
        SECTION
      end

      SectionRender.new(content: sections.join, prompt_blocks: prompt_blocks)
    end

    # Reuse service_description logic for the module-level method.
    def self.service_description(sc)
      if sc.image.include?("postgres")
        "- PostgreSQL is available via the `DATABASE_URL` environment variable."
      elsif sc.image.include?("redis")
        "- Redis is available via the `REDIS_URL` environment variable."
      elsif sc.image.include?("selenium") || sc.image.include?("chromium")
        "- Selenium/Chromium is available via the `SELENIUM_URL` environment variable."
      else
        "- #{sc.name} is available at host `#{sc.name}` on port #{sc.port}."
      end
    end

    private

    def setup_database_instruction
      capability = database_capability
      return "" if capability.unknown?
      return "   A database service is configured for this project, but setup has not confirmed it for this run. Do not assume `DATABASE_URL` is available." if capability.configured?

      ServiceContainerSections.render_database_instruction(
        has_db: capability.provisioned?,
        language: LanguageCommands.detected_language(project),
        project: project
      )
    end

    def service_environment_section(include_setup_instruction: false)
      sections = []

      sections << NEUTRAL_SERVICE_ENVIRONMENT if database_capability.unknown?

      if include_setup_instruction && !database_capability.unknown?
        sections << <<~SECTION
          # Service Environment

          #{setup_database_instruction}
        SECTION
      end

      services = available_services_section
      sections << services if services.present?

      if database_capability.provisioned? && LanguageCommands.detected_language(project) == "ruby"
        sections << ServiceContainerSections.render_schema_workflow_ruby(project: project)
      end

      constraints = no_infrastructure_section
      sections << constraints if constraints.present?

      sections.join
    end

    def no_infrastructure_section
      return "" unless database_capability.unavailable?

      <<~SECTION

        # Environment Constraints

        #{ServiceContainerSections.render_environment_constraints_no_db(project: project)}
      SECTION
    end

    def available_services_section
      containers = configured_service_containers
      return "" if containers.empty?

      lines = containers.map { |sc| service_description(sc) }

      <<~SECTION

        # Available Services

        #{ServiceContainerSections.render_available_services_intro(project: project)}
        #{lines.join("\n")}

        Do NOT install or build these services from source.
        Use the provided environment variables to connect.
      SECTION
    end

    def configured_service_containers
      return [] unless current_agent_run

      @configured_service_containers ||= ServiceContainerSections.available_service_containers(
        project: project,
        agent_run: current_agent_run
      )
    end

    def has_database_container?
      database_capability.provisioned?
    end

    def database_capability
      return @database_capability if defined?(@database_capability)

      @database_capability = ServiceContainerSections.database_capability(
        project: project,
        agent_run: current_agent_run
      )
    end

    def current_agent_run
      respond_to?(:agent_run, true) ? agent_run : nil
    end

    def service_description(sc)
      ServiceContainerSections.service_description(sc)
    end

    class << self
      def render_database_instruction(has_db:, language:, project:)
        render_database_instruction_result(has_db: has_db, language: language, project: project).content
      end

      def render_database_instruction_result(has_db:, language:, project:)
        slug = if has_db
          language == "ruby" ? RUBY_DB_SETUP_SLUG : FRAMEWORK_DB_SETUP_SLUG
        else
          NO_DB_SETUP_SLUG
        end

        render_prompt_block(
          slug: slug,
          project: project,
          fallback: -> { build_database_instruction(has_db: has_db, language: language) }
        )
      end

      def render_available_services_intro(project:)
        render_available_services_intro_result(project: project).content
      end

      def render_available_services_intro_result(project:)
        render_prompt_block(
          slug: AVAILABLE_SERVICES_INTRO_SLUG,
          project: project,
          fallback: -> { available_services_intro }
        )
      end

      def render_schema_workflow_ruby(project:)
        render_schema_workflow_ruby_result(project: project).content
      end

      def render_schema_workflow_ruby_result(project:)
        render_prompt_block(
          slug: SCHEMA_WORKFLOW_RUBY_SLUG,
          project: project,
          fallback: -> { schema_workflow_ruby }
        )
      end

      def render_environment_constraints_no_db(project:)
        render_environment_constraints_no_db_result(project: project).content
      end

      def render_environment_constraints_no_db_result(project:)
        render_prompt_block(
          slug: ENVIRONMENT_CONSTRAINTS_NO_DB_SLUG,
          project: project,
          fallback: -> { environment_constraints_no_db }
        )
      end

      private

      def render_prompt_block(slug:, project:, fallback:)
        prompt = project ? Prompt.resolve(slug, project: project) : Prompt.global.active.find_by(slug: slug)
        version = prompt&.current_version

        if version.nil?
          Rails.logger.warn(
            message: "prompts.render_fallback",
            slug: slug,
            project_id: project&.id,
            reason: "no_active_version"
          )
        end

        PromptBlockRender.new(
          content: version ? version.render({}) : fallback.call,
          prompt_version: version,
          slug: slug
        )
      end
    end
  end
end
