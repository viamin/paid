#!/bin/bash
# Test script for verifying the agent container image
#
# Usage:
#   ./scripts/test-agent-image.sh              # Test default image
#   IMAGE_NAME=myregistry/paid-agent ./scripts/test-agent-image.sh  # Test custom image

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INNER_SCRIPT="${SCRIPT_DIR}/test-agent-image-inner.sh"

IMAGE_NAME="${IMAGE_NAME:-paid-agent}"
IMAGE_TAG="${IMAGE_TAG:-latest}"
FULL_IMAGE="${IMAGE_NAME}:${IMAGE_TAG}"

echo "Testing agent container image: ${FULL_IMAGE}"
echo "============================================="
echo ""

# Test that the image exists
if ! docker image inspect "${FULL_IMAGE}" > /dev/null 2>&1; then
    echo "Error: Image '${FULL_IMAGE}' not found. Build it first with:"
    echo "  ./scripts/build-agent-image.sh"
    exit 1
fi

if [ ! -f "${INNER_SCRIPT}" ]; then
    echo "Error: inner test script not found: ${INNER_SCRIPT}"
    exit 1
fi

# Keep the general toolchain smoke suite on its existing filesystem contract.
docker run --rm \
    -v "${INNER_SCRIPT}:/tmp/test.sh:ro" \
    -v "$(cd "${SCRIPT_DIR}/.." && pwd):/source:ro" \
    "${FULL_IMAGE}" bash /tmp/test.sh

# Docker applies tmpfs ownership before resolving --user by name. Resolve the
# image-owned numeric identity so the mounts stay writable if the base image's
# pre-existing users shift the agent UID/GID.
AGENT_UID=$(docker run --rm --entrypoint id "${FULL_IMAGE}" -u agent)
AGENT_GID=$(docker run --rm --entrypoint id "${FULL_IMAGE}" -g agent)
if [[ ! "${AGENT_UID}" =~ ^[0-9]+$ || ! "${AGENT_GID}" =~ ^[0-9]+$ ]]; then
    echo "Error: image returned an invalid agent UID/GID" >&2
    exit 1
fi

# Verify CodeGraph setup under the production isolation contract.
# @spec CONTAINER-RUNTIME-062
docker run --rm -i \
    --read-only \
    --cap-drop ALL \
    --cap-add NET_RAW \
    --security-opt no-new-privileges:true \
    --user agent \
    --env CLAUDE_CONFIG_DIR=/home/agent/.claude \
    --tmpfs /tmp:exec,size=1g,mode=1777 \
    --tmpfs "/workspace:size=1g,mode=0755,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.cache:exec,size=512m,mode=0755,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.claude:size=256m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.codex:size=256m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.gemini:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.cursor-agent:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.kilocode:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.config/kilocode:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.local/share/kilo:size=256m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.local/state/kilo:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.config/opencode:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.local/share/opencode:size=256m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.omp:size=256m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.config/omp:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.local/share/omp:size=256m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.pi:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    --tmpfs "/home/agent/.copilot:size=64m,mode=0700,uid=${AGENT_UID},gid=${AGENT_GID}" \
    "${FULL_IMAGE}" bash -se <<'PAID_CODEGRAPH_SETUP'
CODEGRAPH_TELEMETRY=0 timeout --kill-after=1s 28s \
    codegraph install --yes --location=global --no-permissions </dev/null
node <<'PAID_CODEGRAPH_ASSERT'
const fs = require("fs");
const configPath = process.env.CLAUDE_CONFIG_DIR + "/.claude.json";
const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
const server = config.mcpServers && config.mcpServers.codegraph;
if (!server || server.command !== "codegraph" || !server.args.includes("--mcp")) process.exit(1);
PAID_CODEGRAPH_ASSERT
PAID_CODEGRAPH_SETUP

echo ""
echo "============================================="
echo "Image test completed successfully!"
