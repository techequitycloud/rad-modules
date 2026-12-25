#!/usr/bin/env bash
# Tests for restart_stopped_services.sh. tofu and gcloud are shell functions here,
# so nothing reaches Google. Run: ./restart_stopped_services_test.sh

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=restart_stopped_services.sh
. "$SCRIPT_DIR/restart_stopped_services.sh"

failures=0
check() {
    if [ "$2" = "$3" ]; then echo "  ✅ $1"; else
        echo "  ❌ $1: expected '$2', got '$3'"; failures=$((failures + 1)); fi
}

STATE=''
GCLOUD_RC=0
tofu() { printf '%s' "$STATE"; }
gcloud() { echo "CALL $*"; return "$GCLOUD_RC"; }

resource() { # account
    printf '{"values":{"root_module":{"child_modules":[{"address":"module.app_cloudrun","resources":[{"address":"module.app_cloudrun.null_resource.stop_before_update[0]","type":"null_resource","name":"stop_before_update","values":{"triggers":{"always_run":"b1","service_name":"site","project_id":"proj","region":"europe-west1","account":"%s"}}}]}]}}}' "$1"
}

echo "restart_stopped_services:"
STATE=$(resource "")
out=$(restart_stopped_services); rc=$?
check "starts the service" "CALL run services update site --project=proj --region=europe-west1 --scaling=auto --quiet" "$(grep CALL <<< "$out")"
check "returns 0" 0 $rc

STATE=$(resource "creator@proj.iam.gserviceaccount.com")
check "uses the module's account" 1 "$(restart_stopped_services | grep -c 'impersonate-service-account=creator@proj')"

STATE='{"values":{"root_module":{"resources":[{"type":"null_resource","name":"other","values":{"triggers":{"service_name":"x"}}}]}}}'
check "does nothing for other modules" "" "$(restart_stopped_services)"

STATE=''
check "does nothing without a state" "" "$(restart_stopped_services)"

STATE='not json'
check "does nothing with an unreadable state" "" "$(restart_stopped_services)"

STATE=$(resource "")
GCLOUD_RC=1
out=$(restart_stopped_services); rc=$?
check "says what to do when the start fails" 1 "$(grep -c '^WARNING: site may still be stopped' <<< "$out")"
check "keeps going when the start fails" 0 $rc

if [ $failures -gt 0 ]; then echo "$failures failed"; exit 1; fi
echo "All passed."
