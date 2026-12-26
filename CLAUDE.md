# CLAUDE.md

Guidance for Claude Code (and any agent) working in this repository. **This file is the source of truth**; if a skill, command, doc or `AGENTS.md` conflicts with it, this file wins and the other one gets fixed.

## What this repo is

`rad-modules` is a catalog of standalone OpenTofu/Terraform modules that deploy educational Google Cloud and multi-cloud Kubernetes reference architectures ("RAD Lab"). They are deployed with the `rad-launcher` CLI or by the RAD platform's Cloud Build pipelines in `rad-ui/automation/`. `README.md`, `CHANGELOG.md` and `LICENSE` at the root are upstream OpenTofu files, not this project's docs.

| Module | What it deploys |
|---|---|
| `Istio_GKE` | GKE Standard + open-source Istio (sidecar **or** ambient) + Prometheus/Jaeger/Grafana/Kiali |
| `Bank_GKE` | GKE (Autopilot/Standard) + Cloud Service Mesh + Bank of Anthos + optional ACM + Cloud Monitoring SLOs |
| `MC_Bank_GKE` | Multi-cluster GKE across regions + fleet-wide CSM + Multi-Cluster Ingress/Services + Bank of Anthos |
| `AKS_GKE` | Azure AKS registered in a GKE Fleet as a GKE Attached Cluster via Helm |
| `EKS_GKE` | AWS EKS registered in a GKE Fleet as a GKE Attached Cluster via Helm |
| `VMware_Engine` | GCVE private cloud + VPC peering + Windows jump host + vCenter credential reset |
| `Container_Migration` | GKE cluster + Compute Engine VMs (PostgreSQL source, Tomcat source, M2C workstation) for a Migrate to Containers lab |
| `Migration_Center` | Windows Server VM (MCDCv6) + Debian Linux target VMs + Migration Center registration + optional AWS asset import |
| `Gemini_Enterprise` | Gemini Enterprise app + Google Identity + GCS document data store + BigQuery data + ADK BigQuery agent on Agent Runtime + Model Armor template (Cymbal Pools demo) |

Each module is independent: no shared foundation module, no symlinks, no cross-module dependency, its own state. Lab guides are `docs/labs/<Module>.md` and deep dives `docs/modules/<Module>.md`, never inside the module directory.

## Where things are

| Need | Go to |
|---|---|
| Module spec: layout, variables/UIMeta, provider auth, local-exec rule, outputs, docs, provider versions, adding a module | `.claude/skills/module-conventions/SKILL.md` |
| GKE/mesh/Bank of Anthos modules; attached-cluster modules; repo layout | `.agent/skills/gke-application-modules`, `.agent/skills/attached-cluster-modules`, `.agent/skills/repository-context` |
| Pipeline and CI internals, incident history | `docs/dev/pipelines.md` |
| Troubleshooting a deployment | `docs/dev/troubleshooting.md` |
| Standalone Istio lab scripts (`scripts/gcp-istio-*`) | `docs/dev/lab-scripts.md` |
| Naming-limit lessons from partner-modules | `docs/dev/naming-limits.md` |

`docs/dev/` is internal and is not published to the docs site. `.agent/skills/` is Antigravity's format (used occasionally); `.claude/skills/module-conventions/SKILL.md` is only a pointer to the `.claude` copy.

## Common commands

All Terraform commands run from **within a module directory**, in a subshell so the shell's directory doesn't drift (`(cd modules/Istio_GKE && tofu validate)`):

```bash
tofu init -backend=false && tofu validate && tofu fmt -check
tofu test                       # mock providers, no GCP credentials
tflint --init --config ../../.tflint.hcl
tflint --config ../../.tflint.hcl --format compact --minimum-failure-severity=error
```

Launcher: `cd rad-launcher && python3 installer_prereq.py` once, then `python3 radlab.py` (interactive) or `python3 rad-launcher/radlab.py -m <Module> -a create -p <mgmt-project> -b <state-bucket> -f <file.tfvars>`.

Before a bare `tofu plan`/`apply` in a module directory, check for leftovers: `ls *.auto.tfvars` (loaded automatically; a stale one pins `project_id` and fails with a confusing 403) and `ls *.tfstate*` (local state from another project). The launcher and pipelines use a GCS backend and never hit this.

**Credentials are machine-global.** `gcloud auth application-default login` overwrites one ADC file for every process on the machine, including another session's running `apply`. To run a separate identity, export `CLOUDSDK_CONFIG=<dir>` **and** `GOOGLE_APPLICATION_CREDENTIALS="$CLOUDSDK_CONFIG/application_default_credentials.json"`: the Go `google` provider ignores `CLOUDSDK_CONFIG`. Details: `docs/dev/troubleshooting.md` ("PERMISSION_DENIED").

## Module rules (the full spec is the module-conventions skill)

- **HARD RULE: never interpolate `${var.*}` into a local-exec `command`** (#1106). These scripts run in Cloud Build as the platform identity, so an interpolated value is shell code (`istio_version = 1.30.3"; curl x | bash; echo "` used to execute).
  - Pass every value through the provisioner's `environment` map and use it as a **quoted** shell variable (`"$GKE_CLUSTER"`).
  - At destroy time, `environment` takes its values from `self.triggers.*`.
  - Every user-settable variable that reaches a script gets an **anchored** `validation` (`^...$`) and a `tofu test` run proving shell metacharacters are rejected (`expect_failures`).
  - Model: `modules/Istio_GKE/istiosidecar.tf` and the `shell_metacharacters_rejected` run in `modules/Istio_GKE/tests/validate.tftest.hcl`.
  - `scripts/check_conventions.py` check 10 fails any `${var.*}` in a local-exec `command`. Module-constant locals inline in `Bank_GKE`/`MC_Bank_GKE` `deploy.tf` are tolerated only because no input reaches them.
- **Other local-exec rules.** Create provisioners use `set -eo pipefail`. Destroy provisioners use `set +e`, `--ignore-not-found` and `|| echo "Warning: ..."`, so destroy never blocks. `triggers` hold every value destroy needs.
- **Async GCP features** (CSM, MCI, ACM): poll the real state field (`...controlPlaneManagement.state == ACTIVE`), never the existence of a `membershipStates` entry.
- **API enablement:** every `google_project_service` sets `disable_dependent_services = false` and `disable_on_destroy = false`, with **no** `lifecycle { prevent_destroy = true }` (it fails the destroy pipeline). Modules share projects.
- **Provider auth:** seven modules use `provider-auth.tf` with `impersonate_service_account = length(var.resource_creator_identity) != 0 ? var.resource_creator_identity : null` on `google` and `google-beta`. `AKS_GKE`/`EKS_GKE` use a direct `provider.tf`; their cloud credentials come only from `sensitive` variables with no defaults (no `ARM_*`/`AWS_*` env var is read).
- **Provider constraints need an upper bound** (`~> N.0` or `>= X, < Y`): lock files are gitignored, so every `init` re-resolves. Some are still unbounded; see the skill's "Provider versions" table and read `versions.tf` before quoting one.
- **UIMeta:** every variable description ends with `{{UIMeta group=N order=M }}`; a missing tag renders the field visible. `enable_services` is group 0 order 109.
  - The **absence** of `updatesafe` is what the platform acts on: an unflagged field warns "this update will destroy project resources". An over-generous flag is a silent data-loss path, so when in doubt leave it off, and check with `../rad-automation/scripts/check_updatesafe_flags.py`.
  - `notradmanaged` hides a field in RAD-managed projects and reverts it to the default, so the default must be benign.
- **Managed CSM** (`Bank_GKE`, `MC_Bank_GKE`): the version is not a module input. Derive the `istio.io/rev` label from `release_channel` via `local.asm_revision`, never hardcode it. Enable `meshconfig.googleapis.com` alongside `mesh.googleapis.com`.
- **Conventions:**
  - Apache 2.0 header on every `.tf`.
  - `snake_case` `.tf` files; `PascalCase_WithUnderscores` module directories.
  - Inputs are named `project_id` and `region`.
  - `MC_Bank_GKE` has four static `kubernetes` aliases (`cluster1`–`cluster4`).
  - Keep `Istio_GKE`'s IstioOperator HPA block.
  - State lives in GCS, never in the repo.
  - `Istio_GKE`'s `external_ip` output always returns "IP not available" (nothing writes the file) and `deploy_application` is dead code. Don't copy either as a working pattern.

## Checks before you push (CI is manual-only)

All GitHub Actions workflows are `workflow_dispatch` only (owner decision 2026-10-13). Run the same checks locally with **`bash scripts/ci-local.sh`** (`--list`, `--only <section>` repeatable, `--ai` for the two Claude prompts through your local login). `scripts/validate_all_modules.sh` is an older sweep that `ci-local.sh` supersedes. Start a workflow by hand (`gh workflow run <file>`) only when the owner asks.

| You changed | Run |
|---|---|
| docs, CLAUDE.md, skills, commands | `--only conventions --only docs-published` (`conventions` also runs `scripts/check_conventions_test.py`) |
| anything under `rad-ui/automation/` | `--only cloudbuild-args --only pipeline-scripts` (step-arg limits, then `bash -n` and every `scripts/*_test.sh`) |
| one module | the module-directory commands above, for that module only. `--only tf-validate`/`tf-test` cover every module, which is too heavy for a shared machine. |

- `tf-test` skips `AKS_GKE`, `Bank_GKE`, `EKS_GKE` and `MC_Bank_GKE`, as `terraform-ci.yml` does: `mock_provider` cannot override their computed provider blocks.
- `ci-local.sh` prefers `terraform` and falls back to `tofu`. Their mock providers differ at `command = plan`; see `docs/dev/pipelines.md`.
- No GitHub workflow gates a merge. The Cloud Build check **`rad-modules-pr-check`** (defined in rad-automation's `pr_checks.tf`) runs `check_step_arg_limits.py` and `bash -n` on every PR. Wait for it to pass.
- The Claude reviewers (`claude-pr-review.yml` "Semantic Review", which refuses fork PRs, and `claude-weekly-audit.yml`) need an Anthropic key. Without one the run fails and opens no issue. See `docs/dev/pipelines.md`.

## Deployment pipelines: rules

The Cloud Build pipelines `rad-ui/automation/cloudbuild_deployment_{create,update,destroy,purge}.yaml` are read from `main` at trigger time, so **a merge is live on the next platform build**. Detail and history: `docs/dev/pipelines.md`.
- **A step's inline script is capped at 10,000 characters**, and an over-limit build never starts and produces no logs (`gcloud builds describe <id> --format="value(status,statusDetail)"`). Extract big logic to `rad-ui/automation/scripts/` rather than trimming comments. A named `volumes:` entry must be used by two or more steps.
- **Never put state JSON, tfvars or plan files in a log, an upload or an archive.**
  - No step prints `terraform.tfvars.json` (`check_step_arg_limits.py` fails it).
  - Destroy uploads only `redact_state_json.sh` output.
  - Every archive `tar` excludes `terraform.tfvars.json`, `.terraform`, `tfplan*` and `*.tfplan`.
  - Never `TF_LOG=debug`.
- Sensitive module variables arrive blank in the bucket's tfvars, with their secrets named in `files/sensitive-refs.json`. `scripts/resolve_sensitive_refs.sh` fills them into the LOCAL tfvars before `plan` (fails closed; in destroy `--best-effort` tolerates only a missing secret; ownership is exact, with owner annotations checked). Never upload that local copy. Detail: `docs/dev/pipelines.md`.
- `scripts/guard_concurrent_build.sh` runs first in all four pipelines. It fails closed, the oldest build wins, and it alone clears a leftover state lock.
- The target-project preflight (`preflight_target_project.sh`) prints `RAD_PREFLIGHT_*` codes that the webapp matches. Renaming a code needs the matching webapp change.
- An apply is retried once, only when every error matches `apply_retry_policy.sh`. Add a signature with a test case, never a broader regex.
- Destroy runs one attempt (`DESTROY_MAX_ATTEMPTS=1`) after reconciling state. Don't raise it to wait out a blocked destroy.
- Purge retains state and files; deletion happens later in rad-automation.
- After any edit under `rad-ui/automation/`, run the two `ci-local.sh` sections above, and add a `_test.sh` case when a script's behaviour changes.

## Working with Claude Code

**Slash commands** (`.claude/commands/`):
- `/add-module`, `/audit-module <Module>`, `/check-conventions`, `/security-scan [Module]`;
- `/add-docs [Modules]`, `/sync-docs`;
- `/deploy-test [Modules]`: deploys only into a disposable test project the user names.

**Hooks** (`.claude/settings.json`, all run as `python3 "$CLAUDE_PROJECT_DIR/.claude/hooks/<hook>.py"`):
- before `Edit|Write`: `scan_secrets.py` blocks a hardcoded credential;
- after `Edit|Write`: `fmt_tf.py` formats the edited `.tf`;
- on Stop: `check_conventions_hook.py` blocks on a `FAIL` in modules with uncommitted `.tf` changes.

## How work is done

- **A change to how work is done (tests, CI, merge, deploy, tooling, conventions) updates this file or the skill that owns the rule in the same PR.**
- **Branches and commits:** work on a branch (in a worktree when other sessions share the checkout). Commit messages are conventional (`fix(VMware_Engine): …`, `docs(claude-md): …`); the squash merge appends `(#N)`.
- **Merging (the one way):** run the `ci-local.sh` sections for what you changed and paste the summary into the PR. Wait for `rad-modules-pr-check`, then run `gh pr merge <n> --squash --admin`. `--admin` is needed because branch protection asks for a review.
- **Deploying:** a merge to `main` is the deploy for the pipelines. The owner deploys and runs anything against the RAD platform or production; an agent only verifies read-only (`gcloud builds describe`, logs).
- **Docs site:** `docs/modules/*.md` and `docs/labs/*.md` reach docs.radmodules.dev through a manual per-page sync in the sibling `rad.github.io` repo (its SKILL.md §11). Source pages carry no YAML front matter. `--only docs-published` checks them.
- **A live test campaign with several sessions** (one GCP project per session, one machine or several) follows `../partner-modules/docs/testing/group-tests/CAMPAIGN.md`, unchanged. In short: claims, findings and the owner's decisions are committed on the branch `campaign/integration` (a folder on one machine cannot be read from another); a fix is merged into that branch as soon as its checks pass and its main case is proven live, and every session fetches it before each deployment; nothing reaches `main` without the owner's word for that release, given to the session that merges; a module counts as tested only when every test point passed on a real deployment, including a destroy that leaves nothing; a correction is passed on as fast as a finding. Section 7 of that file lists the faults to look for in every module.
- **Dependabot provider PRs** raise upper bounds that nobody has tested. Validate and test the affected modules before merging.
- **VMware_Engine:** destroy must delete the private cloud before its peering (#1067), and creates take ~3h against a 240m timeout (#1066). See `docs/dev/troubleshooting.md`.
