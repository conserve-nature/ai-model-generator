# Model Foundry — Architecture & Design

**A multi-tenant service that turns CVAT annotation projects into AI models compiled for targeted edge hardware (Raspberry Pi AI Camera / IMX500, Cisco AI cameras, etc.).**

Status: design for review · Target stack: Crystal (Spider-Gazelle) · Cloud MVP: AWS

---

## 1. Overview

Model Foundry lets an organization connect a CVAT instance, pick a labelled project, choose a target-hardware "device profile" (a Docker image that knows how to train/compile a model for that hardware), and pay to run a generation job. The job runs the chosen Docker image on a GPU machine, produces a model artifact, uploads it to object storage, and bills the organization for the compute time consumed.

The system is built **on top of the `spider-gazelle/multi-tenancy-template`**, which already provides the hardest multi-tenant plumbing: users, organizations, group/permission-based access control, OAuth2/OIDC + API keys, audit logging, plans/subscriptions/invoices/payments, a pluggable payment-provider interface, and a job/cron scheduler (Tasker). We **mirror that template unchanged first**, then add a new domain layer for CVAT connections, device profiles, Docker images, generation jobs, and usage-based charging.

### What we add to the template

| Capability | Template gives us | We add |
|---|---|---|
| Tenancy, users, RBAC | ✅ orgs, groups, permissions, invites | org-scoping for all new resources |
| Auth | ✅ session, JWT/OAuth2, API keys | nothing (reuse) |
| Billing primitives | ✅ plans, subscriptions, invoices, payments, `PaymentProvider` abstraction | usage-based per-job charges, Stripe provider |
| Scheduling | ✅ Tasker cron + `--run-job` CLI | job poller/reconciler |
| CVAT | — | `cvat` shard wrapper + connection storage |
| Device profiles / images | — | global + org-scoped Docker image registry |
| Compute | — | cloud-agnostic VM orchestration (AWS ECS-on-EC2 GPU first) |
| Artifact storage | — | S3 / Azure Blob abstraction with pre-signed URLs |

### Confirmed MVP decisions

- **Compute:** AWS **ECS on EC2** with a GPU capacity provider. (Fargate is ruled out — it has no GPU support.)
- **Billing:** **usage-based per job** = `measured_runtime × instance_rate × margin`, layered on top of the template's existing invoice/payment tables.
- **Payments:** **Stripe**, implemented now as a concrete `PaymentProvider`.
- **Cloud:** AWS for MVP, with an abstraction seam so Azure can be added later.

---

## 2. High-level flow

```
┌────────────┐   1. connect CVAT          ┌─────────────────────┐
│  Org admin │ ─────────────────────────► │  Model Foundry API   │
└────────────┘   2. pick project + image  │ (Crystal / SG)       │
       │         3. choose instance type   └─────────┬───────────┘
       │                                              │ 4. inspect CVAT project
       │                                              │    (count images, sum bytes)
       │                                              ▼
       │                                   estimate storage + cost,
       │                                   create GenerationJob (Pending)
       │         5. confirm + pay hold                │
       ▼                                              ▼
   Stripe ◄──────────────── BillingService ──── Orchestrator.launch()
                                                      │
                                                      ▼
                                    ┌─────────────────────────────────┐
                                    │ AWS ECS (EC2 GPU capacity prov.) │
                                    │  runs <device-profile image>     │
                                    │  args: cvat url/token, project,  │
                                    │        output presigned PUT URL   │
                                    └───────────────┬─────────────────┘
                                                    │ 6. model artifact
                                                    ▼
                                            S3 / Azure Blob
                                                    │ 7. job poller reads
                                                    │    startedAt/stoppedAt
                                                    ▼
                              compute runtime → usage charge → invoice line
                                                    │
                                                    ▼
                              8. pre-signed GET URL returned to user for download
```

---

## 3. Domain model

All new tables follow the template's conventions: `UUID PRIMARY KEY DEFAULT uuidv7()`, `created_at`/`updated_at` timestamps, `micrate` Up/Down migrations under `db/migrations/`, and `PgORM::Base` models under `src/models/`. Postgres enums map through the template's `App::PGEnumConverter`.

### 3.1 Entity-relationship summary

```
organizations (template)
 ├─1:N─ cvat_connections          (org's CVAT endpoints + credentials)
 ├─1:N─ docker_images  ───────────┐ (org-owned generators)
 └─1:N─ generation_jobs           │
                                  │
device_profiles (global, sys-admin)
 └─1:N─ docker_images ────────────┘ (a docker_image realises a device_profile)

generation_jobs
 ├─ belongs_to cvat_connection
 ├─ belongs_to docker_image
 ├─ belongs_to organization
 ├─ has_one    usage_charge
 └─ has_one    model_artifact

usage_charges ──(rolls into)──► invoices/payments  (template billing)
```

### 3.2 New tables

**`cvat_connections`** — an org's connection to a CVAT server.

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| organization_id | uuid fk → organizations | org-scoped |
| name | text | display label |
| base_url | text | e.g. `https://app.cvat.ai` |
| username | text | CVAT login |
| credential_enc | bytea | password/token, **encrypted at rest** (see §8) |
| auth_kind | enum(`password`,`token`) | how `credential_enc` is used |
| last_verified_at | timestamptz null | set on successful test-connection |
| created_at/updated_at | timestamptz | |

**`device_profiles`** — a *global* catalogue entry describing a hardware target. Registered by system admins (`users.sys_admin`). A profile is the "what hardware" concept; one or more Docker images realise it.

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| key | text unique | e.g. `imx500`, `cisco-meraki-mv` |
| name | text | "Raspberry Pi AI Camera (IMX500)" |
| description | text null | |
| vendor | text null | Sony / Cisco / … |
| output_format | text | e.g. `rpk`, `tflite`, `onnx` |
| default_instance_type | text null | suggested GPU instance |
| published | bool | hidden until ready |

**`docker_images`** — a registered generator image. Either **global** (system-admin owned, `organization_id IS NULL`, available to everyone) or **org-owned** (private to one org). Every image targets exactly one `device_profile` and, per requirement, **all images accept the same argument contract** (§5.3).

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| organization_id | uuid fk null | NULL ⇒ global image |
| device_profile_id | uuid fk → device_profiles | |
| name | text | |
| image_ref | text | `ghcr.io/org/cvat-to-imx500:1.4.0` |
| registry_auth_id | uuid fk null | optional private-registry creds |
| default_instance_type | text null | overrides profile default |
| min_gpu_memory_mb | int null | scheduling hint |
| enabled | bool | |

**`registry_credentials`** (optional, org-scoped) — encrypted pull secrets for private image registries.

**`generation_jobs`** — the core unit of work and billing.

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| organization_id | uuid fk | |
| created_by | uuid fk → users | |
| cvat_connection_id | uuid fk | |
| cvat_project_id | bigint | CVAT's numeric project id |
| docker_image_id | uuid fk | |
| instance_type | text | chosen GPU instance (e.g. `g5.xlarge`) |
| state | enum `job_state` | see lifecycle §5.1 |
| estimated_storage_gb | int null | from CVAT inspection |
| estimated_cost_cents | bigint null | shown before confirm |
| compute_provider | text | `aws` (future `azure`) |
| provider_ref | text null | ECS task ARN |
| started_at | timestamptz null | from ECS `startedAt` |
| finished_at | timestamptz null | from ECS `stoppedAt` |
| runtime_seconds | int null | derived, the billable quantity |
| error_message | text null | |
| created_at/updated_at | timestamptz | |

`job_state` enum: `Draft → Estimating → AwaitingPayment → Queued → Provisioning → Running → Uploading → Succeeded` with terminal `Failed` and `Cancelled`.

**`model_artifacts`** — output of a successful job.

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| generation_job_id | uuid fk unique | |
| storage_provider | enum(`s3`,`azure_blob`) | |
| bucket | text | |
| object_key | text | |
| size_bytes | bigint null | |
| checksum | text null | |
| created_at | timestamptz | |

**`usage_charges`** — a metered charge produced when a job finishes; the bridge between jobs and the template's billing.

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| organization_id | uuid fk | |
| generation_job_id | uuid fk unique | |
| runtime_seconds | int | billable quantity |
| unit_rate_cents | bigint | instance $/sec × margin, snapshotted |
| amount_cents | bigint | `ceil(runtime × rate)` |
| invoice_id | uuid fk null | set when rolled into an invoice |
| stripe_usage_record_id | text null | if reported to Stripe metered |
| created_at | timestamptz | |

**`instance_pricing`** — admin-maintained map of instance type → on-demand $/hour and the margin multiplier, so cost math is data-driven (not hard-coded).

| column | type | notes |
|---|---|---|
| id | uuid pk | |
| compute_provider | text | `aws` |
| region | text | |
| instance_type | text | `g5.xlarge` |
| gpu_count / gpu_memory_mb | int | for selection UI |
| price_cents_per_hour | bigint | on-demand base |
| margin_multiplier | numeric | e.g. 1.4 |
| active | bool | |

---

## 4. API surface

REST under the template's `action-controller` conventions; org-scoped resources nest under the existing `/organizations/:id` controller filters (`require_organization_access!`, `require_permission!`). New controllers live in `src/controllers/`.

```
# CVAT connections (Manager+)
GET    /organizations/:id/cvat-connections
POST   /organizations/:id/cvat-connections
PATCH  /organizations/:id/cvat-connections/:cid
DELETE /organizations/:id/cvat-connections/:cid
POST   /organizations/:id/cvat-connections/:cid/test        # login + report ok
GET    /organizations/:id/cvat-connections/:cid/projects    # proxied via cvat shard
GET    /organizations/:id/cvat-connections/:cid/projects/:pid/estimate  # size + cost

# Device profiles (GLOBAL — sys_admin only to write; anyone reads published)
GET    /device-profiles
POST   /device-profiles                      # sys_admin
PATCH  /device-profiles/:key                 # sys_admin
GET    /device-profiles/:key/images          # global images for a profile

# Docker images (global via sys_admin; org-owned via Manager+)
GET    /organizations/:id/docker-images      # org-owned + visible globals
POST   /organizations/:id/docker-images
PATCH  /organizations/:id/docker-images/:iid
DELETE /organizations/:id/docker-images/:iid
POST   /docker-images (sys_admin)            # register a global image

# Generation jobs (User+ to create, Manager+ to see all org jobs)
GET    /organizations/:id/jobs
POST   /organizations/:id/jobs               # body: cvat_connection_id, project_id,
                                             #       docker_image_id, instance_type
                                             # → returns estimate, state=AwaitingPayment
POST   /organizations/:id/jobs/:jid/confirm  # authorize payment, enqueue
POST   /organizations/:id/jobs/:jid/cancel
GET    /organizations/:id/jobs/:jid          # status + timings
GET    /organizations/:id/jobs/:jid/artifact # → pre-signed download URL
GET    /organizations/:id/jobs/:jid/logs     # streamed CloudWatch logs (optional)

# Admin: instance pricing catalogue (sys_admin)
GET/POST/PATCH /admin/instance-pricing
```

All list endpoints reuse the template's pagination/search filter (`build_search_params`, `paginate_results`).

---

## 5. Model generation: lifecycle, orchestration, contracts

### 5.1 Job state machine

```
Draft
  └─(create + inspect CVAT)→ Estimating ──→ AwaitingPayment
                                                  │ confirm (Stripe auth hold)
                                                  ▼
                                               Queued
                                                  │ Orchestrator.launch
                                                  ▼
                                            Provisioning ─(ECS placing task on GPU EC2)→ Running
                                                                                           │
                                                              image uploads artifact ◄─────┘
                                                                                           ▼
                                                                                       Uploading ──→ Succeeded
        any error / timeout ──────────────────────────────────────────────────────────────────► Failed
        user/cancel before Running ───────────────────────────────────────────────────────────► Cancelled
```

Transitions are persisted; a **reconciler job** (Tasker cron, mirroring the template's `InvoiceGenerator`/`OverdueEnforcer` pattern and `--run-job` CLI hook) polls active jobs against ECS and advances state. This keeps the API stateless and survives restarts.

### 5.2 Compute abstraction

A provider-agnostic interface, mirroring how the template abstracts `PaymentProvider`:

```crystal
abstract class ComputeProvider
  abstract def provider_key : String                    # "aws"
  abstract def launch(spec : JobSpec) : LaunchHandle    # returns provider_ref
  abstract def poll(ref : String) : JobStatus           # state + started/stopped times
  abstract def cancel(ref : String) : Bool
  abstract def logs(ref : String) : String?
end
```

`JobSpec` carries: image ref + pull secret, the env/args (§5.3), `instance_type`, `storage_gb`, region, and tags (`org_id`, `job_id`). `JobStatus` returns lifecycle state plus `started_at`/`stopped_at` for billing.

**`AwsEcsProvider` (MVP)**

- One **ECS cluster** with a **GPU capacity provider** backed by an **Auto Scaling Group of GPU instances** (e.g. `g4dn`, `g5`) using the **ECS GPU-optimized AMI**. The ASG scales **from 0**, so we pay only while jobs run; `managed_scaling` + `managed_termination_protection` let ECS grow/shrink capacity per task.
- Each job registers/uses a **task definition** that pins `requiresCompatibilities: [EC2]`, sets `resourceRequirements: [{type: GPU, value: "1"}]`, the container `image`, and `command`/`environment` from the arg contract. Instance-type selection maps to either distinct capacity providers per family or a constraint/placement on the ASG.
- **Timing for billing** comes from the ECS task's `startedAt` and `stoppedAt` (authoritative wall-clock the instance was doing work), not our own clock — robust to API latency.
- **Storage:** ECS-on-EC2 tasks use the instance's disk. We size the ASG launch template's EBS volume (or attach a sized volume) from the CVAT estimate (§5.4). For large datasets the container downloads CVAT data to this scratch volume.
- **Logs:** `awslogs` driver → CloudWatch; surfaced via `/jobs/:jid/logs`.
- **Isolation:** tasks run in a private subnet, egress via NAT to reach CVAT + object storage; a per-job IAM task role grants write only to that job's artifact prefix.

**`AzureProvider` (future)** would implement the same interface via Azure Container Instances / AKS with `Standard_NC` GPU SKUs — no API changes upstream.

### 5.3 Docker image argument contract

Per the requirement, **every generator image accepts the same arguments** (the `cvat-to-imx500` image is the reference shape). We pass them as environment variables (most portable) and mirror the key ones as CLI flags. The orchestrator injects:

| variable | meaning |
|---|---|
| `CVAT_BASE_URL` | CVAT server to pull annotations/images from |
| `CVAT_TOKEN` | short-lived CVAT auth token minted at launch |
| `CVAT_PROJECT_ID` | numeric project id |
| `OUTPUT_UPLOAD_URL` | **pre-signed PUT URL** the image uploads the finished model to |
| `OUTPUT_FORMAT` | from the device profile (e.g. `rpk`) |
| `WORK_DIR` | scratch path on the sized volume |
| `JOB_ID` | for log correlation |

The image is a black box that: authenticates to CVAT, exports the dataset, trains/compiles, and `PUT`s the artifact to `OUTPUT_UPLOAD_URL`. Exit code 0 = success. This contract is what makes new hardware targets pluggable — registering support for new hardware is just registering a new image/profile, no app changes.

### 5.4 CVAT inspection → storage & cost estimate

When a job is created we inspect the project to size the scratch disk and pre-compute cost. The `cvat` shard already gives us `client.projects(org_id:)` returning `CVAT::Project` (id, name, status, tasks count URL). For data **size** we extend the shard (or call the CVAT v2 API directly) to: enumerate the project's tasks, read each task's data meta (`/api/tasks/:id/data/meta` → frame count + sizes) and sum bytes.

```
estimated_storage_gb = ceil( (raw_image_bytes × safety_factor) / 1 GiB ) + base_overhead
estimated_cost_cents = ceil( expected_runtime_hours × price_cents_per_hour × margin )
```

`expected_runtime_hours` for the *estimate* is a heuristic (e.g. function of image count and instance class, refined over time from historical `runtime_seconds`). The estimate is advisory; **actual billing uses measured runtime** (§6). Extending the `cvat` shard with `tasks(project_id)` and `data_meta(task_id)` is a small, self-contained piece of upstream work.

### 5.5 Instance-type selection

The create-job request accepts an optional `instance_type`. The UI offers the `instance_pricing` rows valid for the image's `device_profile` (filtered by `min_gpu_memory_mb`), defaulting to the image's or profile's `default_instance_type`. Each option shows GPU memory and an estimated price so the user trades speed vs cost.

---

## 6. Usage-based billing with Stripe

We **keep the template's billing tables** (`plans`, `subscriptions`, `invoices`, `payments`) for any flat/seat fees and **add metered per-job charges** through the existing `PaymentProvider` seam.

### Flow

1. **Estimate & hold.** On `confirm`, `BillingService` asks the Stripe provider to create a **PaymentIntent authorization (manual capture)** for `estimated_cost_cents` — a hold that guarantees funds without charging yet. Job moves to `Queued`. (Prepaid-credit variant possible later; chosen model is per-job usage.)
2. **Run & measure.** The reconciler records `started_at`/`finished_at` from ECS and computes `runtime_seconds`.
3. **Charge actuals.** On `Succeeded`, create a `usage_charge`: `amount_cents = ceil(runtime_seconds × unit_rate_cents)` where `unit_rate_cents` is snapshotted from `instance_pricing` (`price_cents_per_hour/3600 × margin_multiplier`). The provider **captures** the PaymentIntent for the actual amount (≤ the authorized hold; if actuals exceed the hold we capture the hold and create a follow-up charge). A `payment` row is recorded via the existing `BillingService.record_payment` path, and the charge is attached to (or generates) an `invoice` line.
4. **Failed jobs** release the authorization (no capture) — the org isn't billed for our infra failures; user-data/training failures policy is configurable.

### `StripeProvider < PaymentProvider`

Implements the template's abstract methods (`create_customer`, `charge`, `refund`) plus authorize/capture helpers:

```crystal
class App::Services::PaymentProviders::StripeProvider < App::Services::PaymentProvider
  def provider_key : String; "stripe"; end
  def create_customer(org, email) : String        # Stripe Customer id
  def authorize(amount_cents, customer, idempotency_key) : String  # PaymentIntent (manual capture)
  def capture(payment_intent_id, amount_cents) : String
  def charge(invoice, amount, token) : String      # immediate charge path
  def refund(payment) : Bool
end
```

- Stripe **customer id** is stored on the organization (new nullable column `stripe_customer_id`), created lazily on first billing action.
- **Webhooks** (`/webhooks/stripe`): handle `payment_intent.succeeded/.payment_failed`, `charge.refunded`, signature-verified, idempotent via the template's existing `provider_reference` de-dup in `record_payment`.
- Config via env: `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET` (added to `.env.example` / `constants.cr`).

`BillingService.configure(payment_provider: StripeProvider.new)` swaps it in — exactly the extension point the template already exposes.

---

## 7. Storage abstraction (artifacts)

Mirror the provider pattern again:

```crystal
abstract class StorageProvider
  abstract def provider_key : String                       # "s3" | "azure_blob"
  abstract def presigned_put(key, expires) : String        # image uploads here
  abstract def presigned_get(key, expires) : String        # user downloads here
  abstract def head(key) : ObjectMeta?                      # size/checksum
end
```

- **`S3Provider` (MVP):** pre-signed `PUT` handed to the container via `OUTPUT_UPLOAD_URL`; pre-signed `GET` returned from `/jobs/:jid/artifact`. Bucket per environment, object key `org/{org_id}/job/{job_id}/model.{ext}`. Lifecycle rule expires artifacts after N days (configurable) to control cost.
- **`AzureBlobProvider` (future):** SAS URLs for the same two operations.

The org's chosen storage provider can be a setting; MVP defaults to S3.

---

## 8. Security & multi-tenancy

- **Org scoping everywhere.** Every new query is filtered by `organization_id`; controllers use the template's `require_organization_access!` / `require_permission!` filters. Global resources (`device_profiles`, global `docker_images`) are writable only by `users.sys_admin`.
- **Secrets at rest.** CVAT credentials and registry secrets are encrypted (libsodium/`sodium` or AES-GCM with a KMS-managed key); only decrypted in-memory at launch. CVAT tokens passed to containers are short-lived where CVAT supports it.
- **Least-privilege compute.** Per-job IAM task role can write only that job's artifact prefix and read only the needed pull secret. Tasks run in private subnets.
- **Pre-signed URLs** are time-boxed and single-purpose (separate upload vs download URLs).
- **Audit logging.** Reuse the template's `audit_log` for connection changes, image registration, job creation/confirmation, and admin pricing edits.
- **Tenant isolation of cost.** `unit_rate_cents` is snapshotted per charge so later price changes never retroactively alter past invoices.

---

## 9. Dependencies & configuration

Add to `shard.yml`:

- `cvat` (`spider-gazelle/cvat`) — CVAT API client.
- `awscr-s3` / `aws-sdk-crystal` (or sign requests directly) for S3 pre-signing + ECS/EC2/ASG calls. If a maintained ECS SDK shard is unavailable in Crystal, call the AWS JSON/Query APIs over `HTTP::Client` with SigV4 signing (small, well-scoped helper) — noted as an implementation risk to validate early.
- A Stripe client shard, or thin `HTTP::Client` wrapper over the Stripe REST API (Stripe has no official Crystal SDK).

New env/config (`constants.cr` + `.env.example`): `AWS_REGION`, `AWS_*` creds/role, `ECS_CLUSTER`, `ECS_GPU_CAPACITY_PROVIDER`, `ARTIFACT_BUCKET`, `STRIPE_SECRET_KEY`, `STRIPE_WEBHOOK_SECRET`, `CREDENTIAL_ENC_KEY`.

New Tasker cron / `--run-job` hooks (mirroring existing jobs): `job_reconciler` (poll ECS, advance state, capture/charge), and an optional `artifact_reaper` (expire old artifacts).

---

## 10. Phased roadmap

**Phase 0 — Mirror.** Fork/clone `multi-tenancy-template` into this repo unchanged; confirm it builds, migrates, and tests pass. Rename app identity (`NAME`, cookie keys).

**Phase 1 — CVAT domain.** `cvat_connections` model/migration/controller + `cvat` shard integration; test-connection and project listing; encrypt credentials. Extend the `cvat` shard with task/data-meta sizing.

**Phase 2 — Registry.** `device_profiles`, `docker_images`, `registry_credentials` (global + org-scoped) with sys-admin vs org permissions.

**Phase 3 — Jobs (dry run).** `generation_jobs` + state machine + estimate endpoint + reconciler skeleton, with a **fake `ComputeProvider`** that simulates timings end-to-end (no AWS) so the full flow + billing can be tested deterministically.

**Phase 4 — AWS compute.** `AwsEcsProvider` (cluster, GPU capacity provider/ASG, task defs, timing), `S3Provider` pre-signed URLs, IAM scoping.

**Phase 5 — Stripe.** `StripeProvider` (authorize/capture), customer linkage, webhooks, `usage_charges` → invoices; wire `BillingService.configure`.

**Phase 6 — Polish.** Instance-pricing admin UI, logs streaming, artifact lifecycle, Azure adapters (storage + compute) behind the existing interfaces.

---

## 11. Open questions for review

1. **Failed-job billing policy** — never charge on failure, or charge actual compute for user-data/training failures (vs our infra failures)?
2. **Instance selection trust** — let users pick any GPU instance, or restrict to a curated allow-list per device profile to bound cost/compatibility?
3. **CVAT data egress** — do generator images pull image data directly from CVAT, or do we stage it to S3 first (affects NAT cost and the storage estimate)?
4. **Estimate accuracy** — acceptable to start with a coarse runtime heuristic and refine from historical `runtime_seconds`, or is a tighter upfront estimate required before launch?
5. **Concurrency limits** — per-org max concurrent jobs / GPU quota to cap spend and respect EC2 GPU service quotas?
6. **AWS SDK approach** — adopt an existing Crystal AWS shard vs. hand-rolled SigV4 helper (de-risk in Phase 0/4).
```
