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

# Run the smoke suite under the production isolation contract. The inner script
# is mounted read-only so it can be linted independently by shellcheck.
# @spec CONTAINER-RUNTIME-062
docker run --rm \
    --read-only \
    --cap-drop ALL \
    --cap-add NET_RAW \
    --security-opt no-new-privileges:true \
    --user agent \
    --tmpfs /tmp:exec,size=1g,mode=1777 \
    --tmpfs /workspace:size=1g,mode=0755,uid=1000,gid=1000 \
    --tmpfs /home/agent/.claude:size=256m,mode=0700,uid=1000,gid=1000 \
    -v "${INNER_SCRIPT}:/tmp/test.sh:ro" \
    "${FULL_IMAGE}" bash /tmp/test.sh

echo ""
echo "============================================="
echo "Image test completed successfully!"
