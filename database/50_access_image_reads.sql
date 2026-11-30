-- One row per read of image bytes, allowed or denied, written by the image access service.
-- The service connects as the role image_access, which may only INSERT here, so it cannot rewrite its own history.
-- That role and its grants are created by the service's own database setup (as the postgres admin), not by
-- migrations: pg-schema-diff does not manage roles or privileges.
CREATE TABLE access.image_reads(
  id bigserial
    PRIMARY KEY,
  at timestamptz NOT NULL
    DEFAULT now(),
  -- read | start | end (a whole-tar read logs start before the first byte and end with the bytes sent)
  event text NOT NULL
    DEFAULT 'read',
  request_id text NOT NULL,
  -- Keycloak subject; null when the request had no valid token
  sub text,
  username text,
  -- token azp
  client text,
  source_ip text,
  -- raw | redacted
  form text NOT NULL,
  capture_id text,
  -- image member, or 'tar'
  member text,
  map_id text,
  purpose text,
  reason text,
  -- allow | deny
  decision text NOT NULL,
  deny_reason text,
  status integer,
  -- proxy | signed-url
  route text NOT NULL
    DEFAULT 'proxy',
  url_expiry timestamptz,
  redaction_version text,
  -- hit | miss | admit | pass (clean image) | -
  cache text,
  bytes_sent bigint,
  duration_ms real,
  cpu_ms real,
  detail jsonb
);

CREATE INDEX image_reads_at ON access.image_reads (at);
CREATE INDEX image_reads_sub ON access.image_reads (sub, at);
