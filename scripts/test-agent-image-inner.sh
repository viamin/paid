#!/bin/bash
# Inner test script executed inside the agent container.
# Extracted from test-agent-image.sh so shellcheck can lint it.
#
# Usage (called by test-agent-image.sh):
#   docker run --rm -v ./scripts/test-agent-image-inner.sh:/tmp/test.sh:ro IMAGE bash /tmp/test.sh

FAILURES=0

# check_tool verifies a CLI is installed and runs a version/help check.
#   $1 - human-readable label
#   $2 - command name
#   $3 - version/help flag (default: --version)
check_tool() {
    local label="$1"
    local command_name="$2"
    local version_args="${3:---version}"

    echo "${label}:"
    if ! command -v "${command_name}" >/dev/null 2>&1; then
        echo "   ERROR: ${command_name} is not installed"
        FAILURES=$((FAILURES + 1))
        return
    fi

    # Capture output and exit code separately so pipe to head doesn't mask failures.
    local output
    local rc=0
    # shellcheck disable=SC2086
    output=$("${command_name}" ${version_args} 2>&1) || rc=$?
    local first_line
    first_line=$(printf '%s\n' "${output}" | head -n 1)
    echo "   ${first_line}"

    if [ "$rc" -ne 0 ]; then
        echo "   ERROR: ${command_name} ${version_args} failed (exit code ${rc})"
        FAILURES=$((FAILURES + 1))
    fi
}

echo "Testing installed tools..."
echo ""

echo "1. Core developer tools (must succeed):"
check_tool "   Git" git --version
check_tool "   Node.js" node --version
check_tool "   npm" npm --version
check_tool "   Ruby" ruby --version
check_tool "   Bundler" bundler --version
check_tool "   Python" python3 --version
check_tool "   ast-grep" ast-grep --version
check_tool "   scc" scc --version
check_tool "   rtk" rtk --version
check_tool "   CodeGraph" codegraph --version
check_tool "   warden" warden --version

echo ""
echo "2. CodeGraph Claude MCP setup:"
# @spec CONTAINER-RUNTIME-062
if ! CODEGRAPH_TELEMETRY=0 \
    timeout --kill-after=1s 28s codegraph install --yes --location=global --no-permissions; then
    echo "   ERROR: CodeGraph MCP setup did not complete within its process budget"
    FAILURES=$((FAILURES + 1))
fi

if ! node -e '
const fs = require("fs");
const configPath = process.env.CLAUDE_CONFIG_DIR + "/.claude.json";
const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
const server = config.mcpServers && config.mcpServers.codegraph;
if (!server || server.command !== "codegraph" || !server.args.includes("--mcp")) process.exit(1);
'; then
    echo "   ERROR: CodeGraph MCP config was not installed in CLAUDE_CONFIG_DIR"
    FAILURES=$((FAILURES + 1))
else
    echo "   CodeGraph MCP config is installed in CLAUDE_CONFIG_DIR"
fi

echo ""
echo "3. Agent CLIs (help should succeed without auth):"
check_tool "   Claude Code CLI" claude --help
check_tool "   OpenAI Codex CLI" codex --help
check_tool "   Gemini CLI" gemini --help
check_tool "   Kilocode CLI" kilo --help
check_tool "   Pi CLI" pi --help
check_tool "   Oh My Pi CLI" omp --help
check_tool "   Bun" bun --version
check_tool "   Cursor agent CLI" cursor-agent --version

echo ""
echo "4. Locked Temporal native dependency (must build and load):"
if cd /source && \
   BUNDLE_PATH=/tmp/paid-temporal-bundle \
   BUNDLE_APP_CONFIG=/tmp/paid-temporal-bundle-config \
   BUNDLE_FROZEN=true \
   BUNDLE_WITH=temporal \
   bundle install --jobs 1 --retry 3 && \
   BUNDLE_PATH=/tmp/paid-temporal-bundle \
   BUNDLE_APP_CONFIG=/tmp/paid-temporal-bundle-config \
   BUNDLE_FROZEN=true \
   BUNDLE_WITH=temporal \
   bundle exec ruby -e "require 'temporalio'; puts Gem.loaded_specs.fetch('temporalio').full_gem_path"; then
    echo "   Locked Temporal dependency loaded"
else
    echo "   ERROR: locked Temporal native dependency is not ready"
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "5. User check (should be agent, not root):"
CURRENT_USER=$(whoami)
CURRENT_UID=$(id -u)
echo "   Current user: $CURRENT_USER (UID: $CURRENT_UID)"

if [ "$CURRENT_UID" -eq 0 ]; then
    echo "   ERROR: Running as root (UID 0), should be non-root user"
    FAILURES=$((FAILURES + 1))
fi

if [ "$CURRENT_USER" != "agent" ]; then
    echo "   ERROR: Running as ${CURRENT_USER}, expected agent"
    FAILURES=$((FAILURES + 1))
fi

if [ "$CURRENT_UID" -ne 0 ] && [ "$CURRENT_USER" = "agent" ]; then
    echo "   OK: Running as non-root user: agent"
fi

echo ""
echo "6. Workspace directory:"
ls -la /workspace
if [ -w /workspace ]; then
    echo "   /workspace is writable"
else
    echo "   ERROR: /workspace is not writable"
    FAILURES=$((FAILURES + 1))
fi

echo ""
if [ "$FAILURES" -gt 0 ]; then
    echo "FAILED: ${FAILURES} check(s) failed"
    exit 1
fi

echo "All tests passed!"
