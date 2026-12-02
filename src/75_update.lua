-- 75_update: keeps retromud-mapper and retromud-gui current from the Mudlet
-- package repository (packages.mudlet.org). One updater for both: the GUI
-- depends on the mapper, so it is always here when the GUI is.
-- Checks on each connection, never on install, so a bad index cannot loop.
-- Only a newer version installs. `rmap autoupdate off` is kept in map user data.

rmap.update = {}
local U = rmap.update

local REPO = "https://raw.githubusercontent.com/Mudlet/mudlet-package-repository/main/packages/"
local PACKAGES = { "retromud-mapper", "retromud-gui" }   -- install order
local PREF = "rmap.autoupdate"
local run   -- the check in progress

function U.enabled() return getMapUserData(PREF) ~= "off" end
function U.setEnabled(on) setMapUserData(PREF, on and "on" or "off") end

function U.newer(a, b)
    local x, y = {}, {}
    for n in a:gmatch("%d+") do x[#x + 1] = tonumber(n) end
    for n in b:gmatch("%d+") do y[#y + 1] = tonumber(n) end
    for i = 1, math.max(#x, #y) do
        if (x[i] or 0) ~= (y[i] or 0) then return (x[i] or 0) > (y[i] or 0) end
    end
    return false
end

local function dir() return getMudletHomeDir() .. "/rmap-update" end

local function fail(msg)
    local manual = run.manual
    run = nil
    -- a connection check stays quiet: offline is not news at every login
    if manual then rmap.out("update: " .. msg, "err") end
end

-- A complete zip: local header at the start, end-of-directory record present.
-- An error page or a cut-off download must never replace a working package.
local function isPackage(path)
    local f = io.open(path, "rb")
    if not f then return false end
    local s = f:read("*a")
    f:close()
    return s:sub(1, 2) == "PK" and s:find("PK\005\006", 1, true) ~= nil
end

local function install(list)
    -- Replacing this package kills rmap, so use only locals and Mudlet calls.
    tempTimer(0, function()
        for _, p in ipairs(list) do
            uninstallPackage(p.name)
            installPackage(p.path)
            if getPackageInfo(p.name, "version") == p.version then
                cecho("\n<green>[rmap]<reset> updated " .. p.name .. " to " .. p.version .. "\n")
            else
                cecho("\n<red>[rmap]<reset> update of " .. p.name
                    .. " failed. Install this file in the Package Manager: " .. p.path .. "\n")
            end
        end
    end)
end

local function nextDownload()
    local p = run.queue[run.i]
    if not p then
        local list = run.queue
        run = nil
        return install(list)
    end
    rmap.out("update: downloading " .. p.name .. " " .. p.version)
    downloadFile(p.path, REPO .. p.name .. ".mpackage")
end

local function readIndex(path)
    local f = io.open(path, "rb")
    if not f then return fail("cannot read the package index") end
    local s = f:read("*a")
    f:close()
    local ok, index = pcall(yajl.to_value, s)
    if not ok or type(index) ~= "table" or type(index.packages) ~= "table" then
        return fail("the package index is not readable")
    end
    local remote = {}
    for _, e in ipairs(index.packages) do
        if type(e) == "table" and type(e.version) == "string" then
            remote[e.mpackage or ""] = e.version
        end
    end
    local queue = {}
    for _, name in ipairs(PACKAGES) do
        local have = getPackageInfo(name, "version")
        if have and have ~= "" and remote[name] and U.newer(remote[name], have) then
            queue[#queue + 1] = { name = name, version = remote[name],
                path = dir() .. "/" .. name .. ".mpackage" }
        end
    end
    if #queue == 0 then
        local manual = run.manual
        run = nil
        if manual then rmap.out("update: everything is up to date", "ok") end
        return
    end
    run.queue, run.i = queue, 1
    nextDownload()
end

function U.check(manual)
    if run then
        run.manual = run.manual or manual
        return
    end
    run = { manual = manual, index = dir() .. "/index.json" }
    lfs.mkdir(dir())
    downloadFile(run.index, REPO .. "mpkg.packages.json")
end

local function expected()
    if not run then return nil end
    return run.queue and run.queue[run.i].path or run.index
end

rmap.inits[#rmap.inits + 1] = function()
    run = nil
    rmap.on("sysConnectionEvent", function()
        if U.enabled() then U.check(false) end
    end)
    rmap.on("sysDownloadDone", function(_, path)
        if path ~= expected() then return end
        if not run.queue then return readIndex(path) end
        if not isPackage(path) then return fail("the download of " .. path .. " is broken") end
        run.i = run.i + 1
        nextDownload()
    end)
    rmap.on("sysDownloadError", function(_, err, path)
        if path ~= expected() then return end
        fail("download failed: " .. tostring(err))
    end)
end
