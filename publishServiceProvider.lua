--[[----------------------------------------------------------------------------
publishServiceProvider.lua — Immich publish service

Status:
  Task #26 — scaffold ........................................ done
  Task #27 — narrow metadataThatTriggersRepublish ............ done
  Task #29 — connection settings UI + Immich auth ............ done
  Task #28 — processRenderedPhotos (full-upload routing) ..... done
  Task #31 — metadata-only API routing ....................... DEFERRED
------------------------------------------------------------------------------]]

local LrView          = import 'LrView'
local LrTasks         = import 'LrTasks'
local LrHttp          = import 'LrHttp'
local LrDialogs       = import 'LrDialogs'
local LrPasswords     = import 'LrPasswords'
local LrPathUtils     = import 'LrPathUtils'
local LrFileUtils     = import 'LrFileUtils'
local LrDate          = import 'LrDate'
local LrApplication   = import 'LrApplication'

-- Single append-mode log at /tmp/lr-immich.log so every decision the plugin
-- makes is visible across publish sessions. `tail -f /tmp/lr-immich.log` to watch.
local LOG_PATH = '/tmp/lr-immich.log'
local function log(msg)
    local f = io.open(LOG_PATH, 'a')
    if f then
        f:write(os.date('%Y-%m-%d %H:%M:%S') .. ' [v0.16.2-diag] ' .. tostring(msg) .. '\n')
        f:close()
    end
end
log('---- plugin module loaded ----')

local provider = {}

provider.supportsIncrementalPublish = 'only'

-- Plugin icon — Darkroom Log's "DR" film-reel mark. Shows next to
-- "Immich (lr-immich)" in the Publish Services panel header.
provider.small_icon = 'darkroom-icon.png'

-- IMPORTANT: immichApiKey is NOT in exportPresetFields. That's deliberate.
-- LR persists every declared exportPresetField as plaintext to
-- AgLibraryPublishedCollectionContent. Declaring immichApiKey there leaks the
-- API key into the catalog SQLite file. Instead we keep the key only in the
-- macOS keychain via LrPasswords (indexed by immichBaseUrl) and load it into
-- propertyTable at dialog-open time. The UI binds to that ephemeral
-- propertyTable.immichApiKey field, which never gets written to the catalog
-- because LR's persistence is scoped to exportPresetFields.
provider.exportPresetFields = {
    { key = 'immichBaseUrl',   default = '' },
    { key = 'immichLibraryId', default = '' },
    { key = 'immichDeviceId',  default = 'lr-immich' },
    { key = 'darkroomBaseUrl', default = '' },
}

provider.hideSections = {
    'exportLocation',
    'fileNaming',
    'video',
    'watermarking',
}

----------------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------------

local function normalizeUrl(url)
    if not url then return '' end
    return (url:gsub('/+$', ''))
end

local function passwordKeyFor(url)
    return 'lr-immich:' .. normalizeUrl(url)
end

local function getApiKey(publishSettings)
    -- Always read from the keychain. The propertyTable at publish time
    -- does NOT contain immichApiKey because we don't declare it in
    -- exportPresetFields (catalog-leak avoidance). Only the dialog's
    -- live propertyTable holds it temporarily, and that's not what
    -- processRenderedPhotos receives.
    local url = publishSettings.immichBaseUrl
    if not url or url == '' then return nil end
    return LrPasswords.retrieve(passwordKeyFor(url))
end

----------------------------------------------------------------------------
-- Task #27: narrow trigger blob
----------------------------------------------------------------------------
function provider.metadataThatTriggersRepublish(publishSettings)
    -- v0.13.0: gps/gpsAltitude removed as triggers. EXIF GPS is stored as
    -- DMS rational fractions, so every export round-trip loses precision
    -- below ~6 decimal places versus the catalog's full double-precision
    -- master value. LR appeared to compare against that lossy round-tripped
    -- value, so any GPS-tagged photo re-flagged as "Modified" on every
    -- single publish, forever — confirmed live 2026-07-13 by catching two
    -- freshly-republished photos immediately re-flagging, both showing
    -- Immich's stored lat/lon as exactly the catalog value rounded to 6dp.
    -- GPS still rides inside every exported JPEG on every publish (upload,
    -- or triggered by any other field below) — this only stops a GPS-only
    -- delta from auto-queuing a republish by itself. A deliberate GPS-only
    -- correction can still be pushed manually via pushSelected.lua.
    return {
        default     = false,
        keywords    = true,
        caption     = true,
        title       = true,
        gps         = false,
        gpsAltitude = false,
        dateCreated = true,
    }
end

----------------------------------------------------------------------------
-- Task #29: settings UI
----------------------------------------------------------------------------

local function testConnection(url, apiKey)
    LrTasks.startAsyncTask(function()
        url = normalizeUrl(url)
        if url == '' then
            LrDialogs.message('Immich', 'Set Server URL first.')
            return
        end
        if not apiKey or apiKey == '' then
            LrDialogs.message('Immich', 'Set API Key first.')
            return
        end
        local headers = { { field = 'x-api-key', value = apiKey } }
        local body, respHeaders = LrHttp.get(url .. '/api/server/about', headers, 10)
        local status = respHeaders and respHeaders.status
        if status == 200 then
            LrDialogs.message('Immich connection OK', body or '(empty body)')
        elseif status == 401 or status == 403 then
            LrDialogs.message('Immich auth FAILED',
                'HTTP ' .. tostring(status) .. ' — check the API key.\n\n' .. tostring(body or ''))
        else
            LrDialogs.message('Immich connection FAILED',
                'HTTP ' .. tostring(status or 'unknown') .. '\n\n' .. tostring(body or ''))
        end
    end)
end

function provider.sectionsForTopOfDialog(f, propertyTable)
    return {
        {
            title = 'Immich Connection',
            synopsis = function(props) return normalizeUrl(props.immichBaseUrl) end,

            f:row {
                spacing = f:label_spacing(),
                f:static_text { title = 'Server URL:', alignment = 'right', width = 100 },
                f:edit_field {
                    value = LrView.bind 'immichBaseUrl',
                    width_in_chars = 40,
                    placeholder_string = 'https://immich.example.com',
                    immediate = true,
                },
            },

            f:row {
                spacing = f:label_spacing(),
                f:static_text { title = 'API Key:', alignment = 'right', width = 100 },
                f:edit_field {
                    value = LrView.bind 'immichApiKey',
                    width_in_chars = 40,
                    placeholder_string = '(stored in keychain — not in catalog)',
                    immediate = true,
                },
            },

            f:row {
                spacing = f:label_spacing(),
                f:static_text { title = 'Library ID:', alignment = 'right', width = 100 },
                f:edit_field {
                    value = LrView.bind 'immichLibraryId',
                    width_in_chars = 40,
                    placeholder_string = '(optional — leave blank for default)',
                    immediate = true,
                },
            },

            f:row {
                spacing = f:label_spacing(),
                f:static_text { title = 'Darkroom URL:', alignment = 'right', width = 100 },
                f:edit_field {
                    value = LrView.bind 'darkroomBaseUrl',
                    width_in_chars = 40,
                    placeholder_string = 'https://your-darkroom.example.com  (optional — for title sync)',
                    immediate = true,
                },
            },

            f:row {
                spacing = f:label_spacing(),
                f:static_text { title = '', width = 100 },
                f:push_button {
                    title = 'Test Connection',
                    action = function()
                        testConnection(propertyTable.immichBaseUrl, propertyTable.immichApiKey)
                    end,
                },
            },
        },
    }
end

-- Populate the UI's immichApiKey field from the keychain at dialog-open.
-- This is the ONLY place propertyTable.immichApiKey gets set. It exists
-- in the propertyTable for the duration of the dialog (so the UI can
-- bind/display it), but is NOT in exportPresetFields, so LR won't
-- persist it to the catalog when the user clicks Save.
function provider.startDialog(propertyTable)
    local url = propertyTable.immichBaseUrl
    propertyTable.immichApiKey = ''
    if url and url ~= '' then
        propertyTable.immichApiKey = LrPasswords.retrieve(passwordKeyFor(url)) or ''
    end
end

-- On Save, write the (possibly edited) API key to the keychain.
function provider.endDialog(propertyTable, why)
    if why == 'ok' then
        local url = propertyTable.immichBaseUrl
        if url and url ~= '' then
            LrPasswords.store(passwordKeyFor(url), propertyTable.immichApiKey or '')
        end
    end
    -- Belt-and-suspenders: blank the propertyTable field even though LR
    -- shouldn't be persisting it (not in exportPresetFields).
    propertyTable.immichApiKey = ''
end

----------------------------------------------------------------------------
-- Task #28: full-upload routing
----------------------------------------------------------------------------

-- Build an unambiguous UTC ISO 8601 datetime string (e.g.
-- "2026-07-07T19:00:00Z") from an LR "Cocoa" timestamp (seconds since
-- 2001-01-01 UTC, what LrFileUtils/getRawMetadata('dateTimeOriginal')/
-- LrDate.currentTime() all return). Immich's fileCreatedAt/fileModifiedAt
-- require a full ISO 8601 datetime with a timezone designator; found via
-- throwaway-instance testing 2026-07-07 that:
--   1. LrDate.timeToIsoDate returns DATE ONLY (no time) — always wrong here.
--   2. LrDate.timeToW3CDate's SDK docs promise an offset (e.g.
--      "2007-10-06T12:54:39-07:00") but the actual observed output on this
--      LR version was "2026-07-07T19:00:00.000" — milliseconds, NO offset,
--      which fails Immich v3's stricter Zod validation (v2.7.5 silently
--      accepted it). Rather than guess at that drifted/undocumented
--      behavior, convert to a real Unix epoch via the documented
--      LrDate.timeToPosixDate and format as UTC ourselves — unambiguous,
--      no hidden-offset risk (getting this wrong silently shifts capture
--      times, which is the exact class of corruption this plugin has been
--      burned by before — see lr-immich-real-fix-needed memory).
local function toIso8601Utc(t)
    if not t then return nil end
    return os.date('!%Y-%m-%dT%H:%M:%SZ', LrDate.timeToPosixDate(t))
end

-- Build the multipart body LR's HTTP layer wants for an Immich asset
-- upload. Immich expects fields:
--   * assetData       (binary file)
--   * deviceAssetId   (unique string per device — we use originalFilename)
--   * deviceId        (string)
--   * fileCreatedAt   (ISO datetime)
--   * fileModifiedAt  (ISO datetime)
--   * isFavorite      (bool)
--   * libraryId       (UUID, optional)
local function buildMultipart(jpegPath, deviceId, libraryId, lrPhoto)
    local stat = LrFileUtils.fileAttributes(jpegPath)
    local mtimeIso = toIso8601Utc(stat and stat.fileModificationDate or LrDate.currentTime())
    local createdAt = mtimeIso
    if lrPhoto then
        local captureTime = lrPhoto:getRawMetadata('dateTimeOriginal')
        if captureTime then
            createdAt = toIso8601Utc(captureTime)
        end
    end

    local filename = LrPathUtils.leafName(jpegPath)
    log('    [diag] fileCreatedAt=' .. tostring(createdAt) .. ' fileModifiedAt=' .. tostring(mtimeIso))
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

-- Post a new asset to Immich. Returns (uuid, errMsg).
local function uploadNew(publishSettings, jpegPath, lrPhoto)
    local url = normalizeUrl(publishSettings.immichBaseUrl)
    local apiKey = getApiKey(publishSettings)
    if url == '' or not apiKey or apiKey == '' then
        return nil, 'Immich URL or API key not configured.'
    end

    local headers = {
        { field = 'x-api-key', value = apiKey },
        { field = 'Accept',    value = 'application/json' },
    }
    local fields = buildMultipart(jpegPath, publishSettings.immichDeviceId,
                                   publishSettings.immichLibraryId, lrPhoto)
    local body, respHeaders = LrHttp.postMultipart(url .. '/api/assets', fields, headers)
    local status = respHeaders and respHeaders.status
    if status == 200 or status == 201 then
        -- Body is JSON like {"id":"<uuid>","duplicate":false}. Parse minimally.
        local uuid = body and body:match('"id"%s*:%s*"([^"]+)"')
        if uuid then return uuid, nil end
        return nil, 'Upload returned HTTP ' .. tostring(status) .. ' but no asset id in body:\n' .. tostring(body)
    end
    return nil, 'Upload FAILED — HTTP ' .. tostring(status or 'unknown') .. '\n' .. tostring(body or '')
end

-- Wrap a value in single quotes for safe shell interpolation.
-- Replaces each single quote with the 4-char sequence '\'' (close, escape, literal, open).
local function shellEscape(s)
    if s == nil then return "''" end
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

-- Run an external command via LrTasks.execute, surviving the macOS
-- fork()-on-child-side crash. When LR forks to spawn a command, the child
-- can SIGSEGV before exec because the ObjC/XPC runtime isn't fork-safe
-- (the 2026-06-08 incident: 7 such crashes in a single publish, stack
-- ending in fork → libSystem_atfork_child → objc_class::realizeIfNeeded).
-- The command never ran, so a retry almost always succeeds — the race is
-- intermittent. Every caller here runs an IDEMPOTENT command (multipart
-- PUT replace of the same bytes, `mkdir -p`, an `UPDATE ... SET
-- photoNeedsUpdating=0`), so retrying a genuine failure is harmless too.
-- Returns the final rc (0 = success). v0.9.0.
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

----------------------------------------------------------------------------
-- Signature sidecar store (v0.6.1)
--
-- Replaces v0.5.0–v0.6.0's setPropertyForPlugin approach, which hit
-- SQLITE_BUSY_SNAPSHOT (error 517) whenever LR's connection had a stale
-- snapshot from our prior sqlite3 flag-clear. The catalog writes from
-- LR's withWriteAccessDo then conflict and either lock up LR's UI or
-- silently drop the signature save.
--
-- Sidecar lives at ~/Library/Application Support/lr-immich/signatures.lua
-- and is a single Lua return-table indexed by photo localIdentifier
-- (number) → signature string. Loaded once per LR session, written on
-- every successful publish.
--
-- Tradeoff vs catalog-stored: doesn't survive catalog backup/restore
-- and is per-user-per-Mac (not portable). Worst case after a restore
-- is "fall back to REPLACE path on next publish" — which is what we'd
-- do anyway for any photo we haven't signed yet.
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
    -- dofile-equivalent in memory. Don't use dofile() because we want
    -- explicit error trapping without yielding-in-pcall risk.
    local chunk, err = loadstring(content, 'signatures-sidecar')
    if not chunk then
        log('  signatures: parse failed (' .. tostring(err) .. '); starting empty')
        return _sigCache
    end
    local ok, data = pcall(chunk)
    if ok and type(data) == 'table' then
        _sigCache = data
        local n = 0; for _ in pairs(data) do n = n + 1 end
        log(string.format('  signatures: loaded %d entries from sidecar', n))
    else
        log('  signatures: sidecar returned non-table; starting empty')
    end
    return _sigCache
end

local function saveSignatures()
    if not _sigCache then return true end
    -- Ensure parent dir exists. Use mkdir -p via shell — LR's
    -- LrFileUtils.createAllDirectories may yield in weird contexts.
    execResilient('/bin/mkdir -p ' .. shellEscape(SIG_DIR), 'mkdir sigdir')

    local f, err = io.open(SIG_PATH, 'w')
    if not f then
        log('  signatures: write FAILED — ' .. tostring(err))
        return false
    end
    f:write('-- lr-immich signatures sidecar. Auto-generated; do not edit by hand.\n')
    f:write('-- Indexed by LR photo localIdentifier (number).\n')
    f:write('return {\n')
    -- Stable order helps human-diffing if anyone opens this file.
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

local function getSignature(photoId)
    if not photoId then return nil end
    return loadSignatures()[photoId]
end

local function setSignature(photoId, sig)
    if not photoId or not sig then return end
    loadSignatures()[photoId] = sig
end

----------------------------------------------------------------------------
-- JSON API helper (v0.9.0 — native LrHttp, no fork)
--
-- Was a curl shell-out (v0.6.1) — every LR fork() to run curl could crash
-- on the child side (macOS ObjC runtime isn't fork-safe; the 2026-06-08
-- incident). These small JSON calls (tag list/create, tag link, asset GET,
-- metadata PATCH, title push) were the BULK of our forks, so moving them
-- in-process via LrHttp removes most of the crash surface. (DELETE/unlink
-- is the one exception — see curlJsonShell.)
--
-- Same return contract as the curl version: (httpStatusCode, responseBody).
-- On a transport-level failure (DNS, refused, timeout) returns (0, errText).
-- Like the old NOT-`-f` curl, HTTP 4xx/5xx still return their status AND
-- body so callers can surface Immich's real error message.
----------------------------------------------------------------------------

-- curl shell-out fallback, used only for DELETE-with-body (tag unlink).
-- LrHttp's handling of a request body on DELETE is unverified and Immich's
-- DELETE /api/tags/{id}/assets REQUIRES the {"ids":[...]} body, so we keep
-- DELETE on curl to avoid a silent tag-removal regression — but wrapped in
-- execResilient so a fork-child crash retries instead of failing. Rare path
-- (only fires when a keyword is removed from a published photo). NOT `-f`,
-- so curl exits 0 on HTTP 4xx and we still capture status + body.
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
        local raw = sf:read('*a') or ''; sf:close()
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
    -- DELETE-with-body stays on curl (see curlJsonShell). Everything else
    -- runs in-process via LrHttp — no fork, no crash surface.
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
        -- LrHttp.post's 4th arg IS a method override (unlike postMultipart's,
        -- where it's a timeout — see replaceExisting). So PUT/POST/DELETE all
        -- route through here with the body attached.
        headers[#headers + 1] = { field = 'Content-Type', value = 'application/json' }
        body, respHeaders = LrHttp.post(url, jsonBody or '', headers, method, 30)
    end

    -- LrHttp returns (responseBody, headersTable). headersTable.status holds
    -- the numeric HTTP code on any response (incl. 4xx/5xx). On a transport
    -- failure, responseBody is nil and headersTable is missing/has .error.
    if not respHeaders or respHeaders.error or respHeaders.status == nil then
        local e = respHeaders and respHeaders.error
        local errText = (e and (e.name or tostring(e.errorCode)))
            or 'LrHttp transport error'
        return 0, errText
    end
    return (tonumber(respHeaders.status) or 0), body or ''
end

-- Replace the binary of an existing asset (UUID preserved). Returns (true, nil) or (false, err).
--
-- LR SDK gotcha: LrHttp.postMultipart's 4th arg is timeoutInSeconds, NOT a method override.
-- Passing 'PUT' there gets silently coerced/ignored and the call still POSTs. Immich's
-- /api/assets/<id>/original endpoint REQUIRES PUT — POST gets treated as a new upload and
-- creates a +1 duplicate. So we shell out to curl, which speaks multipart PUT natively.
local function replaceExisting(publishSettings, jpegPath, remoteId, lrPhoto)
    local url = normalizeUrl(publishSettings.immichBaseUrl)
    local apiKey = getApiKey(publishSettings)
    if url == '' or not apiKey or apiKey == '' then
        return false, 'Immich URL or API key not configured.'
    end

    local filename = LrPathUtils.leafName(jpegPath)
    local stat = LrFileUtils.fileAttributes(jpegPath)
    -- see toIso8601Utc() above for why not LrDate.timeToIsoDate/timeToW3CDate directly
    local mtimeIso = toIso8601Utc(stat and stat.fileModificationDate or LrDate.currentTime())
    local createdAt = mtimeIso
    if lrPhoto then
        local captureTime = lrPhoto:getRawMetadata('dateTimeOriginal')
        if captureTime then
            createdAt = toIso8601Utc(captureTime)
        end
    end
    local deviceId = publishSettings.immichDeviceId or 'lr-immich'

    -- Capture curl's output so we can surface real error messages, not just exit codes.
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

    -- curl multipart PUT must stay a shell-out (LrHttp.postMultipart can't
    -- issue PUT — see note above). It's the last fork in the hot path, so
    -- run it through the fork-crash retry wrapper. Replacing the same bytes
    -- twice is idempotent, so a retry is always safe.
    local rc = execResilient(cmd, 'replace ' .. remoteId)
    if rc == 0 then
        -- v0.10.1: parse the replace response to find the trashed shadow it
        -- created. Immich's replaceAsset COPIES the old version, trashes the
        -- copy, and returns {"status":"replaced","id":"<shadowId>"}. We return
        -- that id so the caller can purge the shadow (see deleteShadow). Only
        -- when status=='replaced' — a 'duplicate' id is NOT a shadow.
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
    -- Read curl output for diagnostics
    local detail = ''
    local f = io.open(logPath, 'r')
    if f then detail = f:read('*a') or ''; f:close() end
    -- curl exit codes: 22 = HTTP >= 400, 28 = timeout, 7 = connection refused, 6 = DNS, etc.
    return false, string.format(
        'PUT /api/assets/%s/original failed (curl exit %d).\n%s',
        remoteId, rc, detail)
end

-- v0.10.1: permanently delete the trashed shadow a REPLACE leaves behind.
-- Immich's PUT /assets/{id}/original copies the OLD version, trashes the copy,
-- and returns its id (parsed by replaceExisting). Under upload-only every
-- republish is a REPLACE, so without this, trash grows one asset per edit.
-- SAFETY: we GET the asset first and force-delete ONLY if it reports
-- isTrashed=true — so a mis-parsed/stale id can never nuke a live asset (the
-- live remoteId is active, not trashed, so the guard would skip it). Best-
-- effort: any failure logs and is ignored — it never fails the publish.
local function deleteShadow(publishSettings, shadowId)
    if not shadowId or shadowId == '' then return end
    local url = normalizeUrl(publishSettings.immichBaseUrl)
    local apiKey = getApiKey(publishSettings)
    if url == '' or not apiKey or apiKey == '' then return end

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

----------------------------------------------------------------------------
-- Task #31: metadata-only routing
--
-- Goal: when a photo is flagged for republish but the rendered JPEG bytes
-- would be IDENTICAL to what's on Immich, skip the slow JPEG upload and
-- just PATCH the metadata (caption, GPS, dateCreated).
--
-- Detection: store a "publish signature" per photo via plugin metadata
-- (see metadataProvider.lua). Signature = serialized develop settings +
-- sorted keyword list. If those two are unchanged since last successful
-- publish, the JPEG re-render produces functionally identical bytes
-- (modulo non-deterministic EXIF timestamps Immich ignores).
--
-- On first publish of any pre-v0.5.0 photo, the signature is nil — so
-- we take the full-upload path and record the signature. Subsequent
-- caption/GPS/dateCreated edits then take the cheap PATCH path.
----------------------------------------------------------------------------

-- A value counts as "effectively empty" if it's nil, or a table whose
-- every value is (recursively) effectively empty. This is deliberately
-- recursive/deep, not a shallow next()==nil check — v0.14.5's shallow
-- version missed a real case found live 2026-07-13: LR's SDK returned
-- ExtendedToneCurvePV2012={[1]=nil,[2]=nil,[3]=nil,[4]=nil} (a 4-slot
-- placeholder for an unused tone curve, every slot nil) as a NEW key that
-- didn't exist in the seeded baseline. Note this can only happen because
-- getDevelopSettings() returns a non-standard SDK proxy object — verified
-- a plain Lua table can NEVER produce a nil-valued key via pairs() at all
-- (assigning t[k]=nil removes the key), so any nil-valued key we see here
-- is definitely LR's SDK exposing an "unset slot," not real content.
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

-- Recursively serialize a value into a deterministic string for signature
-- comparison. Sorts table keys so iteration order can't change the result.
--
-- v0.14.5/0.14.6: skip any key that's effectively empty (see
-- isEffectivelyEmpty above). Confirmed via live diagnostic dumps
-- 2026-07-13: Lightroom silently adds new placeholder keys to
-- getDevelopSettings() over time — FilterList={}, LensBlur={}, and
-- nil-slot tone-curve arrays all seen live — none of them representing
-- any real edit. Rather than keep blocklisting each newly-discovered
-- noise key one at a time (that approach is kept available — see
-- AI_NOISE_KEYS above — for genuinely non-empty noise fields), treat
-- "key present but carries no real content" the same as "key absent."
-- This applies at every nesting level, not just top-level, since we have
-- no guarantee future noise keys will only ever appear there. Genuine
-- content is unaffected: if a key holds real entries (e.g. an actual
-- local-adjustment filter, or real tone-curve control points), it's
-- never effectively empty and still serializes normally either way —
-- verified with test cases covering both directions before trusting this.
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

-- Compute the publish fingerprint for a photo. This is now the plugin's
-- OWN source of truth for "did anything real change since last publish" —
-- see v0.14.0 below. It folds in every field that matters for a
-- republish decision: develop settings, keywords, caption, title, GPS,
-- and capture date.
--
-- v0.6.0 narrowing / v0.10.0 UPLOAD-ONLY: this used to be develop-
-- settings-only, since routing no longer distinguished metadata-only
-- vs full-upload republishes (see the REPLACE-path comment below for
-- why that distinction was removed). v0.14.0 reintroduces a real
-- comparison — not to route between metadata-only and full-upload
-- (that path is gone for good, per v0.10.0), but to decide whether to
-- publish AT ALL, independent of LR's own "Modified" flag.
--
-- Why that's necessary: confirmed 2026-07-13 that LR's
-- metadataThatTriggersRepublish/photoNeedsUpdating mechanism is a
-- long-standing, Adobe-acknowledged broken SDK feature — it fires
-- "regardless of plugin configuration settings" (per multiple
-- Lightroom Queen / Adobe community reports) and gets worse on publish
-- services that have been through many iterations of plugin code
-- during development, which describes this service exactly. GPS was
-- one concrete, verifiable instance (EXIF GPS's lossy DMS-rational
-- round-trip made LR perpetually see it as "changed" — see
-- metadataThatTriggersRepublish above) — but even after excluding gps/
-- gpsAltitude there, LR mass-reflagged nearly the entire library and
-- kept trickling in more false flags, with zero real field differences
-- found on every sample checked against Immich (date, caption, keywords
-- even on a 54-keyword photo, title). That's LR's own internal bug, not
-- fixable from the plugin side. So: stop trusting LR's flag as signal:
-- treat it only as "please render a JPEG," and let THIS fingerprint
-- gate whether anything actually gets sent to Immich.
--
-- Get the photo's exportable keyword list — LR resolves containing-
-- keywords and respects the per-keyword "Include on Export" flag. This
-- is what would normally land in the JPEG's EXIF on export, so it's the
-- right authority for what tags should be on the Immich asset. Declared
-- before computeSignature (which calls it) — Lua locals aren't hoisted.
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

-- Adobe's own internal AI-model-version bookkeeping, NOT edit content.
-- Confirmed 2026-07-13: 4 photos replaced with zero real edits, all
-- showing the identical +14-char signature delta, all with hasAIMasks=0
-- (no AI feature in use at all) — traced via Adobe_imageDevelopSettings
-- to aiEditStatus/aiUpdateRequiredStatus, which Lightroom appears to
-- silently write as it renders a photo in the grid, unrelated to any
-- user edit or to how the photo actually looks. Same class of bug as
-- GPS: a field LR churns on its own that we were watching too closely.
-- Deliberately NOT stripping hasAIMasks/hasMasks/hasLensBlur — those are
-- real "does this photo have X" state, not status/version noise; if a
-- mask is genuinely added or removed, that should still trigger REPLACE.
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

-- GPS is rounded to 6 decimal places — the same precision EXIF's lossy
-- DMS-rational format round-trips to anyway (confirmed against Immich's
-- stored values), so this check doesn't reinvent that same rounding
-- trap as a NEW false-positive source.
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

-- A signature computed before v0.14.0 is pure 'D:' + serialized develop
-- settings — no pipe characters at all (serializeForSig only emits
-- {...}/,/= for tables). '|DT:' can only appear in the current format, so
-- its presence is a safe, cheap marker for "this baseline is trustworthy
-- and comparable to a freshly-computed currentSig." Anything else (nil,
-- empty, or old-format) must NOT be treated as a confident mismatch —
-- that was v0.14.0's real bug (see the v0.14.1 CHANGELOG entry): treating
-- "no comparable baseline" the same as "confirmed different" forced every
-- pre-v0.14.0 photo through a real REPLACE just to establish one, which
-- is exactly the wasteful churn this whole feature exists to eliminate.
local function isNewFormatSignature(sig)
    return sig ~= nil and sig ~= '' and sig:find('|DT:', 1, true) ~= nil
end

----------------------------------------------------------------------------
-- v0.14.1: live Immich fallback check.
--
-- Used ONLY when there's no trustworthy local signature (missing or
-- old-format) — never on the fast local-match path, so this network cost
-- is paid only for genuinely ambiguous photos, not every publish. Fetches
-- what Immich currently has stored and compares it directly against LR's
-- live values for the fields Immich can actually tell us about: keywords,
-- caption, GPS, and capture date. Title and develop settings are NOT
-- checked here — Immich has no title field at all (it only lives in
-- Darkroom's separate titles.json), and develop settings never leave LR.
-- That's an acceptable gap: LR's own declared metadataThatTriggersRepublish
-- means develop-only changes never reach this code path in the first
-- place, and any photo with a genuine title/keyword/caption/date/GPS edit
-- that's happened SINCE this baseline was last confirmed would already
-- have failed the local-signature check first (case 3 in the design, not
-- this fallback) — this path only runs when we have NO local baseline to
-- compare against at all.
----------------------------------------------------------------------------

-- Parse an Immich ISO8601 UTC datetime string (e.g.
-- "2026-04-19T21:31:38.060Z") into the same Cocoa-timestamp space LR's own
-- getRawMetadata('dateTimeOriginal') already returns, so the two can be
-- compared as plain numbers with a tolerance — NOT as formatted strings.
-- Comparing formatted strings was the exact mistake that caused the GPS
-- false-positive loop this whole investigation started from (see
-- metadataThatTriggersRepublish's comment) — don't reinvent it here for
-- dates. LrDate.timeFromComponents's 7th arg is SECONDS offset from UTC
-- (Adobe's own 1.3 SDK docs originally said hours — verified via later
-- corrections before relying on it). Passing 0 forces UTC interpretation,
-- which is safe because every dateTimeOriginal this plugin has ever
-- observed from Immich carries a +00/Z offset.
local function immichDateToCocoa(isoStr)
    if not isoStr then return nil end
    local y, mo, d, h, mi, s = isoStr:match('(%d+)-(%d+)-(%d+)[T ](%d+):(%d+):([%d%.]+)')
    if not y then return nil end
    return LrDate.timeFromComponents(tonumber(y), tonumber(mo), tonumber(d),
        tonumber(h), tonumber(mi), tonumber(s), 0)
end

-- GET /api/assets/{id} and extract just the fields we can compare.
-- Returns (fieldsTable, nil) on success, (nil, errMsg) on any failure —
-- callers must treat a failure as "can't verify" and fail safe to REPLACE,
-- same as every other ambiguous-network-result case in this file.
local function fetchImmichLiveFields(baseUrl, apiKey, remoteId)
    local status, body = curlJson('GET', baseUrl .. '/api/assets/' .. remoteId, apiKey, nil)
    if status ~= 200 or not body or body == '' then
        return nil, 'HTTP ' .. tostring(status)
    end

    local keywords = {}
    local tagsBlock = body:match('"tags"%s*:%s*(%b[])')
    if tagsBlock then
        for name in tagsBlock:gmatch('"value"%s*:%s*"([^"]*)"') do
            keywords[#keywords + 1] = name:lower()
        end
    end
    table.sort(keywords)

    local exifBlock = body:match('"exifInfo"%s*:%s*(%b{})') or ''
    local description = exifBlock:match('"description"%s*:%s*"(.-)"') or ''
    local lat = tonumber(exifBlock:match('"latitude"%s*:%s*([%-%d%.]+)'))
    local lon = tonumber(exifBlock:match('"longitude"%s*:%s*([%-%d%.]+)'))
    local dateIso = exifBlock:match('"dateTimeOriginal"%s*:%s*"([^"]+)"')

    return {
        keywords    = keywords,
        description = description,
        lat         = lat,
        lon         = lon,
        dateCocoa   = immichDateToCocoa(dateIso),
    }, nil
end

-- Compare LR's live values against Immich's current stored state. Returns
-- (true, nil) on a confident match, (false, reason) on any real
-- difference. Tolerances deliberately mirror computeSignature's: GPS at
-- 6dp (the same precision EXIF's lossy rational format round-trips to —
-- see v0.13.0), date within 60s (generous enough to absorb any parsing
-- slop, tight enough that no real capture-date edit — always off by
-- minutes/hours/days at minimum — could slip through).
local function liveStateMatches(photo, immichState)
    local lrKws = getKeywordList(photo)
    for i, k in ipairs(lrKws) do lrKws[i] = k:lower() end
    table.sort(lrKws)
    if table.concat(lrKws, ',') ~= table.concat(immichState.keywords, ',') then
        return false, 'keywords differ'
    end

    local lrCaption = (photo:getFormattedMetadata('caption') or ''):gsub('^%s+', ''):gsub('%s+$', '')
    local immichCaption = (immichState.description or ''):gsub('^%s+', ''):gsub('%s+$', '')
    if lrCaption ~= immichCaption then
        return false, 'caption differs'
    end

    local lrGps = photo:getRawMetadata('gps')
    local lrHasGps = lrGps and lrGps.latitude and lrGps.longitude
    local immichHasGps = immichState.lat and immichState.lon
    if (lrHasGps and not immichHasGps) or (immichHasGps and not lrHasGps) then
        return false, 'gps presence differs'
    end
    if lrHasGps and immichHasGps then
        if string.format('%.6f', lrGps.latitude) ~= string.format('%.6f', immichState.lat)
           or string.format('%.6f', lrGps.longitude) ~= string.format('%.6f', immichState.lon) then
            return false, 'gps differs'
        end
    end

    local lrDate = photo:getRawMetadata('dateTimeOriginal')
    if lrDate and immichState.dateCocoa then
        if math.abs(lrDate - immichState.dateCocoa) > 60 then
            return false, 'date differs'
        end
    elseif (lrDate and not immichState.dateCocoa) or (immichState.dateCocoa and not lrDate) then
        return false, 'date presence differs'
    end

    return true, nil
end

-- Minimal JSON-string escape. Caption/title strings are UTF-8 already and
-- JSON accepts raw UTF-8, so we don't need \uXXXX escapes — only backslash,
-- quote, and common control chars. Defined here (rather than near
-- patchMetadata where it was in v0.5.x) so syncTags below can reference it
-- — Lua local-function lookup is lexical-at-definition-time, not at-call.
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

-- Detect the connected server's major version via GET /api/server/about
-- (the same endpoint the plugin's "Test Connection" button already uses).
-- Drives the REPLACE routing decision below: v3 removed PUT
-- /assets/{id}/original outright, so a publish service pointed at a v3
-- server needs the copy-based dance (replaceViaCopy); one still pointed
-- at 2.x keeps using the original curl PUT /original path unchanged. This
-- means the SAME plugin build safely serves an old and a new server at
-- once (e.g. the real production service on 2.7.5 and a throwaway/test
-- service on 3.x) without any manual toggle — added 2026-07-07 while
-- validating the v3 rework against a throwaway instance, specifically so
-- testing against v3 couldn't accidentally break the live 2.7.5 publish
-- service if a real publish fired mid-test.
-- Returns a number (e.g. 3) or nil if undetectable (missing config,
-- transport failure, unparseable response) — callers must treat nil as
-- "assume pre-v3" (the safe default, since that's today's proven path).
local function getServerMajorVersion(publishSettings)
    local url = normalizeUrl(publishSettings.immichBaseUrl)
    local apiKey = getApiKey(publishSettings)
    if url == '' or not apiKey or apiKey == '' then return nil end
    local status, body = curlJson('GET', url .. '/api/server/about', apiKey, nil)
    if status ~= 200 or not body then return nil end
    local verStr = body:match('"version"%s*:%s*"v?(%d+)')
    return verStr and tonumber(verStr) or nil
end

-- v3-compatible replace. v3 removed PUT /assets/{id}/original (asset.replace
-- permission gone entirely) — its replacement is a 3-step dance:
--   1. POST /assets — upload the re-rendered JPEG as a brand-new asset.
--   2. PUT /assets/copy {sourceId=old, targetId=new} — carries over
--      albums/favorite/sharedLinks/sidecar/stack, and tags (no separate
--      toggle — the endpoint always copies them). VERIFIED live against a
--      throwaway v3.0.1 instance 2026-07-07: defaults cover everything,
--      AND it does NOT clobber the new asset's own freshly-extracted tags
--      when they differ from the old asset's (e.g. a keyword removed in
--      this edit stays removed — copyAsset isn't a blind union once the
--      target already has its own tag state). No special-casing needed
--      here for that.
--   3. DELETE /assets {ids:[old], force:true} — trash the old asset.
--      VERIFIED live: force:true only SOFT-deletes on v3 (differs from
--      2.7.x's immediate hard-delete) — the old asset stops appearing in
--      albums/search either way, so this is fine as a fire-and-forget
--      best-effort step; actual space reclaim happens via periodic
--      POST /trash/empty, not inline here.
-- v3 replace changes the asset UUID — external, non-LR consumers keyed by
-- Immich UUID (Darkroom Log's prints.json immichId field, albums.json
-- assets arrays) have no way to find out on their own. Append one
-- {oldId, newId, timestamp} JSON line per remap for reconciliation tooling
-- to consume later (see the immich-v3-migration-plan memory / Phase 4).
-- JSON Lines (one object per line, append-only) rather than a whole-file
-- rewrite — no read-modify-write race, unlike signatures.lua. Best-effort:
-- a logging failure never fails the publish itself.
local REMAP_LOG_PATH = LrPathUtils.child(SIG_DIR, 'uuid-remaps.jsonl')
-- originalCreatedAt (optional): the OLD asset's Immich createdAt, captured
-- before it's deleted. v3's copy-based replace inserts a genuinely NEW
-- asset row, so Immich's own createdAt (bookkeeping: "when was this row
-- inserted") resets to now — copyAsset has no field for it, there's no API
-- way to preserve it. Logged here so a periodic script can restore it via
-- a direct Postgres UPDATE (not done live — this is cosmetic, unlike the
-- Darkroom push above, so it doesn't need to be synchronous). This
-- separates "Date Taken" (fileCreatedAt, always correct) from "Uploaded"
-- (createdAt, restored to the true first-upload date) from "Last Edited"
-- (Immich's updatedAt, which is already correct with zero fix needed —
-- see Darkroom Log CHANGELOG for the new sort mode that surfaces it).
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

-- Returns (newId, nil) on success or (nil, err) on failure. Unlike the old
-- replaceExisting, there's no shadow id to return — v3's copy response is
-- a bare 204, nothing to parse.
local function replaceViaCopy(publishSettings, jpegPath, oldRemoteId, lrPhoto)
    local url = normalizeUrl(publishSettings.immichBaseUrl)
    local apiKey = getApiKey(publishSettings)
    if url == '' or not apiKey or apiKey == '' then
        return nil, 'Immich URL or API key not configured.'
    end

    -- Step 0: capture the old asset's Immich createdAt before it's gone —
    -- needed for the periodic createdAt-restore script (see logUuidRemap).
    -- Best-effort: if this GET fails, the remap still proceeds, just
    -- without a createdAt to restore later.
    local origCreatedAt = nil
    do
        local gstatus, gbody = curlJson('GET', url .. '/api/assets/' .. oldRemoteId, apiKey, nil)
        if gstatus == 200 and gbody then
            origCreatedAt = gbody:match('"createdAt"%s*:%s*"([^"]+)"')
        end
    end

    -- Step 1: upload the re-rendered JPEG as a new asset (reuses the same
    -- uploadNew() the UPLOAD-NEW path already uses — same field-building,
    -- same date-format fix).
    local newId, uerr = uploadNew(publishSettings, jpegPath, lrPhoto)
    if not newId then
        return nil, 'replaceViaCopy: upload step failed: ' .. tostring(uerr)
    end

    -- Step 2: copy the old asset's metadata onto the new one.
    local copyBody = '{"sourceId":' .. jsonString(oldRemoteId) .. ',"targetId":' .. jsonString(newId) .. '}'
    local copyStatus, copyResp = curlJson('PUT', url .. '/api/assets/copy', apiKey, copyBody)
    if copyStatus ~= 204 then
        -- Do NOT delete oldId in this case — it still holds the albums,
        -- favorite and tags that the copy was meant to carry over.
        -- v0.16.1: roll back the new upload. Before this, a failed copy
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

    -- Copy succeeded — the UUID change is now real and permanent for any
    -- external consumer. Log it regardless of whether step 3's delete
    -- below succeeds.
    logUuidRemap(oldRemoteId, newId, origCreatedAt)

    -- Step 3: trash the old asset. Only after the copy succeeded.
    local delBody = '{"ids":[' .. jsonString(oldRemoteId) .. '],"force":true}'
    local delStatus, delResp = curlJson('DELETE', url .. '/api/assets', apiKey, delBody)
    if delStatus ~= 200 and delStatus ~= 204 then
        -- New asset already has everything from the copy; old just didn't
        -- get trashed. Not data-lossy — log and move on rather than fail
        -- the whole publish over a cleanup step.
        log(string.format('    ⚠ replaceViaCopy: delete-old failed (old=%s) HTTP %s: %s — new asset %s is fine, old needs manual trash',
            oldRemoteId, tostring(delStatus), tostring(delResp), newId))
    end

    return newId, nil, origCreatedAt
end

-- Fetch ALL tags in the user's Immich account. Returns nameToId map.
-- v0.6.1 corrected: there's no /api/tags/upsert endpoint (that was a
-- v0.6.0 fabrication). Real Immich shape is GET /api/tags returning
-- a flat array of {id, name, value, ...}. We fetch once per publish
-- run and cache for the duration.
local function fetchAllTags(url, apiKey)
    local status, body = curlJson('GET', url .. '/api/tags', apiKey, nil)
    if status ~= 200 then
        return nil, string.format('GET /api/tags status=%d body=%s', status, body)
    end
    -- Key by the tag's "value" (its FULL hierarchical path), NOT "name"
    -- (the leaf). Immich treats "/" in a tag as a hierarchy separator, so
    -- LR keyword "Summilux 35mm f/1.4 FLE" becomes a tag with
    -- value="Summilux 35mm f/1.4 FLE" but name="1.4 FLE" (child of
    -- "Summilux 35mm f"). LR keywords always match the full value. Keying
    -- by "name" made every "/"-containing keyword miss the cache → POST
    -- /api/tags → 400 "already exists" → syncTags aborted. (v0.9.1)
    local valueToId = {}
    for tagJson in body:gmatch('(%b{})') do
        local tid    = tagJson:match('"id"%s*:%s*"([^"]+)"')
        local tvalue = tagJson:match('"value"%s*:%s*"([^"]+)"')
        if tid and tvalue then
            valueToId[tvalue] = tid
        end
    end
    return valueToId
end

-- Create a single tag in Immich. Returns tag id on success.
-- POST /api/tags {name: "..."} → 201 with {id, name, value, ...}
local function createTag(url, apiKey, name)
    local body = '{"name":' .. jsonString(name) .. '}'
    local status, resp = curlJson('POST', url .. '/api/tags', apiKey, body)
    if status ~= 200 and status ~= 201 then
        return nil, string.format('POST /api/tags name=%q status=%d body=%s',
            name, status, resp)
    end
    local id = resp:match('"id"%s*:%s*"([^"]+)"')
    if not id then
        return nil, string.format('POST /api/tags returned no id, body=%s', resp)
    end
    return id
end

-- Sync the photo's LR keywords to the Immich asset's tags (Option A:
-- mirror — adds AND removes). Returns (ok, errOrSummary, addedN, removedN).
--
-- v0.6.1 uses the REAL Immich tag API (v0.6.0 used a fabricated
-- /api/tags/upsert endpoint that 400'd every time):
--   GET    /api/tags            — list all user tags (cached via globalTagCache)
--   POST   /api/tags            — create a tag {name}
--   PUT    /api/tags/{id}/assets   — link asset(s) to tag {ids: [...]}
--   DELETE /api/tags/{id}/assets   — unlink asset(s) from tag {ids: [...]}
--
-- Caveat (Option A): this nukes tags Jacob added directly in the Immich
-- web UI / iOS app. Don't tag from the Immich side; tag from LR.
local function syncTags(url, apiKey, remoteId, lrKeywords, globalTagCache)
    -- 1. GET current Immich tags on THIS asset.
    local assetStatus, assetBody =
        curlJson('GET', url .. '/api/assets/' .. remoteId, apiKey, nil)
    if assetStatus ~= 200 then
        return false, string.format('GET /api/assets/%s status=%d body=%s',
            remoteId, assetStatus, assetBody)
    end

    -- Key the asset's current tags by "value" (full path) too, to match
    -- the LR-keyword side and fetchAllTags. Assets only ever carry the
    -- actual leaf/full tags they were assigned — never the structural
    -- parent ("Summilux 35mm f") — so the remove-diff below won't wrongly
    -- unlink a parent. (v0.9.1; verified against the asset_tag join.)
    local currentByName = {}
    local tagsBlock = assetBody:match('"tags"%s*:%s*(%b[])')
    if tagsBlock then
        local inner = tagsBlock:sub(2, -2)
        for tagJson in inner:gmatch('(%b{})') do
            local tid    = tagJson:match('"id"%s*:%s*"([^"]+)"')
            local tvalue = tagJson:match('"value"%s*:%s*"([^"]+)"')
            if tid and tvalue then
                currentByName[tvalue] = tid
            end
        end
    end

    -- 2. Build desired set from LR.
    local desiredByName = {}
    for _, kw in ipairs(lrKeywords) do
        desiredByName[kw] = true
    end

    -- 3. Diff.
    local toAddNames = {}
    local toRemoveIds = {}
    for name in pairs(desiredByName) do
        if not currentByName[name] then
            toAddNames[#toAddNames + 1] = name
        end
    end
    for name, tid in pairs(currentByName) do
        if not desiredByName[name] then
            toRemoveIds[#toRemoveIds + 1] = tid
        end
    end

    if #toAddNames == 0 and #toRemoveIds == 0 then
        return true, 'no tag changes', 0, 0
    end

    -- 4. Adds: ensure each tag exists, then link it to the asset.
    --
    -- v0.9.2: PER-TAG RESILIENCE. Previously a single unresolvable tag did
    -- `return false`, which aborted the WHOLE asset's tag sync and silently
    -- dropped every other keyword. Observed 2026-06-10: photo 027 lost all
    -- 24 tags because "shallows" raced Immich's async IPTC importer. Now we
    -- skip only the offending tag and keep syncing the rest; failures are
    -- collected and surfaced, never fatal.
    --
    -- The race: Immich's IPTC parser asynchronously creates tags from the
    -- JPEG we just uploaded, so a brand-new keyword may not be in our
    -- start-of-run cache AND POST /api/tags returns 400 "already exists".
    -- We refresh the cache and retry a few times to let the importer catch
    -- up. Lookups are case-insensitive because Immich tag uniqueness is
    -- case-insensitive — LR keyword "shallows" must still match an Immich
    -- tag stored as "Shallows".
    local failures = {}

    -- Case-insensitive cache lookup: exact hit first (fast), then a
    -- lowercased scan over the cached value→id map.
    local function lookupTag(name)
        local id = globalTagCache[name]
        if id then return id end
        local lname = name:lower()
        for value, vid in pairs(globalTagCache) do
            if value:lower() == lname then return vid end
        end
        return nil
    end

    -- Refresh the whole tag cache from Immich, capped per sync run so a
    -- batch of truly-unresolvable tags can't trigger a GET storm. One
    -- refresh picks up ALL tags the importer just auto-created, so later
    -- tags in the same photo usually hit cache without re-fetching.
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
                -- Tag exists (Immich auto-created it from IPTC) but isn't in
                -- our cache yet. Refresh + retry, giving the importer a beat.
                for attempt = 1, 3 do
                    refreshCache()
                    tagId = lookupTag(name)
                    if tagId then break end
                    LrTasks.sleep(1.0)
                end
                if not tagId then
                    failures[#failures + 1] = name
                    log(string.format('    tag sync: could not resolve %q after retries — skipping, continuing with the rest', name))
                end
            else
                failures[#failures + 1] = name
                log(string.format('    tag sync: create failed for %q (skipped): %s', name, tostring(err)))
            end
        end
        if tagId then
            -- PUT /api/tags/{id}/assets — link the asset (idempotent on Immich).
            local linkBody = '{"ids":["' .. remoteId .. '"]}'
            local lStatus, lBody = curlJson(
                'PUT', url .. '/api/tags/' .. tagId .. '/assets', apiKey, linkBody)
            if lStatus ~= 200 and lStatus ~= 204 then
                failures[#failures + 1] = name
                log(string.format('    tag sync: link failed for %q (skipped): status=%d body=%s',
                    name, lStatus, tostring(lBody)))
            end
        end
    end

    -- 5. Removes (also per-tag non-fatal — a stuck removal must not block adds).
    for _, tid in ipairs(toRemoveIds) do
        local rmBody = '{"ids":["' .. remoteId .. '"]}'
        local dStatus, dBody = curlJson(
            'DELETE', url .. '/api/tags/' .. tid .. '/assets', apiKey, rmBody)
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

-- Push LR title to the Darkroom server. Immich's asset model has no title
-- field, so we use a parallel sidecar API on Darkroom. Called from all three
-- publish paths (metadata-only PATCH, REPLACE, UPLOAD-NEW) so the Darkroom
-- title index is always current regardless of which path the publish took.
--
-- Best-effort: any failure (Darkroom unreachable, wrong URL, missing config)
-- is logged but never bubbles up to fail the publish. Immich is the
-- authoritative store; title sync is a nice-to-have.
local function pushTitleToDarkroom(publishSettings, remoteId, lrPhoto)
    local drUrl = normalizeUrl(publishSettings.darkroomBaseUrl)
    if drUrl == '' then return end
    if not remoteId or remoteId == '' then return end
    if not lrPhoto then return end
    local apiKey = getApiKey(publishSettings)
    if not apiKey or apiKey == '' then return end
    local title = lrPhoto:getFormattedMetadata('title') or ''
    local body = '{"assetId":' .. jsonString(remoteId) .. ',"title":' .. jsonString(title) .. '}'
    local status, resp = curlJson('POST', drUrl .. '/api/lr-title', apiKey, body)
    if status == 200 or status == 204 then
        log(string.format('    ✓ darkroom title push: asset=%s title=%q', remoteId, title))
    else
        log(string.format('    ⚠ darkroom title push failed (best-effort): status=%d body=%s',
            status or 0, tostring(resp)))
    end
end

-- Push an old->new UUID remap to Darkroom the instant it happens (v3
-- copy-based replace only — the legacy PUT-replace path preserves the UUID,
-- so there's nothing to push there). Immich's copyAsset has no idea
-- Darkroom's prints.json/albums.json exist, so without this an already-
-- printed or already-albumed photo goes stale (broken thumbnail, some of
-- which are public via lakatua.me embeds) until a separate reconciliation
-- pass happens to run. Mirrors pushTitleToDarkroom exactly: best-effort,
-- never fails the publish. See darkroom-log CHANGELOG v1.5.81.
local function pushUuidRemapToDarkroom(publishSettings, oldId, newId, originalCreatedAt)
    local drUrl = normalizeUrl(publishSettings.darkroomBaseUrl)
    if drUrl == '' then return end
    if not oldId or oldId == '' or not newId or newId == '' then return end
    local apiKey = getApiKey(publishSettings)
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

-- Drop Darkroom's in-memory full-sweep timeline cache once per publish run
-- (not per-photo — this is a single global bust, not asset-scoped). Without
-- this, a just-uploaded/just-replaced photo can sit outside Upload Date /
-- Last Edited's correct sort position for up to UPLOAD_SWEEP_TTL_MS (5min)
-- server-side. Best-effort, mirrors pushTitleToDarkroom/pushUuidRemapToDarkroom.
local function pushCacheBustToDarkroom(publishSettings)
    local drUrl = normalizeUrl(publishSettings.darkroomBaseUrl)
    if drUrl == '' then return end
    local apiKey = getApiKey(publishSettings)
    if not apiKey or apiKey == '' then return end
    local status, resp = curlJson('POST', drUrl .. '/api/lr-cache-bust', apiKey, '{}')
    if status == 200 or status == 204 then
        log('  ✓ darkroom cache-bust push')
    else
        log(string.format('  ⚠ darkroom cache-bust push failed (best-effort): status=%d body=%s',
            status or 0, tostring(resp)))
    end
end

-- PATCH-style metadata-only update (Immich's PUT /api/assets/{id}). Pushes
-- caption/GPS/dateCreated to the existing asset without touching the bytes.
-- No trashed-shadow side effect (the shadow trick is /original-only).
local function patchMetadata(publishSettings, remoteId, lrPhoto)
    local url = normalizeUrl(publishSettings.immichBaseUrl)
    local apiKey = getApiKey(publishSettings)
    if url == '' or not apiKey or apiKey == '' then
        return false, 'Immich URL or API key not configured.'
    end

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
    if status == 200 or status == 204 then
        return true, nil
    end
    return false, string.format(
        'PUT /api/assets/%s (metadata-only) status=%d body=%s',
        remoteId, status, resp)
end

function provider.processRenderedPhotos(functionContext, exportContext)
    log('processRenderedPhotos START')
    local exportSession = exportContext.exportSession
    local publishSettings = exportContext.propertyTable
    local baseUrl = normalizeUrl(publishSettings.immichBaseUrl)

    -- Fail fast if connection isn't configured.
    local apiKey = getApiKey(publishSettings)
    if baseUrl == '' or not apiKey or apiKey == '' then
        log('  ABORT: URL or API key missing')
        for _, rendition in exportSession:renditions() do
            rendition:waitForRender()
            rendition:uploadFailed('lr-immich: Server URL or API key not configured.')
        end
        return
    end

    local nPhotos = exportSession:countRenditions()
    log('  processing ' .. nPhotos .. ' rendition(s), baseUrl=' .. baseUrl)

    -- v0.6.5: count successes/failures per path so we can show an end-of-run
    -- bezel. Needed because LR's Publish Services panel caches its "Modified
    -- Photos to Re-Publish" grouping and lies about state until restart — the
    -- bezel is the user's only reliable signal that the publish actually went
    -- through.
    local cnSkip, cnReplace, cnUpload, cnFail = 0, 0, 0, 0

    -- Fetch Immich's full tag list once at publish start. syncTags reuses
    -- this cache and updates it whenever it creates a new tag. Saves one
    -- GET /api/tags per photo (which would be wasteful on a 67-photo run).
    local globalTagCache = nil
    do
        local tags, err = fetchAllTags(baseUrl, apiKey)
        if tags then
            local n = 0; for _ in pairs(tags) do n = n + 1 end
            log(string.format('  tag cache: loaded %d existing Immich tags', n))
            globalTagCache = tags
        else
            log('  tag cache: GET /api/tags FAILED — tag sync will be skipped this run. err=' ..
                tostring(err))
            globalTagCache = nil
        end
    end

    -- Detect server major version once per run — drives REPLACE routing
    -- below (v3 removed PUT /original; see getServerMajorVersion/
    -- replaceViaCopy). nil (undetectable) is treated as pre-v3, the safe
    -- default matching today's proven behavior.
    local serverMajor = getServerMajorVersion(publishSettings)
    log('  server version detected: ' .. tostring(serverMajor) ..
        (serverMajor and serverMajor >= 3 and ' — using v3 copy-based replace' or ' — using legacy PUT /original replace'))

    -- Per-photo tag-sync wrapper. v0.6.0: every successful publish path
    -- (metadata-only, replace, upload-new) calls this to mirror LR
    -- keywords → Immich tags. Tag-sync failure logs but does NOT abort
    -- the publish — the photo's bytes/metadata still landed, the tags
    -- can retry on the next publish.
    local function doSyncTags(photo, remoteIdToUse, contextLabel)
        if not photo or not remoteIdToUse or remoteIdToUse == '' then return end
        if not globalTagCache then return end  -- cache fetch failed; skip
        local kws = getKeywordList(photo)
        local ok, msg, addedN, removedN =
            syncTags(baseUrl, apiKey, remoteIdToUse, kws, globalTagCache)
        if ok then
            log(string.format('    tag sync (%s): %s, added=%d removed=%d (lr_kw_count=%d)',
                contextLabel, tostring(msg), addedN or 0, removedN or 0, #kws))
        else
            log(string.format('    tag sync (%s) FAILED: %s', contextLabel, tostring(msg)))
        end
    end

    -- v0.9.3: Detect when a stored remoteId points at an asset that no longer
    -- exists in Immich (deleted server-side / bulk cleanup). Lets a republish
    -- self-heal into a fresh UPLOAD-NEW instead of failing forever on a dead id
    -- (PATCH → 400 "Not found", REPLACE → curl error). Authoritative GET, only
    -- called on the (rare) failure path so normal publishes pay nothing. Also
    -- the behavior Immich v3 forces — it removes PUT /assets/{id}/original.
    local function remoteGone(remoteId)
        if not remoteId or remoteId == '' then return true end
        local s = curlJson('GET', baseUrl .. '/api/assets/' .. remoteId, apiKey, nil)
        return s == 404 or s == 400
    end

    local progressScope = exportContext:configureProgress {
        title = nPhotos > 1
            and ('Publishing ' .. nPhotos .. ' photos to Immich')
            or  'Publishing 1 photo to Immich',
    }

    -- Resolve the LrPublishedCollection. v0.3.5's pcall wrappers triggered
    -- "Yielding is not allowed within a C or metamethod call" — the SDK
    -- methods yield internally and pcall creates a non-yieldable boundary.
    -- Call them directly. processRenderedPhotos is already in a yieldable
    -- context (LR's publish task), so this is fine.
    local publishedCollection = exportContext.publishedCollection
    log('  exportContext.publishedCollection: type=' .. type(publishedCollection))
    if publishedCollection then
        log('    name: ' .. tostring(publishedCollection:getName()))
    end

    -- Build (photo.localIdentifier → remoteId) lookup.
    -- v0.8.0: scan the ENTIRE publish service, not just the collection being
    -- published. LR tracks published-state per collection, so a photo synced
    -- through one collection (e.g. the default 'z8-immich') has no published
    -- record in a sibling smart collection ('tag-z8-immich'). Without this,
    -- publishing the smart collection would route already-synced photos to
    -- UPLOAD-NEW and duplicate them in Immich. Harvesting every collection in
    -- the service lets us find the existing remoteId wherever it lives, route
    -- the photo to metadata-only/replace (UUID preserved), and let LR record
    -- the published-state in the current collection via recordPublishedPhotoId.
    local remoteIdByPhotoId = {}
    local cachedCount = 0

    -- Pull (photo → remoteId) from one collection into the lookup. First
    -- writer wins, so the collection being published is harvested first and
    -- its own remoteIds take precedence over a sibling's.
    local function harvest(coll, label)
        if not coll then return end
        local pubPhotos = coll:getPublishedPhotos()
        local added = 0
        for _, pp in ipairs(pubPhotos) do
            local p = pp:getPhoto()
            local rid = pp:getRemoteId()
            if p and rid and rid ~= '' then
                local key = p.localIdentifier or 0
                if not remoteIdByPhotoId[key] then
                    remoteIdByPhotoId[key] = rid
                    cachedCount = cachedCount + 1
                    added = added + 1
                end
            end
        end
        log(string.format('  harvested %d new remoteIds from %q (%d published rows)',
            added, tostring(label), #pubPhotos))
    end

    -- Recursively gather every published collection under a service/set node.
    -- Call the SDK methods directly (no pcall) — they yield internally and a
    -- pcall boundary triggers "Yielding is not allowed within a C call".
    local function gatherCollections(node, acc)
        local colls = node:getChildCollections()
        if colls then for _, c in ipairs(colls) do acc[#acc + 1] = c end end
        local sets = node:getChildCollectionSets()
        if sets then for _, s in ipairs(sets) do gatherCollections(s, acc) end end
    end

    if publishedCollection then
        harvest(publishedCollection, publishedCollection:getName())  -- current first
        local service = publishedCollection:getService()
        if service then
            local all = {}
            gatherCollections(service, all)
            for _, c in ipairs(all) do
                if c.localIdentifier ~= publishedCollection.localIdentifier then
                    harvest(c, c:getName())
                end
            end
        end
    end
    log('  cached ' .. cachedCount .. ' photoId→remoteId mappings (service-wide)')

    -- Accumulate successfully-replaced photo ids; we'll clear their
    -- photoNeedsUpdating flags in ONE sqlite3 call after the loop ends.
    -- v0.4.0 ran sqlite3 per-photo, which contended with LR's own writes
    -- on the catalog (history-step inserts, etc.) and caused "database is
    -- locked" errors mid-publish on batches > ~5 photos. Single batched
    -- call at the end takes a brief lock once instead of N times.
    local clearedPhotoIds = {}

    -- Track count for the post-loop log. Signatures themselves are
    -- written immediately into the sidecar's in-memory cache on each
    -- successful publish, then flushed to disk in one io.open(...,'w')
    -- call after the loop. Metadata-only path doesn't update signatures
    -- (by definition unchanged).
    local sigsSetCount = 0

    local renditionIndex = 0

    for _, rendition in exportSession:renditions() do
        if progressScope:isCanceled() then break end

        -- Update progress bar BEFORE rendering — gives "X of N" feedback
        -- before the slow render+upload step on the current photo.
        progressScope:setPortionComplete(renditionIndex, nPhotos)

        local success, pathOrMsg = rendition:waitForRender()
        if not success then
            log('  render FAILED: ' .. tostring(pathOrMsg))
            rendition:uploadFailed(tostring(pathOrMsg))
        else
            local jpegPath  = pathOrMsg
            local photo     = rendition.photo
            local photoId   = photo and photo.localIdentifier or nil
            local publishedPhoto = rendition.publishedPhoto
            local remoteId  = publishedPhoto and publishedPhoto:getRemoteId() or nil
            local photoName = photo and photo:getFormattedMetadata('fileName') or '?'
            log(string.format('  rendition: photo=%s photoId=%s | publishedPhoto=%s | remoteId=%s',
                photoName, tostring(photoId),
                tostring(publishedPhoto ~= nil), tostring(remoteId)))

            -- Fallback: if rendition.publishedPhoto didn't give us a remoteId,
            -- look it up via the publishedCollection's published-photos table
            -- which we cached above.
            if (not remoteId or remoteId == '') and photoId then
                local fallback = remoteIdByPhotoId[photoId]
                if fallback then
                    log('    fallback lookup: photoId ' .. tostring(photoId) .. ' → remoteId ' .. fallback)
                    remoteId = fallback
                else
                    log('    fallback lookup: photoId ' .. tostring(photoId) .. ' NOT found in publishedCollection table')
                end
            end

            -- Decide path: metadata-only vs full upload. Only meaningful
            -- for republishes (we have a remoteId AND a previously-stored
            -- signature to compare against).
            -- v0.6.1: signatures live in a sidecar Lua file (see SIG_PATH
            -- and getSignature/setSignature). v0.5.0–v0.6.0 stored them via
            -- setPropertyForPlugin, which hit SQLITE_BUSY_SNAPSHOT 517
            -- when LR's connection had a stale snapshot from our prior
            -- sqlite3 flag-clear.
            -- sigMatch/needsLiveCheck are declared here (not inside the
            -- if-block) so they're visible to the routing decision below.
            local currentSig, storedSig, sigMatch, needsLiveCheck
            if photo and remoteId and remoteId ~= '' then
                currentSig = computeSignature(photo)
                storedSig  = getSignature(photoId)
                if isNewFormatSignature(storedSig) then
                    sigMatch = (storedSig == currentSig)
                    log(string.format('    signature: stored=len=%d current_len=%d match=%s',
                        #storedSig, #currentSig, tostring(sigMatch)))
                    -- TEMPORARY 2026-07-13 diagnostic: dump both full
                    -- signatures on any mismatch so the exact differing
                    -- key can be found by diffing, instead of guessing
                    -- from length deltas again. Remove once root-caused.
                    if not sigMatch then
                        local df = io.open('/tmp/lr-immich-sigdiff.log', 'a')
                        if df then
                            df:write('=== ' .. os.date('%Y-%m-%d %H:%M:%S') .. ' photoId=' .. tostring(photoId) .. ' ===\n')
                            df:write('STORED:  ' .. storedSig .. '\n')
                            df:write('CURRENT: ' .. currentSig .. '\n\n')
                            df:close()
                        end
                    end
                else
                    -- v0.14.1: no trustworthy local baseline (missing, or a
                    -- pre-v0.14.0 develop-only signature that can never
                    -- match the current format). Do NOT treat this as a
                    -- confirmed mismatch — that was v0.14.0's actual bug
                    -- (see CHANGELOG). Fall through to the live Immich
                    -- check below instead of assuming REPLACE is needed.
                    sigMatch = false
                    needsLiveCheck = true
                    log(string.format('    signature: %s — no local baseline, will try live Immich check',
                        storedSig and 'old-format' or 'missing'))
                end
            end

            -- v0.14.1: only reached when there's no local baseline to trust.
            -- Ask Immich what it currently has and compare directly against
            -- LR's live values — if they already match, LR's flag (or our
            -- missing record) was the false signal, not a real edit. Any
            -- failure to verify (network error, mismatch) fails safe to the
            -- normal REPLACE path below.
            local skipViaLiveCheck = false
            if needsLiveCheck and remoteId and remoteId ~= '' then
                local immichState, ferr = fetchImmichLiveFields(baseUrl, apiKey, remoteId)
                if immichState then
                    local matches, reason = liveStateMatches(photo, immichState)
                    if matches then
                        skipViaLiveCheck = true
                        log('    live Immich check: MATCH — nothing real changed')
                    else
                        log('    live Immich check: mismatch (' .. tostring(reason) .. ') — proceeding to REPLACE')
                    end
                else
                    log('    live Immich check: could not verify (' .. tostring(ferr) .. ') — proceeding to REPLACE (fail-safe)')
                end
            end

            -- UPLOAD-NEW: first-time send, AND the self-heal fallback when a
            -- republish targets a remote asset that's gone. Defined per-photo so
            -- it closes over this rendition's locals. Returns true on success.
            local function doUploadNew(reason)
                log('    → UPLOAD-NEW path (POST /api/assets)' .. (reason and (' — ' .. reason) or ''))
                local uuid, uerr = uploadNew(publishSettings, jpegPath, photo)
                if uuid then
                    -- v0.10.0 UPLOAD-ONLY: no API tag sync. Immich extracts the
                    -- embedded JPEG keywords (Keywords/Subject) on upload via
                    -- handleMetadataExtraction → applyTagList (full mirror), with
                    -- ZERO SidecarWrite jobs. The old doSyncTags() linked tags via
                    -- /api/tags/{id}/assets, which queued a SidecarWrite per change
                    -- → bad .xmp sidecars that shadowed the JPEG and corrupted dates.
                    pushTitleToDarkroom(publishSettings, uuid, photo)
                    rendition:recordPublishedPhotoId(uuid)
                    rendition:recordPublishedPhotoUrl(baseUrl .. '/photos/' .. uuid)
                    if photoId then
                        currentSig = currentSig or computeSignature(photo)
                        setSignature(photoId, currentSig)
                        sigsSetCount = sigsSetCount + 1
                    end
                    cnUpload = cnUpload + 1
                    return true
                else
                    log('    ✗ upload failed: ' .. tostring(uerr))
                    rendition:uploadFailed(uerr)
                    cnFail = cnFail + 1
                    return false
                end
            end

            if remoteId and remoteId ~= '' and (sigMatch or skipViaLiveCheck) then
                -- v0.14.0/v0.14.1 SKIP path: either our own local
                -- fingerprint, or (when no local baseline existed) a live
                -- check against Immich's actual current state, confirms
                -- nothing that matters actually changed — so LR flagged
                -- this photo spuriously (see computeSignature's comment for
                -- the full root-cause writeup — this is a confirmed,
                -- long-standing Adobe SDK bug, not something fixable in LR
                -- itself). Skip Immich entirely: no upload, no new UUID, no
                -- Darkroom remap. Still must acknowledge the rendition so
                -- it doesn't sit unacknowledged, and still queue the real
                -- flag-clear — recordPublishedPhotoId alone does NOT
                -- reliably clear photoNeedsUpdating for these fallback-
                -- lookup rows (SDK gotcha #4), the deferred/verified
                -- sqlite3 UPDATE below is what actually does that.
                log('    → SKIP (' .. (sigMatch and 'fingerprint unchanged' or 'verified via live Immich check')
                    .. ', LR flagged spuriously): remoteId=' .. remoteId)
                rendition:recordPublishedPhotoId(remoteId)
                rendition:recordPublishedPhotoUrl(baseUrl .. '/photos/' .. remoteId)
                if photoId then
                    clearedPhotoIds[#clearedPhotoIds + 1] = photoId
                    if skipViaLiveCheck then
                        -- Seed the local baseline now that it's confirmed
                        -- correct, so future publishes skip instantly with
                        -- no network call needed.
                        setSignature(photoId, currentSig)
                        sigsSetCount = sigsSetCount + 1
                    end
                end
                cnSkip = cnSkip + 1
            elseif remoteId and remoteId ~= '' then
                -- v0.10.0 UPLOAD-ONLY: any republish re-uploads the rendered
                -- JPEG bytes via REPLACE. There is no longer a metadata-only
                -- PATCH path — the old PUT /api/assets/{id} + tag-sync APIs each
                -- queued a SidecarWrite that wrote a bad .xmp, which Immich then
                -- read in PREFERENCE to the embedded JPEG (corrupting dates →
                -- midnight and dropping tags). Now ALL metadata (date/caption/
                -- GPS/keywords) rides inside the JPEG and Immich extracts it on
                -- upload with zero sidecar writes. (currentSig/storedSig are
                -- used above to decide the SKIP branch; this branch means the
                -- fingerprint DID change, so re-upload for real.)
                if serverMajor and serverMajor >= 3 then
                    -- v3 REPLACE: PUT /assets/{id}/original is gone — upload
                    -- new + copyAsset + delete-old (replaceViaCopy). The
                    -- resulting UUID CHANGES (unlike the legacy path below,
                    -- which preserves it) — record the NEW id, not remoteId.
                    log('    → REPLACE path (v3 copy-based: upload-new + copyAsset + delete-old, old=' .. remoteId .. ')')
                    local newId, err, origCreatedAt = replaceViaCopy(publishSettings, jpegPath, remoteId, photo)
                    if newId then
                        log('    ✓ replace-via-copy succeeded: old=' .. remoteId .. ' new=' .. newId)
                        pushTitleToDarkroom(publishSettings, newId, photo)
                        pushUuidRemapToDarkroom(publishSettings, remoteId, newId, origCreatedAt)
                        rendition:recordPublishedPhotoId(newId)
                        rendition:recordPublishedPhotoUrl(baseUrl .. '/photos/' .. newId)
                        if photoId then
                            clearedPhotoIds[#clearedPhotoIds + 1] = photoId
                            setSignature(photoId, currentSig)
                            sigsSetCount = sigsSetCount + 1
                        end
                        cnReplace = cnReplace + 1
                    elseif remoteGone(remoteId) then
                        log('    ↻ replace target ' .. remoteId .. ' is gone — self-healing to UPLOAD-NEW')
                        doUploadNew('remote asset deleted server-side; re-uploading')
                    else
                        log('    ✗ replace-via-copy failed: ' .. tostring(err))
                        rendition:uploadFailed(err)
                        cnFail = cnFail + 1
                    end
                else
                    log('    → REPLACE path (curl PUT to /api/assets/' .. remoteId .. '/original)')
                    local ok, err, shadowId = replaceExisting(publishSettings, jpegPath, remoteId, photo)
                    if ok then
                        log('    ✓ replace succeeded, recording remoteId+url')
                        deleteShadow(publishSettings, shadowId)  -- v0.10.1: purge the trashed copy
                        pushTitleToDarkroom(publishSettings, remoteId, photo)
                        rendition:recordPublishedPhotoId(remoteId)
                        rendition:recordPublishedPhotoUrl(baseUrl .. '/photos/' .. remoteId)
                        if photoId then
                            clearedPhotoIds[#clearedPhotoIds + 1] = photoId
                            setSignature(photoId, currentSig)
                            sigsSetCount = sigsSetCount + 1
                        end
                        cnReplace = cnReplace + 1
                    elseif remoteGone(remoteId) then
                        -- v0.9.3: remote asset was deleted — self-heal to a fresh upload.
                        log('    ↻ replace target ' .. remoteId .. ' is gone — self-healing to UPLOAD-NEW')
                        doUploadNew('remote asset deleted server-side; re-uploading')
                    else
                        log('    ✗ replace failed: ' .. tostring(err))
                        rendition:uploadFailed(err)
                        cnFail = cnFail + 1
                    end
                end
            else
                -- UPLOAD-NEW PATH — first time this photo is sent to Immich.
                doUploadNew('no remoteId on rendition')
            end
        end

        renditionIndex = renditionIndex + 1
        progressScope:setPortionComplete(renditionIndex, nPhotos)
    end

    -- Batched flag-clear AFTER the loop. One sqlite3 call total, regardless
    -- of batch size. -cmd ".timeout 30000" makes sqlite3 wait politely up
    -- to 30s if LR holds the write lock. BEGIN IMMEDIATE asks for the
    -- writer slot cleanly under WAL mode so we queue properly behind any
    -- in-flight LR writes instead of racing.
    --
    -- v0.10.2: the flag-clear is now DEFERRED to an async task instead of
    -- running synchronously here. Running the sqlite3 COMMIT inline (still
    -- inside processRenderedPhotos, i.e. inside LR's publish operation)
    -- advanced the catalog WAL while LR held its own read-snapshot for the
    -- publish, invalidating it → LR's next bookkeeping write (variablesTable,
    -- libraryImageDevelopHistoryStep, imageDevelopSettings) failed with
    -- SQLITE_BUSY_SNAPSHOT (error 517) and popped "database is locked" /
    -- "Can't update this collection". The `.timeout`/BEGIN IMMEDIATE only
    -- protect OUR write; they can't stop LR's snapshot from going stale.
    -- Handing the write to a short-sleep async task lets LR commit and
    -- finalize the publish first, so the external write lands AFTER the
    -- publish transaction rather than racing inside it.
    if #clearedPhotoIds > 0 then
        local catalog = LrApplication.activeCatalog()
        local catalogPath = catalog:getPath()
        local collId = publishedCollection and publishedCollection.localIdentifier or nil
        if catalogPath and collId then
            local ids = table.concat(clearedPhotoIds, ',')
            local nCleared = #clearedPhotoIds
            -- v0.12.4: SELECT changes() right after the UPDATE, output
            -- redirected to a temp file, so we can verify the row count
            -- sqlite3 ACTUALLY touched matches what we expected. Found live
            -- 2026-07-11: a giant 3211-photo single-batch flag-clear
            -- reported rc=0 (success) but had silently missed ~60 rows —
            -- rc=0 only means "no lock/syntax error," not "every row
            -- matched." This surfaces that class of failure immediately
            -- in the log instead of it sitting invisible for days.
            local changesPath = os.tmpname()
            local sql = 'BEGIN IMMEDIATE;'
                     .. ' UPDATE AgRemotePhoto SET photoNeedsUpdating = 0'
                     .. ' WHERE collection = ' .. collId
                     .. ' AND photo IN (' .. ids .. ');'
                     .. ' SELECT changes();'
                     .. ' COMMIT;'
            local cmd = string.format(
                '/usr/bin/sqlite3 -cmd %s %s %s > %s 2>&1',
                shellEscape('.timeout 30000'),
                shellEscape(catalogPath),
                shellEscape(sql),
                shellEscape(changesPath))
            LrTasks.startAsyncTask(function()
                LrTasks.sleep(3)  -- let LR commit + finalize the publish, then go idle
                local rc = execResilient(cmd, 'flag-clear-deferred')
                local actual = nil
                if rc == 0 then
                    local f = io.open(changesPath, 'r')
                    if f then
                        local content = f:read('*a') or ''
                        f:close()
                        actual = tonumber((content:match('(%d+)%s*$')))
                    end
                    if actual and actual ~= nCleared then
                        log(string.format(
                            '  ⚠ flag-clear ROW COUNT MISMATCH: expected %d, sqlite3 actually updated %d — %d flag(s) may not have cleared (collection=%s)',
                            nCleared, actual, nCleared - actual, tostring(collId)))
                    end
                end
                -- v0.12.5: os.remove doesn't exist in LR's sandboxed Lua
                -- (crashed the async task with "attempt to call field
                -- 'remove' (a nil value)", surfacing as a scary LR error
                -- dialog even though the actual flag-clear had already
                -- succeeded by this point). Shell out via the same
                -- LrTasks.execute path already used for everything else.
                LrTasks.execute('/bin/rm -f ' .. shellEscape(changesPath))
                log(string.format('  deferred flag-clear: %d photos, rc=%d%s', nCleared, rc,
                    actual and (', verified=' .. actual) or ''))
            end)
            log(string.format('  flag-clear scheduled (deferred, 3s): %d photos', nCleared))
        else
            log('  skipped batched flag-clear — missing catalogPath or collId')
        end
    end

    -- Flush signatures to sidecar file. v0.6.1: no LR catalog writes,
    -- so no lock contention with our prior sqlite3 flag-clear and no
    -- 517 errors. One io.open(...,'w'); the whole signature table gets
    -- rewritten on each publish.
    if sigsSetCount > 0 then
        local ok = saveSignatures()
        if ok then
            local n = 0; for _ in pairs(loadSignatures()) do n = n + 1 end
            log(string.format('  signatures flushed to sidecar: %d new, %d total',
                sigsSetCount, n))
        else
            log('  signatures sidecar write FAILED (see preceding error)')
        end
    end

    if cnUpload > 0 or cnReplace > 0 then
        pushCacheBustToDarkroom(publishSettings)
    end

    progressScope:done()

    -- End-of-run summary. v0.14.9: switched from a transient bezel to an
    -- always-shown modal — the bezel (even at its 10s max) was easy to
    -- miss during a big batch when attention is on the grid finishing,
    -- not the bezel corner. A modal requires an explicit click, so it
    -- can't be missed, at the cost of interrupting every publish (a
    -- deliberate tradeoff while this plugin's routing is under active
    -- scrutiny — worth revisiting if it becomes annoying for routine use).
    local parts = {}
    if cnSkip    > 0 then parts[#parts+1] = string.format('%d skipped (unchanged)', cnSkip) end
    if cnReplace > 0 then parts[#parts+1] = string.format('%d replaced', cnReplace) end
    if cnUpload  > 0 then parts[#parts+1] = string.format('%d new',      cnUpload) end
    local summary = #parts > 0 and table.concat(parts, ' · ') or 'nothing published'
    if cnFail > 0 then summary = summary .. string.format(' · %d FAILED', cnFail) end
    log('Summary: ' .. summary)
    LrDialogs.message('lr-immich', summary, cnFail > 0 and 'warning' or 'info')
end

----------------------------------------------------------------------------
-- Optional: let users click on a published photo in LR and open it in
-- the Immich web UI.
----------------------------------------------------------------------------
function provider.goToPublishedPhoto(publishSettings, info)
    if info.remoteUrl then
        LrHttp.openUrlInBrowser(info.remoteUrl)
    end
end

return provider
