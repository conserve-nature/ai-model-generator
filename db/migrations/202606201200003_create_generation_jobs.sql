-- +micrate Up
-- SQL in section 'Up' is executed when this migration is applied

-- Enum labels match Crystal enum CamelCase to_s (App::PGEnumConverter).
CREATE TYPE job_state AS ENUM (
    'Draft', 'Estimating', 'AwaitingPayment', 'Queued',
    'Provisioning', 'Running', 'Uploading', 'Succeeded',
    'Failed', 'Cancelled'
);

CREATE TYPE artifact_storage AS ENUM ('S3', 'AzureBlob', 'Fake');

-- Admin-maintained instance pricing catalogue (data-driven cost math).
CREATE TABLE instance_pricing (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    compute_provider TEXT NOT NULL DEFAULT 'aws',
    region TEXT NOT NULL,
    instance_type TEXT NOT NULL,
    gpu_count INTEGER NOT NULL DEFAULT 1,
    gpu_memory_mb INTEGER,
    price_cents_per_hour BIGINT NOT NULL,
    margin_multiplier DOUBLE PRECISION NOT NULL DEFAULT 1.4,
    active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX idx_instance_pricing_lookup
    ON instance_pricing(compute_provider, region, instance_type);

-- The core unit of work and billing.
CREATE TABLE generation_jobs (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    created_by UUID REFERENCES users(id) ON DELETE SET NULL,

    cvat_connection_id UUID NOT NULL REFERENCES cvat_connections(id) ON DELETE RESTRICT,
    cvat_project_id BIGINT NOT NULL,
    docker_image_id UUID NOT NULL REFERENCES docker_images(id) ON DELETE RESTRICT,

    instance_type TEXT NOT NULL,
    state job_state NOT NULL DEFAULT 'Draft',

    estimated_storage_gb INTEGER,
    estimated_cost_cents BIGINT,

    compute_provider TEXT NOT NULL DEFAULT 'aws',
    provider_ref TEXT,

    started_at TIMESTAMP WITH TIME ZONE,
    finished_at TIMESTAMP WITH TIME ZONE,
    runtime_seconds INTEGER,

    payment_intent_ref TEXT,
    error_message TEXT,

    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_generation_jobs_org_id ON generation_jobs(organization_id);
CREATE INDEX idx_generation_jobs_state ON generation_jobs(state);

-- Output of a successful job.
CREATE TABLE model_artifacts (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    generation_job_id UUID NOT NULL UNIQUE REFERENCES generation_jobs(id) ON DELETE CASCADE,
    storage_provider artifact_storage NOT NULL,
    bucket TEXT NOT NULL,
    object_key TEXT NOT NULL,
    size_bytes BIGINT,
    checksum TEXT,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

-- Metered per-job charge; bridges jobs to the billing tables.
CREATE TABLE usage_charges (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    generation_job_id UUID NOT NULL UNIQUE REFERENCES generation_jobs(id) ON DELETE CASCADE,
    runtime_seconds INTEGER NOT NULL,
    unit_rate_cents BIGINT NOT NULL,           -- per-second rate (incl. margin), snapshotted
    amount_cents BIGINT NOT NULL,
    invoice_id UUID REFERENCES invoices(id) ON DELETE SET NULL,
    stripe_usage_record_id TEXT,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    -- usage charges are mutable: invoice_id is set later when rolled into an
    -- invoice, so the model uses PgORM::Timestamps and needs updated_at.
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_usage_charges_org_id ON usage_charges(organization_id);

-- +micrate Down
-- SQL in section 'Down' is executed when this migration is rolled back
DROP TABLE usage_charges;
DROP TABLE model_artifacts;
DROP TABLE generation_jobs;
DROP TABLE instance_pricing;
DROP TYPE IF EXISTS artifact_storage;
DROP TYPE IF EXISTS job_state;
