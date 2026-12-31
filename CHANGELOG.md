# lr-immich changelog

## 0.16.2 — 2026-12-30 — Push Selected renders to a temp folder, not the Desktop

Push Selected handed `LrExportSession` the publish service's settings with no
destination in them, so LR used its default, `~/Desktop/Untitled Export`. The
JPEGs were never deleted, and pushing the same photo twice stopped on LR's
"files already exist" dialog (where "Use Unique Names" would have renamed the
upload).

Each push now makes its own `lr-immich-push-<date>` folder in the Mac's temp
area, deletes each JPEG once Immich has answered for it, and removes the folder
when the push ends, including on cancel or error. A folder left by a crash is
removed by a later push once it is an hour old. Deleting is limited to folders
with that name in the temp area.

Photos whose JPEGs would share a name (a `.psd` and `.tif` of one frame,
virtual copies) are rendered into separate subfolders, so neither can replace
the other before its upload.

## 0.16.1 — 2026-11-02 — Failed replace no longer leaves a duplicate in Immich

On Immich v3 the REPLACE path has three steps: upload the new render, then
`PUT /api/assets/copy` (old → new), then delete the old asset. If the copy step
failed, the new upload was left live with nothing in LR pointing at it. The
retry then uploaded *another* new asset, so the first one stayed behind as a
visible duplicate. Case: 2026-11-02 07:19, `2026-11-01_003_mamiya7` ("Load
Limit"), copyAsset `HTTP 0: The network connection was lost` → orphan
`6ef2d70a`. The 07:22 retry succeeded as `2bccdff1`. The orphan was trashed by hand.

Fix (`replaceViaCopy` in both `publishServiceProvider.lua` and
`pushSelected.lua`): when the copy fails, trash the new upload
(`DELETE /api/assets`, `force:false`, so it stays recoverable) before returning the
failure. This is safe whatever the copy actually did on the server: copyAsset
only adds to the target, and LR's remoteId still points to the untouched old
asset. If the rollback delete also fails, the error says so and names the
orphan UUID for manual cleanup. The old asset is still never deleted on a
failed copy.

Log tags bumped `v0.14.9` → `v0.16.1` (they had not been bumped for 0.15.0/0.16.0),
so the log shows which version LR has actually loaded.

## 0.16.0 — 2026-08-10 — Pull from Darkroom now also pulls tags (first-ever keyword write)

Extends v0.15.0's title-only pull to also mirror tags: for each selected
photo, `pullFromDarkroom.lua` now fetches the asset's LIVE tags straight
from Immich (`GET /api/assets/{remoteId}`, same parse logic
`publishServiceProvider.lua`'s `syncTags` already uses) and diffs them
against the photo's current LR keywords — tags on Immich but missing in LR
get added via `photo:addKeyword()`, keywords in LR but missing from
Immich's tag list get removed via `photo:removeKeyword()`, inside the same
per-photo `withWriteAccessDo` transaction as the title write. No new
Darkroom server endpoint needed — Immich is already the write target for
Darkroom's new Library-tab tag editor (`/api/library-tags/:id/add|remove`),
so it's already the correct thing to pull from directly.

This is a full MIRROR, same semantics as the LR→Immich publish direction,
just inverted — meaning an LR keyword added since the photo's last publish
(so Immich doesn't have it yet) WILL get removed by this pull, since
Immich's current tag list is treated as ground truth. Publish before
pulling if that ordering matters for a specific photo. Documented in this
file's header rather than solved with extra logic — the LR→Immich
direction already accepts the same shape of risk and has for months
without incident.

**First-ever `catalog:createKeyword()`/`addKeyword()`/`removeKeyword()`
calls in this codebase** — verified `createKeyword(name, synonyms,
includeOnExport, parent, returnExisting)`'s signature and, critically, its
`returnExisting=true` idempotency behavior (returns the existing keyword
instead of erroring or duplicating) against the SDK reference before
shipping, since there was zero prior precedent to check it against here.

Also reseeds the photo's entry in the fingerprint sidecar
(`signatures.lua`) after every successful write, reusing
`seedFingerprints.lua`'s exact `computeSignature`/`setSignature`/
`saveSignatures` logic (duplicated in, per this codebase's per-file
convention — see that file for why `computeSignature` must stay in
lockstep across all three copies). Without this, a pull-driven keyword
change would look like a fingerprint mismatch on the very next Publish and
trigger a real re-upload that just pushes the same data straight back to
Immich — exactly the wasteful churn the fingerprint system exists to
eliminate.

## 0.15.0 — 2026-08-10 — new: Pull Titles & Tags from Darkroom (title-only, first-ever catalog write)

First reverse-direction sync this plugin has ever done: a new Library →
Plug-in Extras menu item, "Pull Titles & Tags from Darkroom" (new file
`pullFromDarkroom.lua`), pulls a photo's title back FROM Darkroom Log's
new Library-tab title editor INTO the LR catalog. Everything else in this
plugin only ever pushes OUT of LR — this exists because LR Classic has no
push-receiver API, so getting a Darkroom-side edit back into LR has to be
a manual pull, triggered from the LR side.

New Darkroom Log server endpoint `GET /api/lr-title-export` (x-api-key
auth, same pattern as `/api/lr-title`) returns only `source==='manual'`
title-index entries — Library-tab edits, specifically excluding
`source==='lr'` (already matches LR, nothing to pull) and `source==='scan'`
(an IPTC byte-scan LR never wrote, no authority claim over it).

**This is the first catalog write this plugin has ever shipped.**
`setRawMetadata`/`createKeyword`/`addKeyword` have zero prior precedent
anywhere in this codebase — the one earlier attempt (v0.5.0–v0.6.0's
`setPropertyForPlugin` inside `withWriteAccessDo`) was ripped out after
triggering SQLITE_BUSY_SNAPSHOT (error 517; see the v0.6.1 entry below).
That trigger was specifically a raw sqlite3 shell-out racing LR's own live
transaction — this file does no sqlite3 shell-out at all, so the
documented cause doesn't directly apply, but every assumption here is
unverified in this codebase until proven live. Mitigations shipped
because of that: **selected-photos-only** (`catalog:getTargetPhotos()`,
not catalog-wide — same guard as `pushSelected.lua`), one
`withWriteAccessDo` transaction **per photo** (not one for the whole run)
wrapped in a protected call, skip-if-already-matching (no write at all if
LR's title already equals Darkroom's), and per-photo logging so a single
failure is attributable and doesn't block the rest of the batch.

**First live test caught a real bug**: the write failed on every photo
with `withWriteAccessDo: must be called from within an LrTask` — even
though the whole call chain runs inside `LrTasks.startAsyncTask`. Root
cause: `withWriteAccessDo` yields internally while it waits for the write
transaction, and plain Lua 5.1 `pcall` (what this file used) can't yield
across its own boundary — LR surfaces that failure as the misleading
"not within an LrTask" message rather than a yield error. Fix: use
`LrTasks.pcall` instead of plain `pcall`, which exists specifically to
permit a yield inside the protected call. No other file in this codebase
wraps `withWriteAccessDo` at all, so there was no existing precedent to
check this against — caught by testing against a real selected photo
before trusting the feature further, not by inspection.

Verified `photo:setRawMetadata('title', value)` is real writable SDK
surface (confirmed against the Lightroom SDK reference before shipping —
this codebase had never used it) — keywords are explicitly NOT writable
via `setRawMetadata`; that's `addKeyword`/`removeKeyword`, landing in
v0.16.0 as a separate, later change since it's an independently-risky new
SDK surface too and conflating both in one release would make a failure
hard to attribute to a cause.

Also fixed a real bug in `pullFromDarkroom.lua`'s hand-rolled JSON title
parser before it ever shipped: an escape-aware regex meant to protect
against literal quotes inside a title mishandled the empty-string-title
case, corrupting adjacent JSON. Caught by a standalone test harness run
against sample export payloads (including an empty-title entry) before
wiring it into the real pull path — simplified to the same `[^"]*`
non-escape-aware style every other JSON extraction in this codebase
already uses, which trades "a title containing a literal `"` mis-parses"
(never happens in practice — Jacob's titles are short evocative names)
for "empty titles parse correctly" (does happen — a title can legitimately
be cleared to empty).

## 0.14.9-diag — 2026-07-13 — end-of-run summary is now a modal, not a bezel

The transient bezel (even at its 10s max) was easy to miss during a big
batch — attention's on the grid finishing, not the bezel corner.
Switched to `LrDialogs.message()`: requires an explicit click, so the
skipped/replaced/new/failed tally can't be missed. Deliberate tradeoff:
interrupts every publish now, not just failures. Worth revisiting once
this plugin's routing isn't under active scrutiny — for routine daily
use a silent log-only summary (or the old bezel) is probably nicer.

## 0.14.8-diag — 2026-07-13 — fix v0.14.7's own bezel crash

v0.14.7's 15s bezel duration threw "Can't update this collection" /
"fade delay must be a number of seconds between 0 and 10, or nil" on
every single publish — `LrDialogs.showBezel` only accepts 0-10. Crash
was cosmetic only (it fires after flag-clear scheduling and signature
flush both already completed, and the deferred flag-clear still ran and
verified correctly afterward — confirmed via log), but still an ugly
error dialog every time. Capped at 10, the actual max.

## 0.14.7-diag — 2026-07-13 — end-of-run bezel: 5s → 15s

Small UX fix: the completion bezel ("N skipped · N replaced · ...") was
dismissing before it could actually be read, especially on a large batch
where attention is on the grid finishing, not the bezel corner. No
routing/logic changes — diagnostic dump stays active pending further
real-world browsing to confirm v0.14.6 fully closed the develop-settings
noise gap.

## 0.14.6-diag — 2026-07-13 — deep "effectively empty" check (v0.14.5's shallow one missed a case)

Caught live: one photo replaced with confirmed zero real edits, delta
traced via the diagnostic dump to two NEW keys —
`ExtendedToneCurvePV2012`/`...Blue`/`...Green`/`...Red` — each a 4-slot
table where every value is `nil`: `{[1]=nil,[2]=nil,[3]=nil,[4]=nil}`.
v0.14.5's `next(val)==nil` check only catches tables with zero entries;
it doesn't catch a table that has entries whose values are all nil.

Verified this can only be an LR SDK quirk, not something achievable in
plain Lua: confirmed via a direct test that a real Lua table can NEVER
produce a nil-valued key through `pairs()` at all (`t[k]=nil` removes
the key rather than storing nil) — so `getDevelopSettings()` must be
returning a non-standard proxy object that reports these "slots" as
present-but-unset. Same non-edit noise category as before, different
shape.

Replaced the shallow check with `isEffectivelyEmpty()` — recursive: a
value is effectively empty if it's nil, or a table whose every value is
(recursively) effectively empty. Verified against 7 test cases before
trusting it (all 5 from v0.14.5 plus 2 new: nil-slot tone-curve arrays
appearing is ignored, but real curve control points — actual numbers,
not nil — are still correctly detected as a real change).

Fixed the one photo caught by this the same way as all the others —
`updatedAt` reset to `createdAt` in Immich's Postgres.

Diagnostic dump to `/tmp/lr-immich-sigdiff.log` stays active — this is
now the second time it's paid for itself by catching an otherwise-
invisible false positive with concrete evidence instead of a guess.

## 0.14.5-diag — 2026-07-13 — ignore empty-table placeholder keys in develop settings

Root cause of the 35-photo false-replace batch, found via the v0.14.4
diagnostic dump: `CURRENT` had a `FilterList={}` key that simply didn't
exist in the seeded `STORED` baseline — an empty table, no real filter
content, appearing on its own. Same category as v0.14.3's `aiEditStatus`
fix but a different key, confirming this is a pattern (Lightroom's SDK
silently introducing placeholder keys into `getDevelopSettings()` over
time, unrelated to any real edit) rather than a one-off.

Rather than keep blocklisting each newly-discovered noise key by name
(that approach — `AI_NOISE_KEYS` — stays available for genuinely
non-empty noise fields if one turns up), `serializeForSig()` in both
`publishServiceProvider.lua` and `seedFingerprints.lua` now skips any key
whose value is an empty table, at any nesting depth, treating "present
but empty" the same as "absent." Verified with 5 functional test cases
before trusting it: an empty noise key appearing is correctly ignored;
real filter content appearing is still detected; real content being
cleared to empty is still detected (not silently swallowed); a genuine
numeric edit is still detected; and a nested (non-top-level) empty noise
key is also correctly ignored.

The diagnostic dump to `/tmp/lr-immich-sigdiff.log` (added in v0.14.4)
stays in place for now while testing continues, in case another noise
pattern surfaces that this doesn't catch.

Also fixed the 35 photos wrongly replaced by this bug the same way as
the earlier 72 and 4 — reset `updatedAt` to `createdAt` in Immich's
Postgres via the same transactional trigger-disable/update/re-enable
approach, so they drop back out of Darkroom's Last Edited sort.

## 0.14.4-diag — 2026-07-13 — temporary diagnostic build, DO NOT SHIP

v0.14.3's AI-status fix wasn't the whole story: caught a photo replaced
with confirmed zero real edits, showing the same +14-char signature
delta as before, EVEN AFTER the fix and a fresh reseed —
`aiEditStatus`/`aiUpdateRequiredStatus` confirmed unchanged for this
photo. Either the strip isn't matching the SDK's real key names, or
there's a second field with the same footprint. Added a temporary dump
to `/tmp/lr-immich-sigdiff.log` on any mismatch — writes both full
signature strings so the exact differing key can be diffed directly
instead of guessed from length again. Remove this block once root-caused
and folded into a real fix.

## 0.14.3 — 2026-07-13 — exclude Lightroom's own AI-status noise from the fingerprint

Caught live during real-world testing of v0.14.2: 4 photos replaced with
zero real edits, all showing an identical +14-char signature delta, all
with `hasAIMasks=0` (no AI feature in use on any of them at all).
Traced via direct catalog query to `Adobe_imageDevelopSettings
.aiEditStatus`/`.aiUpdateRequiredStatus` — internal Lightroom bookkeeping
that appears to get silently written just from rendering a photo in the
grid, completely unrelated to any user edit or to how the photo actually
looks. Same class of bug as v0.13.0's GPS fix: a field Lightroom churns
on its own that the fingerprint was watching too closely.

`computeSignature()` (both `publishServiceProvider.lua` and
`seedFingerprints.lua` — kept in lockstep) now strips `aiEditStatus` and
`aiUpdateRequiredStatus` from the develop-settings table before hashing.
Deliberately NOT stripping `hasAIMasks`/`hasMasks`/`hasLensBlur` — those
are real "does this photo have X" state; a genuine mask add/remove should
still trigger a real REPLACE. Re-running `seedFingerprints.lua` after
this update is recommended so the sidecar reflects signatures computed
under the corrected (AI-noise-free) formula.

## 0.14.2 — 2026-07-13 — live Immich fallback check when no local baseline exists

Closes the remaining gap in v0.14.0/0.14.1: `seedFingerprints.lua` covers
the bulk one-time backfill, but there was still no answer for any photo
that reaches `processRenderedPhotos` with a missing or old-format local
signature through some other path (sidecar loss, a fresh install, any
future format change) — that case still fell straight through to a real
REPLACE, same wasteful churn as before.

Added a live fallback: when the local signature can't be trusted,
`processRenderedPhotos` now does one `GET /api/assets/{id}` and compares
Immich's actual current state directly against LR's live values —
keywords (case-insensitive set), caption (trimmed), GPS (6dp, same
tolerance as v0.13.0), and capture date (~60s tolerance, converted via
`LrDate.timeFromComponents` into the same Cocoa-timestamp space as LR's
own metadata rather than comparing formatted strings — comparing
formatted date strings would have reintroduced the exact precision
mismatch that caused the original GPS bug). Title and develop settings
are deliberately NOT checked this way — Immich has no title field at all,
and develop settings never leave LR — but that's an acceptable gap: LR's
own declared `metadataThatTriggersRepublish` means develop-only changes
never reach this code path, and a genuine title/keyword/caption/date/GPS
edit would already show up as a real LOCAL signature mismatch (checked
first, before this fallback ever runs).

On a confirmed match: skip the upload entirely (same as the local-match
path) and seed the local signature from this now-verified state, so
future checks are instant again with no network call. On any mismatch,
or if the live check itself can't be completed (network error, timeout),
fail safe and proceed to the normal REPLACE path — never silently assume
"unchanged" without either a trustworthy local record or a live
confirmation.

Added `isNewFormatSignature()` — checks for the `|DT:` marker (only
present in the current fingerprint format; a pre-v0.14.0 develop-only
signature can never contain a pipe character) — so an old-format
signature is treated as "no baseline, try the live check" rather than "a
confirmed mismatch." That distinction was v0.14.0's actual bug.

## 0.14.1 — 2026-07-13 — seed fingerprints WITHOUT publishing (fixes v0.14.0's real flaw)

v0.14.0 shipped the SKIP logic but had no way to populate the new
fingerprint format for the ~3,660 photos published before it existed,
other than running an actual publish to "reseed" — which was tested live
and immediately reproduced the exact problem this feature exists to
solve: 72 photos with zero real changes got fully replaced (new UUIDs)
and landed at the top of Darkroom's Last Edited sort. Correctly called
out: that's not a fix, it's the same failure relocated to install time.

Added `seedFingerprints.lua` (Library → Plug-in Extras → Seed Immich
Publish Fingerprints), a new menu action that computes the same
fingerprint `processRenderedPhotos` would and writes it straight into
the sidecar for every already-published photo — using only local LR
catalog metadata, zero HTTP calls, zero uploads. It doesn't verify
anything against Immich (the whole premise of the false-flag
investigation this CHANGELOG documents is that nothing on Immich needs
correcting), it just records current-state-as-baseline the way it would
have been recorded all along had this fingerprint format existed since
v0.10.0.

Run once after upgrading (or whenever `computeSignature`'s shape changes
again). After that, LR's next spurious "Modified" flag on any of those
photos should hit the SKIP path in `processRenderedPhotos` directly —
no REPLACE, no new UUID, no Darkroom pollution — instead of needing a
real publish to establish the baseline first.

## 0.14.0 — 2026-07-13 — stop trusting LR's "Modified" flag; supersede it with our own fingerprint

Follow-up to v0.13.0. After shipping that GPS fix, LR mass-reflagged
nearly the entire library ("Processing Updated Publish Criteria") and
kept trickling in more false "Modified" entries as photos got browsed —
with zero real field differences found on every sample checked against
Immich (date, caption, keywords even on a 54-keyword photo, title all
ruled out). Cross-referenced against Lightroom Queen / Adobe community
threads: `metadataThatTriggersRepublish`/`photoNeedsUpdating` is a
long-standing, Adobe-acknowledged broken SDK mechanism that fires
"regardless of plugin configuration settings," and gets worse on
publish services that have been through many iterations of plugin code
during development — which describes this service exactly (v0.1.0 →
v0.14.0, this exact function changed multiple times). Adobe's own
documented workaround (delete and recreate the publish service) was
rejected — it requires re-associating ~3,660 existing remoteIds via
direct SQL to avoid a full re-upload, the same class of operation that
made LR declare the catalog "corrupt, cannot be used until repaired" on
2026-05-26.

Decided not to keep fighting LR's internal bug and instead make it
harmless: treat LR's "Modified" flag as meaning only "please render a
JPEG," nothing more, and let the plugin's own fingerprint be the real
source of truth for whether a republish should actually happen.

`computeSignature()` (previously develop-settings-only, unused for
routing since v0.10.0's UPLOAD-ONLY rework) now folds in keywords,
caption, title, GPS (rounded to 6dp — the same precision EXIF's lossy
DMS-rational format round-trips to anyway, so this doesn't reinvent the
v0.13.0 rounding trap), and capture date. `processRenderedPhotos` now
has a real SKIP branch ahead of the REPLACE path: if the current
fingerprint matches what was recorded at the last successful publish,
skip Immich entirely — no upload, no new UUID, no Darkroom remap — call
`recordPublishedPhotoId`/`recordPublishedPhotoUrl` to keep the rendition
from sitting unacknowledged, and queue the same deferred, row-count-
verified sqlite3 flag-clear every other path already uses (per SDK
gotcha #4, `recordPublishedPhotoId` alone doesn't reliably clear
`photoNeedsUpdating` for these fallback-lookup rows — the sqlite3
UPDATE is what actually does that). Genuine changes still take the
existing REPLACE/upload-new paths unchanged.

Net effect: LR's "Modified Photos to Re-Publish" badge may keep
producing false entries forever (can't fix Adobe's bug from here) — but
hitting Publish on a mixed or even fully-spurious batch is now safe
either way. End-of-run summary bezel gained a "N skipped (unchanged)"
count (repurposed the long-dead `cnMeta` counter, unused since the
v0.10.0 metadata-only-PATCH removal).

## 0.13.0 — 2026-07-13 — stop GPS from perpetually re-flagging photos as Modified

Root-caused the "LR flags photos as Modified even though nothing was
edited" complaint — turns out this predates the 2026-07-06 batch-miss
entirely and has been happening since near the plugin's inception.

Caught it live: watched the catalog for `photoNeedsUpdating` flips while
browsing, and the exact photo that had republished cleanly 28 minutes
earlier (`fb51bd55-...`) re-flagged again on its own. A second, unrelated
photo (different file type — `.jpg` vs the first's `.psd`, ruling out a
file-type-specific cause) did the same. Both times, Immich's stored
lat/lon was exactly the catalog's full-precision GPS value rounded to 6
decimal places (e.g. catalog `47.6322083333333` → Immich `47.632208`).

Root cause: EXIF GPS is stored as DMS rational fractions, not raw
decimal floats. Every publish exports a fresh JPEG, and that export
necessarily round-trips GPS through the lossy rational format. LR's own
`metadataThatTriggersRepublish` comparison for `gps` appears to check
the live catalog value against that round-tripped (lossy) value — which
can never match bit-for-bit, so any GPS-tagged photo re-triggers `gps`
on literally every publish, forever. Since GPS gets injected once per
photo via the film-scan pipeline and is rarely touched again, this was
pure noise — but it became sharply visible once Darkroom Log's new
"Last Edited" sort started surfacing every one of these spurious
republishes as a fresh "edit."

Fix: `gps` and `gpsAltitude` set to `false` in
`metadataThatTriggersRepublish` (publishServiceProvider.lua). GPS is
unaffected otherwise — it still rides inside every exported JPEG on
every publish (upload, or triggered by keywords/caption/title/date); this
only stops a GPS-only delta from auto-queuing a republish by itself. A
deliberate GPS-only correction can still be pushed manually via
`pushSelected.lua`.

## 0.12.5 — 2026-07-11 — fix a live crash in v0.12.4's own cleanup code

Found live within hours of shipping v0.12.4: `os.remove(changesPath)` —
used to delete the temp file holding the new row-count-verification
output — threw `attempt to call field 'remove' (a nil value)` and popped
a scary "An internal error has occurred" dialog in Lightroom. `os.remove`
doesn't exist in LR's sandboxed Lua environment; only a restricted subset
of the standard `os` library is exposed (confirmed `os.tmpname`/`os.date`
work fine, `os.remove` does not).

The actual flag-clear UPDATE runs earlier in the same function and had
already succeeded by the time this crashed — verified directly against
the catalog (0 still flagged) — so no data was lost, but the crash meant
every future publish would hit this every single time. Fixed by shelling
out via `LrTasks.execute('/bin/rm -f ' .. shellEscape(changesPath))`,
consistent with how every other subprocess call in this plugin already
works, rather than relying on Lua's `os` library.

## 0.12.4 — 2026-07-11 — verify flag-clear row counts, don't just trust rc=0

Root-caused the "seemingly random need-to-be-republish" reports investigated
this session: a giant 3211-photo single-batch flag-clear on 2026-07-06
silently missed roughly 60+ rows (all TIFF/PSD external-edit files so far
found) while still reporting `rc=0`. `rc=0` from sqlite3 only means "no
lock/syntax error" — it says nothing about whether the `UPDATE ... WHERE
photo IN (...)` actually matched every row in the list. Those ~60 photos
sat silently flagged for 5 days; LR appears to evaluate/persist a photo's
own `photoNeedsUpdating` status lazily (only when that photo is actually
rendered by the Library grid or touched by a Publish run), so they surfaced
in bursts as photos were browsed or republished, looking like an ongoing
"random" bug rather than one bounded historical event.

Both flag-clear implementations now append `SELECT changes();` after every
`UPDATE` in the batched SQL, redirect sqlite3's output to a temp file,
sum/parse it, and log a loud `⚠ ROW COUNT MISMATCH` warning if the actual
count doesn't match what was expected — instead of silently trusting
`rc=0`. This doesn't prevent a future giant-batch partial miss, but it
means one would show up immediately in `/tmp/lr-immich.log`, not get
discovered days later while browsing.

## 0.12.3 — 2026-07-11 — send originalCreatedAt to Darkroom, retire the periodic restore script

`replaceViaCopy()` in both files already captured the old asset's `createdAt`
before deleting it (v0.12.1) and logged it locally, but only a separate
Mac-side script (`immich-restore-created-at.py`, run manually/periodically)
ever did anything with it. In practice the situations that need this
(stale-flag republishes, not just genuine edits) come up often enough that
"periodic" wasn't good enough — Upload Date would sit wrong until someone
remembered to run the script.

Both `replaceViaCopy()` implementations now return `origCreatedAt` as a
third value, and `pushUuidRemapToDarkroom()` (already fired synchronously
right after `copyAsset` succeeds) now sends it along as an optional
`originalCreatedAt` field. Darkroom Log v1.5.84 does the actual Postgres
restore server-side, using a new dedicated least-privilege Postgres role
(`darkroom_svc`, scoped via GRANT to exactly `SELECT(id)`/`UPDATE(createdAt)`
on `asset` — not Immich's own superuser) — see Darkroom's own CHANGELOG for
the full security rationale. `immich-restore-created-at.py` still exists as
a manual fallback/audit tool but is no longer load-bearing.

## 0.12.2 — 2026-07-11 — bust Darkroom's full-sweep cache after every publish

Found live while testing 0.12.1: both the "Last Edited" sort and the
`immich-restore-created-at.py` restore script were correct at the database
level, but Darkroom Log's `/api/immich/recent` (Upload Date / Last Edited,
full-sweep mode) caches its entire timeline sweep for 5 minutes
(`UPLOAD_SWEEP_TTL_MS`) to avoid re-fetching thousands of assets on every
request. A photo published (or a `createdAt` restored) inside that window
didn't show up in the right sort position until the cache aged out.

New Darkroom Log endpoint (v1.5.83): `POST /api/lr-cache-bust`, same
best-effort auth pattern as `/api/lr-title`/`/api/lr-uuid-remap` — just
drops the in-memory cache so the next full-sweep request re-fetches fresh.

Both plugin files now call it once per publish run (not per-photo) right
after the render loop, only when at least one photo was actually uploaded
or replaced: `publishServiceProvider.lua`'s `pushCacheBustToDarkroom()`
fires once after the whole batch; `pushSelected.lua`'s fires once per
service group (it can publish to multiple servers/Darkroom instances in
one run), only if that group actually replaced something.

## 0.12.1 — 2026-07-11 — capture original createdAt before it's lost

v3's copy-based replace inserts a genuinely new asset row, which resets
Immich's own `createdAt` (row-creation bookkeeping) to now — separate from
`fileCreatedAt`/EXIF `dateTimeOriginal` (the actual capture date, always
correct) but real enough to make Darkroom Log's "Upload Date" sort show
every edited photo as freshly uploaded. Spotted live: an 18-photo real
production batch republish all landed at the top of that sort.

`replaceViaCopy()` in both files now `GET`s the old asset right before
deleting it and captures `createdAt`, adding it to the existing
`uuid-remaps.jsonl` entry as `originalCreatedAt` (was `{oldId,newId,
timestamp}`, now `{oldId,newId,timestamp,originalCreatedAt}`). No live
Postgres write from the plugin itself — that stays out of the publish path
on purpose, same reasoning as why the Darkroom UUID push is HTTP instead of
SSH. A new Mac-side script, `immich-restore-created-at.py`, reads the log
and restores `createdAt` via a direct Postgres UPDATE (Immich's API has no
field for it) — run periodically, not urgently.

Companion change in Darkroom Log v1.5.82: a new "Last Edited" sort using
Immich's `updatedAt`, which needed zero fix — it was already correct.
Together: Date Taken / Uploaded / Last Edited are now three distinct,
meaningful axes instead of one field getting silently overwritten.

Known gap: the 18-photo batch that surfaced this predates the fix — those
photos' true original `createdAt` is unrecoverable (old asset rows already
purged from Postgres by the time this shipped). Everything from here
forward captures correctly.

## 0.12.0 — 2026-07-10 — real-time UUID reconciliation with Darkroom Log

Immich v3's copy-based REPLACE (see 0.11.0) means the asset UUID changes on
every republish of an already-published photo. `copyAsset` copies Immich's
own native album membership, but it has no idea Darkroom Log's `prints.json`
(keyed by `immichId`) or `albums.json` (`assets: [uuid,...]` arrays, some
embedded on the public lakatua.me portfolio) even exist. Left alone, any
already-printed or already-albumed photo would go stale — broken thumbnail —
the instant it's next edited in Lightroom, for however long it takes a
separate reconciliation pass to run. Since some of those albums are public,
that's visitor-facing breakage, not just an internal inconvenience.

**New `pushUuidRemapToDarkroom()`** — mirrors the existing title-push
(`pushTitleToDarkroom`) exactly: fires immediately after `copyAsset`
succeeds, in the same publish operation that changed the UUID, POSTs
`{oldId, newId}` to Darkroom's new `POST /api/lr-uuid-remap` endpoint
(darkroom-log CHANGELOG v1.5.81), same auth (the caller's Immich API key,
validated by Darkroom against Immich's `/users/me`). Best-effort: a failure
here is logged but never fails the publish — same as the title push.

- `publishServiceProvider.lua`: `pushUuidRemapToDarkroom` added, called
  alongside the existing `pushTitleToDarkroom` in the v3 REPLACE branch.
- `pushSelected.lua`: same addition — this file previously had **no**
  Darkroom integration at all (no title push either); this is net new here,
  wired through the per-service `entry.props.darkroomBaseUrl` from the
  0.11.0 multi-service fix.
- Verified: the Darkroom endpoint's substitution logic was tested against a
  real copy of production `prints.json`/`albums.json` before deploying
  (a UUID present in both a print and two albums, a UUID used as an album
  cover, and a nonexistent UUID as a safe no-op) — all correct. Live-fired
  from the plugin against the real Darkroom server (currently returns 401 in
  throwaway-instance testing, as expected — the throwaway Immich API key
  can't authenticate against the real Immich `/users/me` check Darkroom
  validates against; confirms the request/response plumbing works and,
  importantly, that a Darkroom failure does NOT fail the publish). Full
  success-path verification (real 200, real file patch via the live plugin)
  will happen naturally during the actual v3 production cutover.
- The standalone `immich-v3-reconcile.py` script (Mac-side) remains as a
  periodic safety net for the rare case Darkroom is unreachable at the exact
  moment of a publish — no longer the primary mechanism for keeping
  `prints.json`/`albums.json` in sync.
- Also fixed a stale doc comment in `pushSelected.lua`'s header (still said
  "uses the FIRST" configured publish service — the actual multi-service
  fix landed in 0.11.0, the comment just never got updated).

## 0.11.0 — 2026-07-08 — Immich v3 support (copy-based REPLACE) + a real date-format bug fix

Immich v3 removes `PUT /assets/{id}/original` (the `asset.replace` permission
is gone entirely) — the endpoint this plugin's REPLACE path has relied on
since day one. Built, and verified end-to-end against a disposable local
Immich v3.0.1 test instance (never touched production), a v3-compatible
replacement for both publish entry points. Production stays on 2.7.5 for now
— this release is forward-compatible, not a forced migration.

**Server auto-detection.** New `getServerMajorVersion()` (one
`GET /server/about` call per publish run) decides routing: a server
reporting v3+ uses the new copy-based dance below; anything older keeps
using the original curl `PUT /original` path, completely unchanged. This
means a single plugin build safely serves an old (2.7.x) publish service and
a v3 one at the same time, with zero manual toggle — confirmed in practice
running a real production 2.7.5 service alongside a v3 test service in the
same catalog throughout development.

**New REPLACE path for v3 (`replaceViaCopy`).** Three steps, replacing the
single `PUT /original` call:
1. `POST /assets` — upload the re-rendered JPEG as a brand-new asset (same
   upload helper the UPLOAD-NEW path already used).
2. `PUT /assets/copy {sourceId: old, targetId: new}` — Immich's v3 asset-copy
   endpoint. Verified live: copies albums, favorites, shared links, sidecar,
   and stack by default, and — the case that actually matters — does NOT
   clobber the new asset's own freshly-extracted tags when they differ from
   the old asset's (e.g. a keyword removed in this edit stays removed; the
   copy isn't a blind union once the target already carries its own tag
   state).
3. `DELETE /assets {ids:[old], force:true}` — trash the old asset. Treated
   as fire-and-forget past the first response; v3's delete semantics differ
   subtly from 2.7.x here but the plugin doesn't depend on the difference
   (see code comments).

The resulting asset UUID **changes** on every v3 replace (unlike the old
path, which preserved it) — external references need to follow the new id:
- `publishServiceProvider.lua`: `rendition:recordPublishedPhotoId(newId)`
  (SDK-native — verified this cleanly repoints the existing catalog row,
  does not duplicate it).
- `pushSelected.lua`: no SDK equivalent exists for its ad-hoc export
  session, so it now does a direct `UPDATE AgRemotePhoto SET remoteId=?,
  url=?, photoNeedsUpdating=0 WHERE collection=? AND photo=?` per remapped
  photo, folded into the same deferred (async, post-commit) SQL batch the
  flag-clear has used safely since v0.10.2 — same risk class (UPDATE to a
  row LR itself created), not a raw-INSERT hazard.

**Bug fix, independent of v3 (would have blocked it outright regardless):**
`buildMultipart()` in both files built `fileCreatedAt`/`fileModifiedAt` from
`LrDate.timeToIsoDate()`, which returns **date only, no time** (e.g.
`"2026-07-07"`). v2.7.5's looser validation silently accepted this; v3's
stricter (Zod-based) validation rejects it outright. New `toIso8601Utc()`
helper in both files builds a correct, unambiguous UTC datetime via the
documented `LrDate.timeToPosixDate()` + `os.date()`, sidestepping an
observed discrepancy between `LrDate.timeToW3CDate()`'s documented output
and its actual behavior on this LR install.

**Bug fix, `pushSelected.lua`, found while testing the above:** the
photo→remoteId lookup hardcoded `catalog:getPublishServices(PLUGIN_ID)[1]`
— silently using only the FIRST lr-immich publish service, regardless of
selection. Harmless with one service (the only configuration this had ever
been tested under); broke as soon as a second one existed, misreporting an
already-published photo as unpublished. Fixed: the lookup now walks every
lr-immich service, and the render loop groups selected photos by their
actual owning service (each with its own credentials/export settings/
server-version detection) instead of assuming one global context.

- `publishServiceProvider.lua`: `getServerMajorVersion`, `replaceViaCopy`,
  `toIso8601Utc` added; REPLACE branch now version-routed.
- `pushSelected.lua`: same three additions, plus the multi-service lookup
  fix and the per-photo `remoteId`/`url` SQL remap.

## 0.10.2 — 2026-07-03 — defer the post-publish flag-clear (fixes 517 "database is locked")

Publishing (any REPLACE, i.e. any re-publish) intermittently popped LrC
dialogs: **"An internal error has occurred … database is locked … (error
code 517)"** and **"Can't update this collection"**, on SQL like
`UPDATE Adobe_variablesTable`, `INSERT INTO Adobe_libraryImageDevelopHistoryStep`,
`UPDATE Adobe_imageDevelopSettings`.

Root cause: the batched `photoNeedsUpdating = 0` flag-clear ran an external
`sqlite3` `BEGIN IMMEDIATE … COMMIT` **synchronously inside
`processRenderedPhotos`** — i.e. while LrC still held its own read-snapshot
for the in-flight publish. Our COMMIT advanced the catalog WAL, LrC's snapshot
went stale, and LrC's very next bookkeeping write failed with
`SQLITE_BUSY_SNAPSHOT` (517). The `.timeout 30000` / `BEGIN IMMEDIATE` only
protect *our* write; they can't keep LrC's snapshot fresh. (The old note that
"WAL makes external writes safe" held only when LrC was otherwise idle.)

Fix: hand the flag-clear to `LrTasks.startAsyncTask` with a 3s sleep, so it
runs *after* LrC commits and finalizes the publish — the external write now
lands after the publish transaction instead of racing inside it. Behavior is
otherwise unchanged (photos still drop out of "Modified to Re-Publish"); the
clear just happens a few seconds later. Log line is now `deferred flag-clear`.

- `publishServiceProvider.lua`: REPLACE-path flag-clear deferred; log tag → v0.10.2.
- `pushSelected.lua`: same fix applied to its grouped flag-clear; log tag →
  `pushSelected/v0.10.2`. Both publish entry points are now race-free.

## 0.10.1 — 2026-06-23 — auto-purge the REPLACE trashed-shadow

Under upload-only (0.10.0) every republish is a REPLACE, and Immich's
`PUT /assets/{id}/original` copies the OLD version, trashes the copy, and
returns `{"status":"replaced","id":"<shadowId>"}`. Left alone, trash grows one
asset per edit. The plugin now parses that shadow id and permanently deletes
it after each successful REPLACE (`DELETE /api/assets {ids,force:true}`).

**Safety guard:** before force-deleting, it `GET`s the asset and deletes ONLY
if the response reports `isTrashed:true`. The live asset (`remoteId`) is active,
not trashed, so even a mis-parsed/stale id can never nuke a live asset — the
guard skips it. Best-effort: any cleanup failure logs and is ignored, never
failing the publish.

- `publishServiceProvider.lua`: `replaceExisting` now returns the shadow id;
  new `deleteShadow()` helper; REPLACE branch calls it.
- `pushSelected.lua`: same — `replaceAsset` returns the shadow id, mirrored
  `deleteShadow()` runs after each re-upload.

(The 126 pre-existing shadows were already purged server-side 2026-06-23 via
the same `isTrashed`-guarded force-delete.)

## 0.10.0 — 2026-06-23 — UPLOAD-ONLY (kills the sidecar-corruption root cause)

**The fix for the date-corruption + tag-drop disaster.** Proven against
Immich v2.7.5 source + live data: every tag link/unlink (`PUT/DELETE
/api/tags/{id}/assets`) and every metadata PATCH (`PUT /api/assets/{id}`
with exif) queued an Immich **`SidecarWrite`** job. Those jobs wrote `.xmp`
sidecars carrying a partial tag set + a midnight date — and **Immich reads
the `.xmp` sidecar in preference to the embedded JPEG metadata**, so the bad
sidecar permanently shadowed the (correct) embedded data: dates collapsed to
00:00 and tags dropped on every re-extraction. 280 assets (film + digital)
had been corrupted this way; all remediated server-side 2026-06-23.

The JPEGs always embedded the COMPLETE keyword set + correct DateTimeOriginal.
Immich's own metadata extraction reads them (`getTagList` → `applyTagList` →
`replaceAssetTags`, a full add/remove mirror) with **zero** sidecar writes.
So the plugin now rides entirely on that path.

Changes:
- **`publishServiceProvider.lua`**: removed all `doSyncTags()` calls and the
  entire METADATA-ONLY (`patchMetadata`) branch. Routing is now simply:
  `remoteId → REPLACE` (re-upload bytes), `no remoteId → UPLOAD-NEW`. All
  metadata (date/caption/GPS/keywords) travels inside the JPEG; Immich
  extracts it on upload. `pushTitleToDarkroom` kept (Darkroom, not Immich —
  no sidecar). `syncTags`/`patchMetadata`/`doSyncTags`/`cnMeta` + the
  start-of-run tag-cache fetch are now dead code (left in place, unused).
- **`pushSelected.lua`**: "Push Selected to Immich" was a metadata-only PATCH
  + tag-sync (same sidecar trigger). Now it re-renders the selected
  (already-published) photos via `LrExportSession` and re-uploads the bytes
  via REPLACE (UUID preserved) — so it honors develop changes too and never
  writes a sidecar. Unpublished selections are skipped (use regular Publish).
  Ported `buildMultipart`/`uploadNewAsset`/`replaceAsset` helpers in.

Trade-off (accepted): metadata-only edits now re-render + re-upload (~5–35s,
creates a trashed shadow) instead of the old ~1s PATCH. New rolls are
unaffected (upload-new anyway). Follow-ups: trashed-shadow auto-cleanup after
REPLACE; Immich **v3** removes `PUT /assets/{id}/original` so REPLACE needs
reworking eventually.

## 0.9.2 — 2026-06-10

Per-tag resilience in `syncTags`. A single unresolvable keyword no longer
aborts the whole asset's tag sync.

Observed 2026-06-10: photo `2025-08-24_027_leicamp-Edit` was given 24
keywords; only the title synced and **all 24 tags were dropped** from the
Immich asset. Cause: when a brand-new keyword (`shallows`) is added, the
REPLACE path uploads the JPEG, Immich's IPTC parser **asynchronously**
auto-creates a `shallows` tag, then `syncTags` tries to create it too and
gets `400 "already exists"`. The v0.6.4 single-refresh recovery lost the
race (likely a Cloudflare-cached `/api/tags` after the v0.9.0 curl→LrHttp
switch), so the lookup stayed nil and the code hit `return false` — which
aborted **every** remaining tag for that photo, not just `shallows`.

Fix:
- **Continue-on-failure**: an unresolvable/failed tag is collected and
  skipped; the rest of the photo's tags still sync. Removals are likewise
  per-tag non-fatal. Returns a `linked N/M, could not resolve: …` summary.
- **Async-import retry**: on a `400 "already exists"`, refresh the cache
  and retry the lookup up to 3× (1s apart) to let Immich's importer catch
  up. One refresh picks up every importer-created tag at once, so later
  tags in the same photo hit cache without re-fetching. Refreshes are
  capped (4/run) to avoid a GET storm.
- **Case-insensitive lookup**: Immich tag uniqueness is case-insensitive,
  so LR keyword `shallows` now also matches an Immich tag stored as
  `Shallows`.

The publish itself was already non-fatal on tag-sync failure; this stops
the silent data loss where good tags vanished alongside one bad one.

## 0.9.1 — 2026-06-08

Tag-sync fix for keywords containing "/". Keywords like
`Summilux 35mm f/1.4 FLE` were failing tag sync on every publish with
`POST /api/tags … 400 "A tag with that name already exists"`, which
aborted `syncTags` for the whole photo.

Cause: Immich treats `/` as a tag **hierarchy separator**. That keyword
becomes a tag whose `value` is the full path `Summilux 35mm f/1.4 FLE`
(child of an auto-created `Summilux 35mm f`), but whose `name` is just the
leaf `1.4 FLE`. `fetchAllTags` and `syncTags` keyed their caches by the
JSON **`name`** field, so any "/"-containing keyword never matched an
existing tag → the plugin tried to *create* it → 400.

Fix: key the tag cache and the asset's current-tags by **`value`** (the
full path) instead of `name`. LR keywords always equal the full value, so
they now match existing tags — no spurious create, no 400, syncTags runs
to completion. Verified against the Immich DB that assets carry only their
leaf/full tags (never the structural parent), so the add/remove diff stays
correct and won't unlink a parent. Applied to both publishServiceProvider.lua
and pushSelected.lua.

## 0.9.0 — 2026-06-08

Fork-crash hardening. Stops the intermittent macOS crash where a publish
run dies mid-batch with `EXC_BAD_ACCESS` / "crashed on child side of fork
pre-exec."

Background:
The 2026-06-08 incident produced 7 crash reports in a single publish,
all fork-children segfaulting before exec — stack ending in
`fork → libSystem_atfork_child → objc_class::realizeIfNeeded`. Cause is
the well-known macOS landmine: `fork()` is not safe in a multithreaded
process with the Objective-C runtime loaded (Lightroom has CEF + ObjC
live). Every `LrTasks.execute` shell-out is such a fork, and the plugin
shelled out to `curl` for *every* JSON API call — so a large batch meant
many forks and good odds one hit the race. (That run still completed: all
33 photos uploaded once, no duplicates — the crashes were non-fatal fork
children, but they flooded logs and could drop individual calls.)

Two fixes:

1. `curlJson` now uses native `LrHttp` instead of shelling out to `curl`.
   Tag list/create, tag link/unlink, asset GET, metadata PATCH, and the
   Darkroom title push all run in-process now — no fork, no crash surface.
   This removes the large majority of forks per publish. Same return
   contract: `(httpStatusCode, responseBody)`; `(0, errText)` on transport
   failure; 4xx/5xx still return status + body for diagnostics.

2. New `execResilient()` wrapper retries `LrTasks.execute` on failure
   (default 3 tries, 0.2s·attempt backoff, logged). Applied to the three
   remaining genuine forks — the `curl` multipart PUT in `replaceExisting`
   (LrHttp can't issue PUT, see its note), `mkdir -p` for the sig sidecar,
   and the sqlite3 `photoNeedsUpdating` flag-clear. All idempotent, so a
   retry after a fork-child crash is always safe and usually succeeds
   (the race is intermittent).

Net: a publish now forks ~once per replaced photo instead of ~5–10×, and
any fork that does crash is retried instead of failing the photo.

`pushSelected.lua` (the Library → Plug-in Extras "Push Selected to Immich"
action) gets the same treatment: `LrHttp` for GET/POST/PUT, curl-only for
DELETE-with-body, and `execResilient` on the DELETE and the sqlite3
flag-clear. It does metadata-only PATCHes (no multipart upload), so after
this it forks at most on a keyword removal or the final flag-clear.

## 0.8.0 — 2026-05-26

Service-wide remoteId lookup. Fixes already-synced photos appearing as
"New Photos to Publish" (and re-uploading as duplicates) when published
through a *different* collection of the same publish service than the
one they were originally synced through.

Background:
LR tracks published-state per collection. The 2026-Digital catalog has
two collections under the Immich service: `z8-immich` (default) and
`tag-z8-immich` (keyword smart collection). All actual syncing — original,
the post-keyword re-sync, and the 2026-05-26 disaster recovery — ran
through `z8-immich`, so its ledger holds the 224 records. The plugin log
confirms `tag-z8-immich` was *never* published through: its ledger was
empty from creation, so it showed all 240 matching photos as "new" even
though 224 were already in Immich. `processRenderedPhotos` built its
`remoteIdByPhotoId` lookup solely from `publishedCollection:getPublishedPhotos()`
(the collection being published), found nothing in `tag-z8-immich`, and
would have routed all 224 already-in-Immich photos to UPLOAD-NEW →
duplicates.

Fix: the lookup now harvests `getPublishedPhotos()` from EVERY collection
in the service (walks `getService()` → `getChildCollections()` /
`getChildCollectionSets()` recursively; current collection harvested
first so it wins ties). Already-synced photos are found wherever their
record lives, route to metadata-only/replace (UUID preserved, no
duplicate), and LR records the published-state into the current
collection via `recordPublishedPhotoId` — the corruption-free way to
re-link, unlike hand-editing AgRemotePhoto/AgLibraryPublishedCollectionImage
directly (which LR rejects as a corrupt catalog; tried and reverted from
backup earlier the same day).

Verified 2026-05-26: published `tag-z8-immich` → `224 metadata · 16 new`.
Immich owner active count 3741 → 3757 (+16, no duplicates); all 224
original UUIDs still single and active; the 16 genuinely-new uploaded
clean. Tested on one photo (`_DSC2803`) via a throwaway `ztest`
collection first — log showed the service-wide harvest finding its
remoteId in `z8-immich` and routing METADATA-ONLY, Immich count unchanged.

## 0.7.0 — 2026-05-19

Title sync to Darkroom. Closes the gap left open by v0.5.0's
metadata-only PATCH path: title-only LR edits no longer get silently
dropped just because Immich's asset model has no `title` field.

Background:
v0.5.0 introduced the metadata-only PATCH path (~500ms vs ~30s full
re-upload) for caption/GPS/dateCreated edits. Title was punted on
because Immich's `PUT /api/assets/{id}` doesn't accept one. Result:
adding a title to an already-published photo flipped it into "Modified
Photos to Re-Publish", a republish ran via the cheap PATCH path, the
bezel said `✓`, but the JPEG bytes (where Darkroom reads title from)
were never updated. Title silently dropped.

Fix: parallel sidecar to a Darkroom Log server (v1.5.48+). Title rides
alongside the cheap PATCH, no re-render. Caption/GPS/date still go to
Immich; title goes to Darkroom's new `POST /api/lr-title` endpoint.

What's new:
- New publish service field **Darkroom URL** (optional). When blank,
  title sync is a no-op — plugin works exactly like v0.6.5. When set
  (e.g., `https://your-darkroom.example.com`), every publish run pushes the
  photo's current LR title to Darkroom via `POST /api/lr-title` with
  body `{"assetId": "<immich-uuid>", "title": "<lr-title>"}`.
- Auth: the Darkroom endpoint reuses the same Immich API key the plugin
  already has (sent as `x-api-key`). No new token to manage. Darkroom
  validates the key against its own Immich and caches valid keys for
  5 min.
- Wired into **all three** publish paths — metadata-only PATCH,
  REPLACE, UPLOAD-NEW — so the Darkroom title index is always current
  regardless of which path a given publish takes.
- Best-effort: if Darkroom is unreachable or the URL is wrong, the
  failure is logged to `/tmp/lr-immich.log` but the photo still
  reports `✓` to LR. Title sync should never break an Immich publish.
- New `exportPresetField` `darkroomBaseUrl` (URL only; no new
  secrets in the catalog).

How Darkroom uses it:
- Title index entries pushed via this endpoint are tagged
  `source: "lr"` and are authoritative. Darkroom's 6-hour JPEG-byte
  scanner skips them so it can't clobber a synced title with whatever
  it does (or doesn't) find in the JPEG.
- Existing JPEGs that already have title baked into IPTC bytes are
  unchanged — the byte scanner still picks those up for non-LR
  uploads.

Files: `Info.lua` (version bump to 0.7.0), `publishServiceProvider.lua`
(+`darkroomBaseUrl` field, UI row, `pushTitleToDarkroom` helper, 3
call-sites in the publish loop).

## 0.6.5 — 2026-05-13

End-of-run publish summary. LR's Publish Services panel caches its
"Modified Photos to Re-Publish" grouping and routinely lies about
state until restart (gotcha #8 — see lr-classic-plugin-sdk-gotchas.md).
That left users unsure whether a metadata-only push actually went
through.

Fix: count successes/failures per path (metadata-only, replace,
upload-new) during `processRenderedPhotos` and show an end-of-run
LR bezel like `lr-immich ✓ 5 metadata · 1 replaced · 0 new`. On any
failure, additionally pop a warning dialog pointing at `/tmp/lr-immich.log`.
Bezel is transient and non-blocking; the dialog only appears when
something actually went wrong.

The Publish Services panel still lies — this doesn't fix the SDK
view-cache bug — but at least the user has reliable confirmation
that the publish itself succeeded.

## 0.6.4 — 2026-05-12

Bug: 16-photo UPLOAD-NEW run only landed 1 tag on most assets (out of
the LR-side 16 keywords).

Root cause: Immich's IPTC parser asynchronously creates tags during
multipart uploads — so by the time `syncTags` runs immediately after
POST `/api/assets`, our `globalTagCache` (fetched at publish-start)
is stale by a couple of seconds. When `syncTags` then tries to POST
`/api/tags` for a keyword that Immich auto-imported during the upload,
Immich returns 400 "A tag with that name already exists". v0.6.3
treated that as a fatal error and aborted the entire sync for that
asset → only the tags created before the first conflict got linked.

Fix: catch the specific 400 "already exists" error. Refresh the global
tag cache from Immich (one-time per sync run, not per-conflict to avoid
N+1 GETs), look up the now-known id, and continue. Tags that get
auto-imported by Immich's parser don't need our POST; they just need
our PUT-to-link to ensure the asset is associated.

Recovery for the 16 photos already uploaded today: Mark each to
Re-publish in the Sync to Immich collection, then click Publish.
They'll take the REPLACE path (since their develop hash matches the
stored signature, but wait — signatures were saved on upload-new, so
they actually take METADATA-ONLY now). Either way, syncTags re-runs
with v0.6.4's resilient retry, and the missing 15 tags per photo get
linked properly.

## 0.6.3 — 2026-05-12

Restored `pushSelected.lua` (was removed in v0.6.2). v0.6.2's removal
was an overcorrection: we attributed the persistent "Modified Photos
to Re-Publish" UI state to pushSelected, but it turned out to be a
universal LR Publish Services view cache — regular Publish has the
same issue, we just notice less because the publish progress dialog
gives visual feedback that "something happened."

What actually happens after either path (pushSelected OR regular
Publish via metadata-only):
- Immich is correctly patched (description, GPS, dateTimeOriginal)
- Tags are mirrored (Option A: adds + removes)
- `AgRemotePhoto.photoNeedsUpdating` is set to 0
- BUT `AgRemotePhoto.metadataDigest` / `developSettingsDigest` are
  NOT updated (only the internal LR machinery behind
  `rendition:recordPublishedPhotoId` updates those, and even that
  may be lazy for migrated rows)
- So when LR's Publish Services view reads the digests, it sees a
  mismatch vs the current photo state and keeps the photo in
  "Modified" until a fresh view-load (LR restart or collection
  switch + back)

User-visible behavior:
- The photo's Immich state is current.
- The LR view is stale but harmless.
- Restart LR (or click another collection and back) to refresh.

The `pushSelected` completion dialog now explicitly tells users about
this so they don't dig into "why is my photo still Modified" again.

## 0.6.2 — 2026-05-12

Removed `pushSelected.lua` and its `LrLibraryMenuItems` wiring in
Info.lua. The menu item worked correctly (PATCH + tag sync + sqlite3
flag-clear) but **LR's "Modified Photos to Re-Publish" UI doesn't
clear** after it runs — LR compares `AgRemotePhoto.metadataDigest`
and `developSettingsDigest` to the photo's current state, and only
`rendition:recordPublishedPhotoId()` (called inside an export
session) triggers LR to recompute and store those digests. A
non-export-session code path like pushSelected can't replicate that
without significant catalog reverse-engineering.

Given the v0.6.1 METADATA-ONLY fast path is ~1 sec for the common
case (no full upload, no trashed shadow), regular Publish is already
the one-click workflow. The menu item was redundant churn.

Investigation findings (left here in case we revisit):
- `AgRemotePhoto` columns relevant to Modified detection:
  - `photoNeedsUpdating` — gets cleared by both sqlite3 hack and
    regular Publish, but LR's UI ignores this.
  - `metadataDigest` — 32-char (MD5) of the photo's metadata at
    last successful publish. Compared against current metadata.
  - `developSettingsDigest` — 32-char (MD5) of develop settings
    at last successful publish.
  - `Adobe_imageDevelopSettings.digest` — develop settings digest
    of the CURRENT photo state (recomputed on develop edit).
- LR's algorithm for these MD5s is internal; no SDK accessor.
- To fix pushSelected we'd need either (a) reverse-engineer the MD5
  input format and write the digests via sqlite3 ourselves, or
  (b) build a custom LrExportSession with `skipRender` per rendition
  so the standard recordPublishedPhotoId flow runs. Both are
  high-effort relative to the marginal benefit over regular Publish.

## 0.6.1 — 2026-05-12

Fixes the two failures that hit during v0.6.0's 67-photo run:

### Bug A — fabricated tag API endpoint

v0.6.0 called `PUT /api/tags/upsert` with `{tags: [names]}`. That
endpoint does not exist on Immich; the path validator tries to parse
`upsert` as the `:id` URL param of `PUT /api/tags/{id}`, fails the
UUID check, and returns 400 with `"id must be a UUID"`. v0.6.0 used
`curl -f` which silently discards 4xx bodies, so the log just showed
`curl exit 56` without surfacing what Immich actually said.

v0.6.1 corrections:
- **Real endpoint shape**: `GET /api/tags` (list user's tags) +
  `POST /api/tags` `{name}` to create one. Immich returns the tag
  object with its UUID on create.
- **`fetchAllTags()` once at publish start** — caches the name→id map
  in `globalTagCache`, shared across all photos in the run. Saves a
  GET per photo.
- **`createTag()` on demand** — only when LR has a keyword that
  doesn't exist in Immich yet. Updates the cache so subsequent photos
  in the same run that share the keyword skip the POST.
- **Drop `-f` flag** on all curl invocations; new `curlJson()` helper
  returns `(httpStatusCode, responseBody)` so error bodies always
  surface in the log.

### Bug B — catalog lock contention (SQLITE_BUSY_SNAPSHOT 517)

v0.5.0–v0.6.0 stored the per-photo `publishSignature` via
`setPropertyForPlugin` inside a `with[Private]WriteAccessDo` block at
end of publish. Symptom: 517 lock errors hung LR's UI, blocked
develop-setting writes (the `Adobe_imageDevelopSettings` UPDATE
dialog), and required force-quit-grade recovery.

Root cause: our prior sqlite3 batch flag-clear (BEGIN IMMEDIATE on
WAL-mode catalog) leaves LR's connection with a stale snapshot. The
subsequent `withWriteAccessDo` block tries 67 INSERT INTO
AgPhotoProperty calls inside one transaction, hits the snapshot
mismatch on the FIRST one, and the whole transaction fails. LR's own
post-publish bookkeeping (which also writes to AgPhotoProperty) then
piles up behind the failed lock state.

v0.6.1 fix: **stop writing to the catalog from plugin code entirely.**
Signatures move to a sidecar Lua file at
`~/Library/Application Support/lr-immich/signatures.lua`. Format is a
single Lua `return { [photoId] = "sig", ... }`. Loaded once on first
access (cached in module state), rewritten whole on each successful
publish run.

- `loadSignatures()` — lazy load from disk, cache.
- `getSignature(photoId)` / `setSignature(photoId, sig)` — in-memory.
- `saveSignatures()` — one `io.open(...'w')` flush at end of publish.

Side effects:
- `LrMetadataProvider` removed from Info.lua; `metadataProvider.lua`
  deleted from the plugin. The plugin no longer touches LR's metadata
  schema at all.
- Signatures don't survive a catalog backup/restore. Worst case after
  restore: fall back to REPLACE path on first publish of each photo,
  same as if upgrading from a pre-v0.5.0 install. Acceptable.
- Not portable across Macs (sidecar is in user's Library). If you
  move catalogs to a new Mac, first publish per photo re-signs.

### Diagnostic improvements (carryover from the v0.6.0 postmortem)
- `curlJson()` separates `-o body.txt -w "%{http_code}"` so we always
  have both the response body and the HTTP status, even on 4xx/5xx.
- `pushSelected.lua` uses the same helper — its tag sync now goes
  through the real Immich API too.

### First-on-wifi validation
1. Plug-in Manager → confirm version reads `0.6.1`.
2. `tail -1 /tmp/lr-immich.log` → expect `[v0.6.1] ---- plugin module loaded ----`.
3. Pick one already-published photo, add ONE keyword, publish.
4. Expected log:
   ```
   tag cache: loaded N existing Immich tags
   → METADATA-ONLY path (PUT /api/assets/...)
   ✓ metadata patch succeeded
   tag sync (metadata-only): tag sync ok, added=1 removed=0 (lr_kw_count=N)
   signatures flushed to sidecar: 0 new, ... total
   ```
   (Note: signatures from this morning's 4-photo run won't be in the
   sidecar — they were never persisted under v0.5.0/v0.6.0. So even
   already-published photos will take REPLACE the first time post-
   v0.6.1.)
5. Verify in Immich web UI: new tag appears on that asset.
6. Remove the keyword, publish again — expect `added=0 removed=1`.

If anything 400s, the log will now include the actual response body.
Paste it and we iterate.

## 0.6.0 — 2026-05-12  ⚠️ UNTESTED — wait for first-on-wifi validation

Keyword → Immich-tag sync (Option A: mirror, includes removals). Closes
the v0.5.0 gap where keyword edits forced a full JPEG re-upload because
the only path to land them in Immich was re-embedding them in EXIF.

What changed:

- **Signature is now develop-settings-only.** v0.5.0 included the sorted
  keyword list in the signature, so any keyword change → mismatch → full
  upload. v0.6.0 drops keywords from the signature. The signature is now
  the gate that asks "have the rendered JPEG bytes changed?", and only
  develop edits flip it.
- **New `syncTags(url, apiKey, remoteId, lrKeywords)` helper.** Mirrors
  the photo's LR keyword list to the Immich asset's tag set:
  - `GET /api/assets/{id}` to read current Immich tags
  - Compute diff (case-sensitive name matching)
  - `PUT /api/tags/upsert` for new names → returns tag UUIDs
  - `PUT /api/tags/{id}/assets` to link each new tag
  - `DELETE /api/tags/{id}/assets` to unlink any Immich tag that's no
    longer in the LR keyword list (Option A semantics).
  Tag names sourced via `getFormattedMetadata('keywordTagsForExport')`,
  which respects LR's per-keyword "Include on Export" flag and handles
  containing-keyword expansion automatically.
- **Wired into all three publish paths** in `processRenderedPhotos` —
  metadata-only, replace, and upload-new. Tag-sync failure is logged but
  does NOT abort the publish (the bytes/metadata still landed; the tags
  can retry on next publish).
- **`pushSelected.lua` wired up** via `LrLibraryMenuItems` in Info.lua.
  Appears as Library → Plug-in Extras → Push Selected to Immich. Uses
  the same metadata + tag-sync path. Develop-edit photos still get
  skipped (need full Publish to re-render).

What this means for your workflow:
- Caption edits, GPS fixes, dateCreated tweaks → fast PATCH (already
  was, no change).
- **Keyword add/remove → fast tag-sync** (NEW). No more full upload, no
  more trashed shadow, ~0.5s/photo over the API.
- Develop edits → full re-render+upload (unchanged — really did change
  the bytes).

⚠️ **Tradeoff baked in** (Option A choice): if you tagged photos
directly in the Immich web UI or iOS app, those tags will get unlinked
the next time LR republishes those photos. From v0.6.0 onward, **tag
only from LR**. Tags themselves remain in Immich's tag library; they
just lose their link to your assets.

Three v1 simplifications:
- Flat tag names (no hierarchy mirroring — LR's `Animals > Birds > Eagle`
  becomes three separate flat Immich tags `Animals`, `Birds`, `Eagle`,
  matching what LR exports to EXIF anyway).
- JSON parsing is pattern-based (no jq dependency). Breaks if a tag
  name contains an unescaped double quote — LR keyword UI strips most
  weird characters so this is academic.
- Multiple lr-immich publish services: pushSelected uses the FIRST one.
  Add a picker when that becomes real.

UNTESTED until Jacob is back on home wifi. Could not validate API
endpoints against a live Immich from the coffee shop. First-on-wifi
checklist:
1. Plugin Manager → confirm version reads 0.6.0.
2. Pick one already-published photo, add a keyword in LR, publish.
3. Log should show `→ METADATA-ONLY path` and
   `tag sync (metadata-only): tag sync ok, added=1 removed=0`.
4. Verify in Immich web UI that the new tag appears on that asset.
5. Remove the keyword in LR, publish, expect `added=0 removed=1`.

If any of the API endpoint names are off (Immich's REST shape varies
across major versions), the curl exit codes in the log will tell us
which call is wrong and the fix is one shellEscape() line.

## 0.5.1 — 2026-05-12

Bugfix: v0.5.0's signature-save block silently failed.

Symptom: 4-photo test run showed `batched flag-clear: 4 photos, rc=0`
but the `batched signature save: 4 photos` line never appeared in the
log. The inner `setPropertyForPlugin` call inside
`catalog:withPrivateWriteAccessDo('name', function() ... end)` either
threw or no-op'd — without the log line on the other side of the
withWriteAccess block, the cause is invisible. Result: photos got
their `photoNeedsUpdating` flag cleared (so they left the Modified
queue) but their `publishSignature` was never persisted, so next
publish they'd take REPLACE path again and re-upload.

Fix:
- Switch to `catalog:withWriteAccessDo('name', function() ... end)` —
  the named, history-visible write API that's the SDK's documented
  path for `setPropertyForPlugin`. The "private" variant works for
  some plugin properties on some SDK versions but is finicky.
- Add a pre-call log line (`signaturesToSave queued: N entries`) so
  if the next write attempt also silently fails we can see whether
  the table even had entries to begin with.

Side effect: signature saves now create a user-visible history step
("lr-immich: save publish signatures"). One step per publish run, not
per photo.

## 0.5.0 — 2026-05-12

Metadata-only routing (task #31). Caption/GPS/dateCreated edits no longer
trigger a full JPEG re-render + upload + trashed-shadow cycle. Instead
they take a fast `PUT /api/assets/{id}` JSON PATCH (~500 ms round-trip),
leaving the Immich asset's bytes — and its file path — untouched.

How it works:
- New plugin metadata field `publishSignature` per photo (declared in
  `metadataProvider.lua`, hidden from the user). Holds a serialized
  hash of develop settings + sorted keyword list — anything that, if
  changed, would alter the rendered JPEG bytes.
- On each publish, `processRenderedPhotos` computes the current
  signature and compares to the stored one:
  - **Match** → metadata-only path. Render is paid (LR doesn't expose a
    safe way to skip it inside this hook), but the curl PUT of the
    JPEG to `/api/assets/{id}/original` — the slow part — is replaced
    by a 200-byte JSON PATCH against `/api/assets/{id}`. No shadow is
    created, no path drift, no trash growth.
  - **Mismatch** (or no stored signature yet) → existing REPLACE / UPLOAD-NEW
    path runs, and the new signature is saved.
- Signatures are batch-saved in one `withPrivateWriteAccessDo` block at
  end of publish — same pattern as the batched flag-clear, to avoid
  catalog write contention.

What the metadata PATCH covers:
- LR caption → Immich `description`
- LR GPS (lat/long) → Immich `latitude` / `longitude`
- LR dateCreated → Immich `dateTimeOriginal`

What's deliberately NOT covered yet:
- **Keywords → Immich tags.** Immich tags are a separate API surface
  (`/api/tags` + asset-tag join endpoints). v0.5.0 plays it safe:
  keyword changes flip the signature, forcing a full re-upload so the
  new keywords get re-embedded in the JPEG EXIF (Immich picks them up
  from there). A follow-up task could sync keywords→tags directly and
  let keyword-only changes take the cheap path too.
- **LR title.** No clean Immich equivalent.

One-time migration cost:
- Existing 3,166 photos have no `publishSignature` recorded. The first
  time each one is flagged for republish after this upgrade, it falls
  into the REPLACE branch (signature mismatch → full upload), pays the
  full cost once, and records its signature on the way out. Every
  subsequent metadata-only edit is fast.

## 0.4.2 — 2026-05-12

Cosmetic polish.

- **Plugin icon**: `provider.small_icon = 'darkroom-icon.png'` —
  Darkroom Log's orange film-reel "DR" mark now shows next to
  "Immich (lr-immich)" in LR's Publish Services panel header.
  Copied from the Darkroom Log container's favicon (32x32 PNG).
  Requires a full LR restart to take effect; LR loads plugin icons
  at plugin-init time, not on plugin reload.
- **Progress bar**: `processRenderedPhotos` now drives
  `progressScope:setPortionComplete(i, nPhotos)` before each
  rendition and after each iteration. v0.4.1's progress bar sat
  at 0% for the entire 89-photo publish because the scope was
  created but never updated.

No behavior change.

## 0.4.1 — 2026-05-12

CRITICAL FIX. v0.4.0 (and v0.3.9 before it) shelled out to sqlite3
per-photo to clear `photoNeedsUpdating=0`. Worked fine for single-photo
testing. **Catastrophic on batches**: during a 60-photo publish, the
rapid-fire sqlite3 UPDATEs contended with LR's own writes (history
steps, AgRemotePhoto state). LR's connection eventually couldn't
acquire its write lock and threw "database is locked (error code 517)"
errors, requiring force-quit.

Fix:
- Accumulate successfully-replaced photo IDs in a Lua table during the
  rendition loop.
- AFTER the loop ends, fire ONE sqlite3 call that clears all of them
  in a single transaction (`BEGIN IMMEDIATE; UPDATE ... IN (id1,id2,...);
  COMMIT;`).
- Add `-cmd ".timeout 30000"` so sqlite3 politely waits up to 30s for
  the write lock instead of racing.

Result: one brief lock acquisition at the very end of publish, instead
of N rapid acquisitions during the busy period when LR is also writing.

## 0.4.0 — 2026-05-12

Fix immichApiKey plaintext leak into catalog SQLite (task #32).

Previous versions declared `immichApiKey` in `provider.exportPresetFields`,
which means LR persists it (along with every other declared field) as
plaintext into `AgLibraryPublishedCollectionContent`. Anyone reading the
catalog file could extract the API key. The keychain-via-LrPasswords
code in startDialog/endDialog was working, but didn't prevent LR's own
framework persistence — which writes the propertyTable BEFORE endDialog
runs.

Fix:
- `immichApiKey` removed from `exportPresetFields` entirely. LR only
  persists declared fields, so the catalog blob will no longer contain it.
- `startDialog` populates `propertyTable.immichApiKey` at runtime from
  the keychain. The UI binds to that ephemeral field. Because the field
  isn't declared in `exportPresetFields`, LR won't write it to the
  catalog on save.
- `endDialog` (on OK) stores the current value to the keychain via
  `LrPasswords` keyed by `immichBaseUrl`.
- `getApiKey()` now reads ONLY from the keychain. The previous
  propertyTable fallback was a holdover from when the field was declared
  in exportPresetFields and arrived at publish time. With the
  declaration removed, the field doesn't exist at publish time anyway.

Verified: the keychain entry is unaffected, settings UI still loads and
saves the key correctly, and the catalog content blob no longer contains
`["com.lakatua.lr-immich_immichApiKey"]`.

One-time cleanup of existing plaintext leak: see SQL migration in the
session log for 2026-05-12. New publish service installs won't leak.

## 0.3.9 — 2026-05-11

Fix collection-id lookup for the sqlite3 photoNeedsUpdating clear.

v0.3.8 tried to get the collection id from
`exportContext.publishedCollectionInfo.id`, but `.id` is nil in this
SDK version (verified in the log). Get it from
`publishedCollection.localIdentifier` instead — same value, different
source. (The `publishedCollection` SDK object is the same one we
already resolved at the top of `processRenderedPhotos` for the
fallback lookup, so no extra work needed.)

## 0.3.8 — 2026-05-11

Bake in the sqlite3 photoNeedsUpdating=0 workaround.

After successful replace, the plugin now:
1. Calls `rendition:recordPublishedPhotoId(remoteId)` + `:recordPublishedPhotoUrl(url)` (LR way)
2. **Also runs `sqlite3 UPDATE AgRemotePhoto SET photoNeedsUpdating=0`** directly against the catalog file.

Why both: for migrated rows where `rendition.publishedPhoto` is nil at publish time (LR doesn't recognize our pre-populated AgRemotePhoto rows as proper LrPublishedPhoto objects), `recordPublishedPhotoId` can't fully clear the flag. The photo bounces back to "Modified to Re-Publish" after every publish.

Why this is safe: LR catalog is in WAL journal mode (verified). Concurrent writes from other processes don't conflict with LR's reads/writes. Tested: setting photoNeedsUpdating=0 via sqlite3 with LR closed; opening LR; photo stays in Published Photos.

Catalog path comes from `LrApplication.activeCatalog():getPath()`. Collection id from `exportContext.publishedCollectionInfo.id`. Photo id from `rendition.photo.localIdentifier`.

## 0.3.7 — 2026-05-11

REPLACE path now marks the rendition fully published.

- v0.3.6 fixed the upload itself (curl PUT works, UUID preserved) but
  the photo bounced back to "Modified to Re-Publish" after publish.
  Cause: the replace branch only called `rendition:recordPublishedPhotoUrl()`
  but NOT `rendition:recordPublishedPhotoId()`. Without the latter, LR
  doesn't update the rendition's publish state and treats the publish
  as incomplete.
- Fix: call both in the replace branch. `recordPublishedPhotoId` is
  idempotent — passing the same remoteId LR already has just refreshes
  the publish state.

Known cosmetic side effect (not addressed here): every PUT-replace
creates a trashed shadow in Immich that holds the old content; the
new content gets path `<filename>+1.jpg` while the shadow keeps the
canonical name. Doesn't affect UUID stability or Darkroom Log refs.
lr-immich-sync.py has the same behavior. Could be addressed by
auto-deleting the shadow after each successful replace — TODO.

## 0.3.6 — 2026-05-11

ROOT CAUSE found and fixed.

v0.3.5's log revealed the smoking gun:
`pcall getName: ok=false result=Yielding is not allowed within a C or metamethod call`

LR Classic SDK methods (`:getName()`, `:getPublishedPhotos()`, etc.) yield
internally to wait on async catalog work. `pcall` creates a non-yieldable
boundary — methods that yield inside pcall fail with this error. So my
"defensive" `pcall(function() return obj:getMethod() end)` wrappers
DEFEATED every SDK call I tried to make on the published collection.

`processRenderedPhotos` is already running inside a yieldable LR publish
task, so SDK methods can be called directly without pcall.

Fix: drop the pcall wrappers around SDK calls. Just invoke `:getName()`
and `:getPublishedPhotos()` directly. The object at
`exportContext.publishedCollection` IS the real LrPublishedCollection
(the type check returned `table`, which is correct — SDK objects are
Lua tables with metatables).

This should unblock the entire publish-via-smart-collection flow.

## 0.3.5 — 2026-05-11

Three-path resolution for LrPublishedCollection. v0.3.4's single attempt
caught `exportContext.publishedCollection` being a table-but-not-an-SDK-
object on some SDK versions (logged "pcall failed" but swallowed the
real error). v0.3.5:

- Path A: try `exportContext.publishedCollection` as SDK object
- Path B: `LrApplication.activeCatalog():getPublishedCollectionByLocalIdentifier(pubCollInfo.id)`
- Path C: iterate `exportContext.publishService:getChildCollections()` matching by localIdentifier
- All three log full pcall results with error messages — no more swallowed errors

Also logs the `publishedCollectionInfo` dict directly (always present per
SDK docs, contains name + id) so we know which collection LR thinks we're
publishing to.

## 0.3.4 — 2026-05-11

Fallback path when `rendition.publishedPhoto` is nil.

- Some renditions in publish-via-smart-collection flow don't get
  `rendition.publishedPhoto` populated even when an AgRemotePhoto row
  exists for `(collection, photo)`. Root cause uncertain; might be SDK
  version, smart-vs-built-in path, or a row-state condition LR checks
  that we haven't yet found.
- New fallback: at the top of `processRenderedPhotos`, build a
  `photo.localIdentifier → remoteId` lookup via
  `exportContext.publishedCollection:getPublishedPhotos()`. For each
  rendition, if the primary path returns no remoteId, fall back to the
  lookup table.
- Also logs the published collection's name and the lookup table size
  so we can see what LR considers "the published photos of this
  collection" at publish time.

## 0.3.3 — 2026-05-11

Diagnostic logging only — no behavior change.

- All routing decisions in `processRenderedPhotos` now log to
  `/tmp/lr-immich.log` (append mode, survives across LR launches).
- Module-load line marks every fresh load of the plugin code so we can
  tell when LR actually reloads vs. when it serves cached bytecode.
- Per-rendition log includes: photo filename, whether `publishedPhoto`
  is non-nil, what `remoteId` came back, which branch (`REPLACE` vs
  `UPLOAD-NEW`) was taken, and success/failure of each branch.
- `tail -f /tmp/lr-immich.log` to watch live during a publish.

This will tell us definitively whether the `+1` duplicates are coming
from stale bytecode (no v0.3.3 marker = LR didn't reload) or from a
real bug in the routing logic (logs show UPLOAD-NEW when REPLACE was
expected, or replace itself failed).

## 0.3.2 — 2026-05-11

Polish on the curl-based replace path.

- Removed the brittle `Accept: application/json` header (Immich returns
  JSON anyway; the header was using an unescaped backslash-space that
  worked in `/bin/sh` but was a parsing hazard).
- `deviceAssetId` on replace now prefixes with `lr-replace-` to match
  the convention `lr-immich-sync.py` uses. Immich writes this onto the
  trashed shadow it creates during PUT-replace, so shadow rows are
  distinguishable in postgres.
- Capture curl stdout+stderr to `/tmp/lr-immich-curl.log` on failure
  and surface the contents in LR's per-photo error message — so
  diagnosing real failures (auth, DNS, timeout, HTTP body) is one
  click instead of guessing from an exit code alone.

## 0.3.1 — 2026-05-11

Critical fix to the republish path.

- **replaceExisting now uses curl for PUT** (task #33). The previous
  call `LrHttp.postMultipart(url, fields, headers, 'PUT')` was broken:
  LR SDK's 4th arg to postMultipart is `timeoutInSeconds`, not a method
  override. The `'PUT'` got silently coerced/ignored and the call still
  POSTed. Immich's `/api/assets/<id>/original` endpoint requires PUT —
  POST gets interpreted as a new upload, hits the filename collision,
  and writes `<name>+1.jpg` as a brand-new asset. UUID stability was
  the whole point of the migration; this broke it.
- Fix shells out to `curl -X PUT` via `LrTasks.execute()`. macOS always
  has curl; curl handles multipart PUT natively. `-f` makes curl exit
  non-zero on HTTP ≥ 400 so we don't need to parse the response body.
- Added a `shellEscape()` helper for safe arg interpolation (single-quote
  wrap with `'\\''` substitution for internal quotes).

## 0.3.0 — 2026-05-11

End-to-end publish flow now implemented (minimum-viable; metadata-only
routing deferred to a follow-on).

- **processRenderedPhotos (task #28)**:
  - First publish of a photo: `POST /api/assets` multipart upload,
    record returned UUID as the LR remote id, link the published URL
    to `${baseUrl}/photos/${uuid}`.
  - Republish of an existing photo: `PUT /api/assets/{id}/original`
    multipart, UUID preserved (matches the behavior of
    `lr-immich-sync.sh` so Darkroom Log `prints.json` UUIDs stay
    stable across the migration).
  - Progress scope wired up; cancel is honored mid-batch.
  - Fail-fast guard: if URL or API key missing, every rendition
    is rejected with `uploadFailed` before LR starts rendering JPEGs.
- **goToPublishedPhoto**: right-click on a published photo in LR →
  "Show in Immich" opens the asset URL in the default browser.
- **immichDeviceId** export field added (default `lr-immich`) so the
  asset's `deviceAssetId` lookup namespace is stable.

Known limitation: every republish currently does a full JPEG upload.
Metadata-only changes (keyword/caption/title bumps) re-send the whole
file even though Immich could accept a small API-only update. Task #31
adds the smarter routing once we see real-world publish times.

## 0.2.0 — 2026-05-11

Plugin is now usable for connection setup; publishing is still stubbed.

- **Trigger blob (task #27)**: declared `metadataThatTriggersRepublish`
  with `default = false` and explicit fields only — `keywords`,
  `caption`, `title`, `gps`, `gpsAltitude`, `dateCreated`. Color
  labels, ratings, and other LR-internal organizational metadata no
  longer flag the catalog for republish. This is the central reason
  the plugin exists.
- **Connection settings UI (task #29)**: server URL, API key, library
  ID fields in the publish service dialog. "Test Connection" button
  hits `/api/server/about` and reports HTTP status / body via
  LrDialogs. API key is stored in macOS keychain via `LrPasswords`,
  indexed by base URL — never persisted to the catalog SQLite. The
  `immichApiKey` propertyTable slot is blanked on dialog close.

## 0.1.0 — 2026-05-11

Scaffold-only release. Plugin loads in LR Plugin Manager but does not yet
publish anything.

- Info.lua: SDK 14.0, identifier `com.lakatua.lr-immich`
- publishServiceProvider.lua: stub `processRenderedPhotos` that records
  `uploadFailed` on every photo (intentional — blocks accidental use
  before real implementation lands)
- Hides export-location / file-naming / video / watermarking sections
  in the publish service settings panel

Next: task #28 (real publish routing).
