# frozen_string_literal: true

require "base64"
require "json"
require "temporalio/error"

module AgentRuns
  # Runs bounded observations inside the run's filesystem namespace.
  # @spec LIVE-PREVIEW-010 LIVE-PREVIEW-013
  class VerificationWorkspace
    MAX_BYTES = 512 * 1024
    MAX_BLOB_BYTES = 4 * 1024 * 1024
    SCRIPT = <<~'PYTHON'
      import base64, hashlib, json, os, pathlib, selectors, stat, subprocess, sys, time

      GIT_TIMEOUT = 10

      root, action, path, limit, tail = sys.argv[1:]
      limit = int(limit)
      directory = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
      root_fd = None
      parent_fd = None
      result = {"state": "unavailable"}
      try:
          root_fd = os.open(root, directory)
          if action in ("head", "digest"):
              git_command = ["/usr/bin/git", "--no-pager", "-c", "core.fsmonitor=false",
                         "-c", "safe.directory=" + root, "-C", root]
              command = git_command + (["rev-parse", "--verify", "HEAD"] if action == "head" else ["show", path])
              git_env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
              git_env.update(GIT_NO_REPLACE_OBJECTS="1", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null",
                             GIT_NO_LAZY_FETCH="1", GIT_ALLOW_PROTOCOL="")
              with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                    env=git_env) as process:
                  try:
                      output, _ = process.communicate(timeout=GIT_TIMEOUT) if action == "head" else (None, None)
                      if action == "digest":
                          digest = hashlib.sha256()
                          total = 0
                          deadline = time.monotonic() + GIT_TIMEOUT
                          with selectors.DefaultSelector() as ready:
                              ready.register(process.stdout, selectors.EVENT_READ)
                              while True:
                                  remaining = deadline - time.monotonic()
                                  if remaining <= 0 or not ready.select(remaining):
                                      raise subprocess.TimeoutExpired(command, GIT_TIMEOUT)
                                  chunk = os.read(process.stdout.fileno(), min(16384, limit + 1 - total))
                                  if not chunk:
                                      break
                                  total += len(chunk)
                                  if total > limit:
                                      process.kill()
                                      break
                                  digest.update(chunk)
                          process.wait(timeout=max(0.01, deadline - time.monotonic()))
                          output = digest.hexdigest().encode() if total <= limit else b""
                      if process.returncode == 0:
                          result = {"state": "present", "value": output.decode().strip()}
                      elif action == "digest":
                          revision, relative_path = path.split(":", 1)
                          remaining = deadline - time.monotonic()
                          if remaining <= 0:
                              raise subprocess.TimeoutExpired(command, GIT_TIMEOUT)
                          listing = subprocess.run(git_command + ["ls-tree", "--format=%(objecttype)", revision,
                                                   "--", ":(literal)" + relative_path],
                                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                                   env=git_env, timeout=remaining)
                          if listing.returncode == 0 and not listing.stdout:
                              result = {"state": "missing"}
                  except subprocess.TimeoutExpired:
                      process.kill()
                      process.wait()
                      result = {"state": "timed_out"}
          else:
              parts = pathlib.PurePosixPath(path).parts
              if not parts or path.startswith("/") or any(p in (".", "..") for p in parts):
                  raise PermissionError()
              parent_fd = os.dup(root_fd)
              for part in parts[:-1]:
                  child = os.open(part, directory, dir_fd=parent_fd)
                  os.close(parent_fd)
                  parent_fd = child
              descriptor = os.open(parts[-1], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent_fd)
              with os.fdopen(descriptor, "rb") as file:
                  before = os.fstat(file.fileno())
                  if not stat.S_ISREG(before.st_mode):
                      raise PermissionError()
                  if action == "remove":
                      current = os.stat(parts[-1], dir_fd=parent_fd, follow_symlinks=False)
                      if current.st_ino == before.st_ino and current.st_dev == before.st_dev:
                          os.unlink(parts[-1], dir_fd=parent_fd)
                      result = {"state": "removed"}
                  elif before.st_size > limit and tail != "true" and action != "stat":
                      result = {"state": "too_large", "size": before.st_size}
                  else:
                      if tail == "true":
                          file.seek(max(0, before.st_size - limit))
                      content = file.read(limit + 1) if action == "read" else b""
                      after = os.fstat(file.fileno())
                      if len(content) > limit or (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
                          result = {"state": "changed"}
                      else:
                          result = {"state": "present", "size": before.st_size,
                                    "data": base64.b64encode(content).decode()}
      except FileNotFoundError:
          result = {"state": "missing" if root_fd is not None else "unavailable"}
      except OSError:
          result = {"state": "inaccessible"}
      finally:
          if parent_fd is not None:
              os.close(parent_fd)
          if root_fd is not None:
              os.close(root_fd)
      print(json.dumps(result))
    PYTHON

    def initialize(repo_path:, execution_environment: nil, agent_run: nil)
      @execution_environment = execution_environment
      @repo_path = repo_path
      @agent_run = agent_run
    end

    def read(path, limit:, tail: false)
      observe("read", path, limit: limit, tail: tail)
    end

    def stat(path)
      observe("stat", path, limit: 0)
    end

    def remove(path)
      return unless VerificationPrompt::TRANSIENT_PATHS.include?(path)

      observe("remove", path, limit: 0)
    end

    def head
      value = git_observation("head", "", limit: 128)["value"].to_s
      value if value.match?(/\A[0-9a-f]{40}\z/)
    end

    def blob_digest(revision, path)
      return :unavailable unless revision.match?(/\A[0-9a-f]{40}\z/i)

      observation = git_observation("digest", "#{revision}:#{path}", limit: MAX_BLOB_BYTES)
      return if observation["state"] == "missing"

      value = observation["value"].to_s
      value.match?(/\A[0-9a-f]{64}\z/) ? value : :unavailable
    end

    private

    def git_observation(action, path, limit:)
      return {} if @git_unavailable

      observation = observe(action, path, limit: limit)
      @git_unavailable = true if observation["state"] == "timed_out"
      observation
    end

    def observe(action, path, limit:, tail: false)
      return @unavailable if @unavailable

      raise ArgumentError, "Invalid read limit" unless limit.between?(0, action == "digest" ? MAX_BLOB_BYTES : MAX_BYTES)

      @execution_environment ||= Containers::Provision.reconnect(agent_run: @agent_run, container_id: @agent_run.container_id)
      result = @execution_environment.execute(
        [ "/usr/bin/python3", "-I", "-c", SCRIPT, @repo_path, action, path, limit.to_s, tail.to_s ],
        timeout: 15, stream: false
      )
      return unavailable unless result.success? && result[:stdout].to_s.bytesize <= MAX_BYTES * 2

      observation = JSON.parse(result[:stdout])
      return unavailable unless observation.is_a?(Hash)

      observation["content"] = Base64.strict_decode64(observation.delete("data")) if observation["data"]
      return unavailable if observation["content"] && observation["content"].bytesize > limit
      if observation["state"] == "present" && action.in?(%w[read stat])
        return unavailable unless observation["size"].is_a?(Integer) && observation["size"] >= 0
      end
      observation
    rescue Temporalio::Error::CanceledError
      raise
    rescue StandardError
      unavailable
    end

    def unavailable
      @unavailable = { "state" => "unavailable" }.freeze
    end
  end
end
