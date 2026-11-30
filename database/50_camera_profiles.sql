-- A client camera registered once: its lens model and intrinsics for one image size. Localization requests name the
-- profile (camera_profile_id) instead of sending the intrinsics. A profile does not change; a new calibration is a new
-- profile. params_hash is the sha256 of the geometry (core.camera_config.camera_params_hash), so the same values
-- posted again find the existing row.
CREATE TABLE camera_profiles (
  tenant_id uuid
    NOT NULL
    REFERENCES auth.tenants(id)
    ON DELETE RESTRICT
    DEFAULT current_tenant(),
  created_at timestamptz
    NOT NULL
    DEFAULT now(),

  name text
    NOT NULL,
  model text
    NOT NULL,
  width integer
    NOT NULL,
  height integer
    NOT NULL,
  fx double precision
    NOT NULL,
  fy double precision
    NOT NULL,
  cx double precision
    NOT NULL,
  cy double precision
    NOT NULL,
  distortion double precision[]
    NOT NULL,
  orientation text
    NOT NULL,
  rectified_hfov_deg double precision
    NOT NULL,
  params_hash text
    NOT NULL,
  created_by_device_id uuid
    NULL,

  id uuid
    PRIMARY KEY
    DEFAULT gen_random_uuid(),

  CONSTRAINT camera_profiles_params_key UNIQUE (tenant_id, params_hash),
  CONSTRAINT camera_profiles_model CHECK (model IN ('PINHOLE', 'OPENCV', 'OPENCV_FISHEYE', 'DOUBLE_SPHERE', 'UNIFIED')),
  CONSTRAINT camera_profiles_distortion_length CHECK (
    coalesce(array_length(distortion, 1), 0) = ANY (CASE model
      WHEN 'PINHOLE' THEN ARRAY[0]
      WHEN 'OPENCV' THEN ARRAY[4, 5]
      WHEN 'OPENCV_FISHEYE' THEN ARRAY[4]
      WHEN 'DOUBLE_SPHERE' THEN ARRAY[2]
      WHEN 'UNIFIED' THEN ARRAY[5]
    END)
  ),
  CONSTRAINT camera_profiles_orientation CHECK (orientation IN (
    'TOP_LEFT', 'TOP_RIGHT', 'BOTTOM_RIGHT', 'BOTTOM_LEFT', 'LEFT_TOP', 'RIGHT_TOP', 'RIGHT_BOTTOM', 'LEFT_BOTTOM'
  )),
  CONSTRAINT camera_profiles_size CHECK (width > 0 AND height > 0 AND fx > 0 AND fy > 0),
  CONSTRAINT camera_profiles_rectified_hfov CHECK (rectified_hfov_deg BETWEEN 60 AND 130)
);

ALTER TABLE camera_profiles ENABLE ROW LEVEL SECURITY;

CREATE POLICY camera_profiles_rls_policy ON camera_profiles
  FOR ALL
    USING (tenant_id = current_tenant())
    WITH CHECK (tenant_id = current_tenant());
