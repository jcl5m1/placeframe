CREATE TYPE reconstruction_status AS ENUM (
  'queued',
  'downloading',
  'extracting_features',
  'matching_features',
  'training_opq_matrix',
  'training_product_quantizer',
  'verifying_geometry',
  'reconstructing',
  'uploading',
  'succeeded',
  'failed',
  'cancelled'
);

CREATE TABLE reconstructions(
  tenant_id uuid
    NOT NULL
    REFERENCES auth.tenants(id)
    ON DELETE RESTRICT
    DEFAULT current_tenant(),
  created_at timestamptz
    NOT NULL
    DEFAULT now(),
  updated_at timestamptz
    NOT NULL
    DEFAULT now(),
  capture_session_id uuid
    NOT NULL
    REFERENCES capture_sessions(id)
    ON DELETE RESTRICT,
  status reconstruction_status
    NOT NULL
    DEFAULT 'queued',
  error text,
  progress_current integer,
  progress_total integer,
  progress_attempt integer,

  manifest jsonb NOT NULL,
  manifest_version smallint NOT NULL,

  id uuid
    PRIMARY KEY
    DEFAULT uuid_generate_v4()
);

ALTER TABLE reconstructions ENABLE ROW LEVEL SECURITY;

CREATE POLICY reconstructions_rls_policy ON reconstructions
  FOR ALL
    USING (tenant_id = current_tenant())
    WITH CHECK (tenant_id = current_tenant());

-- Allow orchestrator role to bypass RLS for all operations
CREATE POLICY reconstructions_orchestrator_rls_policy ON reconstructions
  FOR ALL
    TO placeframe_orchestration_user
    USING (true)
    WITH CHECK (true);

-- The VPS lease broker of reconstructions (placeframe-insta360 mapper/recon_broker.py, #750) reads the build queue
-- as the login role pf_recon_queue: SELECT on all rows, but its column GRANT allows only id, status, created_at and
-- capture_session_id. The role, its password and its GRANTs are made by hand on the VPS as the postgres admin
-- (pg-schema-diff does not manage roles or privileges). The policy is declared here so that a migration plan against
-- the VPS database does not drop it (#768). Databases without the role (local, CI) get no policy.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pf_recon_queue') THEN
    CREATE POLICY reconstructions_queue_reader ON reconstructions
      FOR SELECT
        TO pf_recon_queue
        USING (true);
  END IF;
END
$$;

CREATE TRIGGER reconstructions_touch_updated_at_trigger
  BEFORE UPDATE ON reconstructions
  FOR EACH ROW EXECUTE FUNCTION touch_updated_at();
