#!/usr/bin/env bash
# Fill the build's LOCAL terraform.tfvars.json with the sensitive module
# variables the platform keeps in Secret Manager, so their values never have to
# be stored in the deployments bucket.
#
# WHY. The webapp keeps each sensitive variable (a GitHub PAT, an API key) in a
# secret of the deployment's own, `deployment-var-<deploymentId>-<name>`, and
# publishes it BY REFERENCE: rad-automation's deployment_create writes the
# variable BLANK to files/terraform.tfvars.json and the reference to
# files/sensitive-refs.json beside it ({"<name>": "projects/<p>/secrets/<id>/
# versions/latest"}). Before this, the value itself sat in terraform.tfvars.json
# in the bucket. This script reads each referenced secret at apply time and
# writes it into ./terraform.tfvars.json in the module directory -- the copy
# the build already downloaded, which every archive excludes and no step
# uploads or prints (CLAUDE.md, "Deployment pipelines: rules").
#
# Run in the module directory, before `tofu plan`. Environment:
#   PROJECT_ID     the build's project (where the secrets live)
#   DEPLOYMENT_ID  the deployment being built
#   FILES_PATH     gs://<bucket>/deployments/<module>/<id>/files
# Argument: --best-effort, for a destroy. It tolerates ONLY a secret that is
# missing, unreadable or empty -- warned loudly (RAD_SENSITIVE_REFS_MISSING)
# and applied blank -- because a destroy that fails closed on missing data
# could leave a deployment impossible to tear down, and the user has no way to
# re-enter a value on a destroy. The webapp keeps the secrets until a destroy
# SUCCEEDS, so a destroy or its retry normally finds them. A reference that
# fails the ownership checks is refused even in a destroy: that is not missing
# data, it is a reference that must not be followed.
# Create and update FAIL CLOSED on everything: applying a blank in place of a
# credential the user configured strips it from the deployment.
#
# Ownership (security review 2026-12-17). The webapp's secret name cleans
# [^a-zA-Z0-9_-] to "-", truncates, and uses "-" as its separator, so the NAME
# is ambiguous: deployment "a-b" + variable "c" and deployment "a" + variable
# "b-c" are both deployment-var-a-b-c. So this script
#   1. refuses (never cleans) a DEPLOYMENT_ID outside [A-Za-z0-9_]{1,64} and a
#      variable name that is not a Terraform identifier, and any id over 255;
#   2. compares the WHOLE reference to the one string computed for (this
#      deployment, this name) -- no prefix or pattern match;
#   3. reads the secret's `rad-deployment-id` / `rad-variable-name`
#      annotations (set by the webapp at creation) and refuses a mismatch
#      BEFORE reading the value. A secret created before the annotations has
#      none; for it, the exact name check in 1-2 is the check.
# Only names deployment_create accepted are in the refs file: it refuses any
# name the deployment's module does not declare sensitive.
#
# Never prints a value: names only. No `set -x`. Values pass through files in a
# private temp directory, never through a command line.
#
# Exit: 0 done (or nothing to do), 1 refused or unreadable.

set -uo pipefail
set +x

BEST_EFFORT=false
[ "${1:-}" = "--best-effort" ] && BEST_EFFORT=true

TFVARS="terraform.tfvars.json"

log() { echo "[$(date +'%H:%M:%S')] $1"; }

# Trust failures: always fatal, destroy included.
refuse() {
    log "❌ RAD_SENSITIVE_REFS_FAILED: $1"
    exit 1
}

# Missing data: fatal for create/update, a loud warning for a destroy.
missing() {
    if [ "$BEST_EFFORT" = true ]; then
        log "⚠️  RAD_SENSITIVE_REFS_MISSING: $1 -- destroying with this variable BLANK"
        return 0
    fi
    log "❌ RAD_SENSITIVE_REFS_FAILED: $1"
    exit 1
}

for v in PROJECT_ID DEPLOYMENT_ID FILES_PATH; do
    [ -n "${!v:-}" ] || refuse "$v is not set"
done

umask 077
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# No sidecar: a deployment built before references existed. Its tfvars carry
# whatever they carry; nothing to do.
if ! gsutil -q cp "$FILES_PATH/sensitive-refs.json" "$WORK/refs.json" 2>/dev/null; then
    log "ℹ️  No sensitive-refs.json - no sensitive variables to resolve"
    exit 0
fi

jq -e 'type == "object"' "$WORK/refs.json" >/dev/null 2>&1 || refuse "sensitive-refs.json is not a JSON object"

COUNT=$(jq 'length' "$WORK/refs.json")
if [ "$COUNT" = "0" ]; then
    log "ℹ️  No sensitive variables referenced"
    exit 0
fi

if [ ! -f "$TFVARS" ] || ! jq -e 'type == "object"' "$TFVARS" >/dev/null 2>&1; then
    missing "$TFVARS is missing or not a JSON object"
    exit 0
fi

# 1. Refused, never cleaned: an id with "-" (the separator) or anything the
#    webapp's cleaning would change could alias another deployment's names.
printf '%s' "$DEPLOYMENT_ID" | grep -Eq '^[A-Za-z0-9_]{1,64}$' \
    || refuse "DEPLOYMENT_ID is not an unambiguous id"

log "🔐 Resolving $COUNT sensitive variable(s) from Secret Manager..."

while IFS= read -r name; do
    if ! printf '%s' "$name" | grep -Eq '^[A-Za-z_][A-Za-z0-9_-]{0,127}$'; then
        refuse "a reference names an invalid variable"
    fi
    secret_id="deployment-var-${DEPLOYMENT_ID}-${name}"
    [ "${#secret_id}" -le 255 ] || refuse "the secret id for \"$name\" is over 255 characters"
    # 2. The WHOLE reference, against the one string it may be.
    ref=$(jq -r --arg n "$name" '.[$n] | if type == "string" then . else "" end' "$WORK/refs.json")
    if [ "$ref" != "projects/${PROJECT_ID}/secrets/${secret_id}/versions/latest" ]; then
        refuse "the reference for \"$name\" is not this deployment's own secret"
    fi
    version="latest"

    # Fill only a blank. A non-blank value is a file that still carries it.
    if ! jq -e --arg n "$name" '(.[$n] // "") as $v | ($v == "" or $v == {} or $v == [])' "$TFVARS" >/dev/null; then
        log "ℹ️  $name already has a value in $TFVARS - left as it is"
        continue
    fi

    # 3. Whose secret is it, by its own annotations, before reading a value.
    if ! gcloud secrets describe "$secret_id" --project="$PROJECT_ID" --format=json \
            --quiet > "$WORK/meta.json" 2>"$WORK/err"; then
        missing "could not describe the secret for \"$name\" ($(head -c 200 "$WORK/err" | tr '\n' ' '))"
        continue
    fi
    owner=$(jq -r '(.annotations // {})["rad-deployment-id"] // ""' "$WORK/meta.json")
    owned_name=$(jq -r '(.annotations // {})["rad-variable-name"] // ""' "$WORK/meta.json")
    if [ -n "$owner" ] || [ -n "$owned_name" ]; then
        if [ "$owner" != "$DEPLOYMENT_ID" ] || [ "$owned_name" != "$name" ]; then
            refuse "the secret for \"$name\" is annotated with a different owner"
        fi
    else
        log "ℹ️  $name: secret predates owner annotations; exact name match only"
    fi

    if ! gcloud secrets versions access "$version" --secret="$secret_id" --project="$PROJECT_ID" \
            --quiet > "$WORK/value" 2>"$WORK/err"; then
        missing "could not read the secret for \"$name\" ($(head -c 200 "$WORK/err" | tr '\n' ' '))"
        continue
    fi
    if [ ! -s "$WORK/value" ]; then
        missing "the secret for \"$name\" is empty"
        continue
    fi

    # Raw file -> JSON string -> into the tfvars, so the value never appears
    # on a command line (jq -R -s reads stdin raw; --slurpfile reads JSON).
    jq -R -s '.' < "$WORK/value" > "$WORK/value.json"
    if jq --arg n "$name" --slurpfile v "$WORK/value.json" '.[$n] = $v[0]' "$TFVARS" > "$WORK/tfvars.json"; then
        cat "$WORK/tfvars.json" > "$TFVARS"
        log "✅ $name resolved"
    else
        refuse "could not write \"$name\" into $TFVARS"
    fi
    rm -f "$WORK/value" "$WORK/value.json" "$WORK/tfvars.json" "$WORK/meta.json"
done < <(jq -r 'keys[]' "$WORK/refs.json")

log "✅ Sensitive variables resolved into the local $TFVARS (not uploaded)"
exit 0
