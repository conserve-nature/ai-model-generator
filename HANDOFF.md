# Model Foundry — Session Handoff

Context for continuing work. Project lives in this folder (`ai-model-builder`),
which is the connected/persistent workspace. Read `ARCHITECTURE.md` (design),
`IMPLEMENTATION.md` (what was built + file map), and this file.

## What the project is

A multi-tenant SaaS, written in **Crystal**, that turns a **CVAT** annotation
project into an AI model compiled for **targeted edge hardware** (Raspberry Pi AI
Camera / Sony IMX500, Cisco AI cameras, etc.). Orgs connect CVAT, pick a project +
a "device profile" (a Docker image that trains/compiles for that hardware), pay,
and we run the image on GPU compute, store the model artifact, and bill by runtime.

## Foundations (do not rebuild these)

- Built on a **mirror of `spider-gazelle/multi-tenancy-template`** (Spider-Gazelle /
  action-controller, pg-orm, micrate migrations, Authly OAuth2/JWT, Tasker cron).
  The template already provides users, orgs, groups/permissions (RBAC), invites,
  API keys, audit logging, and billing primitives (plans/subscriptions/invoices/
  payments + a pluggable `PaymentProvider`). Mirrored unchanged, then extended.
- Uses the **`spider-gazelle/cvat`** shard for listing CVAT orgs/projects.

## Confirmed product decisions

- Compute: **AWS ECS on EC2** with a **GPU capacity provider** (Fargate ruled out —
  no GPU). Scales from 0.
- Billing: **usage-based per job** = measured runtime × snapshotted instance rate ×
  margin, layered on the template's invoice/payment tables.
- Payments: **Stripe**, real provider, authorize-hold then capture-actuals.
- Cloud: AWS for MVP; compute + storage behind interfaces so Azure can follow.

## Current state — MVP scaffold is fully written

All new code is in place (≈30 new files). See `IMPLEMENTATION.md` for the exact map.
Summary:

- **Migrations** (`db/migrations/2026062012000xx_*.sql`): cvat_connections;
  device_profiles + docker_images + registry_credentials; generation_jobs +
  model_artifacts + usage_charges + instance_pricing; stripe_customer_id on orgs;
  example seed catalogue (IMX500 profile/image + pricing). Postgres enum labels are
  CamelCase to match the template's `App::PGEnumConverter`.
- **Models** (`src/models/`): cvat_connection, device_profile, docker_image,
  registry_credential, generation_job (state machine enum), model_artifact,
  usage_charge, instance_pricing. CVAT + registry creds encrypted at rest.
- **Services** (`src/services/`): crypto_service (AES-CBC + HMAC); cvat_service
  (shard listing + dataset-size inspection for storage/cost estimate);
  compute_provider abstraction + `compute.cr` factory + fake + aws_ecs_provider;
  storage_provider abstraction + `storage.cr` factory + fake + s3_provider;
  aws/sigv4 (AWS SigV4 signing + S3 presign); payment_providers/stripe_provider
  (authorize/capture/release); usage_billing; job_service (lifecycle orchestrator).
- **Controllers** (`src/controllers/`): cvat_connections, device_profiles,
  docker_images, admin_docker_images, registry_credentials, jobs
  (`App::GenerationJobs`), stripe_webhooks.
- **Job/config**: `jobs/job_reconciler.cr` (Tasker cron + `--run-job=job_reconciler`)
  launches queued jobs, polls compute, registers artifacts, bills. `config.cr` wires
  the reconciler and selects Stripe when `STRIPE_SECRET_KEY` is set.
  `constants.cr` + `.env.example` carry all new config.

**Job lifecycle:** Draft → Estimating → AwaitingPayment → Queued → Provisioning →
Running → Uploading → Succeeded (terminal Failed / Cancelled). Runs end-to-end with
`COMPUTE_PROVIDER=fake STORAGE_PROVIDER=fake` (deterministic simulator, no cloud).

## Verification status — COMPILED, LINTED & TESTED (2026-06-20)

The project now **compiles cleanly and the full spec suite passes.** Crystal 1.19.1
is available locally (macOS/aarch64) and Docker is the test environment.

- `shards install` → OK.
- `crystal build src/app.cr --no-codegen` (type-check) and a full codegen build →
  **both clean (exit 0).** Only one real compile error existed: `out` is a reserved
  word in Crystal (`crypto_service.cr`); renamed to `output`. The static review was
  otherwise accurate.
- `crystal tool format` applied; `./bin/ameba` is clean on all new source files.
- **Full suite via `./test` (Docker): 261 examples, 0 failures, 0 errors, 3 pending**
  (the 3 pending are pre-existing template stubs).

**Two real schema/model bugs were found by the new lifecycle spec and fixed:**
1. `ModelArtifact` included `PgORM::Timestamps` but `model_artifacts` is created_at
   only (artifacts are immutable) → switched the model to
   `attribute created_at : Time = Time.utc` (the template's AuditLog convention).
2. `usage_charges` migration was missing `updated_at`, but `UsageCharge` is mutable
   (invoice_id is set later) and uses `Timestamps` → added the column to the migration.

### How to run tests

`./test` (Docker): pulls images, resets Postgres, runs `crystal spec` in an alpine
Crystal container against `postgres:18-alpine`, then tears down. Pass a path to run
one file, e.g. `./test spec/services/job_lifecycle_spec.cr`. The bundled
`docker-compose.yml` (test + postgres + mailpit) already works — no changes needed.
`crystal spec` direct on the host needs a local Postgres + the load-time env vars
(`PG_DATABASE_URL`, `JWT_SECRET`); prefer `./test`. The four new **unit** specs
(crypto, sigv4, fake compute provider, generation_job predicates) deliberately avoid
`spec_helper`, so they also run DB-free via `crystal spec <file>` on the host.

`verify_build.sh` is still in the repo for a quick type-check + format check.

## Immediate next step

Build is green and the new HTTP surface is now covered:
- `spec/controllers/jobs_spec.cr` — `App::GenerationJobs` auth/authorization (401/403),
  index/show, create (disabled-image 400 + create→estimate happy path via an
  in-process CVAT stub), confirm/cancel, and the artifact download URL.
- `spec/controllers/stripe_webhooks_spec.cr` — signature verification (valid / tampered
  / invalid / missing → 401), enabled by `STRIPE_WEBHOOK_SECRET` in the compose test env.

Pick up the open items below. Remaining untested surface worth covering next: the other
new controllers (cvat_connections incl. `/test` + `/projects`, device_profiles,
docker_images, registry_credentials) and the `aws_ecs_provider` / `s3_provider` request
shapes against mocked AWS endpoints.

## Then (open items, from ARCHITECTURE.md §11)

1. Failed-job billing policy (never charge vs charge actual compute for user-data
   failures).
2. Restrict instance types to a per-profile allow-list, or let users pick any GPU.
3. CVAT data egress: pull directly from CVAT vs stage to S3 first.
4. Confirm the real docker-image arg contract against the actual `cvat-to-imx500`
   image (it was a private repo; current contract is a best-guess:
   CVAT_BASE_URL, CVAT_TOKEN, CVAT_PROJECT_ID, OUTPUT_UPLOAD_URL, OUTPUT_FORMAT).
5. Per-org concurrency / GPU quota caps.
6. Front-end views for the new flows; Azure compute/storage adapters later.
