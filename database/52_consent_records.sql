-- The consent confirmations of a user, for the audit: Terms and Privacy with age 18 or older, the daily navigation
-- safety and upload confirmations, their Always accept choice and its end, the cloud voice notice, and the
-- agreement to the Insta360 camera SDK (kind insta360_sdk, before the app starts the SDK the first time) and its
-- withdrawal in Settings (kind insta360_sdk_off). One row for each confirmation. The API only adds rows
-- (POST /consents) and lists the user's own rows (GET /consents); it never changes or removes one. client_record_id is
-- the id the app gives the record, so a record sent again (after a lost answer) is kept one time.
CREATE TABLE consent_records (
  tenant_id uuid
    NOT NULL
    REFERENCES auth.tenants(id)
    ON DELETE RESTRICT
    DEFAULT current_tenant(),
  user_id uuid
    NOT NULL
    REFERENCES auth.users(id)
    ON DELETE CASCADE,
  recorded_at timestamptz
    NOT NULL
    DEFAULT now(),

  client_record_id uuid
    NOT NULL,
  kind text
    NOT NULL,
  terms_version text
    NOT NULL,
  text_version text
    NOT NULL,
  -- The time on the client when the user confirmed, and the client's local calendar day (the daily confirmations
  -- count by the user's day).
  accepted_at timestamptz
    NOT NULL,
  local_day date
    NOT NULL,
  app_version text
    NOT NULL,
  -- app (the phone app) or web (the upload page).
  source text
    NOT NULL
    DEFAULT 'app',
  -- kind terms: the user confirmed age 18 or older.
  age_confirmed boolean
    NULL,
  -- kinds upload and upload_always: the contribute switch shown (null: not known) and Wi-Fi only.
  contribute boolean
    NULL,
  wifi_only boolean
    NULL,

  id uuid
    PRIMARY KEY
    DEFAULT gen_random_uuid(),

  CONSTRAINT consent_records_client_key UNIQUE (user_id, client_record_id),
  CONSTRAINT consent_records_kind CHECK (kind IN (
    'terms',
    'navigation_safety', 'navigation_safety_always', 'navigation_safety_always_off',
    'upload', 'upload_always', 'upload_always_off',
    'cloud_voice_notice',
    'insta360_sdk', 'insta360_sdk_off'
  )),
  CONSTRAINT consent_records_source CHECK (source IN ('app', 'web')),
  CONSTRAINT consent_records_terms_age CHECK (kind <> 'terms' OR age_confirmed IS TRUE),
  CONSTRAINT consent_records_terms_version_length CHECK (length(terms_version) <= 40),
  CONSTRAINT consent_records_text_version_length CHECK (length(text_version) <= 40),
  CONSTRAINT consent_records_app_version_length CHECK (length(app_version) <= 80)
);

ALTER TABLE consent_records ENABLE ROW LEVEL SECURITY;

CREATE POLICY consent_records_rls_policy ON consent_records
  FOR ALL
    USING (tenant_id = current_tenant())
    WITH CHECK (tenant_id = current_tenant());

CREATE INDEX consent_records_user_kind ON consent_records (user_id, kind, accepted_at);
