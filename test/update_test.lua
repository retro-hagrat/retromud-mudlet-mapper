-- usage: lua update_test.lua <body.lua>
-- Self-update (75_update): newer repository versions install, nothing else does.
local dir = arg[0]:match("^(.*)/[^/]*$") or "."
local S = dofile(dir .. "/mudlet_stub.lua")

local home = os.tmpname() .. ".d"
assert(os.execute("mkdir -p " .. home .. "/rmap-update"))
local installed, remote, log, urls

local function boot()
    S.reset()
    S.install()
    S.load(arg[1])
    log, urls = {}, {}
    _G.getMudletHomeDir = function() return home end
    _G.lfs = { mkdir = function() end }
    _G.yajl = { to_value = function()
        local list = {}
        for n, v in pairs(remote) do list[#list + 1] = { mpackage = n, version = v } end
        return { packages = list }
    end }
    _G.getPackageInfo = function(n) return installed[n] or "" end
    _G.downloadFile = function(path, url) urls[#urls + 1] = { path = path, url = url } end
    _G.uninstallPackage = function(n) log[#log + 1] = "-" .. n; installed[n] = nil end
    _G.installPackage = function(p)
        local n = p:match("([^/]+)%.mpackage$")
        log[#log + 1] = "+" .. n
        installed[n] = remote[n]
    end
    S.fire("sysLoadEvent")
end

-- answer every pending download, packages with `body`
local function serve(body)
    local i = 1
    while urls[i] do
        local f = assert(io.open(urls[i].path, "wb"))
        f:write(urls[i].path:match("json$") and "{}" or body)
        f:close()
        S.fire("sysDownloadDone", urls[i].path)
        i = i + 1
    end
end

local function runTimers()
    for _, t in ipairs(S.timers) do if t.secs == 0 then t.fn() end end
end

local ZIP = "PK\003\004 data PK\005\006"

installed = { ["retromud-mapper"] = "0.0.9", ["retromud-gui"] = "0.0.6" }
remote = { ["retromud-mapper"] = "0.0.10", ["retromud-gui"] = "0.0.7" }
boot()
assert(rmap.update.newer("0.0.10", "0.0.9") and not rmap.update.newer("0.0.9", "0.0.10"))
assert(not rmap.update.newer("1.0", "1.0.0"))
S.fire("sysConnectionEvent")
serve(ZIP)
runTimers()
assert(table.concat(log, " ") ==
    "-retromud-mapper +retromud-mapper -retromud-gui +retromud-gui", table.concat(log, " "))

-- same or older in the repository, and a package that is not installed
installed = { ["retromud-mapper"] = "0.0.11" }
boot()
S.fire("sysConnectionEvent")
serve(ZIP)
runTimers()
assert(#urls == 1 and #log == 0)

-- a broken download replaces nothing
installed = { ["retromud-mapper"] = "0.0.9" }
boot()
S.fire("sysConnectionEvent")
serve("<html>404</html>")
runTimers()
assert(#urls == 2 and #log == 0)

-- off stops the connection check; `rmap update` still works; errors free the updater
boot()
S.alias("rmap autoupdate off")
S.fire("sysConnectionEvent")
assert(#urls == 0)
S.alias("rmap update")
S.fire("sysDownloadError", "offline", urls[1].path)
S.alias("rmap update")
assert(#urls == 2)
S.alias("rmap autoupdate on")
assert(rmap.update.enabled())

os.execute("rm -rf " .. home)
print("update_test ok")
