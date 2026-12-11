# frozen_string_literal: true

module ReviewDependencyImages
  class ReadInputs
    MAX_FILES = 150

    def self.call(project:, revision:, client: project.client)
      raise ArgumentError, "Only the viamin/paid public pilot is supported" unless project.full_name == "viamin/paid"
      raise ArgumentError, "A full commit SHA is required" unless revision.match?(/\A[0-9a-f]{40}\z/)

      new(project, revision, client).call
    end

    def initialize(project, revision, client)
      @project = project
      @client = client
      @revision = revision
      @inputs = {}
      @entries = 0
    end

    def call
      %w[Gemfile Gemfile.lock].each { |path| read_file(path) }
      read_directory("vendor")
      begin
        read_file("bin/install-temporal-build-tools")
      rescue GithubClient::NotFoundError
        # Released native gems do not need the source-build bootstrap.
      end
      @inputs
    end

    private

    def read_directory(path)
      @client.contents(@project.full_name, path: path, ref: @revision).each do |entry|
        @entries += 1
        raise ArgumentError, "Dependency input limit exceeded" if @entries > MAX_FILES
        raise ArgumentError, "Unsupported dependency entry" unless entry.path.start_with?(path + "/") && entry.path.split("/").length <= 8 && entry.path.split("/").none? { |part| [ ".", "..", "" ].include?(part) } && %w[file dir].include?(entry.type)

        entry.type == "dir" ? read_directory(entry.path) : read_file(entry.path)
      end
    end

    def read_file(path)
      raise ArgumentError, "Dependency input limit exceeded" if @inputs.size >= MAX_FILES

      bytes = @client.file_content(@project.full_name, path: path, ref: @revision)
      raise ArgumentError, "Missing dependency input" unless bytes.is_a?(String)

      # Inspect lockfile metadata without evaluating project code.
      if path == "Gemfile.lock"
        bytes.scan(/^PATH\r?\n(.*?)(?=^\S|\z)/m).each do |section|
          paths = section.first.lines.filter_map { |line| line.delete_prefix("  remote: ").strip if line.start_with?("  remote: ") }
          valid = paths.one? && paths.first.match?(%r{\Avendor/[a-zA-Z0-9_./-]+\z}) && paths.first.split("/").none? { |part| [ ".", "..", "" ].include?(part) }
          raise ArgumentError, "Unsupported path dependency outside hashed vendor inputs" unless valid
        end
      end
      @inputs[path] = Digest::SHA256.hexdigest(bytes)
    end
  end
end
