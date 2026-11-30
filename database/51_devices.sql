-- Paired devices (embedded clients) and their pairing codes. A user makes a pairing code in the app (a user token);
-- a device redeems it without a token and gets its own credential, a device id and a secret. The device then gets
-- short-lived access tokens that act as the user (docker/api/src/device_auth.py). Only hashes of codes and secrets
-- are stored.
CREATE TABLE devices (
  tenant_id uuid
    NOT NULL
    REFERENCES auth.tenants(id)
    ON DELETE RESTRICT
    DEFAULT current_tenant(),
  user_id uuid
    NOT NULL
    REFERENCES auth.users(id)
    ON DELETE CASCADE,
  created_at timestamptz
    NOT NULL
    DEFAULT now(),

  name text
    NOT NULL,
  model text
    NULL,
  hardware_id text
    NULL,
  firmware text
    NULL,
  -- sha256 (hex) of the device secret: the secret is 32 random bytes, so a slow hash is not necessary.
  secret_hash text
    NOT NULL,
  map_ids uuid[]
    NOT NULL
    DEFAULT '{}',
  camera_profile_id uuid
    NULL
    REFERENCES camera_profiles(id)
    ON DELETE SET NULL,
  last_seen_at timestamptz
    NULL,
  last_ip text
    NULL,
  revoked_at timestamptz
    NULL,

  id uuid
    PRIMARY KEY
    DEFAULT gen_random_uuid(),

  CONSTRAINT devices_secret_hash_key UNIQUE (secret_hash)
);

ALTER TABLE devices ENABLE ROW LEVEL SECURITY;

CREATE POLICY devices_rls_policy ON devices
  FOR ALL
    USING (tenant_id = current_tenant())
    WITH CHECK (tenant_id = current_tenant());

CREATE INDEX devices_user_id ON devices (user_id);

-- A pairing code: 8 characters of Crockford base 32. The first 2 characters (code_selector) find the open pairing;
-- the server keeps them and the sha256 (hex) of the whole code. A wrong code for an open pairing counts as a failed
-- try; 5 failed tries end it.
CREATE TABLE device_pairings (
  tenant_id uuid
    NOT NULL
    REFERENCES auth.tenants(id)
    ON DELETE RESTRICT
    DEFAULT current_tenant(),
  user_id uuid
    NOT NULL
    REFERENCES auth.users(id)
    ON DELETE CASCADE,
  created_at timestamptz
    NOT NULL
    DEFAULT now(),
  expires_at timestamptz
    NOT NULL,

  code_selector text
    NOT NULL,
  code_hash text
    NOT NULL,
  map_ids uuid[]
    NOT NULL
    DEFAULT '{}',
  failed_attempts integer
    NOT NULL
    DEFAULT 0,
  state text
    NOT NULL
    DEFAULT 'waiting',
  device_id uuid
    NULL
    REFERENCES devices(id)
    ON DELETE SET NULL,

  id uuid
    PRIMARY KEY
    DEFAULT gen_random_uuid(),

  CONSTRAINT device_pairings_state CHECK (state IN ('waiting', 'paired', 'expired', 'cancelled'))
);

ALTER TABLE device_pairings ENABLE ROW LEVEL SECURITY;

CREATE POLICY device_pairings_rls_policy ON device_pairings
  FOR ALL
    USING (tenant_id = current_tenant())
    WITH CHECK (tenant_id = current_tenant());

CREATE UNIQUE INDEX device_pairings_open_selector ON device_pairings (code_selector) WHERE state = 'waiting';

-- Open pairings of every tenant whose time is over become expired, so that their selectors are free again. The API
-- role calls it before it makes a pairing (row-level security limits that role to its own tenant).
CREATE FUNCTION expire_device_pairings()
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
    UPDATE public.device_pairings SET state = 'expired' WHERE state = 'waiting' AND expires_at <= now();
  $$;

-- The functions below are for the requests without a user token (redeem a code, get a device token, check a device
-- token). They run as the owner of the tables, across tenants. They do nothing for a session of another role than
-- the auth role (<database>_auth_user): the API role has USAGE on the auth schema, and pg-schema-diff does not
-- apply function privileges, so EXECUTE cannot be limited with GRANT and REVOKE here.
CREATE FUNCTION auth.is_auth_role()
  RETURNS boolean
  LANGUAGE sql
  STABLE
  AS $$
    SELECT session_user::text LIKE '%\_auth\_user';
  $$;

CREATE FUNCTION auth.device_pairing_open(p_selector text)
  RETURNS TABLE (o_id uuid, o_code_hash text)
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
    SELECT p.id, p.code_hash FROM public.device_pairings AS p
    WHERE p.code_selector = p_selector AND p.state = 'waiting' AND p.expires_at > now() AND p.failed_attempts < 5
      AND auth.is_auth_role();
  $$;

CREATE FUNCTION auth.device_pairing_failed(p_id uuid)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
    UPDATE public.device_pairings
    SET failed_attempts = failed_attempts + 1,
        state = CASE WHEN failed_attempts + 1 >= 5 THEN 'expired' ELSE state END
    WHERE id = p_id AND state = 'waiting' AND auth.is_auth_role();
  $$;

-- o_result: 'paired' (the device row is made), 'invalid' (the pairing is not open, or the code hash differs) or
-- 'device_limit' (the user has p_max_devices active devices; the pairing stays open).
CREATE FUNCTION auth.device_pairing_redeem(
  p_id uuid,
  p_code_hash text,
  p_name text,
  p_model text,
  p_hardware_id text,
  p_firmware text,
  p_secret_hash text,
  p_ip text,
  p_max_devices integer
)
  RETURNS TABLE (o_result text, o_device_id uuid, o_user_id uuid, o_tenant_id uuid, o_map_ids uuid[])
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
DECLARE
  pairing public.device_pairings%ROWTYPE;
  new_id uuid;
BEGIN
  IF NOT auth.is_auth_role() THEN
    RAISE EXCEPTION 'auth role only' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT * INTO pairing FROM public.device_pairings WHERE id = p_id FOR UPDATE;
  IF NOT FOUND OR pairing.state <> 'waiting' OR pairing.expires_at <= now() OR pairing.failed_attempts >= 5
     OR pairing.code_hash <> p_code_hash THEN
    RETURN QUERY SELECT 'invalid'::text, NULL::uuid, NULL::uuid, NULL::uuid, NULL::uuid[];
    RETURN;
  END IF;
  IF (SELECT count(*) FROM public.devices AS d WHERE d.user_id = pairing.user_id AND d.revoked_at IS NULL)
     >= p_max_devices THEN
    RETURN QUERY SELECT 'device_limit'::text, NULL::uuid, pairing.user_id, pairing.tenant_id, NULL::uuid[];
    RETURN;
  END IF;
  INSERT INTO public.devices (tenant_id, user_id, name, model, hardware_id, firmware, secret_hash, map_ids, last_ip)
  VALUES (pairing.tenant_id, pairing.user_id, p_name, p_model, p_hardware_id, p_firmware, p_secret_hash,
          pairing.map_ids, p_ip)
  RETURNING id INTO new_id;
  UPDATE public.device_pairings SET state = 'paired', device_id = new_id WHERE id = p_id;
  RETURN QUERY SELECT 'paired'::text, new_id, pairing.user_id, pairing.tenant_id, pairing.map_ids;
END;
$$;

-- The device as the token endpoint and the request check see it. o_last_used: the last request, else the pairing.
CREATE FUNCTION auth.device_state(p_device_id uuid)
  RETURNS TABLE (
    o_secret_hash text,
    o_user_id uuid,
    o_tenant_id uuid,
    o_revoked_at timestamptz,
    o_last_used timestamptz,
    o_map_ids uuid[],
    o_camera_profile_id uuid,
    o_name text
  )
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
    SELECT d.secret_hash, d.user_id, d.tenant_id, d.revoked_at, coalesce(d.last_seen_at, d.created_at), d.map_ids,
           d.camera_profile_id, d.name
    FROM public.devices AS d WHERE d.id = p_device_id AND auth.is_auth_role();
  $$;

CREATE FUNCTION auth.device_seen(p_device_id uuid, p_ip text)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
    UPDATE public.devices SET last_seen_at = now(), last_ip = p_ip WHERE id = p_device_id AND revoked_at IS NULL AND auth.is_auth_role();
  $$;

CREATE FUNCTION auth.device_revoke(p_device_id uuid)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path = public, pg_temp
  AS $$
    UPDATE public.devices SET revoked_at = now() WHERE id = p_device_id AND revoked_at IS NULL AND auth.is_auth_role();
  $$;

ALTER TABLE camera_profiles
  ADD CONSTRAINT camera_profiles_created_by_device_id_fkey
  FOREIGN KEY (created_by_device_id) REFERENCES devices(id) ON DELETE SET NULL;
