MinIO policies of the per-service users (task #163), as created with `mc admin policy create l <name> <file>`.
Buckets `dev-reconstructions` and `dev-captures` are versioned (`mc version enable`); lifecycle: older versions
expire after 30 days, expired delete markers are removed (`mc ilm rule add --noncurrent-expire-days 30
--expire-delete-marker`). No service user may delete versions or change versioning, lifecycle or policies.
