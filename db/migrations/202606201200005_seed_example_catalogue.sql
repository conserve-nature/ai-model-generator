-- +micrate Up
-- Example catalogue data so the system is demoable out of the box.
-- Safe to remove in production. Uses fixed UUIDs for idempotent reference.

-- A published device profile for the Raspberry Pi AI Camera (Sony IMX500).
INSERT INTO device_profiles (id, key, name, description, vendor, output_format, default_instance_type, published)
VALUES (
    '11111111-1111-1111-1111-111111111111',
    'imx500',
    'Raspberry Pi AI Camera (IMX500)',
    'Compiles a detection model to the Sony IMX500 RPK package format.',
    'Sony',
    'rpk',
    'g5.xlarge',
    TRUE
)
ON CONFLICT (key) DO NOTHING;

-- A global generator image realising the imx500 profile.
INSERT INTO docker_images (id, organization_id, device_profile_id, name, image_ref, default_instance_type, min_gpu_memory_mb, enabled)
VALUES (
    '22222222-2222-2222-2222-222222222222',
    NULL,
    '11111111-1111-1111-1111-111111111111',
    'cvat-to-imx500',
    'ghcr.io/conserve-nature/cvat-to-imx500:latest',
    'g5.xlarge',
    16000,
    TRUE
)
ON CONFLICT (id) DO NOTHING;

-- Example instance pricing (illustrative on-demand rates, us-east-1).
INSERT INTO instance_pricing (compute_provider, region, instance_type, gpu_count, gpu_memory_mb, price_cents_per_hour, margin_multiplier, active)
VALUES
    ('aws', 'us-east-1', 'g4dn.xlarge', 1, 16000, 53, 1.4, TRUE),
    ('aws', 'us-east-1', 'g5.xlarge',   1, 24000, 101, 1.4, TRUE),
    ('aws', 'us-east-1', 'g5.2xlarge',  1, 24000, 121, 1.4, TRUE)
ON CONFLICT (compute_provider, region, instance_type) DO NOTHING;

-- +micrate Down
DELETE FROM instance_pricing WHERE region = 'us-east-1' AND instance_type IN ('g4dn.xlarge', 'g5.xlarge', 'g5.2xlarge');
DELETE FROM docker_images WHERE id = '22222222-2222-2222-2222-222222222222';
DELETE FROM device_profiles WHERE id = '11111111-1111-1111-1111-111111111111';
