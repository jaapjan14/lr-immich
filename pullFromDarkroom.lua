--[[----------------------------------------------------------------------------
pullFromDarkroom.lua — Library → Plug-in Extras menu item

Pull title AND tags for the currently-selected photos FROM Darkroom Log
back INTO the Lightroom catalog. This is the reverse of every other push in
this plugin — LR has no push-receiver API, so this has to be a manual,
user-triggered pull instead of anything automatic.

v0.15.0 shipped title-only, proven live first (see CHANGELOG — the very
first live test caught a real LrTasks.pcall-vs-pcall bug, fixed same
session). v0.16.0 adds tags on top of that same proven path. This is the
FIRST catalog write this plugin has ever shipped — no
withWriteAccessDo/setRawMetadata/createKeyword/addKeyword call exists
anywhere else in this codebase. The plugin's one prior attempt at catalog
writes (v0.5.0–v0.6.0, via setPropertyForPlugin inside withWriteAccessDo)
was ripped out after triggering SQLITE_BUSY_SNAPSHOT (error 517) — see
CHANGELOG.md's v0.6.1 entry. That specific trigger was a raw sqlite3
shell-out racing LR's own live transaction; this file does no sqlite3
shell-out at all, so the documented trigger doesn't directly apply — but
treat every assumption here as unverified in this codebase until proven
live. Hence: selected-photos-only (not catalog-wide), one withWriteAccessDo
transaction PER PHOTO (not one giant transaction for the whole run) wrapped
in LrTasks.pcall, and don't run this while a publish is actively in flight
— not because of the sqlite3 trigger specifically, but because two
concurrent catalog-write transactions is structurally the same shape as
both historical incidents even without that exact cause.

Authority model (Jacob's call, see the two-way-sync plan): once a photo's
title has been edited in Darkroom's Library tab, Darkroom is authoritative
for it — this pull always overwrites LR's title with Darkroom's value, no
merge/diff UI. Only source:'manual' entries (Library-tab edits) are ever
pulled — server.js's /api/lr-title-export deliberately excludes source:'lr'
(already matches LR — pulling it back is a wasted round-trip) and
source:'scan' (an IPTC byte-scan LR never wrote, no authority claim).

Tags work differently from title: there's no Darkroom-side "manual" marker
to gate on — tags are read straight from Immich's live asset record (Jacob's
explicit call: Immich is the tag source of truth for the pull, since
Darkroom's Library-tab tag editor already writes real Immich tags, not a
separate Darkroom-local field — see server.js's /api/library-tags/:id/
add|remove). This pull does a full MIRROR of Immich's tags onto LR's
keywords for each selected photo: tags present on Immich but missing as an
LR keyword get added, keywords present in LR but missing from Immich's tag
list get removed. That's the same mirror semantics the LR→Immich publish
direction already uses (see publishServiceProvider.lua's syncTags) — just
inverted. Real implication worth knowing: if you've added an LR keyword to
a selected photo SINCE its last publish (so Immich doesn't have it yet) and
then run this pull, that not-yet-published keyword gets removed, because
from this pull's point of view Immich's current tag list is ground truth.
Publish before pulling if that matters for a specific photo.

After any successful write, this file also reseeds that photo's entry in
the lr-immich fingerprint sidecar (signatures.lua) using the SAME
computeSignature() shape publishServiceProvider.lua uses to decide
SKIP-vs-REPLACE on the next Publish — see seedFingerprints.lua, which this
logic is duplicated from. Without this, a pull-driven keyword/title change
would immediately look like a fingerprint mismatch on the next Publish and
trigger a real re-upload that just pushes the exact same data right back to
Immich — wasteful, and the kind of churn the whole fingerprint system was
built to eliminate in the first place.
------------------------------------------------------------------------------]]

local LrApplication     = import 'LrApplication'
local LrTasks           = import 'LrTasks'
local LrHttp            = import 'LrHttp'
local LrDialogs         = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrProgressScope   = import 'LrProgressScope'
local LrPasswords       = import 'LrPasswords'
local LrPathUtils       = import 'LrPathUtils'  -- v0.16.0: fingerprint sidecar I/O
local LrFileUtils       = import 'LrFileUtils'  -- v0.16.0: fingerprint sidecar I/O

local PLUGIN_ID = 'com.lakatua.lr-immich'
local LOG_PATH  = '/tmp/lr-immich.log'

local function log(msg)
    local f = io.open(LOG_PATH, 'a')
    if f then
        f:write(os.date('%Y-%m-%d %H:%M:%S') .. ' [pullFromDarkroom/v0.16.0] ' .. tostring(msg) .. '\n')
        f:close()
    end
end

----------------------------------------------------------------------------
-- Helpers (mirrored from pushSelected.lua/publishServiceProvider.lua — no
-- require()-share, per this codebase's per-file-duplication convention).
----------------------------------------------------------------------------

local function normalizeUrl(url)
    if not url then return '' end
    return (url:gsub('/+$', ''))
end

local function passwordKeyFor(url)
    return 'lr-immich:' .. normalizeUrl(url)
end

local function jsonString(s)
    if s == nil then return '""' end
    s = tostring(s)
        :gsub('\\', '\\\\')
        :gsub('"', '\\"')
        :gsub('\n', '\\n')
        :gsub('\r', '\\r')
        :gsub('\t', '\\t')
    return '"' .. s .. '"'
end

-- Only GET is needed in this file (fetching Darkroom's title export, and —
-- from Stage 4 — reading an asset's live Immich tags). No shell-out to curl
-- required, unlike pushSelected.lua's DELETE-body tag-unlink path.
local function curlJson(method, url, apiKey, jsonBody)
    local headers = {
        { field = 'x-api-key', value = apiKey },
        { field = 'Accept',    value = 'application/json' },
    }
    local body, respHeaders
    if method == 'GET' then
        body, respHeaders = LrHttp.get(url, headers, 30)
    else
        headers[#headers + 1] = { field = 'Content-Type', value = 'application/json' }
        body, respHeaders = LrHttp.post(url, jsonBody or '', headers, method, 30)
    end
    if not respHeaders or respHeaders.error or respHeaders.status == nil then
        local e = respHeaders and respHeaders.error
        local errText = (e and (e.name or tostring(e.errorCode))) or 'LrHttp transport error'
        return 0, errText
    end
    return (tonumber(respHeaders.status) or 0), body or ''
end

-- Minimal JSON string-value extractor for a top-level {"assetId": {"title":
-- "...", "updatedAt": "..."}, ...} map — /api/lr-title-export's exact shape.
-- Not a general JSON parser (this codebase doesn't have one; every other
-- file here uses the same %b{}/pattern-match style, see fetchAllTags etc.).
-- [^"]* (not an escape-aware grammar) — correctly handles the empty-string
-- title case (verified against a hand-built test harness before shipping;
-- an earlier escape-aware version had a real bug there), at the cost of
-- mis-parsing a title containing a literal embedded double-quote, which
-- Jacob's short evocative titles never have in practice.
local function parseTitleExport(body)
    local out = {}
    for assetId, obj in body:gmatch('"([%w%-]+)"%s*:%s*(%b{})') do
        local title = obj:match('"title"%s*:%s*"([^"]*)"')
        if title ~= nil then
            out[assetId] = title
        end
    end
    return out
end

-- Fetch an asset's CURRENT tags directly from Immich (not from Darkroom —
-- Immich is the source of truth for the tag pull, per this file's header).
-- Mirrors publishServiceProvider.lua's syncTags read-side exactly (same
-- %b[]/%b{} pattern-match, same "value" field — the full hierarchical
-- path, not "name" the leaf — see that file's fetchAllTags comment for why).
-- Returns a plain list of tag-value strings, or (nil, errMsg) on failure.
local function fetchAssetTags(url, apiKey, remoteId)
    local status, body = curlJson('GET', url .. '/api/assets/' .. remoteId, apiKey, nil)
    if status ~= 200 then
        return nil, string.format('GET /api/assets/%s status=%d body=%s', remoteId, status, tostring(body))
    end
    local tags = {}
    local tagsBlock = body:match('"tags"%s*:%s*(%b[])')
    if tagsBlock then
        local inner = tagsBlock:sub(2, -2)
        for tagJson in inner:gmatch('(%b{})') do
            local tvalue = tagJson:match('"value"%s*:%s*"([^"]+)"')
            if tvalue then tags[#tags + 1] = tvalue end
        end
    end
    return tags
end

----------------------------------------------------------------------------
-- Fingerprint sidecar (signatures.lua) — reseed after a successful write so
-- the next Publish doesn't see a false mismatch and re-upload what this
-- pull just wrote. Duplicated from seedFingerprints.lua/
-- publishServiceProvider.lua per this codebase's per-file convention.
-- computeSignature() MUST stay in lockstep with those two copies — see
-- seedFingerprints.lua's header for why.
----------------------------------------------------------------------------

local SIG_DIR  = LrPathUtils.standardizePath('~/Library/Application Support/lr-immich')
local SIG_PATH = LrPathUtils.child(SIG_DIR, 'signatures.lua')
local _sigCache = nil

local function loadSignatures()
    if _sigCache then return _sigCache end
    _sigCache = {}
    local f = io.open(SIG_PATH, 'r')
    if not f then return _sigCache end
    local content = f:read('*a') or ''
    f:close()
    local chunk = loadstring(content, 'signatures-sidecar')
    if not chunk then return _sigCache end
    local ok, data = pcall(chunk)
    if ok and type(data) == 'table' then _sigCache = data end
    return _sigCache
end

local function saveSignatures()
    if not _sigCache then return true end
    LrFileUtils.createAllDirectories(SIG_DIR)
    local f, err = io.open(SIG_PATH, 'w')
    if not f then
        log('  signatures: write FAILED — ' .. tostring(err))
        return false
    end
    f:write('-- lr-immich signatures sidecar. Auto-generated; do not edit by hand.\n')
    f:write('-- Indexed by LR photo localIdentifier (number).\n')
    f:write('return {\n')
    local keys = {}
    for k in pairs(_sigCache) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        f:write(string.format('  [%d] = %q,\n', k, _sigCache[k]))
    end
    f:write('}\n')
    f:close()
    return true
end

local function setSignature(photoId, sig)
    if not photoId or not sig then return end
    loadSignatures()[photoId] = sig
end

local function getKeywordList(photo)
    local raw = photo:getFormattedMetadata('keywordTagsForExport') or ''
    local list = {}
    for kw in raw:gmatch('([^,]+)') do
        kw = kw:gsub('^%s+', ''):gsub('%s+$', '')
        if kw ~= '' then list[#list + 1] = kw end
    end
    return list
end

-- Must stay in lockstep with publishServiceProvider.lua/seedFingerprints.lua
-- — see seedFingerprints.lua's comments for the full root-cause writeups
-- behind isEffectivelyEmpty (Lightroom's own placeholder develop-setting
-- keys) and AI_NOISE_KEYS (Lightroom's own AI-status bookkeeping fields).
local AI_NOISE_KEYS = { aiEditStatus = true, aiUpdateRequiredStatus = true }

local function isEffectivelyEmpty(v)
    if type(v) ~= 'table' then return v == nil end
    for _, val in pairs(v) do
        if not isEffectivelyEmpty(val) then return false end
    end
    return true
end

local function stripAiNoiseKeys(develop)
    local out = {}
    for k, v in pairs(develop) do
        if not AI_NOISE_KEYS[k] then out[k] = v end
    end
    return out
end

local function serializeForSig(v)
    local t = type(v)
    if t == 'table' then
        local keys = {}
        for k in pairs(v) do
            if not isEffectivelyEmpty(v[k]) then keys[#keys + 1] = tostring(k) end
        end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do
            parts[#parts + 1] = k .. '=' .. serializeForSig(v[k])
        end
        return '{' .. table.concat(parts, ',') .. '}'
    elseif t == 'string' then
        return string.format('%q', v)
    elseif t == 'nil' then
        return 'nil'
    else
        return tostring(v)
    end
end

local function computeSignature(photo)
    local develop = stripAiNoiseKeys(photo:getDevelopSettings() or {})
    local kws = getKeywordList(photo)
    table.sort(kws)
    local caption = photo:getFormattedMetadata('caption') or ''
    local title = photo:getFormattedMetadata('title') or ''
    local gpsStr = 'none'
    local gps = photo:getRawMetadata('gps')
    if gps and gps.latitude and gps.longitude then
        gpsStr = string.format('%.6f,%.6f', gps.latitude, gps.longitude)
    end
    local dateCreated = photo:getRawMetadata('dateTimeOriginal')
    return 'D:' .. serializeForSig(develop)
        .. '|K:' .. table.concat(kws, ',')
        .. '|C:' .. tostring(caption)
        .. '|T:' .. tostring(title)
        .. '|G:' .. gpsStr
        .. '|DT:' .. tostring(dateCreated)
end

local function pullFromDarkroom()
    LrFunctionContext.callWithContext('pullFromDarkroom', function(context)
        local catalog = LrApplication.activeCatalog()
        local selected = catalog:getTargetPhotos() or {}
        if #selected == 0 then
            LrDialogs.message('Pull from Darkroom', 'No photos selected.', 'info')
            return
        end

        log('---- pullFromDarkroom START ----')
        log(string.format('  selected count: %d', #selected))

        local services = catalog:getPublishServices(PLUGIN_ID) or {}
        if #services == 0 then
            LrDialogs.message('Pull from Darkroom', 'No Immich publish service configured.', 'critical')
            return
        end

        -- photoId → {remoteId, url, apiKey, darkroomUrl} for SELECTED photos
        -- only, across all lr-immich services — mirrors pushSelected.lua's
        -- entryByPhotoId walk, just scoped down to the current selection
        -- since we don't need the rest of the library for this run.
        local selectedIds = {}
        for _, p in ipairs(selected) do selectedIds[p.localIdentifier] = true end

        local entryByPhotoId = {}
        for _, svc in ipairs(services) do
            local svcProps = svc:getPublishSettings()
            local svcUrl = normalizeUrl(svcProps.immichBaseUrl)
            local svcApiKey = LrPasswords.retrieve(passwordKeyFor(svcUrl))
            local drUrl = normalizeUrl(svcProps.darkroomBaseUrl)
            if svcUrl ~= '' and svcApiKey and svcApiKey ~= '' and drUrl ~= '' then
                for _, coll in ipairs(svc:getChildCollections() or {}) do
                    if type(coll.getPublishedPhotos) == 'function' then
                        for _, pp in ipairs(coll:getPublishedPhotos() or {}) do
                            local lp = pp:getPhoto()
                            local rid = pp:getRemoteId()
                            if lp and rid and selectedIds[lp.localIdentifier]
                               and not entryByPhotoId[lp.localIdentifier] then
                                entryByPhotoId[lp.localIdentifier] = {
                                    photo = lp, remoteId = rid,
                                    url = svcUrl, apiKey = svcApiKey, darkroomUrl = drUrl,
                                }
                            end
                        end
                    end
                end
            end
        end

        local toPull = {}
        for _, photo in ipairs(selected) do
            local entry = entryByPhotoId[photo.localIdentifier]
            if entry then
                toPull[#toPull + 1] = entry
            else
                log(string.format('  %s: SKIP — not published to Immich (no remoteId)',
                    photo:getFormattedMetadata('fileName') or '?'))
            end
        end

        if #toPull == 0 then
            LrDialogs.message('Pull from Darkroom',
                'None of the selected photos are published to Immich yet.', 'info')
            return
        end

        -- Fetch each distinct Darkroom service's title export ONCE (not per
        -- photo) — keyed by darkroomUrl+apiKey pair since different lr-immich
        -- services can point at different Darkroom instances.
        local exportCache = {}
        local function getExport(darkroomUrl, apiKey)
            local cacheKey = darkroomUrl .. '|' .. apiKey
            if exportCache[cacheKey] ~= nil then return exportCache[cacheKey] end
            local status, body = curlJson('GET', darkroomUrl .. '/api/lr-title-export', apiKey, nil)
            if status ~= 200 then
                log(string.format('  GET /api/lr-title-export FAILED status=%d body=%s', status, tostring(body)))
                exportCache[cacheKey] = {}
                return {}
            end
            local parsed = parseTitleExport(body)
            local n = 0; for _ in pairs(parsed) do n = n + 1 end
            log(string.format('  fetched %d manual-title entries from %s', n, darkroomUrl))
            exportCache[cacheKey] = parsed
            return parsed
        end

        local progress = LrProgressScope {
            title = string.format('Pulling titles & tags from Darkroom (%d photo%s)', #toPull, #toPull == 1 and '' or 's'),
            functionContext = context,
        }

        local stats = { updated = 0, unchanged = 0, no_signal = 0, failed = 0,
                         titlesChanged = 0, tagsAdded = 0, tagsRemoved = 0 }
        local sigsChanged = false

        for i, entry in ipairs(toPull) do
            if progress:isCanceled() then break end
            progress:setPortionComplete(i - 1, #toPull)

            local photo = entry.photo
            local fileName = photo:getFormattedMetadata('fileName') or '?'

            local exportMap = getExport(entry.darkroomUrl, entry.apiKey)
            local newTitle = exportMap[entry.remoteId]  -- nil if no manual Darkroom title
            local currentTitle = photo:getFormattedMetadata('title') or ''
            local titleChanged = (newTitle ~= nil) and (currentTitle ~= newTitle)

            local immichTags, tagErr = fetchAssetTags(entry.url, entry.apiKey, entry.remoteId)
            local toAdd, toRemove = {}, {}
            if immichTags then
                local currentKeywords = getKeywordList(photo)
                local desired, current = {}, {}
                for _, t in ipairs(immichTags) do desired[t] = true end
                for _, k in ipairs(currentKeywords) do current[k] = true end
                for t in pairs(desired) do if not current[t] then toAdd[#toAdd + 1] = t end end
                for k in pairs(current) do if not desired[k] then toRemove[#toRemove + 1] = k end end
            else
                log(string.format('  %s: tag fetch failed (title-only this run): %s', fileName, tostring(tagErr)))
            end

            local anyChange = titleChanged or #toAdd > 0 or #toRemove > 0

            if not anyChange then
                if newTitle == nil and immichTags == nil then
                    stats.no_signal = stats.no_signal + 1
                    log(string.format('  %s: no manual title, no tag data — skip', fileName))
                else
                    stats.unchanged = stats.unchanged + 1
                    log(string.format('  %s: unchanged — skip write', fileName))
                end
            else
                -- LrTasks.pcall, NOT plain pcall: withWriteAccessDo yields
                -- internally while it waits for the write-access
                -- transaction, and Lua 5.1 (what LR embeds) can't yield
                -- across a plain pcall boundary — that surfaces as LR's own
                -- "must be called from within an LrTask" error, which is
                -- what this file's first live test hit before this fix.
                -- LrTasks.pcall exists specifically to allow a yield inside
                -- the protected call.
                local ok, err = LrTasks.pcall(function()
                    catalog:withWriteAccessDo('Pull title & tags from Darkroom', function()
                        if titleChanged then
                            photo:setRawMetadata('title', newTitle)
                        end
                        for _, name in ipairs(toAdd) do
                            -- returnExisting=true makes this idempotent —
                            -- returns the existing keyword instead of
                            -- erroring/duplicating if one already exists
                            -- with this exact name (verified against the
                            -- SDK reference before shipping; no prior
                            -- createKeyword call anywhere in this codebase).
                            local kw = catalog:createKeyword(name, {}, true, nil, true)
                            photo:addKeyword(kw)
                        end
                        for _, name in ipairs(toRemove) do
                            local kw = catalog:createKeyword(name, {}, true, nil, true)
                            photo:removeKeyword(kw)
                        end
                    end)
                end)
                if ok then
                    stats.updated = stats.updated + 1
                    if titleChanged then
                        stats.titlesChanged = stats.titlesChanged + 1
                        log(string.format('  %s: title %q → %q', fileName, currentTitle, newTitle))
                    end
                    if #toAdd > 0 then
                        stats.tagsAdded = stats.tagsAdded + #toAdd
                        log(string.format('  %s: +keywords [%s]', fileName, table.concat(toAdd, ', ')))
                    end
                    if #toRemove > 0 then
                        stats.tagsRemoved = stats.tagsRemoved + #toRemove
                        log(string.format('  %s: -keywords [%s]', fileName, table.concat(toRemove, ', ')))
                    end
                    -- Reseed the fingerprint sidecar AFTER the write, from
                    -- the photo's NOW-current state, so the next Publish
                    -- doesn't see this pull as a mismatch and re-upload the
                    -- exact same data right back to Immich.
                    setSignature(photo.localIdentifier, computeSignature(photo))
                    sigsChanged = true
                else
                    stats.failed = stats.failed + 1
                    log(string.format('  %s: ✗ write FAILED: %s', fileName, tostring(err)))
                end
            end

            progress:setPortionComplete(i, #toPull)
        end

        if sigsChanged then
            local ok = saveSignatures()
            log('  fingerprint sidecar reseeded for pulled photos, save=' .. tostring(ok))
        end

        progress:done()

        log(string.format(
            '  ---- pullFromDarkroom DONE: %d updated (titles=%d, +tags=%d, -tags=%d), %d unchanged, %d no-signal, %d failed ----',
            stats.updated, stats.titlesChanged, stats.tagsAdded, stats.tagsRemoved,
            stats.unchanged, stats.no_signal, stats.failed))

        LrDialogs.message(
            'Pull from Darkroom complete',
            string.format(
                '%d photo(s) updated (%d title%s, %d tag(s) added, %d tag(s) removed).\n%d already matched (no write needed).\n%d had no Darkroom/Immich data to pull.\n%d failed.',
                stats.updated, stats.titlesChanged, stats.titlesChanged == 1 and '' or 's',
                stats.tagsAdded, stats.tagsRemoved,
                stats.unchanged, stats.no_signal, stats.failed),
            'info')
    end)
end

LrTasks.startAsyncTask(pullFromDarkroom)
