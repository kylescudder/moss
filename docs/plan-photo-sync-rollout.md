# Complete the plan-photo sync rollout

The native app writes independent `plan_photos` rows. Without their PowerSync
streams, successful uploads are not delivered back to devices. A later save can
use stale legacy photos and assign a favourite slot already occupied on the
server, causing a permanent sync rejection.

This release restores photo streams for owners, trip members and library members,
including tombstones. It also makes photo insert retries preserve existing rows:
a partially accepted CRUD batch must not replay an initial favourite slot over
later changes. Photo identity and trip editing access are still checked.

## Production prerequisite

Before deploying the streams, a DBA must complete the publication step deferred
by the previous release. Follow `Backend/deploy/README.md` with the deployed
application inventory and a DBA connection to the **Moss application database**:

```sh
PROVISION_DATABASE_URL="$MOSS_DBA_DATABASE_URL" bun scripts/provision-postgres.ts sync
```

Do not print the connection URL or put it into evidence. Confirm:

```sql
select schemaname, tablename
from pg_publication_tables
where pubname = 'powersync' and tablename = 'plan_photos';
```

Expected: `public | plan_photos`. Then deploy the backend release using the normal
release workflow. Owner migrations cannot alter the DBA-owned publication.

## Verify after deployment

Using disposable test accounts, add photos to an event and save. Confirm that
photos remain after sync and after reopening the event, appear on another device,
and appear for accepted trip and library members. Verify that removing a photo
also propagates and that unrelated accounts cannot read it. Retry an upload after
interrupting connectivity and confirm there is no rejection alert.

Local API tests cover accepted uploads, favourite retries, identity and sharing
restrictions, and the configured stream queries including tombstones. These do
not replace testing the running PowerSync service or the native save flow.
Already rejected uploads may need the photos to be added again after rollout.
