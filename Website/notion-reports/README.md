# Office Resume reporting in Notion

The Notion Worker uses the back office at `/backoffice/v1`. Cloudflare owns D1 and applies commands. The Notion Worker holds a scoped read/write token, takes its own lease, and saves the feed cursor when it releases the lease. The doorbell pulls changes when D1 commits. The Notion schedule runs every five minutes and sends pending edits before pulling changes.

## Shared sync core

`src/core/sync.ts` vendors the [VibeLoom sync core at b1bae23](https://github.com/ilya-baimetov/vibeloom-consulting/blob/b1bae2396a22397e2cab04ede02620c3b19ee17d/outreach/core/sync/index.ts). Keep fixes upstream and refresh the pinned file when updating it. The Office Resume changes are the configurable API base, string record IDs and URL encoding, typed command expectations, the roster email lookup, and a page-boundary callback for snapshot reconciliation and computed views. A direct dependency on the private repository would require private GitHub credentials to build this public repository and deploy the Notion Worker.

## Staging cutover and rollout order

1. Verify that the named Cloudflare Preview has the staging D1 binding. Run the local release checks. Record a D1 Time Travel bookmark, apply `0006_backoffice.sql`, and verify migration history and foreign keys. This migration is additive. Deploy the Website Worker to the named staging Preview.
2. In the staging Website Worker, use `/admin/tokens` to issue a named, read/write token for the staging Notion Worker. The bearer is shown once. Put it in the Notion Worker's `BACKOFFICE_TOKEN` secret. Scope the existing Notion integration to the staging page and its child databases. The API contract is available at `/backoffice/v1/openapi.json`.
3. Set `REPORTING_ORIGIN`, `REPORTING_NOTION_TOKEN`, `REPORTING_WEBHOOK_TOKEN`, and the existing data source IDs `REPORTING_USERS`, `REPORTING_DOWNLOADS`, `REPORTING_INSTALLS` and `REPORTING_INCIDENTS`. Set `REPORTING_FREE_USERS` to the separate Notion Free Users data source. Give `REPORTING_FREE_USERS_ACCEPT_AFTER` the same ISO timestamp used by the previous `NOTION_FREE_USERS_ACCEPT_AFTER` setting. This protects older unmatched rows from becoming grants. Preserve `REPORTING_HOME_PAGE` and `REPORTING_FUNNEL_PAGE` wherever the dashboard and Funnels are configured. The runtime uses the `REPORTING_` prefix because Notion reserves `NOTION_`.
4. Deploy the Notion Worker using the staging `workers.json`. Verify the doorbell, the scheduled run, the roster grant and reversible Trash action, and restoration of a trashed read-only page. The first sync attaches hidden IDs to existing rows using their prior title keys. Do not create a second copy of a report database.
5. Retire the staging `REPORTING_READ_TOKEN` after verification. Any rollout to production needs its own approval, production token, migration check, and matching Notion deployment. Keep the legacy read credential through that cutover, then remove it along with the unused Website Worker `NOTION_SYNC_TOKEN`. The computed endpoint continues to serve metrics and Funnels with the scoped read token. Reserve D1 Time Travel for recovering from data loss. A code rollback ordinarily leaves the additive migration in place.

## Notion views and page layouts

The Worker adds missing `ID` and `Sync` rich-text properties, `Sync error` rich text, and `Pending action` select. Keep the existing report properties. The pinned [Notion API version](https://developers.notion.com/reference/versioning) does not expose the full page layout editor. Apply these settings in Notion. [Notion layouts](https://www.notion.com/help/layouts) · [Create a view API](https://developers.notion.com/reference/create-view)

| Database | Table views and columns | Page layout |
|---|---|---|
| Users | **Users**, email ascending, with Email, Access, Paid plan, First verified, Last installed. **Needs attention**, filter Sync error is not empty OR Pending action is not empty, with Email, Access, Sync error, Pending action. Add **Sign out all Macs** to Users only. | Pin Email, Access, Paid plan, Last installed. **Access** groups First verified, Lifetime updates through, Launch discount. **Activity** groups Downloads, Version installs, Latest build, Activations, First activated, Last activated. |
| Downloads | **Recent downloads**, Downloaded descending, with Download ID, Source, Downloaded, Installed, Activated, Verified email. **Unlinked downloads**, filter Verified email is empty and sort Downloaded descending, with Download ID, Source, Downloaded, Installed. **Needs attention**, filter Sync error is not empty, with Download ID, Downloaded, Sync error. | Pin Download ID, Source, Downloaded, Verified email. **Milestones** groups Installed and Activated. |
| Installs | **Recent installs**, Recorded descending, with Verified email, Build, Recorded, Installation ID. **Needs attention**, filter Sync error is not empty, with Install ID, Build, Sync error. | Pin Install ID, Build, Recorded, Verified email. **Installation** groups Installation ID. |
| Incidents | **Open incidents**, filter Status is Open and sort Received descending, with Incident ID, Received, App version, Status, Log, Resolve incident. **Resolved incidents**, filter Status is Resolved and show Incident ID, Received, App version, Status, Log. **Needs attention**, filter Sync error is not empty OR Pending action is not empty, with Incident ID, Status, Sync error, Pending action. | Pin Incident ID, Status, Received, App version. **Diagnostics** groups Build, Verified email, Log, Direct download. |
| Free Users | **Free Users**, Email ascending, with Email, Grant term, Sync status, Grant access. **Needs attention**, filter Sync error is not empty OR Pending action is not empty, with Email, Sync error, Pending action. | Pin Email, Grant term, Sync status. **Actions and sync** contains Grant access, Pending action, Sync error. |

Hide `ID` and `Sync` from every page layout and view. Add an **Actions and sync** section to the remaining layouts and set Sync error and Pending action to **Hide when empty**. Pages are unlocked so users can use their buttons. The sync corrects changes to mirrored fields and restores read-only pages moved to Trash while their D1 record exists. An intentional D1 deletion trashes its mirror. The Free Users roster uses Trash to revoke and Restore to grant again.

## Button actions

| Button | Database and view | Steps |
|---|---|---|
| Grant access | Free Users → Free Users | Set Pending action to `grant`. Configure the webhook below. New complete roster entries also work on the scheduled pull. |
| Resolve incident | Incidents → Open incidents | Set Pending action to `resolve`. Configure the webhook below. |
| Sign out all Macs | Users → Users | First **Show confirmation** with “Sign this account out of all Macs?” Then set Pending action to `revoke_sessions`. Leave this action for the scheduled pull. Clearing Pending action before the pull cancels it. |

For the immediate buttons, use **Send webhook** with the Notion Worker's `onPendingAction` webhook URL. Include the page ID in the Notion payload and the custom header `x-reporting-button-token` with the value stored as `REPORTING_BUTTON_TOKEN` on that Notion Worker. Hide the action buttons from other views. Permanent account deletion and Stripe actions stay in the Website admin. There is no permanent-delete action in Notion.

[Notion database buttons](https://www.notion.com/help/database-buttons)
