# frozen_string_literal: true

require "shellwords"

class MutantResultsReader
  RESULTS_DIRECTORY = ".mutant/results"
  RESULT_PATTERNS = [ "*.yml", "*.yaml" ].freeze
  ENV_ASSIGNMENT_PATTERN = /\A[A-Za-z_][A-Za-z0-9_]*=.*/.freeze

  # @spec QUALITY-LOOPS-014
  # The execution workspace belongs to Docker. Open each component without
  # following links and cap the report before it reaches the Rails process.
  READ_REPORT = <<~'PYTHON'.freeze
    import os, re, stat, sys, time
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    deadline = time.monotonic() + 5
    while True:
        try:
            directory = os.open(".", flags | os.O_DIRECTORY)
            for component in sys.argv[1].split("/"):
                parent = directory
                try:
                    directory = os.open(component, flags | os.O_DIRECTORY, dir_fd=parent)
                finally:
                    os.close(parent)
            try:
                names = [name for name in os.listdir(directory) if re.fullmatch(r"[A-Za-z0-9_.-]+\.ya?ml", name)]
                if not names:
                    raise FileNotFoundError
                if len(names) != 1:
                    sys.exit(1)
                fd = os.open(names[0], flags, dir_fd=directory)
            finally:
                os.close(directory)
            break
        except FileNotFoundError:
            if time.monotonic() >= deadline:
                sys.exit(1)
            time.sleep(0.1)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_size > 4194304:
        sys.exit(1)
    with os.fdopen(fd, "rb") as report:
        data = report.read(4194305)
    if len(data) != info.st_size:
        sys.exit(1)
    sys.stdout.buffer.write(names[0].encode("ascii") + b"\n" + data)
  PYTHON

  def self.read_in_container(directory: RESULTS_DIRECTORY)
    return unless directory == RESULTS_DIRECTORY || directory.match?(%r{\A\.mutant/results/[a-f0-9]{32}\z})

    command = [ "python3", "-c", READ_REPORT, directory ]
    # A successful reader always emits a filename and a report. An empty
    # stream can mean Docker returned before the reader finished.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
    result = yield(command, stream: false, timeout: 30)
    stdout = report_text(result)
    if result.success? && stdout.blank?
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return unless remaining > 0.1

      sleep 0.1
      result = yield(command, stream: false, timeout: remaining - 0.1)
      stdout = report_text(result)
    end
    return unless result.success? && stdout.bytesize <= 4.megabytes + 256

    name, content = stdout.split("\n", 2)
    return unless name&.match?(/\A[a-zA-Z0-9_.-]+\.ya?ml\z/) && content.present?

    data = YAML.safe_load(content, permitted_classes: [ Time ], aliases: false)
    parse(data, File.join(directory, name))
  rescue Psych::Exception
    nil
  end

  # Container output is untrusted. Unprintable bytes are replaced so a
  # malformed report is rejected instead of raising on invalid encoding.
  def self.report_text(result)
    stdout = result[:stdout]
    stdout.is_a?(String) ? stdout.scrub : ""
  end
  private_class_method :report_text

  def self.read(worktree_path)
    new(worktree_path:).read
  end

  # The single rule set that decides whether a Mutant report can carry a
  # score. Returns the reason the report cannot be scored, or nil when it can.
  # @spec QUALITY-LOOPS-014
  def self.scoring_rejection(results, exit_code: nil)
    return "produced no valid mutant results" if results.nil?
    return "reported execution errors" if results[:errored].to_i.positive?
    return "reported zero total mutations" if results[:total_mutations].to_i.zero?
    if exit_code == 1 && results[:killed_mutations] == results[:total_mutations]
      return "reported no survivors with a failing exit code"
    end

    nil
  end

  def self.with_results_dir(command, directory: RESULTS_DIRECTORY)
    return command if command.blank?

    tokens = Shellwords.split(command)
    return command if tokens.empty?

    env_tokens, command_tokens = split_env_prefix(tokens)
    stripped = []
    index = 0

    while index < command_tokens.length
      case command_tokens[index]
      when "--results-dir"
        index += 2
      when /\A--results-dir=/
        index += 1
      else
        stripped << command_tokens[index]
        index += 1
      end
    end

    normalized_env = ensure_test_env(env_tokens)
    normalized_command = stripped + [ "--results-dir", directory ]

    assignments = normalized_env.map do |assignment|
      key, value = assignment.split("=", 2)
      "#{key}=#{Shellwords.escape(value)}"
    end
    (assignments + [ Shellwords.join(normalized_command) ]).join(" ")
  end

  def self.split_env_prefix(tokens)
    env_tokens = []
    index = 0

    while index < tokens.length && tokens[index].match?(ENV_ASSIGNMENT_PATTERN)
      env_tokens << tokens[index]
      index += 1
    end

    [ env_tokens, tokens.drop(index) ]
  end
  private_class_method :split_env_prefix

  def self.ensure_test_env(env_tokens)
    return env_tokens if env_tokens.any? { |token| token.start_with?("RAILS_ENV=") }

    env_tokens + [ "RAILS_ENV=test" ]
  end
  private_class_method :ensure_test_env

  def initialize(worktree_path:)
    @worktree_path = worktree_path
  end

  def read
    return nil if worktree_path.blank?
    return nil unless Dir.exist?(results_directory)

    result_path = latest_result_path
    return nil unless result_path

    data = YAML.safe_load_file(result_path, permitted_classes: [ Time ], aliases: false)
    self.class.parse(data, result_path)
  rescue Psych::Exception
    nil
  end

  def self.parse(data, source_path)
    return unless data.is_a?(Hash)

    counts = data["summary"].is_a?(Hash) ? data["summary"].merge(data) : data
    total = extract_count(counts["total_mutations"])
    killed = extract_count(counts.fetch("killed") { counts["killed_mutations"] })
    errored = extract_count(counts.fetch("errored", 0))
    return unless total && killed && errored && killed + errored <= total

    alive = total - killed - errored
    return if counts.key?("alive") && extract_count(counts["alive"]) != alive

    survivors = data.fetch("alive_mutations", [])
    return unless survivors.is_a?(Array) && survivors.all? { |item| item.is_a?(Hash) }
    return if survivors.length > alive

    { total_mutations: total, killed_mutations: killed, errored: errored,
      source_path: source_path, alive_mutations: survivors }
  end

  private

  attr_reader :worktree_path

  def results_directory
    File.join(worktree_path, RESULTS_DIRECTORY)
  end

  def latest_result_path
    RESULT_PATTERNS
      .flat_map { |pattern| Dir.glob(File.join(results_directory, pattern)) }
      .select { |path| File.exist?(path) }
      .max_by { |path| File.mtime(path) }
  end

  def self.extract_count(value)
    return unless value.is_a?(Integer) || value.is_a?(String)
    return unless value.to_s.match?(/\A[0-9]{1,10}\z/)

    value.to_i
  end
  private_class_method :extract_count
end
