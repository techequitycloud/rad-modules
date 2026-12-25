# Pipelines and CI internals

Internal reference (not published to the docs site). The rules an agent must follow are summarised in `CLAUDE.md` ("Deployment pipelines: rules"); this file holds the detail and the history behind them. Keep it accurate when you change a pipeline, a script under `rad-ui/automation/scripts/` or a workflow.

## CI workflows (all manual-only)

Every workflow is `workflow_dispatch` only (owner decision 2026-10-13, Actions spending limit); `scripts/ci-local.sh` runs the same checks locally. `terraform-ci.yml` (format, validate, tflint, test, Trivy) validates **every** module on a manual dispatch; its changed-module detection only applied to the old push/PR triggers. The `test` matrix excludes `AKS_GKE`, `Bank_GKE`, `EKS_GKE` and `MC_Bank_GKE` because their plan-run configures the kubernetes/helm providers from computed nested blocks that `mock_provider` cannot override (`TEST_EXCLUDE` in `ci-local.sh` mirrors it).

**Mock providers differ at `command = plan`.** Terraform leaves a mocked resource's computed attributes unknown; OpenTofu fills them with generated values (random mixed-case strings, empty lists for computed nested blocks). So a test can pass on one and fail on the other: (1) a mocked `random_id.hex` such as `XI5VmJx9YoV` reaches a resource name and fails the provider's name regex — pin `mock_resource "random_id" { defaults = { hex = "a1b2" } }`; (2) an output indexing a computed block with `[0]` hits an empty list — write `one(x[*].attr)` in the module.

The other workflows: `cloudbuild-lint.yml` (step-arg limits, below), `convention-check.yml` (`scripts/check_conventions.py`), `docs-published.yml` (`scripts/check_docs_published.py`), and the two Claude reviewers:
- **`claude-pr-review.yml`** (job "Semantic Review"; pass `pr_number`, optional `base_ref`). It **refuses a PR from a fork** rather than run the fork's code with the job's secrets; review those locally with `ci-local.sh --ai`.
- **`claude-weekly-audit.yml`** (the formerly weekly convention and doc audit) opens or comments on a `doc-audit` issue when the Claude narrative is anything but `CLEAN` or `check_conventions.py` prints a `FAIL` (that adds the `convention-drift` label). **It needs an Anthropic key:** the "Resolve the Anthropic API key" step exits 1 when neither source yields one, so the run stops there and opens no issue, even for a convention `FAIL`.
- Both resolve the key from Secret Manager first (`anthropic-api-key` in `GCP_PROJECT_ID`, via WIF), fall back to the `ANTHROPIC_API_KEY` repo secret, and print which source they used. Rotate in Secret Manager.
- Both use `claude-haiku-4-5` unless the repo variable `CLAUDE_REVIEW_MODEL` is set, and print the run's cost.
- Both fail loudly (#995, #1013): an auth failure or an empty review turns the job red. A red run is therefore ambiguous — read the log first. `api_error_status 400 / "Credit balance is too low"` with zero tokens means the reviewer never ran.

## Deployment pipelines (`rad-ui/automation/`)

The RAD platform's Cloud Build pipelines live here, not just the module catalog:
`cloudbuild_deployment_{create,update,destroy,purge}.yaml`. They are driven by
Cloud Build triggers that read the YAML from `main` at trigger time
(`git_file_source` in `rad-automation`'s `cloudbuild.tf`), so a merge to `main`
takes effect on the next run — there is no separate deploy step.

**A Cloud Build step's inline script is capped at 10,000 characters, and exceeding
it means the build never starts.** The failure is `invalid build: invalid .steps
field: build step 0 arg 1 too long (max: 10000)` — not a step failure, so there is
no step output to read and the message names nothing you were working on. Adding an
explanatory comment block to the destroy pipeline's first step took it to 10,164 and
broke every destroy on the platform until trimmed. Run
`python3 rad-ui/automation/check_step_arg_limits.py` after touching any
`cloudbuild_*.yaml`; it fails over the limit and warns above 9,000. **It is also
checked** by `.github/workflows/cloudbuild-lint.yml` (manual-only now) and by
`bash scripts/ci-local.sh --only cloudbuild-args` — a red result there
means one of the limits below was crossed, not a real pipeline bug. The largest
steps already sit at 8–9k, so the margin is thinner than it looks.

**The real fix for a step approaching the limit is to extract its script to a file
under `rad-ui/automation/scripts/`, not to trim comments.** The create, update, and
destroy pipelines' Apply/prepare steps now live in
`scripts/apply_infrastructure.sh`, `scripts/apply_infrastructure_update.sh`, and
`scripts/prepare_destroy.sh` respectively — the YAML step just stages and sources
the script. The update pipeline's dependency-cycle recovery is a fourth extracted
script, `scripts/handle_plan_cycle.sh`, invoked as `/pipeline/handle_plan_cycle.sh`
from the plan step; it first shipped inline at 12,429 characters and broke every
UPDATE for every module until it was reverted and extracted. (The destroy
pipeline's separate `Destroy Infrastructure` step, holding
`DESTROY_MAX_ATTEMPTS` and the GKE state-repair logic below, is still inline —
extraction is per-step, not all-or-nothing per pipeline.) `check_step_arg_limits.py`
also enforces a **second, unrelated rule**: any Cloud Build `volumes:` name must be
used by two or more steps, or the build is rejected outright
(`invalid build: Volume "X" is used only once, need twice or more`) — the shared
`pipeline-scripts` volume that stages extracted scripts must be mounted by both the
staging step and every step that sources from it, or this fires. Confirmed live
2026-08-06: an extraction that staged the script but only referenced the volume in
one step broke every destroy in production (7 failed deployments) until fixed.

**`check_step_arg_limits.py` also fails a step that prints the contents of `terraform.tfvars.json`** (`cat …tfvars`, `jq '.' …tfvars`): it holds every sensitive variable in plaintext and the build log is readable by the deployment's owner. Printing key names (`jq keys`) is fine.

**Sensitive module variables arrive by reference.** rad-automation's `deployment_create` writes each sensitive variable the platform holds in Secret Manager BLANK to `files/terraform.tfvars.json` and names its secret in `files/sensitive-refs.json` (`{"<name>": "projects/<p>/secrets/deployment-var-<id>-<name>/versions/latest"}`). `scripts/resolve_sensitive_refs.sh` reads each one into the build's LOCAL tfvars before `tofu plan` (create and update fail closed; destroy runs it from `prepare_destroy.sh` with `--best-effort`, which tolerates only a MISSING secret, applies it blank and logs `RAD_SENSITIVE_REFS_MISSING`, so a deployment can always be torn down). The webapp keeps the secrets until a destroy SUCCEEDS (notification_status deletes them then), so a failed destroy's retry gets the real values. Ownership is exact: the deployment ID must be `[A-Za-z0-9_]{1,64}` and the name a Terraform identifier (refused, never cleaned or truncated); the whole ref must equal `projects/<p>/secrets/deployment-var-<id>-<name>/versions/latest`; and the secret's `rad-deployment-id`/`rad-variable-name` annotations must match before the value is read (secrets created before annotations get the exact-name check only). An ownership failure fails every build, destroy included. Only names that deployment_create accepted appear: it refuses any name the module does not declare sensitive. It fills only a blank and prints names only. Only a sidecar that does not exist (`No URLs matched` or an object `NotFoundException: 404`) means "nothing to do"; any other read failure (403, 503, timeout, missing bucket) is `REFS_UNREADABLE`: fatal on create and update, a warning on destroy. Failures print `RAD_SENSITIVE_REFS_FAILED: <CODE>: <message> -- <fix>`; the codes are listed in the script header and matched by rad-automation's failure diagnosis. Values are trimmed as the webapp's `getSecretValue` trimmed them, and spliced in by `python3` so that every other number keeps its literal (the image's jq is Debian's 1.6, which rewrites `1.10` and large integers). No refs file means an older deployment, and nothing happens. The build SA's access is the conditional `deployment-var-` bindings in rad-automation `iam_permissions.tf` (secretAccessor for values, viewer for the annotations). So the local tfvars holds real values, which is one more reason for the rule below.

**Never put state JSON, tfvars or plan files in a log, an upload or an archive** (#1098, #1106). Destroy uploads only a value-free inventory made by `scripts/redact_state_json.sh` (nothing is uploaded if redaction fails); every deployment archive `tar` excludes `terraform.tfvars.json`, `.terraform`, `tfplan*` and `*.tfplan`. Keep both when you touch these steps.

**Other load-bearing pipeline details** (#1092, #1093, #1098):
- Create and update run the `-refresh-only` apply only when the module has a `kubernetes_ready` output; otherwise the next plan refreshes state itself.
- Clones are `git clone --depth 1`. Destroy's first attempt passes `-refresh=false` when the reconcile refresh before it succeeded.
- The provider cache in GCS was removed (#1093); every `init` downloads providers.
- Create and update export `RAD_RUN_TOKEN` (the build id, written to `/workspace/.rad_run_token`; each apply retry gets a new one). It exists for modules whose "run on every apply" trigger keys on it instead of `timestamp()` (partner-modules' `App_CloudRun/run_token.tf`); no module in this repo reads it yet.

**After editing anything under `rad-ui/automation/`, run `bash scripts/ci-local.sh --only cloudbuild-args --only pipeline-scripts`.** The second section runs `bash -n` on every script and every `scripts/*_test.sh`; add a case to the matching `_test.sh` when you change a script's behaviour.

**An invalid build produces no logs.** `gcloud builds log <id>` shows nothing;
the reason is in `statusDetail` on the build record — use
`gcloud builds describe <id> --format="value(status,statusDetail)"`.

**Create/update applies self-heal an orphaned resource instead of failing outright
on a flaky creation-wait.** `self_heal_orphaned_creates()` (in the extracted apply
scripts) triggers on `Error waiting for (creating|Create)`, `already own it`,
`Error 409:.*already exists`, or `Quota Preference with dimension.*already exist`:
the Terraform provider's
`Create()` doesn't call `SetId()` until its own wait-for-ready poll succeeds, so a
resource that was genuinely created in GCP but whose poll flaked leaves state with
no entry for it — the next apply then tries to create it again and hits `409 already
exists`. The self-heal `tofu import`s any planned-create
`google_sql_database_instance`/`google_container_cluster`/`google_storage_bucket`/`google_cloud_quotas_quota_preference`
by its live resource ID, re-plans, and retries the apply once if anything imported.
Scoped to those four resource types only — a different resource type failing the
same way still needs a manual `tofu import`.

Two details of that self-heal are load-bearing and easy to undo:
- **Addresses are matched inside nested modules, not just at the root.** The glob is
  `*google_storage_bucket.*` (leading wildcard), because a real address looks like
  `module.app_cloudrun.module.app_storage.google_storage_bucket.buckets["addons"]`.
  The required trailing dot is what keeps `google_storage_bucket_object` and
  `google_storage_bucket_iam_member` from over-matching.
- **`google_cloud_quotas_quota_preference` cannot be healed any other way.** Its name
  is a server-generated UUID that the config never knows, and the Cloud Quotas API has
  **no delete** — so "remove it and let Terraform recreate it" is not available. The
  self-heal instead lists live preferences under the parent and matches on
  `service` + `quota_id` + exact `dimensions` to recover the name, then imports
  `<parent>/locations/global/quotaPreferences/<name>`. No match means a real failure,
  not an orphan, and it is left alone.

**Create/update run a target-project preflight before `tofu plan`, and retry an apply ONCE only on an allowlisted transient failure.** `scripts/preflight_target_project.sh` checks, as the impersonated `resource_creator_identity`, that the project is visible and ACTIVE, billing is enabled, and the identity holds `serviceusage.services.enable`; a definitive problem prints one `RAD_PREFLIGHT_FAILED: <CODE>: <message + fix command>` line and fails the step (codes in the script header — the webapp matches on them). It skips when this build may create the project (`create_project`), and **fails open** on anything it cannot read — a false block is worse than the slow failure it replaces. Never run on destroy/purge. The apply budget is 2, but attempt 2 runs only when EVERY Error block matches `scripts/apply_retry_policy.sh` (Google 5xx/429, 409 concurrency, stale plan, SERVICE_DISABLED / IAM 403 only when THIS apply enabled the API / granted IAM). Provisioner errors (the Medusa Kaniko case), "already exists", quota and setIamPolicy-style denials are never retried. Add a signature there with a test case in `apply_retry_policy_test.sh`, never a broader regex.

The preflight's codes are `PROJECT_NOT_ACCESSIBLE`, `PROJECT_NOT_ACTIVE`, `BILLING_DISABLED` and `IAM_PERMISSION_MISSING` (the `fail` calls in the script are the contract); an undeterminable check prints `RAD_PREFLIGHT_WARNING:` and continues, a pass `RAD_PREFLIGHT_OK:`, a skip `RAD_PREFLIGHT_SKIPPED:`. `RAD_PREFLIGHT=off` in the step env disables it. **Renaming or adding a code here needs the matching rule in BOTH webapp copies and their shared fixture.**

**A topology swap that cycles the plan graph is recovered by a two-phase apply.**
`scripts/handle_plan_cycle.sh` runs only when the plan log contains `Error: Cycle`
(grep with `-a`, and against an ANSI-stripped log — Terraform colourises `Error:`
separately from the message, so a plain grep for the literal string matches nothing).
It re-plans once under `TF_LOG_CORE=debug` — deliberately **not** `TF_LOG=debug`, which
would also turn on provider logging and write secrets into the build log — to capture
the cycle's *edges*, since the error names only its members. It then applies the plan's
deletions first with `-target`, re-plans, and hands a now-acyclic plan back to the
caller. Two safety properties: only resource changes whose action is exactly
`["delete"]` are targeted (a replace, `["delete","create"]`, is excluded, so this
changes *when* something is destroyed, never *what*), and a `moved` instance must have
**both** its prior and new addresses targeted or OpenTofu refuses the targeted plan
outright. Phase 1 is `plan -destroy`, not `apply -target`.

**All four pipelines refuse to start while an older build for the same deployment is running** (`scripts/guard_concurrent_build.sh`, #1026). Two builds share one state file; on 2026-08-19 an update cleared a running create's lock as "stale" and both failed after 46 real resources. The guard lists `--ongoing` builds and matches the deployment id client-side (a server-side substitution filter took >150s). The oldest build wins, so two that start together don't refuse each other. It **fails closed**: if it cannot complete the check it stops the build (exit 2), and only after the check passes does it clear a leftover lock itself (`LOCK_PATH`). Keep the lock clear inside the guard, never before it.

**Purge no longer deletes the GCS deployment folder outright.** `cloudbuild_deployment_purge.yaml`
now reports the folder's size/file count and **retains** the Terraform state and
deployment files instead of `gsutil -m rm -r`-ing them — actual deletion moved to
`rad-automation`'s `deployment_cleanup` Phase 3, which runs after a soft-delete grace
period. This changes what "purge" means operationally: it no longer immediately frees
the GCS prefix, and a purge followed immediately by a re-deploy to the same
deployment ID will still find the old state/files present.

**The destroy pipeline decides "nothing to destroy" from state CONTENTS, never file
existence.** `backend.tf` and an empty state object are both written during
preparation, before anything is applied, so their presence proves nothing — an
earlier guard keyed on `backend.tf` refused a deployment whose state held
`serial: 1, resources: []`. It now derives the state path from `backend.tf`'s own
bucket/prefix and counts `.resources`: unreadable → refuse, 0 or absent → skip
Terraform and run the GCS cleanup, 1+ → refuse and name the orphaning risk.

**Destroy runs ONE attempt by default (`DESTROY_MAX_ATTEMPTS`, default 1) — do not
raise it to wait out a blocked destroy.** GCP frees Direct VPC Egress's
`serverless-ipv4-*` addresses usually 20–30 minutes, sometimes more than an hour, after
the owning Cloud Run services are deleted, and a previous 6-attempt/300s-backoff budget sized to outlast that window
could not: one real destroy burned 39m3s of billed build time and still failed. Build
minutes cost money; an operator re-running the delete once the addresses have drained
does not. On that error signature the failure now names the cause and the wait.
The **GKE state repair is deliberately exempt** from the budget — when
`google_container_cluster` is destroyed before `kubernetes_namespace_v1`, the
provider falls back to `localhost:80` and every `kubernetes_*` destroy fails
`connection refused` *permanently*, so re-running would loop forever; it repairs
state and retries once, waiting for nothing. Fail-fast is right for what time fixes,
wrong for corrupted state.

**Because there is only one attempt, state is reconciled with reality BEFORE it — not
only before a retry.** A resource GCP has already removed but state still lists is
planned for deletion, and the provider answers 404. That is an error, not a no-op, so
the destroy fails; and because the failure changes nothing, every later attempt fails
identically and the deployment can never be deleted, billing a full build each time.
Confirmed live 2026-08-17: a destroy deleted three buckets at 23:29 and then ended at
23:32 on three `Error 404: The specified bucket does not exist., notFound` for those
same buckets. Reconciling only before a *retry* was dead code once the budget dropped
to one attempt.
