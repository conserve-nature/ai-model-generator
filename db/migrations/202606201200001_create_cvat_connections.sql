-- +micrate Up
-- SQL in section 'Up' is executed when this migration is applied

-- How the stored credential should be used against CVAT.
-- Labels match the Crystal enum's CamelCase to_s (see App::PGEnumConverter).
CREATE TYPE cvat_auth_kind AS ENUM ('Password', 'Token');

-- An organization's connection to a CVAT server.
-- Credentials are encrypted at rest (AES-256-GCM) — see App::Services::CryptoService.
CREATE TABLE cvat_connections (
    id UUID PRIMARY KEY DEFAULT uuidv7(),
    organization_id UUID NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    base_url TEXT NOT NULL,
    username TEXT NOT NULL,
    credential_enc TEXT NOT NULL,            -- base64(nonce || tag || ciphertext)
    auth_kind cvat_auth_kind NOT NULL DEFAULT 'Password',
    last_verified_at TIMESTAMP WITH TIME ZONE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_cvat_connections_org_id ON cvat_connections(organization_id);

-- +micrate Down
-- SQL in section 'Down' is executed when this migration is rolled back
DROP TABLE cvat_connections;
DROP TYPE IF EXISTS cvat_auth_kind;
