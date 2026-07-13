--[[----------------------------------------------------------------------------
seedFingerprints.lua — Library > Plug-in Extras > Seed Immich Publish Fingerprints

v0.14.0's SKIP logic in publishServiceProvider.lua compares each photo's
CURRENT fingerprint (keywords/caption/title/GPS/dateCreated/develop) against
whatever's stored in the sidecar (signatures.lua). For every photo published
before v0.14.0 existed, the sidecar only has OLD-format (develop-settings-
only) signatures — which can never match the new shape, no matter what. That
means the very first republish after upgrading still falls through to a full
REPLACE for every one of those photos, just to record a fresh baseline. That
IS the exact wasteful churn (new UUIDs, Darkroom "Last Edited" pollution)
this whole effort exists to eliminate — running processRenderedPhotos once to
"reseed" doesn't avoid that cost, it just relocates it to right now, in front
of you, which is exactly what happened testing this the first time
(2026-07-13 morning: 72 photos replaced, no real changes, straight onto
Darkroom's Last Edited sort).

This menu action fixes that properly: it computes the SAME fingerprint
processRenderedPhotos would, directly from the LR catalog's CURRENT metadata,
for every already-published photo in every lr-immich service — with ZERO
network calls and ZERO uploads. It isn't asking "is this different from
Immich" (we already know it isn't, for anything that hasn't genuinely been
edited — that's the entire premise of the false-flag investigation this
plugin's CHANGELOG documents); it just records "this IS the current state" as
the trusted baseline, the same way it would have been recorded all along had
this fingerprint format existed since v0.10.0.

Run this ONCE after upgrading to v0.14.0 (or any time computeSignature's
shape changes again in the future). After it finishes, any future spurious
LR "Modified" flag — LR's own confirmed-broken metadataThatTriggersRepublish
mechanism — will correctly match this seeded baseline and take the SKIP path:
no upload, no new UUID, no Darkroom pollution. Genuine edits still show up as
a real mismatch and republish normally, same as always.

IMPORTANT: computeSignature() here must stay IDENTICAL to
publishServiceProvider.lua's copy, or seeded values will never match what
that file computes at publish time and this whole exercise is pointless. Keep
them in lockstep by hand (this plugin duplicates small helpers per-file
rather than sharing a module — see pushSelected.lua for the existing
precedent).
------------------------------------------------------------------------------]]

local LrApplication  = import 'LrApplication'
local LrTasks        = import 'LrTasks'
local LrDialogs      = import 'LrDialogs'
local LrPathUtils    = import 'LrPathUtils'
local LrFileUtils    = import 'LrFileUtils'
local LrFunctionContext = import 'LrFunctionContext'

local PLUGIN_ID = 'com.lakatua.lr-immich'

local LOG_PATH = '/tmp/lr-immich.log'
local function log(msg)
    local f = io.open(LOG_PATH, 'a')
    if f then
        f:write(os.date('%Y-%m-%d %H:%M:%S') .. ' [seedFingerprints/v0.14.0] ' .. tostring(msg) .. '\n')
        f:close()
    end
end

----------------------------------------------------------------------------
-- Sidecar signature I/O — duplicated from publishServiceProvider.lua.
----------------------------------------------------------------------------

local SIG_DIR  = LrPathUtils.standardizePath('~/Library/Application Support/lr-immich')
local SIG_PATH = LrPathUtils.child(SIG_DIR, 'signatures.lua')
local _sigCache = nil

local function loadSignatures()
    if _sigCache then return _sigCache end
    _sigCache = {}
    local f = io.open(SIG_PATH, 'r')
    if not f then
        log('  signatures: no sidecar at ' .. SIG_PATH .. ' (first run is OK)')
        return _sigCache
    end
    local content = f:read('*a') or ''
    f:close()
    local chunk, err = loadstring(content, 'signatures-sidecar')
    if not chunk then
        log('  signatures: parse failed (' .. tostring(err) .. '); starting empty')
        return _sigCache
    end
    local ok, data = pcall(chunk)
    if ok and type(data) == 'table' then
        _sigCache = data
    else
        log('  signatures: sidecar returned non-table; starting empty')
    end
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

----------------------------------------------------------------------------
-- Fingerprint computation — MUST match publishServiceProvider.lua exactly.
----------------------------------------------------------------------------

-- Must stay in lockstep with publishServiceProvider.lua's copy — see that
-- file's v0.14.5/0.14.6 comments for the full root-cause writeup
-- (Lightroom silently adding placeholder keys like FilterList={} and
-- nil-slot tone-curve arrays to getDevelopSettings(), unrelated to any
-- real edit).
local function isEffectivelyEmpty(v)
    if type(v) ~= 'table' then
        return v == nil
    end
    for k, val in pairs(v) do
        if not isEffectivelyEmpty(val) then
            return false
        end
    end
    return true
end

local function serializeForSig(v)
    local t = type(v)
    if t == 'table' then
        local keys = {}
        for k in pairs(v) do
            if not isEffectivelyEmpty(v[k]) then
                keys[#keys+1] = tostring(k)
            end
        end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do
            parts[#parts+1] = k .. '=' .. serializeForSig(v[k])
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

local function getKeywordList(photo)
    local raw = photo:getFormattedMetadata('keywordTagsForExport') or ''
    local list = {}
    for kw in raw:gmatch('([^,]+)') do
        kw = kw:gsub('^%s+', ''):gsub('%s+$', '')
        if kw ~= '' then
            list[#list + 1] = kw
        end
    end
    return list
end

-- Must stay in lockstep with publishServiceProvider.lua's copy — see that
-- file's comment for the full 2026-07-13 root-cause writeup (Lightroom's
-- own aiEditStatus/aiUpdateRequiredStatus bookkeeping fields, unrelated to
-- any real edit, were causing false REPLACE triggers on photos with zero
-- AI features in use).
local AI_NOISE_KEYS = { aiEditStatus = true, aiUpdateRequiredStatus = true }

local function stripAiNoiseKeys(develop)
    local out = {}
    for k, v in pairs(develop) do
        if not AI_NOISE_KEYS[k] then
            out[k] = v
        end
    end
    return out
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

----------------------------------------------------------------------------
-- Walk every lr-immich service's collections (recursing through collection
-- sets, same as publishServiceProvider.lua's harvest) and seed each
-- published photo's fingerprint. Zero network calls, zero uploads.
----------------------------------------------------------------------------

local function gatherCollections(node, acc)
    local colls = node:getChildCollections()
    if colls then for _, c in ipairs(colls) do acc[#acc + 1] = c end end
    local sets = node:getChildCollectionSets()
    if sets then for _, s in ipairs(sets) do gatherCollections(s, acc) end end
end

local function seedFingerprints()
    LrFunctionContext.callWithContext('seedFingerprints', function(context)
        log('---- seed fingerprints START ----')
        local catalog = LrApplication.activeCatalog()
        local services = catalog:getPublishServices(PLUGIN_ID) or {}
        if #services == 0 then
            LrDialogs.message('lr-immich', 'No Immich publish service configured.', 'critical')
            return
        end

        local seeded, skippedNoRemoteId = 0, 0
        local seenPhotoIds = {}

        for _, svc in ipairs(services) do
            local colls = {}
            gatherCollections(svc, colls)
            for _, coll in ipairs(colls) do
                local pubPhotos = coll:getPublishedPhotos() or {}
                for _, pp in ipairs(pubPhotos) do
                    local photo = pp:getPhoto()
                    local remoteId = pp:getRemoteId()
                    if photo and remoteId and remoteId ~= '' then
                        local photoId = photo.localIdentifier
                        -- First collection to claim a photoId wins, same
                        -- tie-break as publishServiceProvider.lua's harvest
                        -- (a photo can appear in more than one collection of
                        -- the same service).
                        if not seenPhotoIds[photoId] then
                            seenPhotoIds[photoId] = true
                            local sig = computeSignature(photo)
                            setSignature(photoId, sig)
                            seeded = seeded + 1
                        end
                    else
                        skippedNoRemoteId = skippedNoRemoteId + 1
                    end
                end
            end
        end

        local ok = saveSignatures()
        log(string.format('  seeded %d photo fingerprint(s), %d skipped (no remoteId), save=%s',
            seeded, skippedNoRemoteId, tostring(ok)))

        if ok then
            LrDialogs.message('lr-immich',
                string.format(
                    'Seeded %d photo fingerprint(s) — no uploads, no Immich calls.\n\n' ..
                    'Future spurious "Modified" flags on these photos should now ' ..
                    'take the SKIP path instead of re-uploading.', seeded),
                'info')
        else
            LrDialogs.message('lr-immich', 'Seeding finished but the sidecar write FAILED — check ' .. LOG_PATH, 'critical')
        end
    end)
end

LrTasks.startAsyncTask(seedFingerprints)
