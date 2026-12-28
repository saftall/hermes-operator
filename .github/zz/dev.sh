#!/bin/bash
set -uo pipefail
make setup-envtest >/tmp/e 2>&1 || make envtest >>/tmp/e 2>&1 || tail -5 /tmp/e
V=$(grep -oP '^ENVTEST_K8S_VERSION\s*\??:?=\s*\K\S+' Makefile); T=$(ls bin/setup-envtest* 2>/dev/null | head -1); [ -n "$T" ] || { GOBIN=$PWD/bin go install sigs.k8s.io/controller-runtime/tools/setup-envtest@latest; T=bin/setup-envtest; }
case "$V" in ''|*shell*|*'$'*) V=1.32;; esac; export KUBEBUILDER_ASSETS="$($T use $V -p path)"; echo "envtest $V $KUBEBUILDER_ASSETS"
go vet ./internal/... ./api/... ./cmd/... || exit 1
shellcheck --version | sed -n 2p; python3 - <<'P'
s=open('internal/resources/workspace_seed.go').read(); b=s.split('const workspaceSeedScript = `')[1]; b=b[:b.index('exit 0\n`')+7]
for k,v in {'InitialDirsKey':'__hermes_initial_dirs__','agentConfigFile':'config.yaml','selfConfigPatchKey':'selfconfig.yaml'}.items(): b=b.replace('` + '+k+' + `',v)
open('/tmp/s.sh','w').write(b)
P
shellcheck -s sh /tmp/s.sh; sc=$?
f() { grep -E '^( *--- (FAIL|PASS)|ok|FAIL|panic|Ran|\s+\[FAIL|.*_test\.go:[0-9]+)|Error|expected|actual|Expected|to equal|skipped|added' | head -${1:-80}; }
go test ./internal/resources/ ./internal/webhook/ ./api/... >/tmp/u 2>&1; u=$?; f <<<"$(cat /tmp/u)"
go test ./internal/resources/ -run 'Workspace' -v 2>&1 | grep -E '^ *---'
go test ./internal/controller/ -ginkgo.focus 'GitOps coexistence|HermesSelfConfig|FULL spec|idempotent' -v >/tmp/c 2>&1; c=$?; f 60 </tmp/c; [ $c = 0 ] || grep -B2 -A25 '\[FAILED\]' /tmp/c | head -80
echo "== red: earlier requests are not kept"
sed -i 's/if err := keepSelfConfigKeys(.*); err != nil {/if err := error(nil); err != nil {/' internal/controller/hermesinstance_controller.go internal/controller/hermesselfconfig_controller.go; git diff --stat
go test ./internal/controller/ -ginkgo.focus 'keeps the workspace files' >/tmp/r 2>&1; r=$?; grep -A12 '\[FAILED\]' /tmp/r | head -30
echo "RESULT shellcheck=$sc unit=$u envtest=$c red=$r"; [ $sc$u$c = 000 ] && [ $r != 0 ]
