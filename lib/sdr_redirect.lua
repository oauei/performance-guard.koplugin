-- lib/sdr_redirect.lua
-- Centralizes document .sdr metadata from external MicroSD storage to fast internal storage

local DataStorage = require("datastorage")
local logger = require("logger")
local util = require("util")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")

local _dump_mod = nil
local function getDump()
    if not _dump_mod then
        _dump_mod = require("dump")
    end
    return _dump_mod
end

local _luasettings_mod = nil
local function getLuaSettings()
    if not _luasettings_mod then
        _luasettings_mod = require("luasettings")
    end
    return _luasettings_mod
end

local _ensured_dirs = {}

local SdrRedirect = {
    enabled = true,
    initialized = false,
    orig_getSidecarDir = nil,
    orig_flush = nil,
}

local function safeAttr(path, attr)
    if type(path) ~= "string" or path == "" then return nil end
    local fn = lfs.symlinkattributes or lfs.attributes
    if type(fn) ~= "function" then return nil end
    local ok, val = pcall(fn, path, attr)
    return ok and val or nil
end

local function isExternalStorage(path)
    if type(path) ~= "string" or path == "" then return false end
    if path:find("%z") or path:find("%.%.") or path:lower():find("%%2e%%2e") then
        return false
    end
    if path:sub(1, 18) == "/storage/emulated/" or path:sub(1, 8) == "/sdcard/" or path:sub(1, 6) == "/data/" then
        return false
    end
    if path:sub(1, 14) == "/mnt/media_rw/" then
        return true
    end
    local ext_id = path:match("^/storage/([^/]+)")
    if ext_id and ext_id ~= "emulated" and ext_id ~= "self" then
        return true
    end
    return false
end

local function normalizeSegments(path)
    local clean = tostring(path or ""):gsub("%z", "")
    clean = clean:gsub("%%[2][eE]%%[2][eE]", "..")
    local parts = {}
    for segment in clean:gmatch("[^/]+") do
        if segment == ".." then
            if #parts > 0 then
                table.remove(parts)
            end
        elseif segment ~= "." and segment ~= "" then
            parts[#parts + 1] = segment
        end
    end
    return table.concat(parts, "/")
end

local function getRedirectedSdrDir(doc_path)
    if not doc_path or doc_path == "" then return "" end
    local docsettings_dir = DataStorage:getDocSettingsDir()
    local clean_doc = doc_path:gsub("%z", "")
    local dir_part, base_part = clean_doc:match("^(.*)/([^/]+)$")
    local stripped
    if base_part then
        local base_no_ext = base_part:match("^(.*)%.") or base_part
        stripped = (dir_part ~= "" and (dir_part .. "/") or "") .. base_no_ext
    else
        stripped = clean_doc:match("^(.*)%.") or clean_doc
    end
    local normalized = normalizeSegments(stripped)
    return docsettings_dir .. "/" .. normalized .. ".sdr"
end

function SdrRedirect.isExternalStoragePath(path)
    return isExternalStorage(path)
end

function SdrRedirect.getRedirectedPath(doc_path)
    return getRedirectedSdrDir(doc_path)
end

function SdrRedirect.init(_plugin_instance)
    if SdrRedirect.initialized then return end

    local ok_ds, DocSettings = pcall(require, "docsettings")
    if not ok_ds or not DocSettings then
        logger.err("[PerformanceGuard] Failed to require docsettings module")
        return
    end

    if not DocSettings._perf_guard_patched then
        DocSettings._perf_guard_patched = true

        SdrRedirect.orig_getSidecarDir = DocSettings.getSidecarDir
        DocSettings.getSidecarDir = function(self_ds, doc_path, force_location)
            if SdrRedirect.enabled and isExternalStorage(doc_path) then
                if force_location == nil or force_location == "dir" then
                    return getRedirectedSdrDir(doc_path)
                end
            end
            return SdrRedirect.orig_getSidecarDir(self_ds, doc_path, force_location)
        end

        SdrRedirect.orig_flush = DocSettings.flush
        DocSettings.flush = function(self_ds, data, no_custom_metadata)
            data = data or self_ds.data
            local doc_path = data and data.doc_path or (self_ds.data and self_ds.data.doc_path)

            if SdrRedirect.enabled and isExternalStorage(doc_path) and type(self_ds.sidecar_filename) == "string" and self_ds.sidecar_filename ~= "" then
                local target_dir = getRedirectedSdrDir(doc_path)
                if target_dir == "" then
                    return SdrRedirect.orig_flush(self_ds, data, no_custom_metadata)
                end
                if not _ensured_dirs[target_dir] then
                    local ok_mk, mk_res = pcall(util.makePath, target_dir)
                    if ok_mk and mk_res ~= false then
                        _ensured_dirs[target_dir] = true
                    else
                        logger.warn("[PerformanceGuard] util.makePath failed for:", target_dir)
                    end
                end

                local dump_fn = getDump()
                local ser_data = dump_fn(data, nil, true)
                local sidecar_file = target_dir .. "/" .. self_ds.sidecar_filename
                logger.dbg("[PerformanceGuard] Redirecting SDR write to internal flash:", sidecar_file)

                local ls = getLuaSettings()
                local directory_updated = ls and ls.backup and ls:backup(sidecar_file) or false
                local ok_w = util.writeToFile(ser_data, sidecar_file, true, true, directory_updated)
                if ok_w == false then
                    logger.err("[PerformanceGuard] Redirected SDR writeToFile failed:", sidecar_file)
                end

                if not no_custom_metadata then
                    local custom_cover = self_ds.getCustomCoverFile and self_ds:getCustomCoverFile()
                    if custom_cover and safeAttr(custom_cover, "mode") == "file" then
                        local _, fname = util.splitFilePathName(custom_cover)
                        if fname and fname ~= "" then
                            local dest_cover = target_dir .. "/" .. fname
                            if custom_cover ~= dest_cover then
                                local ok_cp, cp_res = pcall(ffiutil.copyFile, custom_cover, dest_cover)
                                local src_sz = safeAttr(custom_cover, "size")
                                local dst_sz = safeAttr(dest_cover, "size")
                                if ok_cp and cp_res == true and dst_sz and (not src_sz or dst_sz == src_sz) then
                                    local ok_rm, rm_err = os.remove(custom_cover)
                                    if not ok_rm then
                                        logger.warn("[PerformanceGuard] Failed to remove moved custom cover:", tostring(rm_err))
                                    end
                                    self_ds:getCustomCoverFile(true)
                                else
                                    logger.warn("[PerformanceGuard] Custom cover copy failed; preserving original:", custom_cover)
                                end
                            end
                        end
                    end
                end
                return
            end

            return SdrRedirect.orig_flush(self_ds, data, no_custom_metadata)
        end
    end

    SdrRedirect.initialized = true
    logger.info("[PerformanceGuard] SdrRedirect initialized successfully")
end

local function copyAndVerifyFile(src, dst)
    if safeAttr(src, "mode") ~= "file" then
        return false, "Source is not a regular file"
    end
    local dest_dir = dst:match("^(.*)/[^/]+$")
    if dest_dir then pcall(util.makePath, dest_dir .. "/") end

    -- Do not overwrite a newer existing internal file
    local src_mtime = safeAttr(src, "modification")
    local dst_mtime = safeAttr(dst, "modification")
    if dst_mtime and src_mtime and dst_mtime >= src_mtime and safeAttr(dst, "mode") == "file" then
        return true, "kept_newer_internal"
    end

    local tmp_dst = dst .. ".tmp"
    if ffiutil and ffiutil.copyFile then
        local ok, res = pcall(ffiutil.copyFile, src, tmp_dst)
        if ok and res == true then
            local src_size = safeAttr(src, "size")
            local dst_size = safeAttr(tmp_dst, "size")
            if src_size and dst_size and src_size == dst_size then
                if os.rename(tmp_dst, dst) then
                    return true
                end
            end
        end
        pcall(os.remove, tmp_dst)
    end

    local rf = io.open(src, "rb")
    if not rf then return false, "Cannot open source file" end

    local wf = io.open(tmp_dst, "wb")
    if not wf then
        rf:close()
        return false, "Cannot create destination file"
    end

    local write_ok = true
    while true do
        local chunk = rf:read(65536)
        if not chunk then break end
        if not wf:write(chunk) then
            write_ok = false
            break
        end
    end
    rf:close()
    if write_ok then
        write_ok = (wf:flush() ~= nil)
    end
    local close_ok = wf:close()
    if not write_ok or not close_ok then
        pcall(os.remove, tmp_dst)
        return false, "Write failed"
    end

    -- Verify size before atomic rename
    local src_size = safeAttr(src, "size")
    local dst_size = safeAttr(tmp_dst, "size")
    if src_size and dst_size and src_size == dst_size then
        if os.rename(tmp_dst, dst) then
            return true
        end
        pcall(os.remove, tmp_dst)
        return false, "Rename failed"
    end
    pcall(os.remove, tmp_dst)
    return false, "Verification failed: size mismatch"
end

local _system_dirs = {
    ["android"] = true,
    ["dcim"] = true,
    ["download"] = true,
    ["downloads"] = true,
    ["music"] = true,
    ["movies"] = true,
    ["pictures"] = true,
    ["lost.dir"] = true,
    [".thumbnails"] = true,
}

--- Recursively finds all .sdr directories within a path, skipping non-book system folders at mount root
local function findSdrFolders(root_dir, results, seen_sdr, seen_dirs, depth)
    results = results or {}
    seen_sdr = seen_sdr or {}
    seen_dirs = seen_dirs or {}
    depth = depth or 1
    if depth > 15 or not root_dir or seen_dirs[root_dir] then return results end
    seen_dirs[root_dir] = true

    if safeAttr(root_dir, "mode") ~= "directory" then
        return results
    end

    local ok_dir, iter, dir_obj = pcall(lfs.dir, root_dir)
    if not ok_dir or not iter then return results end

    for item in iter, dir_obj do
        if item ~= "." and item ~= ".." then
            local item_lower = item:lower()
            if depth > 1 or not _system_dirs[item_lower] then
                local full_path = root_dir .. "/" .. item
                local mode = safeAttr(full_path, "mode")
                if mode == "directory" then
                    if item:sub(-4) == ".sdr" then
                        if not seen_sdr[full_path] then
                            seen_sdr[full_path] = true
                            table.insert(results, full_path)
                        end
                    else
                        findSdrFolders(full_path, results, seen_sdr, seen_dirs, depth + 1)
                    end
                end
            end
        end
    end
    return results
end

--- Scans external MicroSD storage and migrates all .sdr folders to internal storage
function SdrRedirect.migrateExternalSdr(progress_callback, on_complete)
    if SdrRedirect._migrating then
        local busy_res = { total = 0, migrated = 0, files = 0, failed = 0, busy = true }
        if on_complete then pcall(on_complete, busy_res) end
        return busy_res
    end
    SdrRedirect._migrating = true

    local docsettings_dir = DataStorage:getDocSettingsDir()
    local sdr_folders = {}

    local scan_roots = {}
    local seen_roots = {}
    local function addScanRoot(dir)
        if type(dir) == "string" and dir ~= "" and not seen_roots[dir] then
            seen_roots[dir] = true
            if isExternalStorage(dir) and safeAttr(dir, "mode") == "directory" then
                table.insert(scan_roots, dir)
            end
        end
    end

    -- 1. Scan all external mounts under /storage/
    if safeAttr("/storage", "mode") == "directory" then
        local ok_d, iter, dir_obj = pcall(lfs.dir, "/storage")
        if ok_d and iter then
            for mount in iter, dir_obj do
                if mount ~= "." and mount ~= ".." and mount ~= "emulated" and mount ~= "self" then
                    local mount_path = "/storage/" .. mount
                    if safeAttr(mount_path, "mode") == "directory" then
                        addScanRoot(mount_path)
                    end
                end
            end
        end
    end

    -- 2. Scan all external mounts under /mnt/media_rw/
    if safeAttr("/mnt/media_rw", "mode") == "directory" then
        local ok_d, iter, dir_obj = pcall(lfs.dir, "/mnt/media_rw")
        if ok_d and iter then
            for mount in iter, dir_obj do
                if mount ~= "." and mount ~= ".." then
                    local mount_path = "/mnt/media_rw/" .. mount
                    if safeAttr(mount_path, "mode") == "directory" then
                        addScanRoot(mount_path)
                    end
                end
            end
        end
    end

    -- 3. Include Kokomga download dir and user home_dir (if external and not already covered)
    local ok_pl, PluginLoader = pcall(require, "pluginloader")
    local loaded = ok_pl and PluginLoader and PluginLoader.loaded_plugins or nil
    local komga = loaded and loaded["kokomga"]
    local komga_dl = nil
    if komga and type(komga.getDownloadDir) == "function" then
        local ok_dl, d = pcall(komga.getDownloadDir, komga)
        if ok_dl then komga_dl = d end
    end
    if not komga_dl then
        local ok_ds, DataStorageMod = pcall(require, "datastorage")
        local ok_ls, LuaSettings = pcall(require, "luasettings")
        if ok_ds and ok_ls and DataStorageMod and LuaSettings then
            local ok_k, ks = pcall(LuaSettings.open, LuaSettings, DataStorageMod:getSettingsDir() .. "/kokomga.lua")
            if ok_k and ks and ks.readSetting then
                komga_dl = ks:readSetting("download_dir")
            end
        end
    end
    addScanRoot(komga_dl)

    if G_reader_settings and G_reader_settings.readSetting then
        addScanRoot(G_reader_settings:readSetting("home_dir"))
    end

    -- Scan all discovered external roots, tracking seen .sdr paths to prevent duplicates
    local seen_sdr = {}
    for _, root in ipairs(scan_roots) do
        findSdrFolders(root, sdr_folders, seen_sdr)
    end

    local total_folders = #sdr_folders
    local migrated_folders = 0
    local migrated_files = 0
    local failed_folders = 0

    logger.info(string.format("[PerformanceGuard] Found %d .sdr folders on external storage to migrate", total_folders))

    local function processFolder(idx)
        local sdr_dir = sdr_folders[idx]
        local norm_sdr = normalizeSegments(sdr_dir)
        local target_sdr = docsettings_dir .. "/" .. norm_sdr
        pcall(util.makePath, target_sdr .. "/")

        local folder_ok = true
        local files_in_dir = {}

        local ok_d, iter, dir_obj = pcall(lfs.dir, sdr_dir)
        if not ok_d or not iter then
            folder_ok = false
            logger.warn("[PerformanceGuard] Cannot read .sdr folder:", tostring(sdr_dir))
        else
            for fname in iter, dir_obj do
                if fname ~= "." and fname ~= ".." then
                    table.insert(files_in_dir, fname)
                end
            end
        end

        local copied_sources = {}
        if folder_ok then
            for _, fname in ipairs(files_in_dir) do
                local src_file = sdr_dir .. "/" .. fname
                local dst_file = target_sdr .. "/" .. fname
                local mode = safeAttr(src_file, "mode")
                if mode == "file" then
                    local ok_copy, err = copyAndVerifyFile(src_file, dst_file)
                    if ok_copy then
                        copied_sources[#copied_sources + 1] = src_file
                    else
                        folder_ok = false
                        logger.err(string.format("[PerformanceGuard] Migration error copying %s to %s: %s", src_file, dst_file, tostring(err)))
                    end
                elseif mode ~= nil then
                    folder_ok = false
                    logger.warn("[PerformanceGuard] Skipping non-file entry in .sdr:", src_file, tostring(mode))
                end
            end
        end

        -- Delete source files only after ALL files in the folder copied & verified cleanly
        if folder_ok then
            for _, src_file in ipairs(copied_sources) do
                local ok_rm, rm_err = os.remove(src_file)
                if ok_rm then
                    migrated_files = migrated_files + 1
                else
                    folder_ok = false
                    logger.warn("[PerformanceGuard] Failed to remove migrated file:", src_file, tostring(rm_err))
                end
            end
        end

        if folder_ok then
            local ok_rd = pcall(lfs.rmdir, sdr_dir)
            if not ok_rd then pcall(os.remove, sdr_dir) end
            migrated_folders = migrated_folders + 1
        else
            failed_folders = failed_folders + 1
        end

        if progress_callback then
            pcall(progress_callback, idx, total_folders, migrated_folders)
        end
    end

    local ok_ui, UIManager = pcall(require, "ui/uimanager")
    local can_async = on_complete and ok_ui and UIManager and UIManager.scheduleIn

    if can_async then
        local BATCH_SIZE = 5
        local current_idx = 1

        local function finishAsync()
            SdrRedirect._migrating = false
            local res = {
                total = total_folders,
                migrated = migrated_folders,
                files = migrated_files,
                failed = failed_folders,
            }
            logger.info(string.format("[PerformanceGuard] Sliced migration complete: %d folders migrated (%d files), %d failed",
                migrated_folders, migrated_files, failed_folders))
            pcall(on_complete, res)
        end

        local function step()
            local ok_step, step_err = pcall(function()
                local count = 0
                while current_idx <= total_folders and count < BATCH_SIZE do
                    processFolder(current_idx)
                    current_idx = current_idx + 1
                    count = count + 1
                end
            end)
            if not ok_step then
                logger.err("[PerformanceGuard] Migration step failed:", tostring(step_err))
                failed_folders = failed_folders + 1
                finishAsync()
                return
            end

            if current_idx <= total_folders then
                UIManager:scheduleIn(0.02, step)
            else
                finishAsync()
            end
        end

        if total_folders == 0 then
            SdrRedirect._migrating = false
            local res = { total = 0, migrated = 0, files = 0, failed = 0 }
            pcall(on_complete, res)
            return res
        end

        UIManager:scheduleIn(0.02, step)
        return {
            total = total_folders,
            migrated = 0,
            files = 0,
            failed = 0,
        }
    end

    -- Synchronous fallback
    for idx = 1, total_folders do
        pcall(processFolder, idx)
    end
    SdrRedirect._migrating = false

    logger.info(string.format("[PerformanceGuard] Migration complete: %d folders migrated (%d files), %d failed",
        migrated_folders, migrated_files, failed_folders))

    return {
        total = total_folders,
        migrated = migrated_folders,
        files = migrated_files,
        failed = failed_folders,
    }
end

function SdrRedirect.enable()
    SdrRedirect.enabled = true
end

function SdrRedirect.disable()
    SdrRedirect.enabled = false
end

function SdrRedirect.isEnabled()
    return SdrRedirect.enabled
end

return SdrRedirect
