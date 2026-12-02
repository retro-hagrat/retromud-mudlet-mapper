-- 80_commands: all aliases (`rmap <command>`).
-- Contract (docs/design.md): rmap start/stop/goto/path/where/scan/undo/fix/
-- save/load/prompt(Phase 6)/exits/fail/debug/ui/reload/help. Pure
-- consumer of the other modules.
-- Phase 3: where, scan, undo (start/stop only toggle rmap.mapping, which
-- lets `rmap where` create an orphan room when nothing matches).

rmap.commands = {}

function rmap.commands.help()
    rmap.out("retromud " .. rmap.version .. " - RetroMUD auto-mapper")
    for _, c in ipairs({
        { "rmap help", "show this text" },
        { "rmap start|stop", "mapping on/off (where may create a room)" },
        { "rmap where", "re-sync position from the room you are in" },
        { "rmap scan", "peer every exit of this room and map the stubs" },
        { "rmap undo", "remove the last auto-created room" },
        { "rmap update", "check for a newer mapper and GUI now" },
        { "rmap autoupdate on|off", "update by itself when you connect (default on)" },
        { "rmap area [name]", "show, or pin, the area new rooms go into (default: their origin room's)" },
    }) do
        rmap.out(string.format("  <cyan>%-24s<reset>%s", c[1], c[2]), "markup")
    end
end

local T, B = rmap.track, rmap.build

-- the choice is remembered across sessions (see 45_seed)
function rmap.commands.start()
    rmap.setMapping(true)
    rmap.seed.remember("on")
    rmap.out("mapping on", "ok")
end
function rmap.commands.stop()
    rmap.setMapping(false)
    rmap.seed.remember("off")
    rmap.out("mapping off", "ok")
end

-- Every where/scan run gets a fresh id; its callbacks drop out once the
-- job was cancelled or replaced, so a late reply never revives it.
local function startJob(name)
    rmap.job = name
    rmap.jobId = (rmap.jobId or 0) + 1
    return rmap.jobId
end
local function live(id) return rmap.job ~= nil and rmap.jobId == id end

local function finish(msg, cb, ok)
    rmap.job = nil
    T.focus()
    if msg then rmap.out(msg, ok and "ok" or "skip") end
    if cb then cb(ok) end
end

-- Neighbour of room `id` through exit `ex` (linked or special), or nil.
local function beyond(id, ex)
    return getRoomExits(id)[ex] or getSpecialExitsSwap(id)[ex]
end

-- Peer each exit of `b` and drop candidate rooms whose known neighbour
-- through that exit has another fingerprint. Calls done(room or nil).
local function narrow(c, b, i, id, done)
    if #c <= 1 then return done(c[1]) end
    local ex = b.exits[i]
    if not ex then return done(nil) end
    T.exec("peer " .. ex, function(pb)
        if not live(id) then return end                  -- cancelled
        if pb then
            local keep = {}
            for _, id in ipairs(c) do
                local n = beyond(id, ex)
                if not n or B.fp(n) == pb.fingerprint then
                    keep[#keep + 1] = id
                end
            end
            c = keep
        end
        narrow(c, b, i + 1, id, done)
    end)
end

-- rmap where: look; unique fingerprint -> synced; several -> disambiguate
-- by peering; none -> report (or adopt when mapping). cb(ok) when done.
local function where(cb)
    local id = rmap.jobId
    T.exec("look", function(b)
        if not live(id) then return end                  -- cancelled
        if not b then return finish("where: no room seen", cb, false) end
        local c = B.candidates(b.fingerprint)
        if #c == 1 then
            T.pos = c[1]
            return finish("where: synced", cb, true)
        end
        if #c == 0 then
            if not rmap.mapping then
                return finish("where: no match in the map", cb, false)
            end
            T.adopt(b)
            return finish("where: created a new room", cb, true)
        end
        narrow(c, b, 1, id, function(room)
            if not room then
                return finish("where: could not narrow to one room", cb, false)
            end
            T.pos = room
            finish("where: synced", cb, true)
        end)
    end)
end

function rmap.commands.where()
    if not rmap.canRun() then return end
    startJob("where")
    where()
end

-- rmap scan: peer every exit that is not already linked to a real room.
function rmap.commands.scan()
    if not rmap.canRun() then return end
    if not rmap.mapping then
        return rmap.out("scan writes rooms: type 'rmap start' first", "skip")
    end
    local id = startJob("scan")
    local function scan()
        T.exec("look", function(b)
            if not live(id) then return end              -- cancelled
            local cur = T.pos
            if not b or not cur or B.fp(cur) ~= b.fingerprint then
                return finish("scan: position lost", nil)
            end
            -- cardinals first: freeform rooms take the nearest free cell
            -- and must not squat on a cardinal neighbour's cell
            local order = {}
            for _, want in ipairs({ true, false }) do
                for _, ex in ipairs(b.exits) do
                    if (rmap.settings.dirs[ex] ~= nil) == want then
                        order[#order + 1] = ex
                    end
                end
            end
            local made, i = 0, 0
            local function nextExit()
                i = i + 1
                local ex = order[i]
                if not ex then
                    return finish("scan: done, " .. made .. " new", nil, true)
                end
                local to = beyond(cur, ex)
                if to and getRoomUserData(to, "source") ~= "peer" then
                    return nextExit()
                end
                T.exec("peer " .. ex, function(pb)
                    if not live(id) then return end          -- cancelled
                    if not rmap.mapping or T.pos ~= cur then
                        return finish("scan: stopped", nil)
                    end
                    if pb then
                        local n = #B.created
                        if rmap.settings.dirs[ex] then
                            B.advance(cur, ex, pb, true)
                        else
                            B.special(cur, ex, pb, true)
                        end
                        made = made + #B.created - n
                    end
                    nextExit()
                end)
            end
            nextExit()
        end)
    end
    if T.state() ~= "UNSYNCED" then return scan() end
    where(function(ok)
        -- where() already ended the shared job; only a newer job voids this
        if rmap.jobId ~= id then return end
        if not ok then return finish("scan: could not sync", nil) end
        rmap.job = "scan"
        scan()
    end)
end

-- Area names are session-only (not persisted); set it before mapping.
function rmap.commands.area(name)
    if name and name ~= "" then
        rmap.settings.areaName = name
        rmap.settings.areaPinned = true     -- new rooms go here, not to their origin's area
    end
    rmap.out("area: " .. rmap.settings.areaName, "ok")
end

function rmap.commands.undo()
    -- a running job holds room ids that undo would delete under it
    if rmap.job then return rmap.out("busy with " .. rmap.job, "skip") end
    local e = B.undo()
    if not e then return rmap.out("undo: nothing to undo", "skip") end
    if T.pos == e.id then T.pos = nil end
    T.notify()
    rmap.out("undo: removed '" .. e.name .. "' (room " .. e.id .. ")", "ok")
    return true
end

function rmap.commands.update() rmap.update.check(true) end

function rmap.commands.autoupdate(arg)
    if arg == "on" or arg == "off" then rmap.update.setEnabled(arg == "on") end
    rmap.out("autoupdate: " .. (rmap.update.enabled() and "on" or "off"), "ok")
end

function rmap.command(arg)
    local cmd, rest = arg:match("^%s*(%S*)%s*(.-)%s*$")
    if cmd == "" then cmd = "help" end
    local fn = rmap.commands[cmd]
    if fn then
        fn(rest)
    else
        rmap.out("unknown command '" .. cmd .. "'. Try 'rmap help'.", "err")
    end
end

rmap.inits[#rmap.inits + 1] = function()
    -- unverified: an unmatched optional group leaves matches[2] nil or ""
    rmap.alias("^rmap( .*)?$", function() rmap.command(matches[2] or "") end)
end

-- Last module: a script re-run (save in the editor) does not raise
-- sysLoadEvent again, so resume if the previous instance was running.
if rmap.restart then rmap.restart = nil rmap.start() end
