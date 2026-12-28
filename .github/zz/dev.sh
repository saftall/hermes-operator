#!/bin/bash
set -uo pipefail
go vet ./internal/controller/ || exit 1
T='TestRemoveFailedPods|TestCountProbeFailures|TestRolledBackReason|TestIsNewer'
echo "== green"; go test ./internal/controller/ -run "$T" -v 2>&1 | grep -E '^( *--- |ok|FAIL|PASS|panic|.*\.go:)' ; g=${PIPESTATUS[0]}
f=internal/controller/autoupdate.go
sed -i 's/if !pod.DeletionTimestamp.IsZero() || /if pod.Name != sts.Name+"-0" || !pod.DeletionTimestamp.IsZero() || /; s/ || !isReplicaName(e.InvolvedObject.Name, resources.StatefulSetName(inst))/ || e.InvolvedObject.Name != resources.StatefulSetName(inst)+"-0"/' $f; git diff --stat
echo "== red: only ordinal 0, as before"; go test ./internal/controller/ -run "$T" -v 2>&1 | grep -E '^( *--- |ok|FAIL)'; r=${PIPESTATUS[0]}
echo "RESULT green=$g red=$r"; [ $g = 0 ] && [ $r != 0 ]
