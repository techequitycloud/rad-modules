---
name: gke-application-modules
description: How the Bank_GKE, MC_Bank_GKE, and Istio_GKE modules provision native GKE clusters, install a service mesh, and deploy a demo application on top.
---

# GKE Application Modules

Three modules provision Google-native GKE clusters and install a full Kubernetes workload on top of them:

| Module | Clusters | Service Mesh | Workload |
|---|---|---|---|
| `Bank_GKE` | 1 GKE (Autopilot or Standard) | Cloud Service Mesh (managed) | Bank of Anthos v0.6.10 |
| `MC_Bank_GKE` | N GKE (2–4 typical), multi-region | CSM fleet-wide + MCI + MCS | Bank of Anthos v0.6.10 across clusters |
| `Istio_GKE` | 1 GKE Standard | Open-source Istio (sidecar or ambient) | None — `deploy_application` is inert; Bookinfo is deployed by hand per the lab guide |

They all use provider-auth Pattern B (impersonated Google provider in `provider-auth.tf`) and share the same `main.tf` boilerplate described in the `module-conventions` skill.

## File Decomposition

```
modules/Bank_GKE/          modules/MC_Bank_GKE/        modules/Istio_GKE/
├── main.tf                ├── main.tf                 ├── main.tf
├── variables.tf           ├── variables.tf            ├── variables.tf
├── versions.tf            ├── versions.tf             ├── versions.tf
├── provider-auth.tf       ├── provider-auth.tf        ├── provider-auth.tf
├── network.tf             ├── network.tf              ├── network.tf
├── gke.tf                 ├── gke.tf                  ├── gke.tf
├── hub.tf                 ├── hub.tf                  ├── istiosidecar.tf
├── asm.tf                 ├── asm.tf                  ├── istioambient.tf
├── deploy.tf              ├── mcs.tf                  ├── outputs.tf
├── glb.tf                 ├── glb.tf                  └── (no deploy.tf — inline in istio*.tf)
├── monitoring.tf          ├── deploy.tf
├── outputs.tf             ├── manifests.tf
├── templates/*.tpl        ├── outputs.tf
└── ...                    └── templates/*.tpl
```

`templates/*.yaml.tpl` files hold Kubernetes manifests with variable substitution. In `MC_Bank_GKE` they are rendered by `manifests.tf` via `templatefile(...)` and written out to `manifests/`, so that directory is generated build output rather than hand-authored source — do not edit it. `Istio_GKE` ships both directories but references neither from any `.tf` file: its Kubernetes objects are applied inline from heredocs in `istiosidecar.tf` / `istioambient.tf`, leaving `templates/` and `manifests/` there as unused leftovers.

## Cluster Creation (`gke.tf`)

### Single-cluster (Bank_GKE, Istio_GKE)

```hcl
resource "google_container_cluster" "gke_cluster" {
  count                    = var.create_cluster ? 1 : 0
  project                  = local.project.project_id
  name                     = var.gke_cluster
  location                 = var.region
  deletion_protection      = false
  network                  = local.network.name
  subnetwork               = local.subnet.name
  enable_autopilot         = var.create_autopilot_cluster
  remove_default_node_pool = var.create_autopilot_cluster ? null : true
  initial_node_count       = var.create_autopilot_cluster ? null : 1
  ip_allocation_policy {
    cluster_secondary_range_name  = var.pod_ip_range
    services_secondary_range_name = var.service_ip_range
  }
  addons_config { http_load_balancing { disabled = false } ... }
}
```

`Bank_GKE` also supports `var.create_cluster = false` (adopt an existing cluster) by routing a `data.google_container_cluster.existing_cluster` data source through a `local.cluster` selector. Mirror this pattern when adding optional-BYO-cluster support to other modules.

### Multi-cluster (MC_Bank_GKE)

`MC_Bank_GKE` creates N clusters via `for_each`, assigning them round-robin across `var.available_regions`. It pre-declares **per-cluster** `kubernetes` provider aliases (`cluster1`, `cluster2`, `cluster3`, `cluster4`) in `gke.tf`, because Terraform providers cannot themselves be dynamic. **This caps the module at 4 clusters.** If expanding beyond 4, add more aliased providers; if the alias ceiling is in the way, consider splitting the module.

```hcl
provider "kubernetes" {
  alias                  = "cluster1"
  host                   = "https://${google_container_cluster.gke_cluster["cluster1"].endpoint}"
  token                  = data.google_client_config.gke_cluster.access_token
  cluster_ca_certificate = base64decode(google_container_cluster.gke_cluster["cluster1"].master_auth[0].cluster_ca_certificate)
}
# ... cluster2, cluster3, cluster4
```

## Service Mesh (`asm.tf`, `hub.tf`, `istiosidecar.tf`, `istioambient.tf`)

### Cloud Service Mesh (Bank_GKE, MC_Bank_GKE)

Managed mesh, installed via GKE Hub features:

```hcl
# hub.tf
resource "google_gke_hub_membership" "cluster" {
  project       = local.project.project_id
  membership_id = "<cluster-name>"
  endpoint { gke_cluster { resource_link = "//container.googleapis.com/${local.cluster.id}" } }
}

# asm.tf
resource "google_gke_hub_feature" "servicemesh" {
  project  = local.project.project_id
  name     = "servicemesh"
  location = "global"
}

resource "google_gke_hub_feature_membership" "cluster" {
  project    = local.project.project_id
  feature    = "servicemesh"
  membership = google_gke_hub_membership.cluster.membership_id
  mesh { management = "MANAGEMENT_AUTOMATIC" }
  location   = "global"
}
```

Both modules wrap these with `null_resource` polling blocks that shell out to `gcloud` until the API/feature is actually usable — `google_project_service` returns before it is, and downstream `google_gke_hub_feature` calls race ahead otherwise. The names differ per module: `Bank_GKE` uses `verify_gke_hub_api_activation` / `verify_mesh_api_activation` / `verify_mesh_feature_active` / `verify_hub_membership` / `verify_mesh_status` / `wait_for_service_mesh` (`asm.tf`) plus `verify_gke_hub_api_activation_hub` / `wait_for_api_propagation` / `wait_for_iam_propagation` (`hub.tf`); `MC_Bank_GKE` uses `wait_for_fleet_registration` / `enable_asm` / `wait_for_service_mesh` (`hub.tf`). Note the real resource labels are `google_gke_hub_membership.gke_cluster` (Bank_GKE) / `.hub_membership` (MC_Bank_GKE), `google_gke_hub_feature.service_mesh` / `.service_mesh_feature`, and `google_gke_hub_feature_membership.service_mesh_feature_member`. Preserve these verification resources when refactoring.

`MC_Bank_GKE` additionally creates `google_gke_hub_feature.multiclusteringress_feature` to enable MCI at fleet level (see `deploy.tf`). MCS resources (MultiClusterService manifests) are applied via `null_resource.app_multicluster_ingress` in `deploy.tf`. `mcs.tf` contains only the destroy-time cleanup resource (`null_resource.cleanup_mci_resources`).

### Open-source Istio (Istio_GKE)

Installed via `null_resource` that runs `istioctl install` locally against the cluster. Two mutually-exclusive files:

- `istiosidecar.tf` — `count = var.install_ambient_mesh ? 0 : 1`, installs sidecar-mode Istio + observability addons (Prometheus, Jaeger, Grafana, Kiali).
- `istioambient.tf` — `count = var.install_ambient_mesh ? 1 : 0`, installs ambient-mode Istio + ztunnel/waypoint.

Both shell scripts install `kubectl` and `istioctl` locally if missing. Note the `external_ip` output is currently inert: it reads `${path.module}/scripts/app/external_ip.txt`, but no `scripts/` directory exists in the module and neither install script ever writes that file, so the output always returns `"IP not available"`. When editing these, remember the **destroy** provisioner also needs to reference `var.resource_creator_identity` — it is pulled through `triggers` precisely so the `local-exec` on destroy has access to it.

## Application Deployment (`deploy.tf`, `manifests.tf`)

### Bank of Anthos (Bank_GKE, MC_Bank_GKE)

`deploy.tf` downloads a release tarball from GitHub and extracts it to `${path.module}/.terraform/bank-of-anthos/...`:

```hcl
locals {
  bank_of_anthos_version = "v0.6.10"
  release_url            = "https://github.com/GoogleCloudPlatform/bank-of-anthos/archive/refs/tags/${local.bank_of_anthos_version}.tar.gz"
  download_path          = "${path.module}/.terraform/bank-of-anthos"
  extracted_path         = "${local.download_path}/bank-of-anthos-${trimprefix(local.bank_of_anthos_version, "v")}"
  manifests_path         = "${local.extracted_path}/kubernetes-manifests"
  jwt_secret_path        = "${local.extracted_path}/extras/jwt/jwt-secret.yaml"
}

resource "null_resource" "download_bank_of_anthos" {
  count    = var.deploy_application ? 1 : 0
  triggers = { version = local.bank_of_anthos_version, always_run = timestamp() }
  provisioner "local-exec" { /* curl | tar -xz | verify */ }
}

# Bank_GKE — single cluster, uses count
resource "null_resource" "deploy_bank_of_anthos" {
  count      = var.deploy_application ? 1 : 0
  depends_on = [ null_resource.download_bank_of_anthos, ... ]
  provisioner "local-exec" { /* kubectl apply -f <manifests_path> */ }
}

# MC_Bank_GKE — one resource per cluster via for_each; includes primary/non-primary logic
resource "null_resource" "deploy_bank_of_anthos" {
  for_each   = var.deploy_application ? local.cluster_configs : {}
  triggers   = { ..., is_primary = each.key == "cluster1" ? "true" : "false" }
  provisioner "local-exec" {
    # Primary cluster (cluster1): apply all manifests including accounts-db.yaml, ledger-db.yaml
    # Non-primary clusters: skip DB manifests; delete any pre-existing DB resources so
    # they are not duplicated. Non-primary clusters reach the DBs via Multi-Cluster Services.
  }
}
```

**Primary/non-primary cluster distinction (MC_Bank_GKE only):** The `accounts-db` and `ledger-db` StatefulSets are deployed exclusively to `cluster1` (the primary cluster). Non-primary clusters apply all other manifests and rely on MCS to route to the databases on the primary. On re-apply, any pre-existing DB resources on non-primary clusters are deleted. `cluster1` is always the primary; this is hard-coded, not configurable.

Only `MC_Bank_GKE` renders templates: `manifests.tf` writes `templates/*.yaml.tpl` (ingress, nodeport service, managed cert, frontend/backend config, configmap, `multicluster_ingress`, `multicluster_service`) to `manifests/` with `templatefile(...)` + `local_file`, so the app is tied to the module's global IP and managed certificate. The rendered `manifests/*.yaml` files are committed. `Bank_GKE`'s `templates/` is unreferenced by any `.tf` file; don't copy a pattern from it.

`always_run = timestamp()` on the download resource forces a fresh pull every apply; keep it — Bank of Anthos releases are updated in place.

### Bookinfo (Istio_GKE)

**Not installed by the module.** `var.deploy_application` exists but is not wired into `istiosidecar.tf` / `istioambient.tf`, so Bookinfo is never deployed regardless of its value (a known gap, recorded in the variable's own description). What the scripts do is label the `default` namespace `istio-injection=enabled` (sidecar mode) and install the observability addons; Bookinfo is then deployed by hand into that pre-labelled namespace per `docs/labs/Istio_GKE.md`. Do not assume the flag works when composing this module into a lab.

## Managed Cloud Service Mesh invariants (moved from CLAUDE.md)

`Bank_GKE` and `MC_Bank_GKE` provision Cloud Service Mesh via `google_gke_hub_feature_membership` with `mesh { management = "MANAGEMENT_AUTOMATIC" }`. Two things follow from that which are easy to get wrong:

- **CSM's version is not a module input.** Google selects it from the cluster's GKE `release_channel` at provision time — there is no Terraform-settable version. A `cloud_service_mesh_version`-style variable is dead code unless it is actually threaded into an `asmcli` invocation; both modules previously had exactly this variable declared and unused, with a stale default. Don't add one back without wiring it to something real.
- **The CSM revision label must be derived from `release_channel`, never hardcoded.** The namespace label `istio.io/rev` selects which control-plane revision injects sidecars: `asm-managed` (REGULAR), `asm-managed-rapid` (RAPID), `asm-managed-stable` (STABLE). A label naming a revision the cluster's channel isn't serving does **not** error — injection is silently skipped, so the app comes up with zero sidecars while `tofu apply` reports success. Both modules compute this once as `local.asm_revision` in `main.tf` and reference it everywhere the label is set (namespace `metadata.labels`, `kubectl label --overwrite`, and — for `MC_Bank_GKE` — the `istio-<revision>` mesh-config ConfigMap name in `templates/configmap.yaml.tpl`). If you add CSM to another module, copy this pattern rather than hardcoding `asm-managed`.
- **`meshconfig.googleapis.com` must be enabled alongside `mesh.googleapis.com`.** `asm.tf`'s `verify_mesh_api_activation` guard polls for both and `exit 1`s after 300s if either is missing — a module that enables only `mesh.googleapis.com` will hard-fail its own mesh gate every time. Confirmed live: `Bank_GKE`'s `default_apis` was missing it while `MC_Bank_GKE`'s always had it.

## Networking (`network.tf`)

All three modules create:

```hcl
resource "google_compute_network"    "vpc"      { routing_mode = "GLOBAL" }  # MC_Bank_GKE uses GLOBAL
resource "google_compute_subnetwork" "subnet"   { secondary_ip_range = [pod, service] }
resource "google_compute_firewall"   "..." * 6  # internal, health-checks, SSH, etc.
resource "google_compute_router"     "router"   { }
resource "google_compute_router_nat" "nat"      { }
```

Both single-cluster modules support `var.create_network = false` with a data-source fallback pattern; preserve this when adding a new variant. `MC_Bank_GKE` creates one router + NAT per region via `for_each`.

A module-level `google_compute_global_address.glb` (Bank_GKE / MC_Bank_GKE, both in `glb.tf:22`) reserves a global IP for the Ingress in the GCLB created by `glb.tf`.

## Required GCP APIs

Declared in `main.tf → local.default_apis`. Representative (Bank_GKE):

```
iap.googleapis.com               container.googleapis.com        compute.googleapis.com
monitoring.googleapis.com        logging.googleapis.com          servicenetworking.googleapis.com
containersecurity.googleapis.com iamcredentials.googleapis.com   iam.googleapis.com
artifactregistry.googleapis.com  storage.googleapis.com          cloudtrace.googleapis.com
anthos.googleapis.com            mesh.googleapis.com             meshconfig.googleapis.com
gkeconnect.googleapis.com
gkehub.googleapis.com            anthospolicycontroller.googleapis.com
anthosconfigmanagement.googleapis.com  websecurityscanner.googleapis.com
billingbudgets.googleapis.com
```

`Istio_GKE` is much shorter (only `cloudapis.googleapis.com` and `container.googleapis.com`) because open-source Istio does not depend on GCP managed services.

Keep `disable_dependent_services = false` and `disable_on_destroy = false` — see the `module-conventions` skill for why.

## Monitoring (Bank_GKE)

`monitoring.tf` creates `google_monitoring_service` + `google_monitoring_slo` for each of the nine Bank of Anthos microservices, gated on `var.enable_monitoring`. This pattern is specific to `Bank_GKE` — `MC_Bank_GKE` does not currently replicate it, and adding it would require per-cluster SLO definitions.

## Gotchas When Modifying These Modules

- **Kubernetes provider alias cap (MC_Bank_GKE)**: The explicit `cluster1`..`cluster4` aliases limit the module to 4 clusters. `var.cluster_size > 4` will fail at plan time.
- **Verification `null_resource` blocks**: `verify_gke_hub_api_activation`, `verify_mesh_api_activation`, `wait_for_container_api` exist to defeat API-readiness races. Deleting them to "simplify" the code will cause intermittent apply failures.
- **Bank of Anthos version pin**: Hard-coded to `v0.6.10` in `deploy.tf` (both `Bank_GKE` and `MC_Bank_GKE` keep their own copy — update both). Bumping it may require new fields in the rendered template files; test end-to-end. Before assuming a bump is a drop-in swap, diff the release tarball's `kubernetes-manifests/`/`extras/jwt/` listing against the pinned version and check whether the `bank-of-anthos` KSA's `iam.gke.io/gcp-service-account` annotation still points at the upstream `bank-of-anthos-ci` SA — if so, `deploy.tf`'s Workload Identity re-annotation step is still required as-is.
- **Primary cluster is always `cluster1` (MC_Bank_GKE)**: The DB StatefulSets are applied to the cluster whose `local.cluster_configs` key is `"cluster1"`. This is not driven by a variable. If you rename cluster keys, the primary cluster assignment silently changes; always keep the first/main cluster as `cluster1`.
- **`path.module/.terraform/...` staging**: `deploy.tf` writes into `.terraform/` under each module. Do not put this path in `.gitignore` at module scope — the root-level `.gitignore` already covers it.
- **`always_run = timestamp()`**: Used deliberately on download resources to force a re-run. Changing it to a stable trigger (e.g. a version string) will leave stale tarballs in place.
- **Istio destroy provisioner variables**: `triggers = { ... resource_creator_identity = var.resource_creator_identity }` looks redundant, but destroy provisioners cannot reference `var.*` directly — they must go through `self.triggers.*`. Keep the duplication.
- **Global routing mode (MC_Bank_GKE)**: `routing_mode = "GLOBAL"` is required on the VPC for MCI/MCS to work. Do not flip to `REGIONAL`.
- **Multiple copyright holders**: Some files carry `Google LLC`, others `Tech Equity Ltd` (e.g. `asm.tf`, `hub.tf`, `istiosidecar.tf`). Preserve whichever header is already present; don't normalize them in a drive-by.
- **Local-exec values go through `environment`, never `${var.*}` in `command`** (#1106). See the `module-conventions` skill, "Post-Provisioning Scripts".

- **Ordering chains**: ASM resources depend on the Hub membership, and the Hub destroy provisioner must run after ASM is gone; keep the `depends_on` chains. In `MC_Bank_GKE`, MCI needs the `glb.tf` global address before the MCI manifests apply, and `mcs.tf`'s destroy-time cleanup deletes MCI/MCS objects (tolerating missing ones) before the fleet features are removed.
- **Never both Istio modes**: `istiosidecar.tf` and `istioambient.tf` use inverse `count`s on `install_ambient_mesh`; keep them mutually exclusive.
## Maintenance

- **GKE versions:** none of these modules pins `min_master_version`; they set `release_channel` (default `REGULAR`) and Google picks the version. Don't add a version pin to "upgrade" a cluster; changing the channel is the lever.
- **Istio version (Istio_GKE):** update the `istio_version` default in `variables.tf` and the matching assertion in `tests/validate.tftest.hcl`. Before choosing it, compare what GKE serves on the channel (`gcloud container get-server-config --region=<region> --format=json`) with Istio's supported-releases table (istio.io/latest/docs/releases/supported-releases/); support windows are about 4 Kubernetes minors and releases go EOL roughly every 6 months. Confirm `samples/addons/{prometheus,jaeger,grafana,kiali}.yaml` exist on the new `release-<X.Y>` branch: a missing file only prints a warning and the addon silently doesn't install. Then grep `ISTIO_VERSION=`, `istio_version` and the old version across `modules/`, `scripts/` and `docs/` — the two lab scripts pin their own copy.
- **Bank of Anthos version:** update `local.bank_of_anthos_version` in both `Bank_GKE/deploy.tf` and `MC_Bank_GKE/deploy.tf` (see Gotchas for the tarball and Workload Identity checks).
- **Adding or removing an MC_Bank_GKE cluster:** change `local.cluster_configs` in `variables.tf` and the matching static `kubernetes` provider alias in `gke.tf`. Removing a key destroys that cluster's Hub and mesh memberships; drain its workloads first, and review the plan for replacements.
- **Before a maintenance apply:** review `tofu plan` for unexpected `-/+` replacements and flag any to the user. **After it:** `tofu state list`, `kubectl get pods -A`, `gcloud container fleet mesh describe` (CSM) or `istioctl verify-install` (Istio), and the Bank of Anthos frontend login.
