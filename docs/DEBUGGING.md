# Sync defects and how they were found

Every fix below has a test that fails without it. `scripts/repro.sh` reproduces A and B: it checks out the code before
the fix (tag `baseline/pre-step5`), runs the same seeded scenarios there and on the current code, and prints both.

## A. One offline item became two

The server saved the new item, but its reply was lost. The retry created a second item.

Three causes: the create request did not contain the phone's id, the idempotency key was new on every sync, and the
server answered a repeated id with a 500. Now the phone picks the id, the key is stored with the queued change, and the
server returns the existing row (`X-Idempotent-Replay: true`).

100 seeded runs with 60% lost replies: 39 runs ended with a duplicate before the fix, 0 after.

## B. Deleted items stayed on the phone

The pull skipped deleted rows as "nothing to show", then moved its cursor past them, so the delete never came again.
Now a deleted row is applied like any other change.

100 seeded runs: 200 of 200 deletes were lost before the fix, 0 after.

## C. Edits made around a sync disappeared

Tests: `LocalEditTests.swift`.

| What the person did | What happened |
|---|---|
| Edited a new item before its first upload | It was sent as an update of an item the server did not know (404), and lost |
| Edited or deleted an item while it was uploading | The answer marked the item as synced, so the change was never sent |
| Edited an item, and the reply was lost | The retry looked like a conflict with the person's own change |
| Edited an item while a conflict was being resolved | The merged copy replaced the newer edit |
| Deleted an item before its first upload | The delete stayed in the queue forever |

The store now compares what was sent with what is there when the answer comes back (`afterPush(of:server:)`), and only
marks the item as synced if nothing changed in between.

## D. The server's change feed skipped rows

Tests: `server/test/safety.test.ts`.

- When one table filled a page, the cursor also moved past waiting rows of the other tables.
- Change numbers are handed out before a transaction commits. A phone could read change 11, store that as its cursor,
  and never see change 10, which committed a moment later. The feed now stops before the oldest change that is still
  being written.

## E. Any user could change any item

`PATCH` and `DELETE` did not check the owner, and the feed sent everyone's trades and wishlists to everyone. Changes to
someone else's item now get a 403, and trades and wishlists only go to the people in them. Accepting a trade also checks
again that both people still own the items.
