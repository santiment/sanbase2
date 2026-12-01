# Metric Registry

The Metric Registry is our tool for managing which metrics are exposed in our API and how.
This document explains how to use the web interface to add and edit metrics, review change
requests, verify changes and sync them from stage to production.

---

## Location

- stage: <http://sanbase-admin.stage.san:31080/admin/metric_registry>
- prod: <http://sanbase-admin.production.san:31080/admin/metric_registry>

---

## The Lifecycle of a Change

Every change to a metric, including creating a new one, goes through the same steps:

1. **Submit a change request** on stage (create or edit a metric).
2. **Approve** the change request. The change is applied and the metric becomes
   UNVERIFIED and NOT SYNCED.
3. **Test** the metric on stage and mark it as **VERIFIED**.
4. **Sync** the verified metrics to production.

Steps 2 and 3 can be done in one click with `Approve & Verify` for changes that do not
need testing. See [Approve & Verify](#approve--verify).

---

## Difference between stage and production

The Metric Registry behaves differently on stage and production. This reflects the way
metrics are supposed to be tested and deployed.

- **Stage**: Metrics are created and edited only on stage, always through change requests.
  After a change is applied, the metric is UNVERIFIED and NOT SYNCED. After the change is
  tested, the metric can be marked as VERIFIED. Verified but not synced metrics can be
  synced to production.
- **Production**: No direct changes are allowed on production. All changes come from stage
  via syncing, so stage and production are kept in the exact same state. The only
  exception is the `Metric Registry Owner` role, which is not restricted on production.
  Owners should not make changes there either, except in an emergency.

---

## Roles

Access is controlled by roles. A user without any Metric Registry role cannot open the
pages at all. Users with the `Metric Registry Owner` role can do everything.

| Role                               | Allows (on stage)                                    |
| ---------------------------------- | ---------------------------------------------------- |
| `Metric Registry Viewer`           | Open the pages and see the metrics                   |
| `Metric Registry Change Suggester` | Create and edit metrics by submitting change requests; edit your own pending change requests |
| `Metric Registry Change Approver`  | Approve, decline and undo change requests            |
| `Metric Registry Deployer`         | Sync metrics from stage to production                |
| `Metric Registry Owner`            | Everything above                                     |

Changing the verified status of metrics is not tied to a role: on stage, every user with
any Metric Registry role (the Viewer included) can verify and unverify metrics.

The history and the sync runs can be seen by everyone, on stage and on production.

---

## Metric Registry Index

![](./metric_registry_index.png)

The index page lists all the metrics. The buttons at the top lead to the other parts of the
Metric Registry: creating a metric, change requests, syncing, sync runs, these docs,
categorization, UI display order and tags.

### What is left to do

The counters at the top show what is waiting:

- `Waiting for verification`: metrics with applied changes that are not verified yet.
  Click it to list them.
- `Ready to sync`: metrics that are verified but not synced yet. Click it to list them.
- `Pending change requests`: click it to open the change requests.

Clicking a counter clears the other filters, so the list matches the number.

### Finding metrics

- **Filter by metric name**: matches the API name, the internal (DB) name and the human
  readable name.
- **Dropdowns**: status (alpha, beta, released), access (free, restricted), Sanbase min plan
  and API min plan.
- **Chips**: `Deprecated`, `Verified`, `Synced` and `Has docs`. Click a chip to switch
  between any (grey), yes (highlighted, with a check) and no (dark, with an x and the
  label changed to `Not deprecated`, `Unverified`, `Not synced` or `Without docs`).
  Deprecated means marked as deprecated or past its `Hard Deprecate After` date.
- **Sort By**: ID, name, created at or updated at.

All the filters can be combined. For example, `Sanbase: Pro` + `Not deprecated` lists the
metrics that need a Pro plan in Sanbase and are not deprecated.

The table shows the first 100 matching metrics. More are loaded when you scroll to the
bottom, or when you click `Load more`. The count at the top shows how many metrics match
the filters.

The `Access` column shows whether the metric is free or restricted and its Sanbase and API
min plans. A metric with pending change requests has a `N pending change requests` badge
under its name.

Each row has a `Show` button that opens the metric page, and an `Edit` button.

### The metric page

![](./metric_registry_show.png)

The `Show` page lists all the fields of a metric. From there you can also:

- `Edit Metric`: submit a change request for this metric.
- `History`: all the changes applied to this metric.
- `Diff Since Last Sync`: what changed since the metric was last synced.
- `Duplicate Metric`: create a new metric with the fields prefilled from this one.
- `Notifications`: the notifications sent for this metric.
- `Test Metric`: open GraphiQL with a query for this metric.

---

## Creating a New Metric

![](./metric_registry_create_new.png)

1. On the index page, either:
   - click `Create New Metric` to start from an empty form, or
   - open a similar metric with `Show` and click `Duplicate Metric` to start with all the
     fields prefilled from it.
2. Fill in the form.
3. Click `Submit Change Request`.

The metric is created only after the change request is approved.

---

## Editing an Existing Metric

![](./metric_registry_edit.png)

1. Find the metric on the index page, for example with the name filter.
2. Click `Edit` on its row.
3. Change the fields you need. The form is the same as the one for creating metrics.
4. Click `Submit Change Request`.

The change is applied only after the change request is approved.

---

## Deleting a Metric

A metric record cannot be deleted. To stop serving a metric, mark it as deprecated and set
a `Hard Deprecate After` date. After that date the metric is no longer accessible.

If this is not enough, contact the backend team.

---

## Change Requests

![](./metric_registry_cr_button.png)
![](./metric_registry_cr_page.png)

Changes are not written directly to the metric. Instead, a change request is created, and it
can be reviewed, approved, declined or undone. Open the list with `See Change Requests` on
the index page.

If you are not in a hurry, ask someone else to review your change request, to avoid
mistakes.

### Reading a change request

The requests are split into `Pending Approval`, `Approved` and `Declined` tabs, and can be
filtered by submitter. For each request, the first column shows the metric (or a
`NEW METRIC` badge), its status, when it was created or updated, and who submitted it.
The `Changes` column shows what will change:

- A simple field change is shown as `old → new`, for example `sanbase_min_plan: "free" → "max"`.
- A change to a list (docs, tables, selectors, parameters, ...) is shown one element per line:
  - `+ [0] https://academy.santiment.net/...` - an element was added at position 0.
  - `− [1] slug` - the element at position 1 was removed.
  - `~ [0] name: "a" → "c"` - the element at position 0 was changed.

New metrics without any docs are marked with `MISSING DOCUMENTATION`.

### Actions

Pending requests can be:

- **Approved**: the changes are applied to the metric. The metric becomes UNVERIFIED and
  NOT SYNCED and has to be tested, verified and synced.
- **Declined**: nothing changes in the metric.
- **Edited**: only by the person who submitted the request (and by Owners).

Approved and declined requests can be **undone**, which puts them back to pending.

NOTE: Undoing an approved change reverts the fields to the values they had **before** this
change was applied. Be careful with this if other changes to the same metric were approved
after it. They might be reverted as well. The safest way is to submit a new change request.
Approving a new metric cannot be undone, because metrics cannot be deleted.

### Approve & Verify

Some changes do not need testing on stage, for example changing the min plan or the access
of a metric. For these, turn on the `Enable "Approve & Verify"` toggle at the top of the
Change Requests page. Every pending request for an existing metric then gets an
`Approve & Verify` button. It applies the change and marks the metric as VERIFIED in one
step, so the metric is ready to be synced.

- The toggle is off by default and is reset every time you open the page.
- It is not available for change requests that create a new metric. New metrics must be
  tested before they are verified.
- It is refused while the metric is UNVERIFIED. Verifying marks the whole metric as
  verified, so it would also verify the other approved changes that are still waiting to
  be tested. Approve the request instead, and verify the metric after testing.
- It requires the permission to approve change requests.

---

## Verifying Changes

After a change is applied, the metric is UNVERIFIED and NOT SYNCED.

![](./metric_registry_unverified.png)

Test the metric on stage. Once it is good, find it on the index page (the
`Waiting for verification` counter helps) and click its toggle in the `Verified Status`
column. The toggle can also be used to mark a metric as UNVERIFIED again.

Toggling does not save anything yet. Click `Apply Verified Status Changes`, review the list
of changes and click `Confirm Changes`.

![](./metric_registry_verify_button.png)
![](./metric_registry_verify_modal.png)

Metrics are verified one by one on purpose. Every verified metric should have been looked
at. For changes that do not need testing, use [Approve & Verify](#approve--verify) instead.

---

## Sync Stage -> Prod

Changes to the Metric Registry are made only on stage. When the changes are applied, tested
and verified, they can be synced to production. All metrics that are VERIFIED and NOT SYNCED
(changed after their last sync) can be synced.

1. Click `Sync Metrics` on the index page.

   ![](./metric_registry_sync_button.png)

2. All the metrics that can be synced are preselected. Unselect the ones you do not want
   to sync. **Dry Run is on by default**: a dry run only shows what would be synced and
   does not change anything on production. Uncheck it and click `Sync Metrics` to apply
   the sync.

   ![](./metric_registry_sync_page.png)

3. You are redirected to the list of all sync runs.

   ![](./metric_registry_sync_runs.png)

On stage you see only `Outgoing` syncs, and on production only `Incoming` syncs.
Click `Details` to see what exactly was synced.

### Checking for drift

`Check Sync Drift` (on the Sync Metrics and Sync Runs pages) compares the stage registry
with the production one and lists the differences: records that exist only on stage, only
on production, or differ between the two. Use it when you suspect that stage and production
are out of sync. It can be run only from stage.

---

## Metric History

![](./metric_registry_history_button.png)
![](./metric_registry_history_page.png)

The `History` button on the metric page lists all the changes applied to a metric, each
marked with what caused it: an approved or undone change request (on stage) or a sync
(on production).

---

## The Local Dump

The registry lives only in the database. There are no metric JSON files any more, and the
application never falls back to a file when the database is unavailable.

For local development and the tests, a dump of the production registry is committed in
`priv/metric_registry_dump/`: a `manifest.json` and one JSON file per table. It covers
the registry and the tables depending on it (categories, groups, mappings, ui metadata,
tags and display order), with all columns and the original ids. Only **released**
metrics are included, because the repository is public.

- `mix metric_registry.load` replaces the local tables with the dump. It runs only
  against a local `sanbase_dev`/`sanbase_test` database, refuses anything that looks like
  stage or production (including a set `DATABASE_URL`), and asks you to type `yes` before
  deleting any data. `--dry-run` shows what would change. `mix ecto.setup` runs it on the
  fresh database, and the test seeds load the dump on every test run.
- `mix metric_registry.dump` refreshes the dump from production (it needs the
  `METRIC_REGISTRY_EXPORT_SECRET` env var). Run it when production has changed, review the
  diff and commit it. The dump is refreshed by hand, so it can be behind production.
