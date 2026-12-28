#!/bin/bash
# The publish workflow builds for amd64 and arm64 with QEMU. Does the new step work for arm64?
set -euo pipefail
docker run --privileged --rm tonistiigi/binfmt --install arm64 >/dev/null
docker buildx create --use >/dev/null
docker buildx build --platform linux/arm64 --load --progress plain -t hermes-agent:arm images/hermes-agent 2>&1 | grep -E 'uv sync|honcho-ai|Installed|DONE|ERROR|error' | tail -12
docker run --rm --platform linux/arm64 --user 10000:10000 --entrypoint /opt/hermes/.venv/bin/python hermes-agent:arm -c 'import honcho, platform; from importlib.metadata import version; print("RESULT", platform.machine(), "honcho-ai", version("honcho-ai"))'
