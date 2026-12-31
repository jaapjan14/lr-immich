--[[----------------------------------------------------------------------------
pushSelected.lua — Library → Plug-in Extras menu item

Re-publish the currently-selected (already-published) photos to Immich
immediately, bypassing the publish-service queue. Useful when you've made
caption / GPS / keyword / dateCreated / develop edits on a handful of
already-published photos and want them on Immich without batch-publishing
whatever else is in the Modified queue.

v0.10.0 UPLOAD-ONLY: this re-renders each selected photo and re-uploads
the JPEG bytes via REPLACE (PUT /api/assets/{id}/original, preserving the
UUID). Immich extracts the embedded metadata (date/caption/GPS/keywords)
on upload with ZERO sidecar writes. The OLD path did a metadata-only
PUT /api/assets/{id} + /api/tags sync, which each queued a SidecarWrite
that wrote a bad .xmp — Immich read that sidecar in preference to the
embedded JPEG, corrupting dates to midnight and dropping tags. Never again.

Known UI quirk (NOT a bug — it's how LR's Publish Services view works):
  The photo will stay visually in "Modified Photos to Re-Publish" after
  this menu runs. LR caches its publish-service view state and doesn't
  refresh until restart, plugin reload, or collection-switch + back.
  The data IS correct (AgRemotePhoto.photoNeedsUpdating is 0) — just LR's
  UI displays stale state.

Limitations:
  1. Photo must already be published to Immich (need a UUID to REPLACE).
     Unpublished selections are skipped — use regular Publish for those.
  2. Re-renders bytes every time (no fast metadata-only path anymore) —
     that's the cost of never corrupting dates again.
  3. (RESOLVED v0.11.0) Previously used only the FIRST configured lr-immich
     publish service if more than one existed. Now walks all of them and
     groups by each photo's actual owning service.
------------------------------------------------------------------------------]]

local LrApplication     = import 'LrApplication'
local LrTasks           = import 'LrTasks'
local LrHttp            = import 'LrHttp'
local LrDialogs         = import 'LrDialogs'
local LrFunctionContext = import 'LrFunctionContext'
local LrProgressScope   = import 'LrProgressScope'
local LrPathUtils       = import 'LrPathUtils'
local LrDate            = import 'LrDate'
local LrPasswords       = import 'LrPasswords'
local LrFileUtils       = import 'LrFileUtils'        -- v0.10.0: buildMultipart fileAttributes
local LrExportSession   = import 'LrExportSession'    -- v0.10.0: re-render selected for full re-upload

local PLUGIN_ID = 'com.lakatua.lr-immich'
local LOG_PATH  = '/tmp/lr-immich.log'

local function log(msg)
    local f = io.open(LOG_PATH, 'a')
    if f then
        f:write(os.date('%Y-%m-%d %H:%M:%S') .. ' [pushSelected/v0.16.2] ' .. tostring(msg) .. '\n')
        f:close()
    end
end

----------------------------------------------------------------------------
-- Helpers (mirrored from publishServiceProvider.lua — no require()-share)
----------------------------------------------------------------------------

local function normalizeUrl(url)
    if not url then return '' end
    return (url:gsub('/+$', ''))
end

local function passwordKeyFor(url)
    return 'lr-immich:' .. normalizeUrl(url)
end

local function shellEscape(s)
    if s == nil then return "''" end
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- Run an external command, surviving the macOS fork()-on-child-side crash
-- (ObjC runtime isn't fork-safe; see publishServiceProvider.lua's note and
-- the 2026-06-08 incident). Retries on failure since the race is
-- intermittent and these commands (sqlite UPDATE, curl DELETE) are
-- idempotent. Returns the final rc. v0.9.0.
local function execResilient(cmd, label, tries)
    tries = tries or 3
    local rc = 0
    for attempt = 1, tries do
        rc = LrTasks.execute(cmd)
        if rc == 0 then
            if attempt > 1 then
                log(string.format('  execResilient[%s]: succeeded on attempt %d/%d',
                    tostring(label), attempt, tries))
            end
            return 0
        end
        log(string.format('  execResilient[%s]: attempt %d/%d rc=%d%s',
            tostring(label), attempt, tries, rc,
            attempt < tries and ' — retrying' or ' — giving up'))
        if attempt < tries then LrTasks.sleep(0.2 * attempt) end
    end
    return rc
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

local function serializeForSig(v)
    local t = type(v)
    if t == 'table' then
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = tostring(k) end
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
    local develop = photo:getDevelopSettings() or {}
    return 'D:' .. serializeForSig(develop)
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

----------------------------------------------------------------------------
-- Sidecar signature store (read-only here — only publishServiceProvider
-- writes the sidecar; pushSelected just reads to decide who qualifies).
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
    local chunk, _ = loadstring(content, 'signatures-sidecar')
    if not chunk then return _sigCache end
    local ok, data = pcall(chunk)
    if ok and type(data) == 'table' then _sigCache = data end
    return _sigCache
end
local function getSignature(photoId)
    if not photoId then return nil end
    return loadSignatures()[photoId]
end

----------------------------------------------------------------------------
-- JSON API helper (v0.9.0 — native LrHttp, no fork).
--
-- Was a curl shell-out — every LR fork() to run curl could crash on the
-- child side (macOS ObjC runtime isn't fork-safe; the 2026-06-08 incident).
-- GET/POST/PUT now run in-process via LrHttp. DELETE-with-body (tag unlink)
-- stays on curl (curlJsonShell) because LrHttp's DELETE-body behavior is
-- unverified and Immich's unlink endpoint requires the body — wrapped in
-- execResilient so a fork-child crash retries. Same return contract:
-- (httpStatusCode, responseBody); (0, errText) on transport failure.
-- Mirrors publishServiceProvider.lua's curlJson.
----------------------------------------------------------------------------

local function curlJsonShell(method, url, apiKey, jsonBody)
    local bodyPath   = '/tmp/lr-immich-curl-body.txt'
    local statusPath = '/tmp/lr-immich-curl-status.txt'
    local cf = io.open(bodyPath, 'w'); if cf then cf:close() end

    local args = {
        'curl', '-sS', '--max-time', '30',
        '-X', method,
        '-H', shellEscape('x-api-key: ' .. apiKey),
        '-H', shellEscape('Accept: application/json'),
    }
    if jsonBody then
        args[#args + 1] = '-H'
        args[#args + 1] = shellEscape('Content-Type: application/json')
        args[#args + 1] = '-d'
        args[#args + 1] = shellEscape(jsonBody)
    end
    args[#args + 1] = '-o'; args[#args + 1] = shellEscape(bodyPath)
    args[#args + 1] = '-w'; args[#args + 1] = shellEscape('%{http_code}')
    args[#args + 1] = shellEscape(url)
    args[#args + 1] = '>'; args[#args + 1] = shellEscape(statusPath)
    args[#args + 1] = '2>&1'

    local rc = execResilient(table.concat(args, ' '), method .. ' (curl)')

    local statusCode = 0
    local sf = io.open(statusPath, 'r')
    if sf then
        local raw = sf:read('*a') or ''
        sf:close()
        statusCode = tonumber(raw:match('(%d+)')) or 0
    end
    local body = ''
    local bf = io.open(bodyPath, 'r')
    if bf then body = bf:read('*a') or ''; bf:close() end

    if rc ~= 0 and statusCode == 0 then
        return 0, string.format('curl exit %d', rc)
    end
    return statusCode, body
end

local function curlJson(method, url, apiKey, jsonBody)
    if method == 'DELETE' then
        return curlJsonShell(method, url, apiKey, jsonBody)
    end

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
        local errText = (e and (e.name or tostring(e.errorCode)))
            or 'LrHttp transport error'
        return 0, errText
    end
    return (tonumber(respHeaders.status) or 0), body or ''
end

----------------------------------------------------------------------------
-- Real Immich tag API
----------------------------------------------------------------------------

local function fetchAllTags(url, apiKey)
    local status, body = curlJson('GET', url .. '/api/tags', apiKey, nil)
    if status ~= 200 then
        return nil, string.format('GET /api/tags status=%d body=%s', status, body)
    end
    -- Key by tag "value" (full hierarchical path), NOT "name" (leaf).
    -- Immich treats "/" as a hierarchy separator, so "Summilux 35mm f/1.4
    -- FLE" has value=full-path, name=leaf. LR keywords match the value.
    -- (v0.9.1 — see publishServiceProvider.lua for the full writeup.)
    local valueToId = {}
    for tagJson in body:gmatch('(%b{})') do
        local tid    = tagJson:match('"id"%s*:%s*"([^"]+)"')
        local tvalue = tagJson:match('"value"%s*:%s*"([^"]+)"')
        if tid and tvalue then valueToId[tvalue] = tid end
    end
    return valueToId
end

local function createTag(url, apiKey, name)
    local body = '{"name":' .. jsonString(name) .. '}'
    local status, resp = curlJson('POST', url .. '/api/tags', apiKey, body)
    if status ~= 200 and status ~= 201 then
        return nil, string.format('POST /api/tags name=%q status=%d body=%s', name, status, resp)
    end
    local id = resp:match('"id"%s*:%s*"([^"]+)"')
    if not id then
        return nil, string.format('POST /api/tags returned no id, body=%s', resp)
    end
    return id
end

local function syncTags(url, apiKey, remoteId, lrKeywords, globalTagCache)
    local assetStatus, assetBody =
        curlJson('GET', url .. '/api/assets/' .. remoteId, apiKey, nil)
    if assetStatus ~= 200 then
        return false, string.format('GET /api/assets/%s status=%d body=%s',
            remoteId, assetStatus, assetBody)
    end

    -- Key current asset tags by "value" (full path) to match LR keywords
    -- and fetchAllTags. Assets carry only leaf/full tags, never structural
    -- parents, so the remove-diff stays correct. (v0.9.1)
    local currentByName = {}
    local tagsBlock = assetBody:match('"tags"%s*:%s*(%b[])')
    if tagsBlock then
        local inner = tagsBlock:sub(2, -2)
        for tagJson in inner:gmatch('(%b{})') do
            local tid    = tagJson:match('"id"%s*:%s*"([^"]+)"')
            local tvalue = tagJson:match('"value"%s*:%s*"([^"]+)"')
            if tid and tvalue then currentByName[tvalue] = tid end
        end
    end

    local desiredByName = {}
    for _, kw in ipairs(lrKeywords) do desiredByName[kw] = true end

    local toAddNames, toRemoveIds = {}, {}
    for name in pairs(desiredByName) do
        if not currentByName[name] then toAddNames[#toAddNames + 1] = name end
    end
    for name, tid in pairs(currentByName) do
        if not desiredByName[name] then toRemoveIds[#toRemoveIds + 1] = tid end
    end

    if #toAddNames == 0 and #toRemoveIds == 0 then
        return true, 'no tag changes', 0, 0
    end

    -- v0.9.2: per-tag resilience — one unresolvable tag must not drop the
    -- rest. Mirrors publishServiceProvider.lua's syncTags. Case-insensitive
    -- lookup (Immich tag uniqueness is case-insensitive) + refresh/retry on
    -- a 400 "already exists" + continue-on-failure.
    local failures = {}

    local function lookupTag(name)
        local id = globalTagCache[name]
        if id then return id end
        local lname = name:lower()
        for value, vid in pairs(globalTagCache) do
            if value:lower() == lname then return vid end
        end
        return nil
    end

    local refreshes = 0
    local function refreshCache()
        if refreshes >= 4 then return end
        refreshes = refreshes + 1
        local fresh = fetchAllTags(url, apiKey)
        if fresh then
            for k, v in pairs(fresh) do globalTagCache[k] = v end
        end
    end

    for _, name in ipairs(toAddNames) do
        local tagId = lookupTag(name)
        if not tagId then
            local newId, err = createTag(url, apiKey, name)
            if newId then
                globalTagCache[name] = newId
                tagId = newId
            elseif tostring(err):find('already exists', 1, true) then
                for attempt = 1, 3 do
                    refreshCache()
                    tagId = lookupTag(name)
                    if tagId then break end
                    LrTasks.sleep(1.0)
                end
                if not tagId then
                    failures[#failures + 1] = name
                    log(string.format('    tag sync: could not resolve %q after retries — skipping', name))
                end
            else
                failures[#failures + 1] = name
                log(string.format('    tag sync: create failed for %q (skipped): %s', name, tostring(err)))
            end
        end
        if tagId then
            local linkBody = '{"ids":["' .. remoteId .. '"]}'
            local lStatus, lBody =
                curlJson('PUT', url .. '/api/tags/' .. tagId .. '/assets', apiKey, linkBody)
            if lStatus ~= 200 and lStatus ~= 204 then
                failures[#failures + 1] = name
                log(string.format('    tag sync: link failed for %q (skipped): status=%d body=%s',
                    name, lStatus, tostring(lBody)))
            end
        end
    end

    for _, tid in ipairs(toRemoveIds) do
        local rmBody = '{"ids":["' .. remoteId .. '"]}'
        local dStatus, dBody =
            curlJson('DELETE', url .. '/api/tags/' .. tid .. '/assets', apiKey, rmBody)
        if dStatus ~= 200 and dStatus ~= 204 then
            log(string.format('    tag sync: unlink failed for tag=%s (skipped): status=%d body=%s',
                tid, dStatus, tostring(dBody)))
        end
    end

    if #failures > 0 then
        return false, string.format('linked %d/%d, could not resolve: %s',
            #toAddNames - #failures, #toAddNames, table.concat(failures, ', ')),
            #toAddNames - #failures, #toRemoveIds
    end
    return true, 'tag sync ok', #toAddNames, #toRemoveIds
end

local function patchMetadata(url, apiKey, remoteId, lrPhoto)
    local parts = {}
    local caption = lrPhoto:getFormattedMetadata('caption') or ''
    parts[#parts + 1] = '"description":' .. jsonString(caption)
    local gps = lrPhoto:getRawMetadata('gps')
    if gps and gps.latitude and gps.longitude then
        parts[#parts + 1] = '"latitude":'  .. tostring(gps.latitude)
        parts[#parts + 1] = '"longitude":' .. tostring(gps.longitude)
    end
    local dateCreated = lrPhoto:getRawMetadata('dateTimeOriginal')
    if dateCreated then
        parts[#parts + 1] = '"dateTimeOriginal":' .. jsonString(LrDate.timeToIsoDate(dateCreated))
    end
    local body = '{' .. table.concat(parts, ',') .. '}'
    local status, resp = curlJson('PUT', url .. '/api/assets/' .. remoteId, apiKey, body)
    if status == 200 or status == 204 then return true, nil end
    return false, string.format('PUT /api/assets/%s status=%d body=%s', remoteId, status, resp)
end

----------------------------------------------------------------------------
-- Main
----------------------------------------------------------------------------

-- v0.10.0 UPLOAD-ONLY upload helpers (ported from publishServiceProvider.lua,
-- adapted to explicit url/apiKey args). "Push Selected" now re-renders the
-- selected photos and re-uploads the bytes so Immich extracts the embedded
-- metadata (date/caption/GPS/keywords) — instead of the old metadata-only
-- PATCH + /api/tags sync, which each queued a SidecarWrite that wrote a bad
-- .xmp, corrupted dates to midnight, and dropped tags.
-- See publishServiceProvider.lua's toIso8601Utc for why: LrDate.timeToIsoDate
-- is date-only, and LrDate.timeToW3CDate's actual output on this LR version
-- omits the timezone designator its own docs promise (milliseconds instead) —
-- both fail Immich v3's stricter datetime validation. Convert via the
-- documented timeToPosixDate instead, format UTC ourselves, unambiguous.
local function toIso8601Utc(t)
    if not t then return nil end
    return os.date('!%Y-%m-%dT%H:%M:%SZ', LrDate.timeToPosixDate(t))
end

local function buildMultipart(jpegPath, deviceId, libraryId, lrPhoto)
    local stat = LrFileUtils.fileAttributes(jpegPath)
    local mtimeIso = toIso8601Utc(stat and stat.fileModificationDate or LrDate.currentTime())
    local createdAt = mtimeIso
    if lrPhoto then
        local captureTime = lrPhoto:getRawMetadata('dateTimeOriginal')
        if captureTime then createdAt = toIso8601Utc(captureTime) end
    end
    local filename = LrPathUtils.leafName(jpegPath)
    local fields = {
        { name = 'deviceAssetId',  value = filename },
        { name = 'deviceId',       value = deviceId or 'lr-immich' },
        { name = 'fileCreatedAt',  value = createdAt },
        { name = 'fileModifiedAt', value = mtimeIso },
        { name = 'isFavorite',     value = 'false' },
        { name = 'assetData',
          fileName    = filename,
          filePath    = jpegPath,
          contentType = 'image/jpeg' },
    }
    if libraryId and libraryId ~= '' then
        table.insert(fields, { name = 'libraryId', value = libraryId })
    end
    return fields
end

-- POST a new asset. Returns (uuid, errMsg).
local function uploadNewAsset(url, apiKey, deviceId, libraryId, jpegPath, lrPhoto)
    local headers = {
        { field = 'x-api-key', value = apiKey },
        { field = 'Accept',    value = 'application/json' },
    }
    local fields = buildMultipart(jpegPath, deviceId, libraryId, lrPhoto)
    local body, respHeaders = LrHttp.postMultipart(url .. '/api/assets', fields, headers)
    local status = respHeaders and respHeaders.status
    if status == 200 or status == 201 then
        local uuid = body and body:match('"id"%s*:%s*"([^"]+)"')
        if uuid then return uuid, nil end
        return nil, 'Upload HTTP ' .. tostring(status) .. ' but no asset id:\n' .. tostring(body)
    end
    return nil, 'Upload FAILED — HTTP ' .. tostring(status or '?') .. '\n' .. tostring(body or '')
end

-- PUT replace existing asset bytes (preserves UUID). Returns (true) or (false, err).
-- /api/assets/<id>/original REQUIRES multipart PUT — shell out to curl (LrHttp can't PUT multipart).
local function replaceAsset(url, apiKey, deviceId, jpegPath, remoteId, lrPhoto)
    local filename = LrPathUtils.leafName(jpegPath)
    local stat = LrFileUtils.fileAttributes(jpegPath)
    local mtimeIso = toIso8601Utc(stat and stat.fileModificationDate or LrDate.currentTime())
    local createdAt = mtimeIso
    if lrPhoto then
        local captureTime = lrPhoto:getRawMetadata('dateTimeOriginal')
        if captureTime then createdAt = toIso8601Utc(captureTime) end
    end
    deviceId = deviceId or 'lr-immich'
    local logPath = LrPathUtils.standardizePath('/tmp/lr-immich-curl.log')
    local cmd = table.concat({
        'curl', '-sS', '-f', '--max-time', '120',
        '-X', 'PUT',
        '-H', shellEscape('x-api-key: ' .. apiKey),
        '-F', shellEscape('assetData=@' .. jpegPath),
        '-F', shellEscape('deviceAssetId=lr-replace-' .. filename),
        '-F', shellEscape('deviceId='      .. deviceId),
        '-F', shellEscape('fileCreatedAt=' .. createdAt),
        '-F', shellEscape('fileModifiedAt='.. mtimeIso),
        shellEscape(url .. '/api/assets/' .. remoteId .. '/original'),
        '>', shellEscape(logPath), '2>&1',
    }, ' ')
    local rc = execResilient(cmd, 'replace ' .. remoteId)
    if rc == 0 then
        -- v0.10.1: parse the trashed-shadow id from the replace response
        -- ({"status":"replaced","id":"<shadowId>"}) for cleanup. Only on 'replaced'.
        local shadowId = nil
        local rf = io.open(logPath, 'r')
        if rf then
            local rbody = rf:read('*a') or ''; rf:close()
            if rbody:match('"status"%s*:%s*"replaced"') then
                shadowId = rbody:match('"id"%s*:%s*"([^"]+)"')
            end
        end
        return true, nil, shadowId
    end
    local detail = ''
    local f = io.open(logPath, 'r')
    if f then detail = f:read('*a') or ''; f:close() end
    return false, string.format('PUT /api/assets/%s/original failed (curl exit %d).\n%s',
        remoteId, rc, detail)
end

-- v0.10.1: purge the trashed shadow a REPLACE leaves behind (mirrors
-- publishServiceProvider.lua deleteShadow). GET-guard: force-delete ONLY if the
-- asset reports isTrashed=true, so a stale/mis-parsed id can't touch a live asset.
local function deleteShadow(url, apiKey, shadowId)
    if not shadowId or shadowId == '' then return end
    local gstatus, gbody = curlJson('GET', url .. '/api/assets/' .. shadowId, apiKey, nil)
    if gstatus ~= 200 then
        log('    shadow-cleanup: GET ' .. shadowId .. ' status=' .. tostring(gstatus) .. ' — skip')
        return
    end
    if not (gbody and gbody:match('"isTrashed"%s*:%s*true')) then
        log('    shadow-cleanup: ' .. shadowId .. ' not trashed — SKIP delete (safety guard)')
        return
    end
    local dstatus, dbody = curlJson('DELETE', url .. '/api/assets', apiKey,
        '{"ids":["' .. shadowId .. '"],"force":true}')
    if dstatus == 200 or dstatus == 204 then
        log('    shadow-cleanup: ✓ purged trashed shadow ' .. shadowId)
    else
        log('    shadow-cleanup: DELETE status=' .. tostring(dstatus) .. ' body=' .. tostring(dbody))
    end
end

-- Mirrors publishServiceProvider.lua's getServerMajorVersion — see that
-- file for the full rationale. nil (undetectable) means treat as pre-v3.
local function getServerMajorVersion(url, apiKey)
    if url == '' or not apiKey or apiKey == '' then return nil end
    local status, body = curlJson('GET', url .. '/api/server/about', apiKey, nil)
    if status ~= 200 or not body then return nil end
    local verStr = body:match('"version"%s*:%s*"v?(%d+)')
    return verStr and tonumber(verStr) or nil
end

-- Mirrors publishServiceProvider.lua's logUuidRemap — see that file for
-- the full rationale. Same JSON-Lines append-only sidecar, shared path (both
-- files write to the same uuid-remaps.jsonl regardless of which entry point
-- did the replace).
local REMAP_LOG_PATH = LrPathUtils.child(SIG_DIR, 'uuid-remaps.jsonl')
-- originalCreatedAt (optional): see publishServiceProvider.lua's logUuidRemap
-- for the full rationale (restores Immich's createdAt via a periodic
-- Postgres-write script, separating "Uploaded" from "Last Edited").
local function logUuidRemap(oldId, newId, originalCreatedAt)
    local f = io.open(REMAP_LOG_PATH, 'a')
    if not f then
        log('    ⚠ could not open uuid-remaps.jsonl for logging (old=' .. tostring(oldId) .. ' new=' .. tostring(newId) .. ')')
        return
    end
    f:write(string.format('{"oldId":%s,"newId":%s,"timestamp":%s,"originalCreatedAt":%s}\n',
        jsonString(oldId), jsonString(newId), jsonString(os.date('!%Y-%m-%dT%H:%M:%SZ')),
        originalCreatedAt and jsonString(originalCreatedAt) or 'null'))
    f:close()
end

-- Mirrors publishServiceProvider.lua's pushUuidRemapToDarkroom — see that
-- file for the full rationale (real-time fix for prints.json/albums.json
-- going stale on a v3 copy-based replace, since copyAsset has no idea those
-- files exist). This file has no existing Darkroom integration at all
-- (unlike publishServiceProvider.lua's title push) — this is net new here.
-- Best-effort: never fails the push.
local function pushUuidRemapToDarkroom(darkroomUrl, apiKey, oldId, newId, originalCreatedAt)
    local drUrl = normalizeUrl(darkroomUrl)
    if drUrl == '' then return end
    if not oldId or oldId == '' or not newId or newId == '' then return end
    if not apiKey or apiKey == '' then return end
    local body = '{"oldId":' .. jsonString(oldId) .. ',"newId":' .. jsonString(newId)
    if originalCreatedAt and originalCreatedAt ~= '' then
        body = body .. ',"originalCreatedAt":' .. jsonString(originalCreatedAt)
    end
    body = body .. '}'
    local status, resp = curlJson('POST', drUrl .. '/api/lr-uuid-remap', apiKey, body)
    if status == 200 or status == 204 then
        log(string.format('    ✓ darkroom uuid-remap push: old=%s new=%s resp=%s', oldId, newId, tostring(resp)))
    else
        log(string.format('    ⚠ darkroom uuid-remap push failed (best-effort): status=%d body=%s — will still be caught by the periodic reconciliation script',
            status or 0, tostring(resp)))
    end
end

-- Mirrors publishServiceProvider.lua's pushCacheBustToDarkroom. Called once
-- per service group after its rendition loop, not per-photo — see that
-- file for the full rationale (Darkroom's 5min full-sweep timeline cache
-- otherwise leaves a just-replaced photo out of Upload Date/Last Edited's
-- correct sort position until the TTL lapses).
local function pushCacheBustToDarkroom(darkroomUrl, apiKey)
    local drUrl = normalizeUrl(darkroomUrl)
    if drUrl == '' then return end
    if not apiKey or apiKey == '' then return end
    local status, resp = curlJson('POST', drUrl .. '/api/lr-cache-bust', apiKey, '{}')
    if status == 200 or status == 204 then
        log('  ✓ darkroom cache-bust push')
    else
        log(string.format('  ⚠ darkroom cache-bust push failed (best-effort): status=%d body=%s',
            status or 0, tostring(resp)))
    end
end

-- Mirrors publishServiceProvider.lua's replaceViaCopy (see that file for
-- the full rationale + verification notes). Same 3-step dance: upload-new,
-- PUT /assets/copy, delete-old. Returns (newId, nil) or (nil, err).
local function replaceViaCopy(url, apiKey, deviceId, libraryId, jpegPath, oldRemoteId, lrPhoto)
    -- Step 0: capture the old asset's createdAt before it's gone. See
    -- publishServiceProvider.lua's replaceViaCopy for the full rationale.
    local origCreatedAt = nil
    do
        local gstatus, gbody = curlJson('GET', url .. '/api/assets/' .. oldRemoteId, apiKey, nil)
        if gstatus == 200 and gbody then
            origCreatedAt = gbody:match('"createdAt"%s*:%s*"([^"]+)"')
        end
    end

    local newId, uerr = uploadNewAsset(url, apiKey, deviceId, libraryId, jpegPath, lrPhoto)
    if not newId then
        return nil, 'replaceViaCopy: upload step failed: ' .. tostring(uerr)
    end

    local copyBody = '{"sourceId":' .. jsonString(oldRemoteId) .. ',"targetId":' .. jsonString(newId) .. '}'
    local copyStatus, copyResp = curlJson('PUT', url .. '/api/assets/copy', apiKey, copyBody)
    if copyStatus ~= 204 then
        -- v0.16.1: roll back the new upload (same as publishServiceProvider.lua). Before this, a failed copy
        -- left newId live with no LR record pointing at it, so the retry
        -- produced a second new asset and newId stayed behind as a visible
        -- duplicate (2026-11-02, 2026-11-01_003_mamiya7: copyAsset got
        -- "HTTP 0: The network connection was lost"). Trashing it is safe
        -- whatever the copy actually did server-side: copyAsset only adds
        -- to the target and never takes anything off the source, and LR's
        -- remoteId still points at oldRemoteId, which is untouched. Trash
        -- (force=false), not a hard delete, so it stays recoverable.
        local rbBody = '{"ids":[' .. jsonString(newId) .. '],"force":false}'
        local rbStatus, rbResp = curlJson('DELETE', url .. '/api/assets', apiKey, rbBody)
        local rbNote
        if rbStatus == 200 or rbStatus == 204 then
            rbNote = 'new upload ' .. newId .. ' trashed (rolled back); old untouched, retry publish'
        else
            rbNote = string.format('ROLLBACK ALSO FAILED (HTTP %s: %s) — new upload %s is a live orphan, trash it by hand; old untouched',
                tostring(rbStatus), tostring(rbResp), newId)
        end
        return nil, string.format(
            'replaceViaCopy: copyAsset FAILED (old=%s new=%s) HTTP %s: %s — %s',
            oldRemoteId, newId, tostring(copyStatus), tostring(copyResp), rbNote)
    end

    logUuidRemap(oldRemoteId, newId, origCreatedAt)

    local delBody = '{"ids":[' .. jsonString(oldRemoteId) .. '],"force":true}'
    local delStatus, delResp = curlJson('DELETE', url .. '/api/assets', apiKey, delBody)
    if delStatus ~= 200 and delStatus ~= 204 then
        log(string.format('    ⚠ replaceViaCopy: delete-old failed (old=%s) HTTP %s: %s — new asset %s is fine, old needs manual trash',
            oldRemoteId, tostring(delStatus), tostring(delResp), newId))
    end

    return newId, nil, origCreatedAt
end

----------------------------------------------------------------------------
-- v0.16.2: the rendered JPEGs go to a folder of this push's own in the Mac's
-- temp area. Before, the session took the publish service's settings as they
-- were, with no destination, and LR fell back to ~/Desktop/Untitled Export:
-- the JPEGs piled up there, and a second push stopped on "files already
-- exist". Each JPEG is deleted once Immich has answered for it, and the
-- folder when the push ends, however it ends (see the cleanup handler).
--
-- Everything deleted here is checked by isInPushDir first: it must be inside
-- the temp area, in a folder named PUSH_DIR_PREFIX..., never anywhere else.
----------------------------------------------------------------------------
local PUSH_DIR_PREFIX = 'lr-immich-push-'
local STALE_PUSH_DIR_SECONDS = 3600

local function tempRoot()
    return (LrPathUtils.getStandardFilePath('temp'):gsub('/+$', ''))
end

local function isPushDir(path)
    return type(path) == 'string'
        and LrPathUtils.parent(path) == tempRoot()
        and LrPathUtils.leafName(path):sub(1, #PUSH_DIR_PREFIX) == PUSH_DIR_PREFIX
end

local function isInPushDir(path, dir)
    return isPushDir(dir) and type(path) == 'string'
        and path:sub(1, #dir + 1) == dir .. '/'
        and not path:find('/../', 1, true)
end

-- No yielding calls in here: it runs from a context cleanup handler.
local function removePushDir(dir)
    if not isPushDir(dir) then
        log('  ⚠ temp cleanup: refused, not a push folder: ' .. tostring(dir))
        return false
    end
    if not LrFileUtils.exists(dir) then return true end
    local function empty(folder)
        local entries = {}
        for path in LrFileUtils.directoryEntries(folder) do entries[#entries + 1] = path end
        for _, path in ipairs(entries) do
            if isInPushDir(path, dir) then
                if LrFileUtils.exists(path) == 'directory' then empty(path) end
                LrFileUtils.delete(path)
            end
        end
    end
    empty(dir)
    LrFileUtils.delete(dir)
    if LrFileUtils.exists(dir) then
        log('  ⚠ temp cleanup: could not remove ' .. dir .. ' (the next push tries again)')
        return false
    end
    return true
end

-- Folders a crashed push left. Only ones untouched for an hour: a folder's
-- date moves with every JPEG written or deleted, so a push still running in
-- another task is never taken for a leftover.
local function sweepStalePushDirs()
    local stale = {}
    for path in LrFileUtils.directoryEntries(tempRoot()) do
        if isPushDir(path) then
            local attrs = LrFileUtils.fileAttributes(path)
            local modified = attrs and attrs.fileModificationDate
            if modified and LrDate.currentTime() - modified > STALE_PUSH_DIR_SECONDS then
                stale[#stale + 1] = path
            end
        end
    end
    for _, path in ipairs(stale) do
        if removePushDir(path) then log('  temp cleanup: removed leftover ' .. path) end
    end
end

-- Returns the new folder, or nil if it couldn't be made.
local function createPushDir()
    local base = LrPathUtils.child(tempRoot(),
        PUSH_DIR_PREFIX .. os.date('%Y%m%d-%H%M%S'))
    local dir, n = base, 1
    while LrFileUtils.exists(dir) do
        n = n + 1
        dir = base .. '-' .. n
    end
    LrFileUtils.createAllDirectories(dir)
    if LrFileUtils.exists(dir) ~= 'directory' then return nil end
    return dir
end

-- The service's own export settings, sent to `folder` instead. A copy: the
-- service's settings are left alone.
--
-- getPublishSettings() returns one of LR's property tables, which reads
-- normally by key but shows pairs() little or nothing (2026-12-30: the first
-- version of this copy came out empty). Its values are under "< contents >",
-- and LR's own way to list them is its :pairs() method. Each way is tried, and
-- a copy is used only if it has what decides the server and the JPEG.
local function copySettings(props)
    local mustMatch = { 'immichBaseUrl', 'LR_format', 'LR_jpeg_quality' }
    local ways = {
        { 'pairs',      function(put) for k, v in pairs(props) do put(k, v) end end },
        { 'contents',   function(put) for k, v in pairs(props['< contents >']) do put(k, v) end end },
        { 'own pairs',  function(put) for k, v in props:pairs() do put(k, v) end end },
    }
    for _, way in ipairs(ways) do
        local copy, count = {}, 0
        local ok = pcall(way[2], function(k, v) copy[k] = v; count = count + 1 end)
        for _, key in ipairs(mustMatch) do
            if copy[key] == nil or copy[key] ~= props[key] then ok = false end
        end
        log(string.format('  export settings by %s: %d values%s', way[1], count,
            ok and '' or ' — incomplete'))
        if ok then return copy end
    end
    -- LR's defaults would decide the quality, size and metadata: stop
    -- rather than upload that.
    error('lr-immich: could not read the export settings; nothing was pushed')
end

local function settingsForFolder(props, folder)
    local settings = copySettings(props)
    settings.LR_export_destinationType       = 'specificFolder'
    settings.LR_export_destinationPathPrefix = folder
    settings.LR_export_destinationPathSuffix = ''
    settings.LR_export_useSubfolder          = false
    settings.LR_collisionHandling            = 'overwrite'
    settings.LR_reimportExportedPhoto        = false
    settings.LR_export_postProcessing        = 'doNothing'
    return settings
end

local function pushSelected()
    LrFunctionContext.callWithContext('pushSelected', function(context)
        LrDialogs.attachErrorDialogToFunctionContext(context)  -- an error stops the push: say so
        local catalog = LrApplication.activeCatalog()
        local selected = catalog:getTargetPhotos() or {}
        if #selected == 0 then
            LrDialogs.message('Push to Immich', 'No photos selected.', 'info')
            return
        end

        log('---- pushSelected START ----')
        log(string.format('  selected count: %d', #selected))

        local services = catalog:getPublishServices(PLUGIN_ID) or {}
        if #services == 0 then
            LrDialogs.message('Push to Immich',
                'No Immich publish service configured.', 'critical')
            return
        end

        -- photoId → {remoteId, collectionId, service, props, url, apiKey,
        -- deviceId, libraryId} across ALL lr-immich publish services, not
        -- just the first one. FIXED 2026-07-08: this used to hardcode
        -- services[1], which silently checked only ONE service — if a
        -- selected photo was published under a DIFFERENT lr-immich service
        -- (e.g. a throwaway/test service alongside the real production
        -- one), it was misreported as "not yet published" even though it
        -- was. Each service can point at a different server with different
        -- credentials/export settings, so each entry carries its own.
        -- First service/collection to claim a photoId wins (same tie-break
        -- the single-service code already used within one service).
        local entryByPhotoId = {}
        local lookupCount = 0
        for _, svc in ipairs(services) do
            local svcProps = svc:getPublishSettings()
            local svcUrl = normalizeUrl(svcProps.immichBaseUrl)
            local svcApiKey = LrPasswords.retrieve(passwordKeyFor(svcUrl))
            if svcUrl ~= '' and svcApiKey and svcApiKey ~= '' then
                for _, coll in ipairs(svc:getChildCollections() or {}) do
                    local hasGetPP = (type(coll.getPublishedPhotos) == 'function')
                    if hasGetPP then
                        local pp = coll:getPublishedPhotos() or {}
                        local cid = coll.localIdentifier
                        for _, p in ipairs(pp) do
                            local lp = p:getPhoto()
                            local rid = p:getRemoteId()
                            if lp and rid and not entryByPhotoId[lp.localIdentifier] then
                                entryByPhotoId[lp.localIdentifier] = {
                                    remoteId = rid, collectionId = cid,
                                    service = svc, props = svcProps,
                                    url = svcUrl, apiKey = svcApiKey,
                                    deviceId = svcProps.immichDeviceId,
                                    libraryId = svcProps.immichLibraryId,
                                }
                                lookupCount = lookupCount + 1
                            end
                        end
                    end
                end
            end
        end
        log(string.format('  built lookup of %d published photos across %d service(s)', lookupCount, #services))

        -- v0.10.0 UPLOAD-ONLY: only photos already published to Immich (have a
        -- remoteId) get re-rendered + re-uploaded here. Unpublished ones are
        -- skipped — use regular Publish to send them new.
        local stats = {
            replaced             = 0,
            skipped_unpublished  = 0,
            failed               = 0,
        }
        local clearedEntries = {}

        local toRender = {}
        for _, photo in ipairs(selected) do
            if entryByPhotoId[photo.localIdentifier] then
                toRender[#toRender + 1] = photo
            else
                local fileName = photo:getFormattedMetadata('fileName') or '?'
                log(string.format('  %s: SKIP — not yet published to Immich', fileName))
                stats.skipped_unpublished = stats.skipped_unpublished + 1
            end
        end

        if #toRender == 0 then
            LrDialogs.message('Push to Immich',
                'None of the selected photos are published to Immich yet.\nUse regular Publish to send them.', 'info')
            return
        end

        -- Group by owning service — export settings (JPEG quality/size/etc.)
        -- and server credentials are per-service, so each group needs its
        -- own LrExportSession and its own server-version detection. Keyed
        -- by the service object itself (valid as a Lua table key; avoids
        -- depending on an unconfirmed .localIdentifier on service objects).
        -- v0.16.2: photos whose JPEGs would share a name (a frame's .psd and
        -- .tif, virtual copies) go in separate groups, each with a folder of
        -- its own, so neither overwrites the other before it is uploaded.
        local groupsBySvc, groupOrder = {}, {}
        for _, photo in ipairs(toRender) do
            local entry = entryByPhotoId[photo.localIdentifier]
            local svc = entry.service
            local name = LrPathUtils.removeExtension(
                photo:getFormattedMetadata('fileName') or ''):lower()
            groupsBySvc[svc] = groupsBySvc[svc] or {}
            local group = nil
            for _, g in ipairs(groupsBySvc[svc]) do
                if not g.names[name] then group = g; break end
            end
            if not group then
                group = { entry = entry, photos = {}, names = {} }
                table.insert(groupsBySvc[svc], group)
                groupOrder[#groupOrder + 1] = group
            end
            group.names[name] = true
            table.insert(group.photos, photo)
        end

        sweepStalePushDirs()
        local pushDir = createPushDir()
        if not pushDir then
            log('  ✗ could not make a temp folder in ' .. tempRoot() .. ' — nothing pushed')
            LrDialogs.message('Push to Immich',
                'Could not make a temporary folder for the JPEGs. Nothing was pushed.', 'critical')
            return
        end
        log('  temp folder: ' .. pushDir)
        -- Runs when this context ends: finished, canceled or stopped by an error.
        context:addCleanupHandler(function()
            if removePushDir(pushDir) then log('  temp folder removed') end
        end)

        local progress = LrProgressScope {
            title = string.format('Re-publishing %d photo%s to Immich',
                #toRender, #toRender == 1 and '' or 's'),
            functionContext = context,
        }

        -- Re-render the selected photos through the SAME export settings as
        -- their OWNING publish service, then re-upload the bytes via
        -- REPLACE. Immich extracts the embedded metadata (date/caption/GPS/
        -- keywords) on upload with ZERO sidecar writes. This is what makes
        -- "Push Selected" honor develop changes too (the old path skipped them).
        local doneCount = 0
        for groupIndex, group in ipairs(groupOrder) do
            local gUrl, gApiKey = group.entry.url, group.entry.apiKey
            local gDeviceId, gLibraryId = group.entry.deviceId, group.entry.libraryId
            local groupReplaced = 0

            -- Detect server major version once per service group — see
            -- publishServiceProvider.lua's getServerMajorVersion for full
            -- rationale. nil (undetectable) is treated as pre-v3.
            local serverMajor = getServerMajorVersion(gUrl, gApiKey)
            log(string.format('  [%s] server version detected: %s%s', gUrl, tostring(serverMajor),
                serverMajor and serverMajor >= 3 and ' — using v3 copy-based replace' or ' — using legacy PUT /original replace'))

            local groupDir = LrPathUtils.child(pushDir, tostring(groupIndex))
            LrFileUtils.createAllDirectories(groupDir)
            local exportSession = LrExportSession {
                photosToExport = group.photos,
                exportSettings = settingsForFolder(group.entry.props, groupDir),
            }

            for _, rendition in exportSession:renditions() do
                if progress:isCanceled() then break end
                doneCount = doneCount + 1
                progress:setPortionComplete(doneCount - 1, #toRender)

                local success, pathOrMsg = rendition:waitForRender()
                local photo    = rendition.photo
                local pid      = photo and photo.localIdentifier
                local entry    = pid and entryByPhotoId[pid]
                local fileName = photo and photo:getFormattedMetadata('fileName') or '?'

                if not success then
                    log(string.format('  %s: render FAILED: %s', fileName, tostring(pathOrMsg)))
                    stats.failed = stats.failed + 1
                elseif entry then
                    if serverMajor and serverMajor >= 3 then
                        -- v3: PUT /assets/{id}/original is gone — upload-new +
                        -- copyAsset + delete-old (replaceViaCopy). The UUID
                        -- CHANGES, so the catalog's remoteId needs an explicit
                        -- rewrite below (this file has no rendition:recordPublishedPhotoId
                        -- equivalent — see the batched-SQL section).
                        log(string.format('  %s: REPLACE (v3 copy-based, old=%s)', fileName, entry.remoteId))
                        local newId, err, origCreatedAt = replaceViaCopy(gUrl, gApiKey, gDeviceId, gLibraryId, pathOrMsg, entry.remoteId, photo)
                        if newId then
                            log('    ✓ replace-via-copy succeeded: new=' .. newId)
                            pushUuidRemapToDarkroom(entry.props.darkroomBaseUrl, gApiKey, entry.remoteId, newId, origCreatedAt)
                            stats.replaced = stats.replaced + 1
                            groupReplaced = groupReplaced + 1
                            clearedEntries[#clearedEntries + 1] = {
                                photoId = pid, collectionId = entry.collectionId,
                                newRemoteId = newId, newUrl = gUrl .. '/photos/' .. newId,
                            }
                        else
                            log('    ✗ replace-via-copy failed: ' .. tostring(err))
                            stats.failed = stats.failed + 1
                        end
                    else
                        log(string.format('  %s: REPLACE → PUT /api/assets/%s/original', fileName, entry.remoteId))
                        local ok, err, shadowId = replaceAsset(gUrl, gApiKey, gDeviceId, pathOrMsg, entry.remoteId, photo)
                        if ok then
                            log('    ✓ re-uploaded (Immich will re-extract embedded metadata)')
                            deleteShadow(gUrl, gApiKey, shadowId)  -- v0.10.1: purge the trashed copy
                            stats.replaced = stats.replaced + 1
                            groupReplaced = groupReplaced + 1
                            clearedEntries[#clearedEntries + 1] = {
                                photoId = pid, collectionId = entry.collectionId,
                            }
                        else
                            log('    ✗ replace failed: ' .. tostring(err))
                            stats.failed = stats.failed + 1
                        end
                    end
                end

                -- Immich has answered (or the photo failed): its JPEG is done
                -- with either way, as the next push renders it again.
                if success then
                    if isInPushDir(pathOrMsg, pushDir) then
                        LrFileUtils.delete(pathOrMsg)
                    else
                        log('    ⚠ rendered outside the temp folder, left there: ' .. tostring(pathOrMsg))
                    end
                end

                progress:setPortionComplete(doneCount, #toRender)
            end

            if groupReplaced > 0 then
                pushCacheBustToDarkroom(group.entry.props.darkroomBaseUrl, gApiKey)
            end
        end

        -- Batched flag-clear (one sqlite3 invocation, grouped by collection),
        -- PLUS per-photo remoteId/url rewrites for any v3 copy-based replaces.
        -- v0.10.2: DEFERRED via async task — see publishServiceProvider.lua.
        -- Running the sqlite3 COMMIT synchronously here advanced the catalog
        -- WAL while LR held a read-snapshot, poisoning it → LR writes failed
        -- with SQLITE_BUSY_SNAPSHOT (error 517, "database is locked"). The 3s
        -- sleep lets LR settle so our write lands after LR's, not inside it.
        --
        -- The remoteId rewrite (added for v3 support, 2026-07-08) is an
        -- UPDATE to a row LR itself created via a normal publish — NOT a raw
        -- INSERT of a fabricated row, which is what corrupted the catalog on
        -- 2026-05-26 (see lr-catalog-no-hand-edit-publish-rows memory). Same
        -- risk class as the photoNeedsUpdating flag-clear this file has done
        -- safely since v0.6.1, just a different column. Scoped by
        -- collection+photo, same as the flag-clear, so it can only ever
        -- touch a row this exact publish run just replaced.
        if #clearedEntries > 0 then
            local catalogPath = catalog:getPath()
            if catalogPath then
                -- SQL string-literal escape (doubled single quotes) — distinct
                -- from shellEscape, which is for shell-arg quoting. remoteId
                -- is a server-issued UUID and url is our own construction, so
                -- neither should ever contain a quote, but embed defensively.
                local function sqlString(s)
                    return "'" .. tostring(s):gsub("'", "''") .. "'"
                end

                local legacy, remapped = {}, {}
                for _, e in ipairs(clearedEntries) do
                    if e.newRemoteId then remapped[#remapped + 1] = e
                    else legacy[#legacy + 1] = e end
                end

                local byColl = {}
                for _, e in ipairs(legacy) do
                    byColl[e.collectionId] = byColl[e.collectionId] or {}
                    table.insert(byColl[e.collectionId], e.photoId)
                end
                -- v0.12.4: SELECT changes() after every UPDATE, output
                -- redirected to a temp file, summed and compared against
                -- the expected total. Mirrors publishServiceProvider.lua's
                -- same fix — see that file for the full rationale (a
                -- giant single-batch flag-clear silently missed rows while
                -- still reporting rc=0 on 2026-07-06, invisible for days).
                local sqlParts = { 'BEGIN IMMEDIATE;' }
                for cid, pids in pairs(byColl) do
                    sqlParts[#sqlParts + 1] = string.format(
                        ' UPDATE AgRemotePhoto SET photoNeedsUpdating = 0' ..
                        ' WHERE collection = %d AND photo IN (%s);' ..
                        ' SELECT changes();',
                        cid, table.concat(pids, ','))
                end
                for _, e in ipairs(remapped) do
                    sqlParts[#sqlParts + 1] = string.format(
                        ' UPDATE AgRemotePhoto SET remoteId = %s, url = %s, photoNeedsUpdating = 0' ..
                        ' WHERE collection = %d AND photo = %d;' ..
                        ' SELECT changes();',
                        sqlString(e.newRemoteId), sqlString(e.newUrl), e.collectionId, e.photoId)
                end
                sqlParts[#sqlParts + 1] = ' COMMIT;'

                local changesPath = os.tmpname()
                local cmd = string.format(
                    '/usr/bin/sqlite3 -cmd %s %s %s > %s 2>&1',
                    shellEscape('.timeout 30000'),
                    shellEscape(catalogPath),
                    shellEscape(table.concat(sqlParts)),
                    shellEscape(changesPath))
                local nEntries = #clearedEntries
                local nc = 0; for _ in pairs(byColl) do nc = nc + 1 end
                LrTasks.startAsyncTask(function()
                    LrTasks.sleep(3)  -- let LR commit + go idle before we write
                    local rc = execResilient(cmd, 'flag-clear-deferred')
                    local actual = nil
                    if rc == 0 then
                        local f = io.open(changesPath, 'r')
                        if f then
                            local content = f:read('*a') or ''
                            f:close()
                            actual = 0
                            for n in content:gmatch('(%d+)') do actual = actual + tonumber(n) end
                        end
                        if actual and actual ~= nEntries then
                            log(string.format(
                                '  ⚠ flag-clear ROW COUNT MISMATCH: expected %d, sqlite3 actually updated %d — %d flag(s)/remap(s) may not have applied',
                                nEntries, actual, nEntries - actual))
                        end
                    end
                    -- v0.12.5: os.remove doesn't exist in LR's sandboxed
                    -- Lua — see publishServiceProvider.lua for the crash
                    -- this caused live. Shell out instead.
                    LrTasks.execute('/bin/rm -f ' .. shellEscape(changesPath))
                    log(string.format('  deferred flag-clear: %d photo(s) across %d collection(s), %d remoteId remap(s), rc=%d%s',
                        #legacy, nc, #remapped, rc, actual and (', verified=' .. actual) or ''))
                end)
                log(string.format('  flag-clear/remap scheduled (deferred, 3s): %d legacy across %d collection(s), %d remapped',
                    #legacy, nc, #remapped))
            end
        end

        progress:done()

        log(string.format(
            '  ---- pushSelected DONE: %d re-uploaded, %d unpublished(skipped), %d failed ----',
            stats.replaced, stats.skipped_unpublished, stats.failed))

        LrDialogs.message(
            'Push to Immich complete',
            string.format(
                '%d re-uploaded (Immich re-extracts embedded date/caption/keywords).\n%d skipped (not yet published — use regular Publish).\n%d failed.\n\nNote: photo(s) may still appear in "Modified Photos to Re-Publish" until you restart LR or switch collections — that\'s LR UI caching, not a real status.',
                stats.replaced, stats.skipped_unpublished, stats.failed),
            'info')
    end)
end

LrTasks.startAsyncTask(pushSelected)
