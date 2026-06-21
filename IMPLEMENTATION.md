# Model Foundry — Implementation Notes

This builds the Model Foundry service (see `ARCHITECTURE.md`) on top of a
mirror of `spider-gazelle/multi-tenancy-template`. The template's tenancy, auth,
RBAC, billing primitives and job scheduler are reused unchanged; everything below
is the new domain layer.

## What was added

### Migrations (`db/migrations/`)
- `…200001_create_cvat_connections.sql` — org CVAT endpoints, encrypted credentials.
- `…200002_create_device_profiles_and_images.sql` — global device profiles, org/global docker images, registry pull secrets.
- `…200003_create_generation_jobs.sql` — jobs, model artifacts, usage charges, instance pricing.
- `…200004_add_stripe_customer_to_orgs.sql` — `organizations.stripe_customer_id`.
- `…200005_seed_example_catalogue.sql` — example IMX500 profile/image + pricing (remove in prod).

Enum labels are CamelCase to match the template's `App::PGEnumConverter` (which
serialises Crystal enum `to_s`).

### Models (`src/models/`)
`cvat_connection`, `device_profile`, `docker_image`, `registry_credential`,
`generation_job`, `model_artifact`, `usage_charge`, `instance_pricing`
(+ `stripe_customer_id` on `organization`). CVAT and registry credentials are
encrypted at rest via `CryptoService`.

### Services (`src/services/`)
- `crypto_service` — AES-256-CBC + HMAC-SHA256 (encrypt-then-MAC) for secrets.
- `cvat_service` — wraps the `cvat` shard for listing projects; adds dataset-size
  inspection (sums task frame counts) to size scratch storage and estimate cost.
- `compute_provider` (+ `compute.cr` factory) — cloud-agnostic compute interface;
  `compute_providers/fake_provider` (deterministic simulator) and
  `compute_providers/aws_ecs_provider` (ECS-on-EC2 GPU).
- `storage_provider` (+ `storage.cr` factory) — pre-signed PUT/GET interface;
  `storage_providers/fake_provider` and `storage_providers/s3_provider`.
- `aws/sigv4` — AWS SigV4 (header signing for ECS, query presigning for S3).
- `payment_providers/stripe_provider` — Stripe with authorize→capture holds; the
  base `PaymentProvider` gained `authorize/capture/release` (no-op defaults so the
  template's manual provider still works).
- `usage_billing` — per-job metering: authorize hold on confirm, capture actuals
  on success (`amount = ceil(runtime/3600 × snapshotted hourly rate)`).
- `job_service` — the lifecycle orchestrator (estimate, confirm, launch, poll,
  register artifact, bill, cancel, download URL).

### Controllers (`src/controllers/`)
- `cvat_connections` — `…/cvat-connections` CRUD + `/test`, `/projects`, `/projects/:pid/estimate`.
- `device_profiles` — global `/device-profiles` (sys-admin write).
- `docker_images` — org `…/docker-images` (own + global visible).
- `admin_docker_images` — `/admin/docker-images` (sys-admin, global images).
- `registry_credentials` — org `…/registry-credentials`.
- `jobs` (`App::GenerationJobs`) — `…/jobs` create/confirm/cancel/artifact/logs.
- `stripe_webhooks` — `/webhooks/stripe` (signature-verified).

### Jobs / config
- `jobs/job_reconciler` — Tasker cron (`CRON_JOB_RECONCILER`, default every minute)
  and `--run-job=job_reconciler`. Launches queued jobs, advances state, bills.
- `config.cr` wires the reconciler cron and selects Stripe when `STRIPE_SECRET_KEY` is set.
- `constants.cr` / `.env.example` add all new config (encryption key, provider
  selection, AWS, artifact bucket, Stripe).

## Job lifecycle

`Draft → Estimating → AwaitingPayment → Queued → Provisioning → Running →
Uploading → Succeeded` (terminal `Failed` / `Cancelled`). The reconciler drives
everything after `confirm`, so state survives restarts.

## Running locally (no cloud)

Set `COMPUTE_PROVIDER=fake` and `STORAGE_PROVIDER=fake` (defaults). The fake
compute simulates a short, storage-scaled run and the full estimate→confirm→bill
flow works end to end without AWS or Stripe (manual provider holds are no-ops).

```
shards install
# create the DB, then:
crystal run src/app.cr            # runs migrations on boot
# or run the reconciler once:
crystal run src/app.cr -- --run-job=job_reconciler
```

To go live: `COMPUTE_PROVIDER=aws`, `STORAGE_PROVIDER=s3`, set AWS + ECS env
(cluster, GPU capacity provider, execution role, subnets, security groups,
bucket), and `STRIPE_SECRET_KEY` / `STRIPE_WEBHOOK_SECRET`.

## Verification status

This was written against the template's and `cvat` shard's actual APIs and
reviewed statically, but **not compiled here** — a Crystal toolchain could not be
installed in this environment (package mirrors off the network allowlist). Before
running, do a local `shards install && crystal build src/app.cr`. Items most
worth checking against a live environment:

1. The `cvat` shard's `Client` base-URL construction (a pre-existing quirk in the
   shard) when listing projects via password auth — the size-estimate path uses
   our own signed calls and is unaffected.
2. The AWS ECS integration (`aws_ecs_provider`) — RegisterTaskDefinition/RunTask/
   DescribeTasks shapes, GPU capacity provider, and IAM scoping against a real account.
3. Stripe authorize/capture assumes a payment method is attached/confirmed
   client-side (Stripe Elements); the server creates the manual-capture intent.
