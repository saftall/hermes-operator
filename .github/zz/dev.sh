#!/bin/bash
set -uo pipefail
make manifests generate sync-chart-crds sync-bundle-crds api-docs >/tmp/o 2>&1 || { tail -30 /tmp/o; exit 1; }
git diff --stat
echo "== added and removed field names, config/crd/bases"
git diff -U0 -- config/crd/bases | grep -oE '^[-+] +[A-Za-z0-9]+:$' | sed 's/^\([-+]\) */\1 /' | sort | uniq -c | sort -rn | head -40
echo "DIFF $(git diff -- config/crd/bases/hermes.agent_hermesinstances.yaml | gzip -9c | base64 -w0)"
