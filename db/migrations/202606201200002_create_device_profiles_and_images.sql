-- +micrate Up
-- SQL in section 'Up' is executed when this migration is applied

-- Global catalogue of target hardware. Registered by system admins.
CREATE TABLE device_profiles (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    key TEXT UNIQUE NOT NULL,                 -- e.g. 'imx500', 'cisco-meraki-mv'
    name TEXT NOT NULL,
    description TEXT,
    vendor TEXT,
    output_format TEXT NOT NULL,              -- e.g. 'rpk', 'tflite', 'onnx'
    default_instance_type TEXT,
    published BOOLEAN NOT NULL DEFAULT FALSE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

-- Org-scoped private registry pull secrets (encrypted at rest).
CREATE TABLE registry_credentials (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    registry TEXT NOT NULL,                   -- e.g. 'ghcr.io'
    username TEXT NOT NULL,
    credential_enc TEXT NOT NULL,             -- base64(iv || hmac || ciphertext)
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_registry_credentials_org_id ON registry_credentials(organization_id);

-- Generator images. organization_id NULL => global (system) image available to all.
CREATE TABLE docker_images (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    organization_id UUID REFERENCES organizations(id) ON DELETE CASCADE,
    device_profile_id UUID NOT NULL REFERENCES device_profiles(id) ON DELETE RESTRICT,
    name TEXT NOT NULL,
    image_ref TEXT NOT NULL,                  -- e.g. 'ghcr.io/org/cvat-to-imx500:1.4.0'
    registry_credential_id UUID REFERENCES registry_credentials(id) ON DELETE SET NULL,
    default_instance_type TEXT,
    min_gpu_memory_mb INTEGER,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_docker_images_org_id ON docker_images(organization_id);
CREATE INDEX idx_docker_images_profile_id ON docker_images(device_profile_id);

-- +micrate Down
-- SQL in section 'Down' is executed when this migration is rolled back
DROP TABLE docker_images;
DROP TABLE registry_credentials;
DROP TABLE device_profiles;
