#!/bin/bash
# What a category without specs reports, on main and with the change.
set -uo pipefail
export KUBECONFIG=$HOME/.kube/config
git fetch -q --depth 1 origin main && git worktree add -q /tmp/main FETCH_HEAD
r() { local label=$1 dir=$2; shift 2; ( cd "$dir" && env "$@" ) >/tmp/out 2>&1; local rc=$?; sed 's/\x1b\[[0-9;]*m//g' /tmp/out > /tmp/plain; echo "RESULT $label | exit $rc | $(grep -oE 'Ran [0-9]+ of [0-9]+ Specs' /tmp/plain | tail -1) | $(grep -oE 'focus .* executed none' /tmp/plain | head -1)"; }
for c in gitops failure; do r "main: make conformance-$c" /tmp/main make conformance-$c; done
r "main: make conformance-negative, no cluster" /tmp/main KUBECONFIG=/none make conformance-negative
r "change: make conformance-negative, no cluster" "$PWD" KUBECONFIG=/none make conformance-negative
r "change: a focus that matches nothing" "$PWD/test/conformance" CONFORMANCE_REQUIRED=1 go test -v -ginkgo.focus=no-such-category ./...
r "change: make conformance-gitops" "$PWD" make conformance-gitops
exit 0
