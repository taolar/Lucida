-- Lucida · 明室 — 严格合规的 Lightroom Classic SDK 桥接模块
-- 仅使用官方 Lr* SDK 接口与安全基础库，零受限全局调用
local App = import 'LrApplication'
local Date = import 'LrDate'
local Dialogs = import 'LrDialogs'
local ExportSession = import 'LrExportSession'
local Files = import 'LrFileUtils'
local Paths = import 'LrPathUtils'
local Tasks = import 'LrTasks'
local UUID = import 'LrUUID'

local J = dofile(Paths.child(_PLUGIN.path, 'Json.lua'))
local function resolveAppPath()
    local home = Paths.getStandardFilePath('home')
    local userApp = Paths.child(Paths.child(home, 'Applications'), 'Lucida.app')
    if Files.exists(userApp) == 'directory' then
        return userApp
    end
    return '/Applications/Lucida.app'
end

local M = {}

local function shellQuote(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function appSupportDir()
    local home = Paths.getStandardFilePath('home')
    return Paths.child(Paths.child(Paths.child(home, 'Library'), 'Application Support'), 'Lucida')
end

local function writeAtomic(path, tbl)
    local tmp = path .. '.tmp.' .. UUID.generateUUID()
    local f = assert(io.open(tmp, 'wb'), '无法写入临时文件：' .. tostring(tmp))
    f:write(J.encode(tbl))
    f:close()
    if Files.exists(path) then
        Files.delete(path)
    end
    assert(Files.move(tmp, path), '原子替换文件失败：' .. tostring(path))
end

local function readJson(path)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local text = f:read('*a')
    f:close()
    if not text or text == '' then return nil end
    local ok, val = pcall(J.decode, text)
    return ok and val or nil
end

local function xmpNeedsAcr(xmpPath)
    local f = io.open(xmpPath, 'rb')
    if not f then return true end
    local text = f:read('*a') or ''
    f:close()
    return text:find('MaskDigest', 1, true) ~= nil
        or text:find('BaseRawDepthTable', 1, true) ~= nil
        or text:find('BaseHighlightGuideTable', 1, true) ~= nil
        or text:find('BaseLayeredDepthTable', 1, true) ~= nil
        or text:find('OriginalInstanceDigest', 1, true) ~= nil
end

local function freshSidecarRaw(photo, now)
    if photo:getRawMetadata('isVirtualCopy') then return nil end
    local rawPath = photo:getRawMetadata('path')
    if not rawPath or rawPath == '' then return nil end
    local stem = Paths.removeExtension(rawPath)
    local xmpPath = stem .. '.xmp'
    if Files.exists(xmpPath) ~= 'file' then
        xmpPath = stem .. '.XMP'
        if Files.exists(xmpPath) ~= 'file' then return nil end
    end
    local editTime = photo:getRawMetadata('lastEditTime')
    local attrs = Files.fileAttributes(xmpPath)
    local xmpTime = attrs and attrs.fileModificationDate
    if type(editTime) ~= 'number' or type(xmpTime) ~= 'number' then return nil end
    if math.abs(now - editTime) < 315360000 and (now - editTime) >= 3 and xmpTime >= math.floor(editTime) then
        if xmpNeedsAcr(xmpPath) then
            local acrPath = stem .. '.acr'
            if Files.exists(acrPath) ~= 'file' then
                acrPath = stem .. '.ACR'
                if Files.exists(acrPath) ~= 'file' then return nil end
            end
            local acrAttrs = Files.fileAttributes(acrPath)
            local acrTime = acrAttrs and acrAttrs.fileModificationDate
            local acrSize = acrAttrs and acrAttrs.fileSize
            if type(acrTime) ~= 'number' or type(acrSize) ~= 'number' or acrSize <= 32 or (acrTime + 2) < math.floor(editTime) then
                return nil
            end
        end
        return rawPath
    end
    return nil
end

local function collectSelection(catalog)
    local photos = catalog:getTargetPhoto() and catalog:getTargetPhotos() or {}
    local selected = {}
    for i, photo in ipairs(photos) do
        selected[i] = {
            index = i,
            localId = tostring(photo.localIdentifier),
            path = tostring(photo:getRawMetadata('path') or ''),
            isVirtualCopy = photo:getRawMetadata('isVirtualCopy') == true,
        }
    end
    local activeFolderPath = nil
    local okSources, sources = Tasks.pcall(function() return catalog:getActiveSources() end)
    if okSources and type(sources) == 'table' then
        for _, src in ipairs(sources) do
            if type(src) == 'table' and src.type and src:type() == 'LrFolder' then
                local okP, folderPath = Tasks.pcall(function() return src:getPath() end)
                if okP and type(folderPath) == 'string' and folderPath ~= '' then
                    activeFolderPath = folderPath
                    break
                end
            end
        end
    end
    return photos, selected, activeFolderPath
end

local function buildExportSettings(folder, colorSpace, format, maxEdge)
    local cfg = {
        LR_exportServiceProvider = 'com.adobe.ag.export.file',
        LR_format = format or 'TIFF',
        LR_export_bitDepth = 16,
        LR_tiff_compressionMethod = 'compressionMethod_None',
        LR_tiff_preserveTransparency = false,
        LR_export_colorSpace = (colorSpace == 'srgb') and 'sRGB' or 'DisplayP3',
        LR_enableHDRDisplay = false,
        LR_export_destinationType = 'specificFolder',
        LR_export_destinationPathPrefix = folder,
        LR_export_useSubfolder = false,
        LR_export_useParentFolder = false,
        LR_collisionHandling = 'overwrite',
        LR_extensionCase = 'lowercase',
        LR_renamingTokensOn = false,
        LR_tokens = '{{image_name}}',
        LR_size_doConstrain = maxEdge ~= nil,
        LR_size_percentage = 100,
        LR_size_resolution = 240,
        LR_size_resolutionUnits = 'inch',
        LR_outputSharpeningOn = false,
        LR_useWatermark = false,
        LR_embeddedMetadataOption = 'all',
        LR_minimizeEmbeddedMetadata = false,
        LR_metadata_keywordOptions = 'flat',
        LR_includeFaceTagsAsKeywords = true,
        LR_includeFaceTagsInIptc = true,
        LR_removeFaceMetadata = false,
        LR_removeLocationMetadata = false,
        LR_contentCredentials_include_status = 'exclude',
        LR_export_videoFileHandling = 'exclude',
        LR_includeVideoFiles = false,
        LR_reimportExportedPhoto = false,
        LR_export_postProcessing = 'doNothing',
        LR_export_externalEditingApp = '',
    }
    if maxEdge then
        cfg.LR_size_maxWidth = maxEdge
        cfg.LR_size_maxHeight = maxEdge
        cfg.LR_size_resizeType = 'longEdge'
        cfg.LR_size_units = 'pixels'
        cfg.LR_size_dontEnlarge = true
    end
    return cfg
end

local function resolveRenderPhotos(cmd, sessionPhotos, catalog)
    if type(cmd.photoPaths) ~= 'table' or #cmd.photoPaths == 0 then
        return sessionPhotos
    end
    local byPath = {}
    for _, p in ipairs(sessionPhotos) do
        local pPath = tostring(p:getRawMetadata('path') or '')
        if pPath ~= '' then
            byPath[pPath] = byPath[pPath] or {}
            byPath[pPath][#byPath[pPath] + 1] = p
        end
    end
    local used = {}
    local resolved = {}
    for i, targetPath in ipairs(cmd.photoPaths) do
        local found = nil
        local bucket = byPath[targetPath]
        if bucket then
            for _, cand in ipairs(bucket) do
                if not used[cand.localIdentifier] then
                    found = cand
                    used[cand.localIdentifier] = true
                    break
                end
            end
        end
        if not found then
            found = catalog:findPhotoByPath(targetPath)
        end
        assert(found, 'Lightroom 编目中找不到照片：' .. tostring(targetPath))
        resolved[i] = found
    end
    return resolved
end

local function handleRender(cmd, sessionPhotos, catalog, sessionDir)
    local photos = resolveRenderPhotos(cmd, sessionPhotos, catalog)
    assert(#photos > 0, '没有可供 Lightroom 渲染的照片。')

    local natReadyDir = cmd.natReadyDir
    local carriersPath = cmd.carriersPath
    local colorSpace = cmd.colorSpace or 'display_p3'
    local maxEdge = cmd.maxEdge
    local fromDng = cmd.fromDng == true
    local cancelFile = Paths.child(sessionDir, 'cancel')
    local workDir = Paths.child(natReadyDir, '_lr_lanes')
    Files.createAllDirectories(workDir)

    -- 1. 收集未落盘或虚拟副本的 XMP/ACR 载体
    if fromDng then
        local now = Date.currentTime()
        local carriers = {}
        local needOriginals, origIdx = {}, {}
        for i = 1, #photos do
            local p = photos[i]
            local fast = freshSidecarRaw(p, now)
            if fast then
                carriers[tostring(i)] = fast
            else
                needOriginals[#needOriginals + 1] = p
                origIdx[p.localIdentifier] = i
            end
        end
        if #needOriginals > 0 then
            local carrierDir = Paths.child(workDir, 'carriers')
            Files.createAllDirectories(carrierDir)
            local sess = ExportSession {
                photosToExport = needOriginals,
                exportSettings = buildExportSettings(carrierDir, colorSpace, 'ORIGINAL', nil),
            }
            for _, rendition in sess:renditions() do
                if Files.exists(cancelFile) == 'file' then break end
                local ok, exported = rendition:waitForRender()
                assert(ok, 'LR 导出当前编辑参数失败：' .. tostring(exported))
                carriers[tostring(origIdx[rendition.photo.localIdentifier])] = exported
            end
        end
        writeAtomic(carriersPath, carriers)
        if cmd.carriersOnly == true then
            return
        end
    end

    -- 2. 4 路并发 ExportSession 流式渲染 TIFF 参考图/直出图
    local total = #photos
    local laneCount = math.min(4, total)
    local active = laneCount
    local lrErr = nil

    for lane = 1, laneCount do
        local lanePhotos, laneIndices = {}, {}
        for i = lane, total, laneCount do
            local p = photos[i]
            lanePhotos[#lanePhotos + 1] = p
            laneIndices[p.localIdentifier] = i
        end
        local laneFolder = Paths.child(workDir, 'lane-' .. tostring(lane))
        Files.createAllDirectories(laneFolder)
        Tasks.startAsyncTask(function()
            local ok, reason = Tasks.pcall(function()
                local sess = ExportSession {
                    photosToExport = lanePhotos,
                    exportSettings = buildExportSettings(laneFolder, colorSpace, 'TIFF', maxEdge),
                }
                for _, rendition in sess:renditions() do
                    if Files.exists(cancelFile) == 'file' or lrErr then break end
                    local rendered, tiff = rendition:waitForRender()
                    assert(rendered, 'LR 显影失败：' .. tostring(tiff))
                    local idx = laneIndices[rendition.photo.localIdentifier]
                    writeAtomic(Paths.child(natReadyDir, tostring(idx) .. '.json'), { tiff = tiff })
                end
            end)
            if not ok then
                lrErr = lrErr or tostring(reason)
                pcall(writeAtomic, Paths.child(natReadyDir, '_abort.json'), { error = tostring(reason) })
            end
            active = active - 1
        end)
    end

    while active > 0 do
        Tasks.sleep(0.10)
    end
    if lrErr then error(lrErr) end
end

local function runSessionLoop(sessionDir, sessionId, initialPhotos)
    local photos = initialPhotos or {}
    local cmdFile = Paths.child(sessionDir, 'lr-cmd.json')
    local hbFile = Paths.child(sessionDir, 'app-heartbeat')
    local startedAt = os.time()
    local lastCmdId = nil

    while true do
        local cmd = Files.exists(cmdFile) == 'file' and readJson(cmdFile) or nil
        if cmd and cmd.id and cmd.id ~= lastCmdId then
            lastCmdId = cmd.id
            if Files.exists(cmdFile) then
                pcall(Files.delete, cmdFile)
            end
            if cmd.cmd == 'close' then
                break
            elseif cmd.cmd == 'ping' then
                local catalog = App.activeCatalog()
                if cmd.respPath then
                    writeAtomic(cmd.respPath, {
                        ok = true,
                        catalogPath = tostring(catalog and catalog:getPath() or ''),
                        selectedCount = #photos,
                    })
                end
            elseif cmd.cmd == 'refresh_selection' then
                local ok, payload = Tasks.pcall(function()
                    local catalog = App.activeCatalog()
                    local newPhotos, newSelected, activeFolder = collectSelection(catalog)
                    photos = newPhotos
                    local info = {
                        sessionId = sessionId,
                        sessionDir = sessionDir,
                        catalogPath = tostring(catalog:getPath() or ''),
                        activeFolderPath = activeFolder,
                        selectedPhotos = newSelected,
                    }
                    writeAtomic(Paths.child(sessionDir, 'session.json'), info)
                    return info
                end)
                if cmd.respPath then
                    if ok then
                        writeAtomic(cmd.respPath, { ok = true, session = payload })
                    else
                        writeAtomic(cmd.respPath, { ok = false, error = tostring(payload) })
                    end
                end
            elseif cmd.cmd == 'set_gps' then
                local ok, err = Tasks.pcall(function()
                    local catalog = App.activeCatalog()
                    local status = catalog:withWriteAccessDo('Lucida：更新定位标签', function()
                        for path, loc in pairs(cmd.locations or {}) do
                            local photo = catalog:findPhotoByPath(path)
                            if photo then photo:setRawMetadata('gps', loc) end
                        end
                    end, { timeout = 60 })
                    assert(status == 'executed', 'Lightroom 编目写入超时')
                end)
                if cmd.respPath then
                    writeAtomic(cmd.respPath, { ok = ok, error = not ok and tostring(err) or nil })
                end
            elseif cmd.cmd == 'render' then
                local ok, err = Tasks.pcall(function()
                    handleRender(cmd, photos, App.activeCatalog(), sessionDir)
                end)
                if cmd.respPath then
                    writeAtomic(cmd.respPath, { ok = ok, error = not ok and tostring(err) or nil })
                end
            end
        end

        -- 稳健看门狗：启动宽限 120s，心跳超时 45s
        local now = os.time()
        local f = io.open(hbFile, 'rb')
        if f then
            local ts = tonumber(f:read('*a') or '')
            f:close()
            if ts and (now - ts) > 45 then break end
        elseif (now - startedAt) > 120 then
            break
        end

        Tasks.sleep(0.12)
    end

    pcall(Files.delete, sessionDir)
end

local function createSessionFiles()
    local supportDir = appSupportDir()
    local sessionsDir = Paths.child(supportDir, 'sessions')
    local sessionId = UUID.generateUUID()
    local sessionDir = Paths.child(sessionsDir, sessionId)
    Files.createAllDirectories(sessionDir)

    local catalog = App.activeCatalog()
    local photos, selected, activeFolder = collectSelection(catalog)
    local info = {
        sessionId = sessionId,
        sessionDir = sessionDir,
        catalogPath = tostring(catalog:getPath() or ''),
        activeFolderPath = activeFolder,
        selectedPhotos = selected,
    }
    writeAtomic(Paths.child(sessionDir, 'session.json'), info)
    writeAtomic(Paths.child(supportDir, 'active-session.json'), {
        sessionId = sessionId,
        sessionDir = sessionDir,
        timestamp = os.time(),
    })
    return sessionDir, sessionId, photos, info
end

function M.openSessionAndLaunch()
    Tasks.startAsyncTask(function()
        local appPath = resolveAppPath()
        if Files.exists(appPath) ~= 'directory' then
            Dialogs.message('找不到 Lucida（明室）', '请确认 ~/Applications/Lucida.app 或 /Applications/Lucida.app 已正确安装。', 'critical')
            return
        end

        local ok, sessionDir, sessionId, photos = Tasks.pcall(function()
            local d, id, p = createSessionFiles()
            return d, id, p
        end)
        if not ok then
            Dialogs.message('Lucida（明室）初始化失败', tostring(sessionDir), 'critical')
            return
        end

        local launchCmd = '/usr/bin/open -a ' .. shellQuote(appPath) .. ' --args --session ' .. shellQuote(sessionDir)
        local rc = Tasks.execute(launchCmd)
        if rc ~= 0 then
            Dialogs.message('无法启动 Lucida（明室）', '启动命令返回错误码：' .. tostring(rc), 'critical')
            pcall(Files.delete, sessionDir)
            return
        end

        runSessionLoop(sessionDir, sessionId, photos)
    end)
end

function M.startBackgroundDaemon()
    Tasks.startAsyncTask(function()
        local supportDir = appSupportDir()
        Files.createAllDirectories(supportDir)
        local token = UUID.generateUUID()
        local tokenFile = Paths.child(supportDir, 'lr-daemon-token.json')
        local reqFile = Paths.child(supportDir, 'lr-daemon-req.json')
        pcall(writeAtomic, tokenFile, { token = token, startedAt = os.time() })

        while true do
            local t = readJson(tokenFile)
            if t and t.token and t.token ~= token then
                break
            end
            if Files.exists(reqFile) == 'file' then
                local req = readJson(reqFile)
                pcall(Files.delete, reqFile)
                if req and req.cmd == 'create_session' and req.respPath then
                    local ok, sessionDir, sessionId, photos, info = Tasks.pcall(function()
                        return createSessionFiles()
                    end)
                    if ok then
                        pcall(writeAtomic, req.respPath, { ok = true, sessionDir = sessionDir, session = info })
                        Tasks.startAsyncTask(function()
                            runSessionLoop(sessionDir, sessionId, photos)
                        end)
                    else
                        pcall(writeAtomic, req.respPath, { ok = false, error = tostring(sessionDir) })
                    end
                end
            end
            Tasks.sleep(0.35)
        end
    end)
end

return M
