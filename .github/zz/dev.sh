#!/bin/bash
set -uo pipefail
make manifests generate envtest >/tmp/o 2>&1 || { tail -30 /tmp/o; exit 1; }
KUBEBUILDER_ASSETS="$(bin/setup-envtest use 1.33.0 --bin-dir "$PWD/bin" -p path)"; export KUBEBUILDER_ASSETS
go build ./... && go vet ./... || exit 1
(cd test/conformance && go vet ./...) || exit 1
go test $(go list ./... | grep -vE '/internal/controller$|/test/') 2>&1 | grep -v 'no test files' | tail -40 &
go test ./internal/controller/ 2>&1 | grep -vE '^\s*$|^20|INFO|DEBUG' | tail -80 > /tmp/ctl; c=${PIPESTATUS[0]}; wait $!; u=$?
cat /tmp/ctl; echo "RESULT controller=$c unit=$u"; [ $c = 0 ] && [ $u = 0 ]
