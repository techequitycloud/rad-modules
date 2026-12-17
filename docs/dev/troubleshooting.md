# Troubleshooting rad-modules deployments

Internal notes for engineers and agents (not published to the docs site). Start by naming the module, the phase (initial `tofu apply`, post-provisioning install, steady state, or `tofu destroy`), the error message and the last step that succeeded.

The rules these notes rely on are in `CLAUDE.md`; module-specific detail is in `.claude/skills/module-conventions/SKILL.md` and `.agent/skills/`.

## null_resource provisioner failures

**Symptom**: `Error: local-exec provisioner error` during apply.
- Check that `gcloud`, `kubectl`, and (for Istio) `istioctl` are available on the machine running `tofu apply`. The `istiosidecar.tf` provisioner installs `kubectl` and `istioctl` into `$HOME/.local/bin` on demand — verify this path is on `$PATH` after the install step.
- Verify ADC is configured: `gcloud auth application-default login` or that `resource_creator_identity` is set and the SA holds `roles/owner` on the project.
- Check `set -eo pipefail` — any command that exits non-zero aborts the provisioner. Review each command in the failing block.

## Cluster credentials fail in a null_resource

**Symptom**: `gcloud container clusters get-credentials` returns an error inside a local-exec provisioner.
- The local-exec runs on the machine running `tofu apply`, not in GCP. Confirm `gcloud` is authenticated.
- If using impersonation, verify the provisioner passes the identity through its `environment` map (`RESOURCE_CREATOR_IDENTITY = var.resource_creator_identity`, or `self.triggers.resource_creator_identity` at destroy) and the script appends (written inside the HCL heredoc) `$${RESOURCE_CREATOR_IDENTITY:+"--impersonate-service-account=$RESOURCE_CREATOR_IDENTITY"}`, and that the SA has `container.clusters.get` on the project. Never interpolate `${var.*}` into the script (CLAUDE.md, "Module rules").
- If the cluster is in a private network with no public endpoint, ensure the machine has VPC connectivity or the cluster has an authorized network entry for the runner's IP.

## `istioctl install` fails with HPA naming conflicts

**Symptom**: Error referencing HPA or `scaleTargetRef` during sidecar-mode install.
- The custom `IstioOperator` YAML in `istiosidecar.tf` sets `hpaSpec.scaleTargetRef.name = istio-ingressgateway`. Verify this block is present and unmodified.
- If you are reinstalling over an existing mesh, uninstall first: `istioctl uninstall --purge -y`.

## Istio / ASM pods stuck in Pending

**Symptom**: Mesh control-plane pods never become Ready.
- Check node pool resources: `kubectl describe nodes` — verify CPU and memory are not exhausted.
- For Istio_GKE, verify the node pool has enough capacity for the istiod deployment (default request: ~500m CPU, 2Gi memory).
- For Bank_GKE/MC_Bank_GKE with ASM, the managed control plane runs in GCP; check fleet feature status: `gcloud container fleet mesh describe --project=<project>`.

## Bank of Anthos pods stuck in Pending or CrashLoopBackOff

**Symptom**: Bank of Anthos workloads never become Ready after `deploy.tf` runs.
- The `deploy.tf` `null_resource` downloads the release tarball into `.terraform/bank-of-anthos/` on the apply machine. Verify the download succeeded; the path is shown in the provisioner stdout.
- Check that the namespace `bank-of-anthos` was created before the manifests were applied: `kubectl get namespace bank-of-anthos`.
- Verify the correct label is present — `Bank_GKE`/`MC_Bank_GKE` use managed Cloud Service Mesh, which reads `istio.io/rev=<revision>` (`asm-managed`/`asm-managed-rapid`/`asm-managed-stable`, matching the cluster's `release_channel`), **not** `istio-injection=enabled` (that label is `Istio_GKE`'s open-source sidecar-mode convention and does nothing on a CSM-managed cluster). Check with `kubectl get namespace bank-of-anthos --show-labels`.

## Bank_GKE apply hangs ~5 minutes then fails on the mesh API guard

**Symptom**: `asm.tf`'s `verify_mesh_api_activation` (or `verify_gke_hub_api_activation`) times out after exactly 300s during apply.
- `mesh.googleapis.com` alone is not sufficient for managed CSM — `meshconfig.googleapis.com` must also be enabled. Check both: `gcloud services list --enabled --project=<project> --filter="name:mesh.googleapis.com OR name:meshconfig.googleapis.com"`. If `meshconfig` is missing, add it to the module's `default_apis` in `main.tf` (it belongs alongside `mesh.googleapis.com`) and re-apply.

## Bank of Anthos pods are Running with sidecars injected, but `tofu apply` reported no errors and the app still looks meshless

**Symptom**: `gcloud container fleet mesh describe` shows the control plane `ACTIVE`, but pods that should have an `istio-proxy` container don't, or vice versa the deploy silently used the wrong revision.
- Check that the namespace's `istio.io/rev` label matches the revision the cluster's `release_channel` actually maps to (`asm-managed`↔REGULAR, `asm-managed-rapid`↔RAPID, `asm-managed-stable`↔STABLE). A mismatched label does not error at apply time — sidecar injection is simply skipped for that namespace. `gcloud container hub features describe servicemesh --project=<project> --format="value(membershipStates)"` shows which revision is actually active; compare it against `kubectl get namespace bank-of-anthos -o jsonpath='{.metadata.labels.istio\.io/rev}'`.
- If they don't match, either fix `release_channel` to match the label's expectation or (if the module still hardcodes the label rather than deriving it from `local.asm_revision`) that's the underlying bug — see the `gke-application-modules` skill, "Managed Cloud Service Mesh invariants".

## MC_Bank_GKE: Bank of Anthos pods have zero `istio-proxy` sidecars even though the namespace label is correct and `enable_cloud_service_mesh = true`

**Symptom**: Every pod in `bank-of-anthos` shows only its app container — `kubectl get pods -n bank-of-anthos -o jsonpath='{.items[*].spec.containers[*].name}'` never shows `istio-proxy` — and `gcloud container fleet mesh describe --project=<project>` shows `controlPlaneManagement.state` as `PROVISIONING`, not `ACTIVE`, even though `tofu apply` completed with no errors.
- This is the timing bug described under "Background: Async GCP Feature Readiness" below: `deploy.tf` ran before the managed control plane was actually live, so the injector webhook wasn't there to act on the pods at creation time. Unlike the revision-mismatch case above, the label is already correct here — the problem is pure timing, and Deployments don't retroactively gain a sidecar once the control plane catches up.
- Fix for a live deployment: wait for `controlPlaneManagement.state` to reach `ACTIVE` (`gcloud container fleet mesh describe --project=<project> --format="value(membershipStates)"`), then `kubectl rollout restart deployment,statefulset -n bank-of-anthos` on the affected cluster(s) — this is the only way to trigger sidecar injection after the fact. First-time control-plane provisioning in a fresh project can take ~20-25 minutes.
- Fix for the module: confirm `hub.tf`'s `wait_for_service_mesh` polls the actual state field (see rule 7); if it only checks entry existence, this will recur on every apply.

## Regional resource creation fails with `violates constraint constraints/gcp.resourceLocations`

**Symptom**: `tofu apply` fails on a subnet, router, NAT gateway, or address with `Error 412: ... violates constraint constraints/gcp.resourceLocations ..., conditionNotMet` — not a quota or permission error, and easy to misdiagnose as one since the resource name and region look completely valid.
- The destination project enforces an org policy allowlisting specific regions/locations — common on ephemeral training/lab projects (e.g. Qwiklabs). Check the effective policy: `gcloud org-policies describe constraints/gcp.resourceLocations --project=<id> --effective` (enable `orgpolicy.googleapis.com` first if the command itself 403s).
- For `MC_Bank_GKE`, a single allowed region in `available_regions` still deploys every cluster, just co-located.
- For single-region modules (`Istio_GKE`, `Bank_GKE`), change `region` to a value from the effective policy's allowlist.

## GKE cluster or node pool creation fails with `GCE_STOCKOUT`

**Symptom**: `tofu apply` fails after 30+ minutes with `Error waiting for creating GKE cluster: ... Instance '...' creation failed: The zone '...' does not have enough resources available to fulfill the request` — a transient capacity error, not a config or quota problem. It can recur in a *different* zone on the next retry within the same region.
- GKE always provisions a transient "default" node pool as part of `google_container_cluster` creation itself, even with `remove_default_node_pool = true` — a stockout here fails the whole cluster resource before Terraform ever reaches your own node pool.
- For `Istio_GKE`, `google_container_node_pool.preemptible_nodes` sets `node_locations` to every zone in the region (`data.google_compute_zones.available_zones.names`); for a regional pool, `node_count` applies **per zone**, so `node_count = 2` across 4 zones actually provisions 8 nodes, and a stockout in *any single* zone fails the whole pool.
- Killing/interrupting `tofu apply` does **not** cancel the GCP-side operation — check `gcloud container clusters describe <cluster> --region=<region> --format="value(status,statusMessage)"` directly rather than trusting local state after an interrupt. If the cluster shows `ERROR`, delete it with `gcloud container clusters delete` (it's likely not in `tofu state list` yet — `Create()` doesn't call `SetId()` until its ready-wait succeeds — so `tofu destroy` won't find it) and re-`apply`. See "Interrupted or Manual `tofu apply` Can Leave GCP Ahead of Local State" below.
- If the project is also org-policy-restricted to one region (previous entry), there is no fallback region to retry into — the only options are retrying the same region or waiting.

## `tofu plan`/`apply` fails with `PERMISSION_DENIED` on a project you can definitely access

**Symptom**: `data.google_project.existing_project` (or any early `google_*` data source) fails with a 403 even though you just authenticated to the right project, or a deploy that was working mid-session suddenly can't reach GCP.
- Application Default Credentials are a single file shared machine-wide (`~/.config/gcloud/application_default_credentials.json`) — running `gcloud auth application-default login` in *any* terminal, including a different unrelated task, overwrites it for every process on the machine, including one mid-`tofu apply`. `gcloud config configurations` does **not** protect against this; the configuration files themselves live in the same shared, globally-overwritable directory.
- Diagnose: `curl -s "https://oauth2.googleapis.com/tokeninfo?access_token=$(gcloud auth application-default print-access-token)"` and compare the `email` field against who you expect to be authenticated as.
- Fix for the current run: re-authenticate as the correct identity (`gcloud auth application-default login`, then `gcloud auth application-default set-quota-project <project>`), then retry.
- Fix to prevent recurrence when running two identities/projects on one machine concurrently: give each session its own `CLOUDSDK_CONFIG=<dir>` before authenticating. `CLOUDSDK_CORE_ACCOUNT`/`CLOUDSDK_CORE_PROJECT` only scope a script's own `gcloud` shell-outs (useful for pinning a module's `null_resource` provisioners to the right identity) — they do not affect ADC, which is what the `google`/`google-beta` Terraform providers actually read.
- **`CLOUDSDK_CONFIG` alone is not enough for `tofu`/`terraform` itself.** The Go-based `google` provider hardcodes `~/.config/gcloud/application_default_credentials.json` (or `GOOGLE_APPLICATION_CREDENTIALS` if set) and has no knowledge of `CLOUDSDK_CONFIG` — unlike `gcloud`'s own Python code. After isolating a session with `CLOUDSDK_CONFIG=<dir>` and authenticating inside it, also export `GOOGLE_APPLICATION_CREDENTIALS="<dir>/application_default_credentials.json"` before running `tofu`, or it silently reads whatever stale ADC file happens to be at the shared default path.

## Multi-Cluster Ingress never gets a VIP

**Symptom**: `kubectl get mci -n bank-of-anthos` shows `ADDRESS` as empty.
- MCI requires the Hub Ingress feature to be enabled at fleet level. Check: `gcloud container fleet ingress describe --project=<project>`.
- The config cluster (the cluster from which MCI reads the MultiClusterIngress resource) must be set. Check: `gcloud container fleet ingress describe --format="value(spec.multiclusteringress.configMembership)"`.
- The global static IP from `glb.tf` must be annotated on the MCI resource as `kubernetes.io/ingress.global-static-ip-name`.

## AKS/EKS attached cluster never appears in GCP Console

**Symptom**: The cluster is not visible under `Kubernetes Engine > Clusters` after apply.
- The GKE Connect agent must be installed on the attached cluster. Verify the `attached-install-manifest` submodule's Helm release succeeded: check Helm release status on the AKS/EKS cluster.
- Confirm `gkemulticloud.googleapis.com` and `gkehub.googleapis.com` are enabled: `gcloud services list --project=<project>`.
- Check Fleet membership: `gcloud container fleet memberships list --project=<project>`.

## Destroy hangs, loops, or leaves orphaned resources

**Symptom**: `tofu destroy` times out or a null_resource destroy provisioner keeps retrying.
- Every destroy provisioner must use `set +e` (not `set -e`), `--ignore-not-found` on `kubectl delete` calls, and `|| echo "Warning: ..."` to be best-effort.
- If a destroy provisioner is hanging on a `kubectl` call, the cluster may already be deleted. Check the provisioner code for unconditional `set -e` or missing error tolerances.
- For MC_Bank_GKE, the MCI/MCS resources must be deleted before Terraform removes the fleet features. If this step was skipped, manually run: `kubectl delete mci --all -n bank-of-anthos` and `kubectl delete mcs --all -n bank-of-anthos` on the config cluster, then re-run `tofu destroy`.

## VMware_Engine destroy fails on the network peering with "Error code 13"

**Symptom**: deleting `google_vmwareengine_network_peering` fails with `Error code 13, an internal error has occurred`, and every retry fails the same way.
- GCP refuses to delete the peering while the private cloud still exists. Since #1067 the private cloud depends on the peering, so destroy removes the cloud first; check that `private_cloud.tf`'s `depends_on` still lists `google_vmwareengine_network_peering.vpc_peering`.
- `deletion_delay_hours = 0` (with `send_deletion_delay_hours_if_zero = true`) skips the API's 3-hour default delete delay; both need `google >= 5.39`.
- For a deployment created before #1067: delete the private cloud first (it was confirmed that the same peering delete then finished in 23s), then re-run destroy.

## VMware_Engine create times out but the private cloud keeps building

**Symptom**: the apply fails on `google_vmwareengine_private_cloud` with a timeout, and `gcloud vmware private-clouds list` still shows the cloud being created.
- Real creates took 2h43m and 2h56m; the module's create timeout is 240m (#1066). Wait for the cloud to finish, then import it or delete it before re-applying.

## API disabled after destroy

**Symptom**: After a `tofu destroy`, other deployments in the same project start failing with errors like `API [container.googleapis.com] not enabled on project`, `googleapi: Error 403: ... is disabled`, or similar.

**Root cause**: A `google_project_service` resource had `disable_on_destroy = true` (or the flag was omitted; it defaults to `true`). When the resource was destroyed, Terraform issued an API disable call that affected the whole project.

**Fix on the destroyed module**: Open `main.tf` and confirm the resource matches the canonical pattern from the module-conventions skill — both protections must be present, and there must be **no** `lifecycle` block (see the module-conventions skill: `prevent_destroy = true` here breaks the platform destroy pipeline):

```hcl
resource "google_project_service" "enabled_services" {
  for_each                   = toset(local.default_apis)
  project                    = local.project.project_id
  service                    = each.value
  disable_dependent_services = false
  disable_on_destroy         = false
}
```

Correct the flags **before** running another destroy. Changing the flags does not re-enable already-disabled APIs.

**Re-enabling a disabled API**: Run `gcloud services enable <api> --project=<project_id>` for each affected API. For GKE modules the most commonly disabled API is `container.googleapis.com`; re-enable it and then re-run `tofu apply` on any module that was impacted.

**Auditing for this mistake**: Run the following to find `google_project_service` blocks missing the safe flags:

```bash
grep -n "disable_on_destroy\|disable_dependent_services\|prevent_destroy" modules/*/main.tf
```

Every block must show both `disable_dependent_services = false` and `disable_on_destroy = false`. A missing line is a defect — add it explicitly rather than relying on defaults. A `prevent_destroy` line inside a `google_project_service` block is itself the defect (the module-conventions skill): remove it.

## API `prevent_destroy` blocks `tofu destroy`

A `lifecycle { prevent_destroy = true }` on a `google_project_service` is a defect, not a safeguard (module-conventions skill): it fails the platform destroy pipeline with "Instance cannot be destroyed". Remove the `lifecycle` block; `disable_on_destroy = false` already keeps the API enabled when the resource record is destroyed. Then re-run `tofu destroy`.

## VMware Engine `prevent_destroy` blocks `tofu destroy`

The `google_project_iam_member.vmmigration_sa_user` resource carries a `lifecycle` block, but it is set to `prevent_destroy = false` (`modules/VMware_Engine/main.tf:68`) — it does **not** block `tofu destroy`, and nothing needs removing before decommissioning. If a destroy is blocked, the cause is elsewhere. Only flip that flag to `true` if the VM Migration service agent binding genuinely must survive a partial destroy, and expect the platform destroy pipeline to fail with "Instance cannot be destroyed" once you do.

## `deploy_application` (Istio_GKE) does nothing

`variables.tf` declares `deploy_application` (default `true`) and describes it as deploying the Istio Bookinfo sample, but no `.tf` file, script, or manifest in the module reads `var.deploy_application` — toggling it has no effect in either direction. `docs/modules/Istio_GKE.md` and `docs/labs/Istio_GKE.md` already document the real behavior (no demo app is provisioned; deploy Bookinfo yourself into the pre-labelled `default` namespace). If you wire this variable up for real or remove it, update `variables.tf`'s `module_description` too — it previously implied Bookinfo came free with the module — and check the RAD platform UI form definition and any saved deployment tfvars for references before removing the variable outright.

## Interrupted or Manual `tofu apply` Can Leave GCP Ahead of Local State

Killing/interrupting `tofu apply` (Ctrl-C, a wrapper script's timeout, a crashed
terminal) does **not** cancel the underlying GCP operation — cluster creation, for
example, keeps running to completion or failure entirely server-side. Confirmed
live: a `tofu apply` creating an Istio_GKE cluster was killed by an external
10-minute process timeout while `google_container_cluster` was still "creating" at
the 37-minute mark; `gcloud container clusters list` immediately afterward showed
the cluster still `PROVISIONING` in GCP, unaffected by the local process dying. If
you must bound how long you wait on a manual `apply`/`destroy`, poll GCP directly
(`gcloud container clusters describe ... --format="value(status)"`) in a loop
instead of imposing a hard kill on the `tofu` process itself — a hard kill only
desyncs your local view, it does not stop the operation.

This desync reproduces the same failure mode `self_heal_orphaned_creates()`
handles automatically in the CI/Cloud Build pipelines (see `docs/dev/pipelines.md`), but **manual/local `tofu apply` has no such self-heal**. After an
interrupted or failed create, check `tofu state list` against
`gcloud container clusters list`/`describe` before doing anything else:
- If the resource is in GCP but *not* in `tofu state list` (its `Create()` never
  reached `SetId()`), either `tofu import` it once it reaches a stable state, or —
  if it landed in `ERROR` (e.g. from a `GCE_STOCKOUT`, see above) — delete it
  directly with `gcloud container clusters delete` (Terraform doesn't know about it,
  so `tofu destroy` won't touch it) and re-`apply`.
- Re-running `apply` without checking first risks a `409 already exists` if GCP
  finished creating the resource, or a conflicting operation error if GCP is still
  mid-create.

## Background: Async GCP Feature Readiness — Check State, Not Existence

When a `null_resource` waits for a GCP-managed async feature (GKE Hub/Fleet features like
Cloud Service Mesh, MCI, ACM) before continuing, poll the actual status field — never
treat the mere existence of a `membershipStates` entry as "ready." Google creates that
entry in `PROVISIONING` state within seconds of a membership spec update, long before the
managed control plane and its sidecar-injection webhook are actually live.
`MC_Bank_GKE/hub.tf`'s `wait_for_service_mesh` originally checked
`gcloud container fleet mesh describe --format='get(membershipStates)' | grep -c
$CLUSTER_NAME`, which returned success in ~3 seconds; `deploy.tf` then created the Bank of
Anthos namespace and pods immediately, and every pod came up with zero `istio-proxy`
sidecars — Deployments don't retroactively gain a sidecar once the control plane finishes
rolling out later. Fixed by polling
`membershipStates['<membership-path>'].servicemesh.controlPlaneManagement.state` until it
equals `ACTIVE`, matching the pattern `Bank_GKE/asm.tf`'s `wait_for_service_mesh` had all
along. If a live deployment already shows this symptom (namespace labelled with an ASM
revision but pods have no `istio-proxy` container), `kubectl rollout restart
deployment,statefulset -n <namespace>` once the control plane reaches `ACTIVE` forces pod
recreation so the injector can act on them.

## `Gemini_Enterprise` Live-Test Findings (2026-09-28)

Confirmed against a Qwiklabs project; each one failed an apply before it was fixed:
- **Model Armor has no `global` templates.** The API answers `UNSUPPORTED_REQUEST_LOCATION`, and the provider builds a non-existent `modelarmor.global.rep.googleapis.com` endpoint for it. A `global` Gemini Enterprise app's assistant accepts a `us` template, so `main.tf` maps `global` → `us`. `scripts/gcp-ge-cymbal` creates templates at `$GE_LOCATION` and hits the same wall when that is `global`.
- **`discoveryengine`/`modelarmor` need a quota project under user ADC**, and the Go provider does not forward the ADC file's `quota_project_id` (`gcloud auth application-default set-quota-project` does not help). `provider-auth.tf` sets `billing_project` + `user_project_override`; without them a `resource_creator_identity = ""` run 403s on the data store.
- **Agent Runtime rejects an env var with an empty value** (`400 ... deployment_spec.env[N].value: Required field is not set`), so never write `KEY=` into an ADK agent's `.env`. `adk deploy agent_engine --region X` also overrides `GOOGLE_CLOUD_LOCATION` with `X`, which silently discards the lab's `GOOGLE_CLOUD_LOCATION=global`.
- **An output that `file()`s something a `null_resource` writes needs `depends_on`** on that resource, or it is evaluated early in the apply graph and records the fallback value. `Istio_GKE`'s `external_ip` output has the same latent shape.
- **Lab projects may set `constraints/vertexai.allowedModels` to `denyAll`.** The agent still deploys, and every query fails `FAILED_PRECONDITION ... disallowed Gen AI model`. Check the effective policy before blaming the agent.

## Useful diagnostic commands
```bash
# GKE cluster status
gcloud container clusters list --project=<project>

# Fleet/Hub membership status
gcloud container fleet memberships list --project=<project>

# ASM/CSM fleet mesh status
gcloud container fleet mesh describe --project=<project>

# Kubernetes pod status
kubectl get pods --all-namespaces
kubectl describe pod <pod> -n <namespace>

# Helm release status (for attached clusters)
helm list --all-namespaces

# Istio installation status
istioctl verify-install
istioctl proxy-status

# Cloud Build logs (for RAD platform deployments)
gcloud builds list --project=<project> --limit=10
gcloud builds log <build-id> --project=<project>
```
