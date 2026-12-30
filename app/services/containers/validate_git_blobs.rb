# frozen_string_literal: true

module Containers
  # Inspects object headers inside the workspace; only bounded metadata crosses
  # the container boundary. Git paths and blob contents never enter diagnostics.
  class ValidateGitBlobs
    LIMIT = 100 * 1024 * 1024
    MAX_OBJECTS = 100_000
    class Error < StandardError; end

    SCRIPT = <<~'BASH'
      exec 2>/dev/null
      export GIT_NO_REPLACE_OBJECTS=1 GIT_NO_LAZY_FETCH=1
      objects() {
        if [ "$1" = staged ]; then
          git -c core.fsmonitor=false diff --cached --raw --no-abbrev --no-renames --no-ext-diff --no-textconv --diff-filter=d -z -- |
            while IFS= read -r -d '' header; do
              IFS= read -r -d '' path || return 1
              read -r oldmode newmode oldoid newoid status <<< "$header"
              [[ "$oldmode" =~ ^:[0-7]{6}$ && "$newmode" =~ ^[0-7]{6}$ && "$newoid" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
              [ "$newmode" = 160000 ] || printf '%s\n' "$newoid"
            done
        elif [ -n "$2" ]; then
          git rev-list --objects --no-object-names HEAD "^$2" --
        else
          git rev-list --objects --no-object-names HEAD --
        fi
      }
      objects "$1" "$2" | head -n "$(( $4 + 1 ))" |
        git cat-file --batch-check='%(objectname) %(objecttype) %(objectsize)' |
        awk -v limit="$3" -v maximum="$4" '
          NF != 3 || $1 !~ /^[0-9a-f]+$/ || (length($1) != 40 && length($1) != 64) ||
            $2 !~ /^(blob|tree|commit|tag)$/ || $3 !~ /^[0-9]+$/ { invalid=1; exit }
          NR > maximum { invalid=1; exit }
          $2 == "blob" && $3 > limit { if (++oversized <= 3) print $1, $3 }
          END {
            if (invalid) exit 2
            if (oversized) exit 65
            print "ok"
          }'
    BASH

    def initialize(container_service:)
      @container_service = container_service
    end

    def staged!
      validate!("staged")
    end

    def unpublished!(baseline:)
      if baseline.present? && !baseline.match?(/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/)
        raise Error, unavailable_message
      end

      validate!("unpublished", baseline.to_s)
    end

    private

    def validate!(scope, baseline = "")
      result = @container_service.execute(
        [ "bash", "-o", "pipefail", "-c", SCRIPT, "paid-git-blobs", scope, baseline, LIMIT.to_s, MAX_OBJECTS.to_s ],
        timeout: 30, stream: false)
      return if result.success? && result[:stdout] == "ok\n"

      samples = result[:stdout].to_s.b
      if result[:exit_code] == 65 && samples.bytesize <= 258 &&
          samples.match?(/\A(?:(?:[a-f0-9]{40}|[a-f0-9]{64}) [0-9]{1,20}\n){1,3}\z/)
        raise Error, "Git blob size rejected: limit #{LIMIT} bytes; object IDs and byte sizes: #{samples.strip}. " \
          "Work and history are retained. Reconcile intended source and the repository's reviewed large-file storage contract before publication."
      end

      raise Error, unavailable_message
    rescue Provision::Error
      raise Error, unavailable_message
    end

    def unavailable_message
      "Git blob metadata unavailable or inspection budget exceeded; commit/publication stopped. " \
        "Work and history are retained. Restore metadata inspection before publication."
    end
  end
end
