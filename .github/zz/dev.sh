#!/bin/bash
set -uo pipefail
make manifests generate envtest >/tmp/o 2>&1 || { tail -30 /tmp/o; exit 1; }
KUBEBUILDER_ASSETS="$(bin/setup-envtest use 1.33.0 --bin-dir "$PWD/bin" -p path)"; export KUBEBUILDER_ASSETS; ls "$KUBEBUILDER_ASSETS" || exit 1
go vet ./api/... ./internal/... ./cmd/... || exit 1
(cd test/conformance && go vet ./...) || exit 1
go test ./api/... ./internal/webhook/ ./internal/resources/ 2>&1 | tail -40 & 
go test ./internal/controller/ 2>&1 | grep -vE '^\s*$|^20|INFO|DEBUG' | tail -60 > /tmp/ctl; c=${PIPESTATUS[0]}; wait $!; u=$?
cat /tmp/ctl; echo "controller=$c unit=$u"
F='without the defaulting webhook'; T='TestDefaulter_FillsTheRestOfAPartialBlock|TestBuiltInDefaults|TestValidator_AllowsAnEmptySpec'
go test ./internal/webhook/ -run "$T" -v | grep -E '^ *---'
echo "== red 1: the schema defaults of main are back (types and CRDs)"
git fetch -q --depth 1 https://github.com/stubbi/hermes-operator main && git checkout -q FETCH_HEAD -- api config/crd
go test ./internal/controller/ -ginkgo.focus "$F" 2>&1 | grep -E 'Expected|to equal|to be|^ok|^FAIL|Passed|\[FAIL\]' | head; r1=${PIPESTATUS[0]}
git checkout -q HEAD -- api config/crd
echo "== red 2: no built-in defaults after the cluster defaults"
sed -i '/ApplyClusterDefaults(inst, builtInDefaults())/d' internal/webhook/webhook_hermesinstance_default.go
go test ./internal/webhook/ -run "$T" -v 2>&1 | grep -E '^ *---'; r2=${PIPESTATUS[0]}
echo "RESULT controller=$c unit=$u red1=$r1 red2=$r2"; [ $c = 0 ] && [ $u = 0 ] && [ $r1 != 0 ] && [ $r2 != 0 ]
