#!/usr/bin/env bash
# Starts the old version of a site again after a failed update.
#
# Some Cloud Run apps keep their database in a file that only one container may
# use. Before an update of such an app, the module sets the service to zero
# containers (App_CloudRun/stop_before_update.tf) and back to automatic scaling
# afterwards. When the apply fails in between, the second step never runs and the
# site would stay stopped, although its old version still works.
#
# The state names the services: null_resource.stop_before_update records them in
# its triggers. A module without that resource has nothing to start.
#
# Sourced by apply_infrastructure_update.sh, which calls this from its EXIT trap.
# Never changes the exit code: the update has already failed.

restart_stopped_services() {
    local services name project region account
    services=$(tofu show -json 2>/dev/null | jq -r '
        [.. | objects | select(.type? == "null_resource" and .name? == "stop_before_update") | .values.triggers]
        | .[] | select(.service_name != null)
        | [.service_name, .project_id, .region, (.account // "")] | join("|")' 2>/dev/null) || return 0
    [ -n "$services" ] || return 0

    while IFS='|' read -r name project region account; do
        echo "The update failed. Starting the old version of $name again."
        if ! gcloud run services update "$name" --project="$project" --region="$region" \
            --scaling=auto --quiet ${account:+--impersonate-service-account="$account"} < /dev/null; then
            echo "WARNING: $name may still be stopped. To start it:"
            echo "  gcloud run services update $name --project=$project --region=$region --scaling=auto"
        fi
    done <<< "$services"
    return 0
}
