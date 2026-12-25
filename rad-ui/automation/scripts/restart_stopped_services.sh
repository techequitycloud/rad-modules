#!/usr/bin/env bash
# Starts the old version of a site again after a failed update.
#
# Some Cloud Run apps keep their database in a file that only one container may
# use. Before an update of such an app, the module sets the service to zero
# containers (App_CloudRun/stop_before_update.tf) and starts it afterwards. When
# the apply fails in between, the site would stay stopped, although its old
# version still works.
#
# The state holds what is needed: the triggers of null_resource.stop_before_update.
# The module's own script does the start, because the obvious command, "gcloud run
# services update --scaling", also starts the failed version. That gives two
# containers on one database file, and it destroyed a database in a test.
#
# Sourced by apply_infrastructure_update.sh, which calls this from its EXIT trap,
# in the module's folder. Never changes the exit code: the update already failed.

SERVING_REVISIONS="${SERVING_REVISIONS:-/workspace/.serving_revisions}"

stopped_services() {
    tofu show -json 2>/dev/null | jq -r '
        [.. | objects | select(.type? == "null_resource" and .name? == "stop_before_update") | .values.triggers]
        | .[] | select(.service_name != null)
        | [.service_name, .project_id, .region, (.account // ""), (.revision // "")] | join("|")' 2>/dev/null
}

# Before a second attempt. The site is stopped then, so the next plan can no
# longer see which version served the visitors. The first name stays.
remember_serving_revisions() {
    local name project region account revision
    while IFS='|' read -r name project region account revision; do
        if [ -n "$revision" ] && ! grep -qs "^$name|" "$SERVING_REVISIONS"; then
            echo "$name|$revision" >> "$SERVING_REVISIONS"
        fi
    done <<< "$(stopped_services)"
    return 0
}

restart_stopped_services() {
    local services script name project region account revision
    services=$(stopped_services) || return 0
    [ -n "$services" ] || return 0
    remember_serving_revisions
    for script in ../App_CloudRun/scripts/set-copies.sh scripts/set-copies.sh; do
        [ -f "$script" ] && break
    done

    while IFS='|' read -r name project region account revision; do
        revision=$(sed -n "s/^$name|//p" "$SERVING_REVISIONS" 2>/dev/null | head -1)
        echo "The update failed. Starting the old version of $name again, if it is stopped."
        if ! bash "$script" restore "$name" "$project" "$region" "$account" "$revision" < /dev/null; then
            echo "WARNING: $name may still be stopped. Do not start it with 'gcloud run services update':"
            echo "WARNING: that can damage its database. Correct the cause above and run the update again."
        fi
    done <<< "$services"
    return 0
}
