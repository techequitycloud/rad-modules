#!/usr/bin/env bash
# Tests for restart_stopped_services.sh. tofu is a shell function and the module's
# script a stand-in, so nothing reaches Google. Run: ./restart_stopped_services_test.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK=$(mktemp -d)
mkdir -p "$WORK/modules/App_CloudRun/scripts" "$WORK/modules/Site_CloudRun"
echo 'echo "CALL $1 $2 $3 $4 [${5:-}] [${6:-}]"; exit "${RESTORE_RC:-0}"' > "$WORK/modules/App_CloudRun/scripts/set-copies.sh"
SERVING_REVISIONS="$WORK/revisions"
# shellcheck source=restart_stopped_services.sh
. "$SCRIPT_DIR/restart_stopped_services.sh"
cd "$WORK/modules/Site_CloudRun" || exit 1

failures=0
check() {
    if [ "$2" = "$3" ]; then echo "  ✅ $1"; else
        echo "  ❌ $1: expected '$2', got '$3'"; failures=$((failures + 1)); fi
}

STATE=''
tofu() { printf '%s' "$STATE"; }
resource() { # account revision
    printf '{"values":{"root_module":{"child_modules":[{"address":"module.app_cloudrun","resources":[{"address":"module.app_cloudrun.null_resource.stop_before_update[0]","type":"null_resource","name":"stop_before_update","values":{"triggers":{"always_run":"b1","service_name":"site","project_id":"proj","region":"europe-west1","account":"%s","revision":"%s"}}}]}]}}}' "$1" "$2"
}
calls() { restart_stopped_services | grep CALL; }
fresh() { : > "$SERVING_REVISIONS"; }

echo "restart_stopped_services:"
STATE=$(resource "" "site-00007")
out=$(restart_stopped_services); rc=$?
check "starts the version that served before" "CALL restore site proj europe-west1 [] [site-00007]" "$(grep CALL <<< "$out")"
check "returns 0" 0 $rc

fresh; STATE=$(resource "creator@proj.iam.gserviceaccount.com" "site-00007")
check "passes the module's account" "CALL restore site proj europe-west1 [creator@proj.iam.gserviceaccount.com] [site-00007]" "$(calls)"

fresh; STATE=$(resource "" "site-00007"); remember_serving_revisions
STATE=$(resource "" ""); remember_serving_revisions
check "keeps the version of the first attempt when the second sees none" "CALL restore site proj europe-west1 [] [site-00007]" "$(calls)"

fresh; STATE=$(resource "" "")
check "lets the module's script choose when no version is known" "CALL restore site proj europe-west1 [] []" "$(calls)"

fresh; STATE='{"values":{"root_module":{"resources":[{"type":"null_resource","name":"other","values":{"triggers":{"service_name":"x"}}}]}}}'
check "does nothing for other modules" "" "$(restart_stopped_services)"
STATE=''
check "does nothing without a state" "" "$(restart_stopped_services)"
STATE='not json'
check "does nothing with an unreadable state" "" "$(restart_stopped_services)"

STATE=$(resource "" "site-00007"); export RESTORE_RC=1
out=$(restart_stopped_services); rc=$?
check "warns when the start fails" 1 "$(grep -c '^WARNING: site may still be stopped' <<< "$out")"
check "returns 0 when the start fails" 0 $rc

if [ $failures -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo "All passed."
