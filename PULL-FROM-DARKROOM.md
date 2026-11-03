# Two-Way Title & Tag Sync (Darkroom ↔ Lightroom)

Titles and tags can now be edited directly in Darkroom Log's **Library** tab
and pulled back into Lightroom's catalog. Everything else in this plugin
only ever pushes *out* of LR — this is the one path that goes the other way.

## Editing in Darkroom

Open any photo in the **Library** tab (not Prints — Prints stays scoped to
the physical-print workflow and its tags are a separate, unrelated field).

- **Title**: click the ✎ next to the title, edit, Enter or Save.
- **Tags**: click **+ tag** to add, click the **×** on a chip to remove.
  These are real Immich tags — same ones LR keywords sync to on publish —
  not a Darkroom-only field.

Both save immediately, no separate "publish" step on the Darkroom side.

## Pulling into Lightroom

LR has no way to receive a push, so getting a Darkroom edit back into LR is
a manual, deliberate action:

1. Select the photo(s) in LR (must already be published to Immich).
2. **Library → Plug-in Extras → Pull Titles & Tags from Darkroom**.
3. A dialog reports what changed: titles updated, tags added/removed,
   already-matched, and any failures.

## How conflicts resolve

- **Title**: Darkroom always wins. Once you've edited a title in Darkroom's
  Library tab, that's the value pulled in — no merge, no diff prompt.
- **Tags**: Immich's current tag list is treated as ground truth and fully
  **mirrored** onto LR's keywords — tags on Immich but missing in LR get
  added, keywords in LR but missing from Immich get removed. This is the
  same mirror logic the normal LR→Immich publish direction already uses,
  just inverted.

## One thing to know before pulling

If you've added a keyword in LR to a photo **since its last publish**,
Immich doesn't have it yet — pulling will remove it, because the pull only
knows what Immich currently has. **Publish first if you want to keep a
recent LR-side keyword edit**, then pull.

## Where this lives

- Darkroom Log: `PUT /api/library-title/:id`, `POST /api/library-tags/:id/add`
  and `/remove` (server.js), Library detail-view edit UI (public/app.js).
- LR plugin: `pullFromDarkroom.lua` (Library → Plug-in Extras menu item),
  reads `GET /api/lr-title-export` for titles and Immich's `/api/assets/{id}`
  directly for tags. Full technical writeup in `CHANGELOG.md` (v0.15.0 and
  v0.16.0 entries).
