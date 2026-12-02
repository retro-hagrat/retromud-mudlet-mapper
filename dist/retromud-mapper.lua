-- 10_rm: namespace, version, lifecycle, event wiring.
-- Contract (docs/design.md): one global namespace `rmap`, nothing else leaks.
-- Load/install (sysLoadEvent, sysInstall) runs rmap.start(), which runs the
-- init functions other modules appended to rmap.inits (they build their
-- temp triggers/aliases/UI). sysUninstallPackage runs rmap.stop(), which
-- kills every registered handler/trigger/alias id. Every id a module
-- creates must be tracked here via rmap.on / rmap.alias so teardown is total.

-- Re-running the script (Mudlet re-executes it on save): tear down first.
local wasStarted = rmap and rmap.started
if rmap and rmap.stop then rmap.stop() end
rmap = {}
rmap.restart = wasStarted
rmap.name = "retromud-mapper"
rmap.version = "0.0.28"
rmap.inits = {}
rmap.started = false
rmap.mapping = false
rmap.uiContract = 1

-- The one writer of rmap.mapping: tells the GUI when the flag changes.
function rmap.setMapping(on)
    on = on and true or false
    if rmap.mapping == on then return end
    rmap.mapping = on
    raiseEvent("rmap.onMapping", on)
end
rmap.ids = { handler = {}, trigger = {}, alias = {} }

-- One tagged line per message: "[rmap] text". level colours the tag:
-- "ok" green, "skip" yellow, "err" red, nil cyan, "plain" no tag, and
-- "markup" no tag with the caller's own cecho colours (help body).
-- Output can land on the prompt's line, so start a new line first
-- when the last line already has text.
-- getLines(from, to) excludes `to` (checked live), hence last + 1
local COLOR = { ok = "green", skip = "yellow", err = "red" }
function rmap.out(text, level)
    local last = getLastLineNumber("main")
    local cur = getLines(last, last + 1)[1]
    if cur and cur ~= "" then echo("\n") end
    if level ~= "markup" then text = text:gsub("<", "<<") end
    if level == "plain" or level == "markup" then
        cecho(text .. "\n")
    else
        cecho("<" .. (COLOR[level] or "cyan") .. ">[rmap]<reset> "
            .. text .. "\n")
    end
end

function rmap.on(event, fn)
    local id = registerAnonymousEventHandler(event, fn)
    rmap.ids.handler[#rmap.ids.handler + 1] = id
    return id
end

function rmap.alias(pattern, fn)
    -- unverified: tempAlias accepts a Lua function as its code argument
    local id = tempAlias(pattern, fn)
    rmap.ids.alias[#rmap.ids.alias + 1] = id
    return id
end

function rmap.start()
    if rmap.started then return end
    rmap.started = true
    for i = 1, #rmap.inits do rmap.inits[i]() end
end

function rmap.stop()
    for i = 1, #rmap.ids.handler do
        killAnonymousEventHandler(rmap.ids.handler[i])
    end
    for i = 1, #rmap.ids.trigger do killTrigger(rmap.ids.trigger[i]) end
    for i = 1, #rmap.ids.alias do killAlias(rmap.ids.alias[i]) end
    rmap.job = nil
    -- delete, not hide: a hidden pane stays registered under its name, and the
    -- next install then builds a second one while the GUI adopts the stale one
    if rmap.pane then
        pcall(rmap.pane.delete or rmap.pane.hide, rmap.pane)
        rmap.pane = nil
    end
    if rmap.ids.timer then killTimer(rmap.ids.timer) end
    -- the one documented global exception (see 60_speedwalk): put back the
    -- profile's own, but only if the global is still ours
    if doSpeedWalk == rmap.speedwalk then doSpeedWalk = rmap.prevSpeedWalk end
    rmap.prevSpeedWalk = nil
    rmap.ids = { handler = {}, trigger = {}, alias = {} }
    rmap.started = false
end

rmap.on("sysLoadEvent", function() rmap.start() end)
-- unverified: sysInstall is raised with (event, packageName) after an
-- .mpackage install, and after this script body has already run
rmap.on("sysInstall", function(_, pkg)
    if pkg == rmap.name then rmap.start() end
end)
rmap.on("sysUninstallPackage", function(_, pkg)
    if pkg == rmap.name then rmap.stop() end
end)

-- 20_settings: defaults + merge/load/save of user overrides.
-- Contract (docs/design.md): defaults in code, user overrides merged from
-- a table.save'd file in the profile dir; per-character prompt/exits
-- patterns; persisted UI geometry. No behavior. Phase 0 holds defaults
-- only; persistence arrives with the first setting that needs it.

rmap.settings = {
    -- Fallback prompt pattern (Lua pattern), used when the connection
    -- sends no GA and by offline replay. Not end-anchored. See
    -- docs/output-format.md "Prompt patterns".
    -- Allows an "EQ Tick: " style prefix and a negative Sp.
    promptPattern = "^[%w ]*:? *Hp:%s*%d+/%d+%s+Sp:%s*%-?%d+/%d+%s+Ep:%s*%d+/%d+",
    -- The short tick prompt (nothing after Ep). It can land between a
    -- command and its output (swimming: "You are in deep water...", short
    -- prompt, then the room block), so once a full prompt has been seen a
    -- segment ending at it is "soft" and closes no command.
    shortPrompt = "^Hp:%s*%d+/%d+%s+Sp:%s*%-?%d+/%d+%s+Ep:%s*%d+/%d+%s*$",

    -- Exits grammar (docs/output-format.md "Exits grammar"). The solo
    -- pattern is lazy so the trailing period is not captured.
    exitsMulti = "^Obvious exits are:%s+(.*)",
    exitsNone = "^There are no obvious exits%.?%s*$",
    exitsSolo = "^The only obvious exit is%s+(%S-)%.?%s*$",

    -- Noise lines skipped when looking for the room title.
    ignore = {
        "^You are flying%.$",
        "^.- starts using ",
        "^ %*%*%* NEW ROUND %*%*%*",
        "^%-%-%- HP:",
        "^You hit ", "^You do not hit ", "^You attack ",
        " fails to hit you%.$", " hits you ",
        "is DEAD, R%.I%.P%.$", "^You can act again%.$",
        "^The clouds begin to break apart",
    },

    -- Lines buffered with no prompt before reporting "no usable prompt".
    maxBlockLines = 500,

    -- Seconds before an unresolved expectation is dropped (a silent or
    -- failed command must never stall the queue).
    expectTimeout = 10,

    -- Command classification (docs/mapper-protocol.md). First word of
    -- the sent command; extend during calibration.
    verifyVerbs = { look = true, l = true, glance = true },
    previewVerbs = { peer = true, scry = true },
    -- Teleports that work from any room: they re-sync by fingerprint, never
    -- become a special exit (a "wizhome" link on every room walked from).
    -- Freeform verbs that mean "back the way you came in": from a room entered
    -- by another exit they lead back to it, even among look-alikes.
    leaveVerbs = { out = true, leave = true, exit = true, back = true },
    teleportVerbs = { ["goto"] = true, wizhome = true, home = true },

    -- Lines that cancel the head expectation (a move that did not move).
    moveFail = { "^You can't go that way!" },

    -- Fold an exit onto a look-alike room that sits two cells from where it
    -- points (a non-Euclidean map). Off: in the areas walked it only ever
    -- merged different rooms that share a name and exits (forests, camps),
    -- and a duplicate is easy to merge by hand while a false merge breaks paths.
    nearMerge = false,
    -- Freeform verbs that are vertical in meaning: layers to climb (layout
    -- only; the link is by room id either way).
    freeformDz = { climb = 1 },
    areaName = "RetroMUD",

    -- Map zoom set when a guild seed loads (lower is closer). The default of 20 is too far out to
    -- read the room symbols; 8 shows about a dozen rooms in the map pane. Returning players keep theirs.
    seedZoom = 8,

    -- Room blocks the game prints around character creation and the first
    -- login. They are not part of the world: capture never raises them, so
    -- neither the tracker nor the seeder sees them. By fingerprint.
    ignoreRooms = {
        ["Character Creation|enter,prev,shrines"] = true,
        ["Race Selection Room|next,prev"] = true,
        ["Guild Selection Room|next"] = true,
        ["Welcome to RetroMUD|enter,skip"] = true,       -- one-time disclaimers room
        -- the creation shrines (stat boosts) off Character Creation: a hub and
        -- fourteen identical rooms
        ["A room full of shrines|agi,allstats,cha,con,dex,hermmax,int,maxsize,minsize,out,per,skillmax,spirmax,str,wis"] = true,
        ["A small shrine|out"] = true,
    },

    -- Cardinal directions: abbreviation, Mudlet direction number
    -- (setExit/setExitStub), coordinate delta, opposite. in/out are not
    -- here: they have no delta, so they are freeform (special) exits.
    dirs = {
        north     = { abbr = "n",  num = 1,  dx = 0,  dy = 1,  dz = 0,  opp = "south" },
        northeast = { abbr = "ne", num = 2,  dx = 1,  dy = 1,  dz = 0,  opp = "southwest" },
        northwest = { abbr = "nw", num = 3,  dx = -1, dy = 1,  dz = 0,  opp = "southeast" },
        east      = { abbr = "e",  num = 4,  dx = 1,  dy = 0,  dz = 0,  opp = "west" },
        west      = { abbr = "w",  num = 5,  dx = -1, dy = 0,  dz = 0,  opp = "east" },
        southeast = { abbr = "se", num = 7,  dx = 1,  dy = -1, dz = 0,  opp = "northwest" },
        southwest = { abbr = "sw", num = 8,  dx = -1, dy = -1, dz = 0,  opp = "northeast" },
        south     = { abbr = "s",  num = 6,  dx = 0,  dy = -1, dz = 0,  opp = "north" },
        up        = { abbr = "u",  num = 9,  dx = 0,  dy = 0,  dz = 1,  opp = "down" },
        down      = { abbr = "d",  num = 10, dx = 0,  dy = 0,  dz = -1, opp = "up" },
    },
}

-- 30_capture: line buffer -> room-block detection -> rmap.onRoom event.
-- Contract (docs/design.md, docs/output-format.md): rmap.onLine(line) is
-- called once per received line (a trigger live, the replay harness
-- offline). Segments end at a prompt: isPrompt() (GA/EOR) live, else
-- rmap.settings.promptPattern. Each exits line in a segment raises
-- raiseEvent("rmap.onRoom", {name=, exits={...}, lines={...},
-- fingerprint=}), then rmap.onSegment(n); a move-fail line raises
-- rmap.onMoveFail. Knows nothing about the map.

rmap.cap = { buf = {}, warned = false }

local function isNoise(line)
    if line:find("^%s*$") then return true end
    for i = 1, #rmap.settings.ignore do
        if line:find(rmap.settings.ignore[i]) then return true end
    end
    return false
end

-- Exits starting at buf[i]: returns exits list, index of last line.
local function parseExits(buf, i)
    local s = rmap.settings
    if buf[i]:find(s.exitsNone) then return {}, i end
    local solo = buf[i]:match(s.exitsSolo)
    if solo then return { solo:lower() }, i end
    local rest = buf[i]:match(s.exitsMulti)
    if not rest then return nil end
    local j = i
    while not rest:find("%.%s*$") do
        j = j + 1
        if not buf[j] then return nil end
        if not isNoise(buf[j]) then rest = rest .. " " .. buf[j] end
    end
    local exits = {}
    -- names never contain spaces (underscores), so "a and b" splits too
    for name in rest:gsub("%.%s*$", ""):gmatch("[^,%s]+") do
        if name ~= "and" then exits[#exits + 1] = name:lower() end
    end
    return exits, j
end

local function fingerprint(name, exits)
    local sorted = {}
    for i = 1, #exits do sorted[i] = exits[i] end
    table.sort(sorted)
    return name .. "|" .. table.concat(sorted, ",")
end

-- A plausible title: not a continuation (lowercase start) and not a
-- list header ("There are several special commands here:").
local function titleLike(line)
    return not line:find("^%l") and not line:find(":%s*$")
        and not line:find("^[^%w\"'(]")
end

-- Nearest non-noise, non-indented line above d, or nil.
local function titleAbove(buf, lo, d)
    local t = d - 1
    while t >= lo and (isNoise(buf[t]) or buf[t]:find("^%s")) do t = t - 1 end
    if t >= lo then return t end
end

-- Walk back from each exits line to a description start: a line indented
-- 2 spaces, else 3+ (builders vary: 2, 4, 10; deeper indents inside a
-- description are boxes and lists, so exactly 2 wins) whose non-noise, non-indented
-- predecessor looks like a title. A later paragraph's first line has a
-- sentence fragment above it, so nearer candidates with such a
-- predecessor are skipped. Description-less rooms (title, then the
-- single-space light line) fall back to that light line.
local function findTitle(buf, lo, i)
    for _, pat in ipairs({ "^  %S", "^  $", "^   +%S", "^   +$", "^ %S" }) do
        for d = i - 1, lo, -1 do
            if buf[d]:find(pat) then
                local t = titleAbove(buf, lo, d)
                if t and titleLike(buf[t]) then return t end
            end
        end
    end
end

-- Last resort for areas whose descriptions are not indented at all: the
-- earliest line before the exits line that reads as a title (short, not
-- indented, no sentence punctuation at the end) and is directly followed
-- by text. Chatter ends in punctuation ("...tower.'", "...alarm!").
local function bareTitle(buf, lo, i)
    for t = lo, i - 2 do
        local l = buf[t]
        if not isNoise(l) and not l:find("^%s") and #l <= 60
            and not l:find("[%.!?'\"%]%)]%s*$") and titleLike(l)
            and not isNoise(buf[t + 1]) then
            return t
        end
    end
end

-- Returns the index after the last exits line handled.
local function scan(buf)
    local lo, i = 1, 1
    while i <= #buf do
        local exits, last = parseExits(buf, i)
        if exits then
            local t = findTitle(buf, lo, i) or bareTitle(buf, lo, i)
            if t then
                local lines = {}
                for k = t, last do lines[#lines + 1] = buf[k] end
                local name = buf[t]:match("^(.-)%s*$")
                local fp = fingerprint(name, exits)
                if not rmap.settings.ignoreRooms[fp] then
                    raiseEvent("rmap.onRoom", {
                        name = name, exits = exits, lines = lines,
                        fingerprint = fp,
                    })
                end
            end
            lo, i = last + 1, last + 1
        else
            i = i + 1
        end
    end
    return lo
end

-- Raises rmap.onRoom per room, then rmap.onSegment(n, soft) with the count of
-- non-noise lines, so the tracker can close commands that print no room.
-- keepTail: on a forced flush keep the unscanned tail so a room whose
-- title is already buffered is not split from its exits line.
-- soft: the segment ended at a short tick prompt, so it may be only the
-- first half of a command's reply (see settings.shortPrompt).
local function flush(keepTail, soft)
    local buf = rmap.cap.buf
    rmap.cap.buf = {}
    local lo = scan(buf)
    if keepTail then
        for k = math.max(lo, #buf - 40), #buf do
            rmap.cap.buf[#rmap.cap.buf + 1] = buf[k]
        end
    end
    local n = 0
    for i = 1, #buf do
        if not isNoise(buf[i]) then n = n + 1 end
    end
    raiseEvent("rmap.onSegment", n, soft)
end

function rmap.onLine(line)
    local c = rmap.cap
    if isPrompt() or line:find(rmap.settings.promptPattern) then
        c.warned = false
        local soft = false
        if line:find(rmap.settings.shortPrompt) then
            soft = c.tall                    -- a tick prompt, not a reply
        else
            c.tall = true
        end
        flush(false, soft)
        return
    end
    -- a reconnect banner (login art) is never part of a room
    if line:find("^%% Connected to") then c.buf = {} end
    for i = 1, #rmap.settings.moveFail do
        if line:find(rmap.settings.moveFail[i]) then
            raiseEvent("rmap.onMoveFail")
            break
        end
    end
    c.buf[#c.buf + 1] = line
    if #c.buf > rmap.settings.maxBlockLines then
        if not c.warned then
            c.warned = true
            rmap.out("no usable prompt (no GA, and the prompt "
                .. "pattern never matched in " .. #c.buf .. " lines); "
                .. "set rmap.settings.promptPattern", "err")
        end
        flush(true)
    end
end

rmap.inits[#rmap.inits + 1] = function()
    -- unverified: tempRegexTrigger("^", fn) fires for every line, and
    -- the global `line` holds the current line inside fn
    local id = tempRegexTrigger("^", function() rmap.onLine(line) end)
    rmap.ids.trigger[#rmap.ids.trigger + 1] = id
end

-- 40_tracker: expectation queue and sync state.
-- Contract (docs/design.md, docs/mapper-protocol.md): sysDataSendRequest
-- pushes one classified expectation (VERIFY / PREVIEW / ADVANCE /
-- MAYBE_MOVE) per sent command; sync state is SYNCED / UNSYNCED /
-- PENDING; each rmap.onRoom block resolves the queue head. Decides
-- advance/verify/preview. Never writes the graph (rmap.build does).
-- Rules 3 and 4 of the protocol hold by construction: T.send below is
-- the only function that pushes onto the queue; no module calls
-- sendSocket or pushes directly.

rmap.track = { q = {}, pos = nil, handled = false, following = false }
local T = rmap.track

-- name or abbreviation -> full direction name
local dirAlias = {}
for name, d in pairs(rmap.settings.dirs) do
    dirAlias[name] = name
    dirAlias[d.abbr] = name
end

function rmap.now() return os.time() end

local function classify(cmd)
    local word = cmd:match("^(%S+)")
    if rmap.settings.verifyVerbs[word] then return "VERIFY" end
    if rmap.settings.previewVerbs[word] then return "PREVIEW" end
    if rmap.settings.teleportVerbs[word] then return "TELEPORT" end
    if dirAlias[cmd] then return "ADVANCE", dirAlias[cmd] end
    return "MAYBE_MOVE"
end

-- An expectation can carry cb(block_or_nil, why): called when it
-- resolves (block), is cancelled (nil, "fail"), closed with no room
-- (nil) or expires (nil, "timeout"). Used by speedwalk/scan/where.
local function done(e, b, why)
    if e and e.cb then e.cb(b, why) end
end

-- room id, name and area name of the current position (nil when UNSYNCED)
function T.where()
    if not T.pos then return end
    local ok, name, area = pcall(function()
        return getRoomName(T.pos), getRoomAreaName(getRoomArea(T.pos))
    end)
    if ok then return T.pos, name, area end
    return T.pos
end

-- Tell the GUI when the sync state or the position changed since last time.
function T.notify()
    local st = T.state()
    if st ~= T.lastState then
        T.lastState = st
        raiseEvent("rmap.onState", st)
    end
    if T.pos and T.pos ~= T.lastPos then
        raiseEvent("rmap.onMoved", T.where())
    end
    T.lastPos = T.pos
end

local function expire()
    local cutoff = rmap.now() - rmap.settings.expectTimeout
    local dead = {}
    while T.q[1] and T.q[1].t < cutoff do
        local e = table.remove(T.q, 1)
        dead[#dead + 1] = e
        -- a step we never saw land leaves us unsure where we are; a late
        -- reply must not be linked from the old room (it re-syncs by
        -- unique fingerprint instead). Only directions: an unrecognised
        -- verb that printed nothing ("get gold") is not a lost move.
        if e.kind == "ADVANCE" then T.pos = nil end
    end
    for i = 1, #dead do done(dead[i], nil, "timeout") end
    if #dead > 0 then T.notify() end
end

-- SYNCED / PENDING / UNSYNCED (PENDING = synced with a command in flight)
function T.state()
    if not T.pos then return "UNSYNCED" end
    if #T.q > 0 then return "PENDING" end
    return "SYNCED"
end

-- Rule 1 and 2: skip empty commands, one expectation per embedded line.
function T.send(_, cmd)
    for raw in (tostring(cmd) .. "\n"):gmatch("(.-)\r?\n") do
        local part = raw:lower():match("^%s*(.-)%s*$")
        if part ~= "" then
            -- the player moved on mid-job: later steps/previews would come
            -- from another room, so the job stops here (its callbacks
            -- see rmap.job == nil and drop out)
            if not T.hook and rmap.job then
                rmap.out(rmap.job .. ": stopped, you sent a command", "skip")
                rmap.job = nil
            end
            expire()
            local kind, dir = classify(part)
            T.q[#T.q + 1] = { kind = kind, cmd = part, dir = dir,
                t = rmap.now(), cb = T.hook }
            T.hook = nil
            -- unverified: `follow` syntax; "follow self"/"unfollow" end it
            local verb, arg = part:match("^(%S+)%s*(%S*)")
            if verb == "follow" then
                T.following = arg ~= "" and arg ~= "self"
            elseif verb == "unfollow" then
                T.following = false
            end
        end
    end
    T.notify()
end

-- Internal sends (speedwalk, scan, where) go through send() so that
-- T.send above still pushes the expectation; cb rides on it.
function T.exec(cmd, cb)
    T.hook = cb
    -- unverified: sysDataSendRequest handlers run synchronously in send()
    send(cmd)
    -- no expectation took the callback (not connected, no event): end the
    -- job now, or it would wait forever and block every later job
    local lost = T.hook
    T.hook = nil
    if lost then return lost(nil, "not sent") end
    -- a silent game must not stall a job: expire() runs from this timer
    if rmap.ids.timer then killTimer(rmap.ids.timer) end
    -- unverified: tempTimer(seconds, fn) returns a timer id for killTimer
    rmap.ids.timer = tempTimer(rmap.settings.expectTimeout + 1, expire)
end

local function resolve(e, b)
    if e.kind == "PREVIEW" then return end
    if e.kind == "TELEPORT" then
        T.pos = rmap.build.find(b.fingerprint)       -- known room or lost, never a link
        return
    end
    local cur = T.pos
    -- mapping off: follow what is already mapped, never write the graph
    local move = rmap.mapping and rmap.build or { advance = rmap.build.follow,
        special = rmap.build.follow }
    if not cur then
        -- never guess: only a unique fingerprint match re-syncs
        T.pos = rmap.build.find(b.fingerprint)
    elseif e.kind == "ADVANCE" then
        T.pos = move.advance(cur, e.dir, b)
    elseif e.kind == "MAYBE_MOVE" and rmap.build.known(cur, e.cmd, b) then
        T.pos = rmap.build.known(cur, e.cmd, b)      -- into a look-alike room
    elseif rmap.build.fp(cur) == b.fingerprint then    -- VERIFY / no move
        return
    elseif e.kind == "VERIFY" then
        T.pos = rmap.build.find(b.fingerprint)
    else
        T.pos = move.special(cur, e.cmd, b)
    end
end

-- Keep the Mudlet map pane on the player's room (it follows the area).
-- unverified: centerview(id) switches the pane to that room's area.
function T.focus()
    if T.pos then centerview(T.pos) end
end

local function onRoom(_, b)
    expire()
    T.handled = true
    local e = table.remove(T.q, 1)
    if not e then                                    -- SPONTANEOUS
        -- The game printing the room we are already in (after registration,
        -- say) is not movement. Any other room means we may have been moved
        -- (drag, summon, or a lost position healing): sync only to the one
        -- known room with this fingerprint, never guess, never create. Twin
        -- rooms share a fingerprint, so a forced move between twins goes
        -- unnoticed. (pcall: the position may name a room deleted since.)
        local same = T.pos and select(2, pcall(rmap.build.fp, T.pos)) == b.fingerprint
        if not same then
            T.pos = rmap.build.find(b.fingerprint)
            T.focus()
        end
        return
    end
    resolve(e, b)
    T.focus()
    done(e, b)
end

function T.onRoom(...)
    onRoom(...)
    T.notify()
end

-- A failed move cancels the head expectation; nothing was created on send.
function T.onMoveFail()
    expire()
    T.handled = true
    local e = table.remove(T.q, 1)
    if e and e.kind == "ADVANCE" and T.pos and rmap.mapping then
        rmap.build.reject(T.pos, e.dir)
    end
    done(e, nil, "fail")
    T.notify()
end

-- A prompt closed a segment with n real lines. If no room block and no
-- fail message already resolved the head, the head command is done.
-- An ADVANCE head is the exception: its ack is the room block or the
-- fail line, so unrelated chatter before it must not close it (timeout
-- covers a move that prints neither). A soft segment (ended by a short
-- tick prompt) closes nothing: swimming prints "You are in deep water..."
-- and a short prompt before the room block.
function T.onSegment(_, n, soft)
    expire()
    local e, head = nil, T.q[1]
    if not T.handled and not soft and n > 0 and head
        and head.kind ~= "ADVANCE" then
        e = table.remove(T.q, 1)
    end
    T.handled = false
    done(e, nil)
end

-- Explicit orphan creation / re-sync entry point (used by `rmap where`).
function T.adopt(b) T.pos = rmap.build.adopt(b) T.focus() T.notify() end

rmap.inits[#rmap.inits + 1] = function()
    rmap.on("sysDataSendRequest", T.send)
    rmap.on("rmap.onRoom", T.onRoom)
    rmap.on("rmap.onMoveFail", T.onMoveFail)
    rmap.on("rmap.onSegment", T.onSegment)
end

-- 45_seed: put every guild map into the player's map, and welcome a new player.
-- Contract: build.py embeds each seeds/<guild>.json as rmap.seedData. Whenever the
-- package starts, and again at the first room block of a session, every seed the
-- map has not yet had is merged in as its own area (named for the guild). Merging adds
-- rooms with fresh ids and never touches or replaces a room the player already has
-- (loadJsonMap replaces the whole map, so it is not used). Which seeds were merged is
-- kept in the map's user data, so a deleted area is not brought back.
-- A new character is told apart by an empty map at the first merge: that sets
-- "rmap.welcome" to pending, and the first room block then puts the player on their
-- room (a guild start room is in the map), turns mapping on, opens the map pane and
-- zooms in. Everyone else just resumes mapping, unless they ran `rmap stop`.
-- Runs after 40_tracker so the tracker has already resolved the block (a spontaneous
-- login block leaves T.pos nil). Creation and first-login rooms never reach it:
-- see settings.ignoreRooms.

rmap.seed = { checked = false }
local S = rmap.seed

-- The player's explicit `rmap start` / `rmap stop` is kept in the map's user
-- data, so it survives sessions and goes with the map. Unset means "on".
S.PREF = "rmap.mapping"
function S.remember(choice) setMapUserData(S.PREF, choice) end
function S.wantsMapping() return getMapUserData(S.PREF) ~= "off" end

S.MERGED, S.WELCOME = "rmap.merged", "rmap.welcome"

-- Mudlet direction numbers (the same as settings.dirs)
local DIRNUM = { north = 1, northeast = 2, northwest = 3, east = 4, west = 5, south = 6,
    southeast = 7, southwest = 8, up = 9, down = 10, ["in"] = 11, out = 12 }

local function names(csv)
    local t = {}
    for n in (csv or ""):gmatch("[^,]+") do t[n] = true end
    return t
end

-- One seed as a new area. Returns the number of rooms added.
function S.mergeSeed(name, d)
    if getAreaTable()[d.area] then return 0 end   -- the player already has an area of that name
    local area = addAreaName(d.area)
    if not area then return 0 end
    local ids, made = {}, {}
    for _, r in ipairs(d.rooms) do
        local id = createRoomID()
        addRoom(id)
        setRoomArea(id, area)
        setRoomName(id, r[2])
        setRoomCoordinates(id, r[3], r[4], r[5])
        for k, v in pairs(r[8]) do setRoomUserData(id, k, v) end
        ids[r[1]], made[#made + 1] = id, id
    end
    for _, r in ipairs(d.rooms) do
        local from = ids[r[1]]
        for dir, to in pairs(r[6]) do
            if ids[to] then
                if DIRNUM[dir] then setExit(from, ids[to], DIRNUM[dir])
                else addSpecialExit(from, ids[to], dir) end    -- a named exit, e.g. "college"
            end
        end
        for _, dir in ipairs(r[7]) do setExitStub(from, DIRNUM[dir], true) end
    end
    rmap.icons.apply(name, made)
    return #made
end

-- Merge every seed the map has not had. A new character's map is empty: mark it.
function S.mergeAll()
    local done = names(getMapUserData(S.MERGED))
    local todo = {}
    for name in pairs(rmap.seedData or {}) do
        if not done[name] then todo[#todo + 1] = name end
    end
    if #todo == 0 then return 0 end
    table.sort(todo)
    local fresh = next(getRooms() or {}) == nil and next(done) == nil
    local n = 0
    for _, name in ipairs(todo) do
        n = n + S.mergeSeed(name, rmap.seedData[name])
        done[name] = true
    end
    local list = {}
    for name in pairs(done) do list[#list + 1] = name end
    table.sort(list)
    setMapUserData(S.MERGED, table.concat(list, ","))
    if fresh then setMapUserData(S.WELCOME, "pending") end
    if updateMap then updateMap() end
    return n
end

function S.onRoom(_, b)
    if S.checked then return end
    S.checked = true                 -- once per session, whatever happens
    -- Whatever is still queued comes from commands typed before this room
    -- (creation, login, registration): none can relate to the map. Left in,
    -- a stale entry would claim the next room block.
    rmap.track.q = {}
    S.mergeAll()                     -- no-op unless the map was not ready at start-up
    local welcome = getMapUserData(S.WELCOME) == "pending"
    if welcome then setMapUserData(S.WELCOME, "done") end
    if not welcome and not S.wantsMapping() then return end
    rmap.setMapping(true)
    if not welcome then
        rmap.out("mapping is on (rmap stop turns it off)", "ok")
        return
    end
    local id = rmap.build.find(b.fingerprint)
    if not id then
        rmap.track.adopt(b)
        rmap.out("new map started here; mapping is on", "ok")
        return
    end
    rmap.track.pos = id
    rmap.track.focus()
    rmap.track.notify()
    -- zoom is stored per area: without the area it lands on whichever one was showing
    if setMapZoom then pcall(setMapZoom, rmap.settings.seedZoom, getRoomArea(id)) end
    -- unverified: openMapWidget() exists in Mudlet 4.17+
    if openMapWidget and not rmap.api.container() then pcall(openMapWidget) end
    rmap.out("the guild maps are loaded; mapping is on", "ok")
end

rmap.inits[#rmap.inits + 1] = function()
    S.checked = false
    rmap.on("rmap.onRoom", S.onRoom)
    S.mergeAll()
end

-- 46_icons: ASCII symbols on guild-service rooms of a seeded map.
-- Contract: after a seed loads, rooms whose title names a service get a one-character
-- symbol (and colour) so a new player can find joining, advancing, training and so on.
-- Only seeds listed in I.seeds are marked: each one is checked by hand first, since the
-- rules go by title words. The start room is `S`.
-- ASCII only, and nothing religious: the shrines use `*`.

rmap.icons = {}
local I = rmap.icons

I.seeds = { biomancer = true }

-- first match wins; plain, case-insensitive substrings of the room title
I.rules = {
    { "joining", "J" }, { "initiation", "J" }, { "admissions", "J" },
    { "advancement", "A" }, { "training", "T" }, { "check room", "C" },
    { "supplies", "$" }, { "wares", "$" },
    { "lecture", "L" }, { "main hall of the library", "L" },
    { "entrance", "E" },
}

I.colors = {
    S = { 80, 255, 80 }, E = { 255, 200, 60 }, ["$"] = { 255, 220, 120 },
    L = { 200, 160, 255 },
    J = { 120, 200, 255 }, A = { 120, 200, 255 }, T = { 120, 200, 255 }, C = { 120, 200, 255 },
}

function I.symbolFor(title)
    local t = title:lower()
    for _, r in ipairs(I.rules) do
        if t:find(r[1], 1, true) then return r[2] end
    end
end

-- Mark the rooms `ids` of the seed just merged.
function I.apply(seedName, ids)
    if not I.seeds[seedName] then return 0 end
    local n = 0
    for _, id in ipairs(ids) do
        local ch = getRoomUserData(id, "start") == "1" and "S" or I.symbolFor(getRoomName(id))
        if ch then
            setRoomChar(id, ch)
            local c = I.colors[ch]
            if c then setRoomCharColor(id, c[1], c[2], c[3]) end
            n = n + 1
        end
    end
    return n
end

-- 50_builder: the ONLY module that writes the map graph.
-- Contract (docs/design.md, docs/mapper-protocol.md): fingerprint
-- matching, coordinate-first dedupe, room/area/exit creation, stub
-- semantics, special exits. Each decision function returns the room id
-- the player is now in, or nil when the map disagrees with the block
-- (the tracker then goes UNSYNCED; nothing is guessed or created).
-- Fingerprints persist as room user data "fp".

rmap.build = {}
local B = rmap.build
-- Auto-created rooms, newest last: { id, from, dir | cmd } (for undo).
B.created = {}

local function areaId()
    local name = rmap.settings.areaName
    -- unverified: getAreaTable() returns {name = id}; addAreaName returns the id
    return getAreaTable()[name] or addAreaName(name)
end

-- The area a room entered from `from` joins: its origin's, so walking out of
-- a seeded guild map stays in that guild's area. `rmap area <name>` pins the
-- setting instead; a room with no origin (adopt) uses the setting too.
local function areaFor(from)
    if not rmap.settings.areaPinned and from then
        local a = getRoomArea(from)
        if a then return a end
    end
    return areaId()
end

function B.fp(id)
    -- unverified: getRoomUserData returns "" when the key is unset
    return getRoomUserData(id, "fp")
end

-- area: defaults to the one new rooms go into; pass a room's own area
-- when the cell is relative to that room (coordinates are per area).
local function roomAt(x, y, z, area)
    -- unverified: getRoomsByPosition(area, x, y, z) returns a table of ids
    for _, id in pairs(getRoomsByPosition(area or areaId(), x, y, z)) do
        return id
    end
end

-- Every room with this fingerprint, in any area: `rmap area` changes
-- where new rooms go, not which known rooms the player can be in.
local function candidates(fp)
    local out = {}
    -- unverified: searchRoomUserData(key, value) returns the matching room ids
    for _, id in pairs(searchRoomUserData("fp", fp)) do out[#out + 1] = id end
    return out
end
B.candidates = candidates

-- The one room with this fingerprint, or nil if none or ambiguous.
function B.find(fp)
    local c = candidates(fp)
    if #c == 1 then return c[1] end
end

local function link(from, to, dir)
    local n = rmap.settings.dirs[dir].num
    -- unverified: setExit takes the direction number 1-12
    setExit(from, to, n)
    -- unverified: setExit leaves a stub in place, so clear it
    setExitStub(from, n, false)
end

-- What the room reads like: the start of its description, lowercased with
-- punctuation squeezed out. The fingerprint is only name + exits, so two
-- rooms that differ in what they say are different rooms; the text can veto a
-- guess (it never makes one), and rooms without it (seeds) are never vetoed.
local function descKey(b)
    local t = {}
    for i = 2, #(b.lines or {}) - 1 do t[#t + 1] = b.lines[i] end
    return (table.concat(t, " "):lower():gsub("%W+", " ")):sub(1, 100)
end

local function sameDesc(id, b)
    local d, k = getRoomUserData(id, "desc"), descKey(b)
    return d == nil or d == "" or k == "" or d == k
end

-- Coordinate frame: rooms reached by compass exits share their origin's
-- frame; a freeform exit or an orphan sync starts a new one, since where it
-- puts the room is only a free cell. Geometry-based reuse (the room on the
-- expected cell, near) is trusted within one frame only.
local function frame(id)
    return getRoomUserData(id, "comp")
end

local function create(b, x, y, z, peer, from, newFrame)
    local id = createRoomID()
    addRoom(id)
    setRoomArea(id, areaFor(from))
    setRoomName(id, b.name)
    setRoomCoordinates(id, x, y, z)
    setRoomUserData(id, "fp", b.fingerprint)
    setRoomUserData(id, "source", peer and "peer" or "walk")
    -- the room it was entered from: a freeform way out of it (out, leave)
    -- leads back there (see B.special)
    if from then setRoomUserData(id, "via", tostring(from)) end
    setRoomUserData(id, "comp", (from and not newFrame) and frame(from) or tostring(id))
    setRoomUserData(id, "desc", descKey(b))
    return id
end

-- Walking into a peer stub confirms it.
local function confirm(id)
    if getRoomUserData(id, "source") == "peer" then
        setRoomUserData(id, "source", "walk")
    end
end

-- Listed cardinal exits not linked yet become stubs. Freeform exits
-- (gate, leave) have no stub form; they link when first walked.
local function stub(id, b)
    -- unverified: getRoomExits returns {directionName = roomId}
    local linked = getRoomExits(id)
    for _, ex in ipairs(b.exits) do
        local d = rmap.settings.dirs[ex]
        if d and not linked[ex] then setExitStub(id, d.num, true) end
    end
end

-- Existing room one step in dir: a real link first (second result true),
-- else whatever sits on the expected cell (a guess; see B.advance).
local function neighbor(from, dir)
    local to = getRoomExits(from)[dir]
    if to then return to, true end
    local d = rmap.settings.dirs[dir]
    local x, y, z = getRoomCoordinates(from)
    return roomAt(x + d.dx, y + d.dy, z + d.dz, getRoomArea(from)), false
end

-- The grid is only a layout: the MUD's exits need not fit on it. The
-- cell (x, y, z) if free, else the nearest free cell on that level that
-- is not in `reserved` ("x,y,z" keys). The room slides outward along the
-- exit's ray first (a NE exit never draws as east); failing that, of the
-- nearest free cells the one whose bearing from the source cell (sx, sy)
-- is closest to the exit's, then the closest to the source. Cells are
-- checked in `area`, the area the new room will join.
-- cells a room may slide along its exit's own direction: a long link in
-- the right direction beats a short one that points the wrong way
local RAY_MAX = 16

local function freeCell(x, y, z, reserved, sx, sy, area)
    reserved = reserved or {}
    -- first slide the room outward along the exit's own ray, which keeps
    -- its compass bearing exact; only then search the grid around it
    local ux, uy = x - (sx or x), y - (sy or y)
    if ux ~= 0 or uy ~= 0 then
        for k = 0, RAY_MAX do
            local cx, cy = x + k * ux, y + k * uy
            if not roomAt(cx, cy, z, area) and not reserved[cx .. "," .. cy .. "," .. z] then
                return cx, cy, z
            end
        end
    end
    for r = 0, math.huge do
        local bx, by, bd
        for i = -r, r do
            for j = -r, r do
                local cx, cy = x + i, y + j
                if math.max(math.abs(i), math.abs(j)) == r
                    and not roomAt(cx, cy, z, area)
                    and not reserved[cx .. "," .. cy .. "," .. z] then
                    local d = 0
                    if sx then
                        local vx, vy, ux, uy = cx - sx, cy - sy, x - sx, y - sy
                        local len = math.sqrt(vx * vx + vy * vy) * math.sqrt(ux * ux + uy * uy)
                        -- bearing off by 1-cos in 1e-6 steps; none for up/down/freeform (u = 0)
                        local off = len > 0 and math.floor((1 - (vx * ux + vy * uy) / len) * 1e6 + 0.5) or 0
                        d = off * 1e4 + vx * vx + vy * vy
                    end
                    if not bd or d < bd then bx, by, bd = cx, cy, d end
                end
            end
        end
        if bd then return bx, by, z end
    end
end

-- Cells that `from`'s other listed cardinal exits will want, so a nudged
-- room does not steal them (a nudge must not force the next nudge).
local function reservedFor(from, dir)
    local out = {}
    local x, y, z = getRoomCoordinates(from)
    for ex in (B.fp(from):match("^.*|(.*)$") or ""):gmatch("[^,]+") do
        local d = rmap.settings.dirs[ex]
        if d and ex ~= dir then
            out[(x + d.dx) .. "," .. (y + d.dy) .. "," .. (z + d.dz)] = true
        end
    end
    return out
end

-- Set of rooms `from` already leads to. The exit walked now is a
-- different one, so a look-alike behind it is a different room (two
-- exits to one look-alike become a duplicate, easy to merge by hand,
-- rather than a false merge that breaks paths).
local function leadsTo(from)
    local taken = {}
    for _, id in pairs(getRoomExits(from)) do taken[id] = true end
    for _, id in pairs(getSpecialExitsSwap(from)) do taken[id] = true end
    return taken
end

-- The room `from` was entered from, when this arrival looks like it and no
-- exit of `from` already leads there. Only for verbs that mean "go back out"
-- (leaveVerbs): a compass exit could just as well reach a look-alike sibling.
local function cameFrom(from, b)
    local ok, v = pcall(function() return tonumber(getRoomUserData(from, "via")) end)
    if ok and v and v ~= from and select(1, pcall(B.fp, v)) and B.fp(v) == b.fingerprint
        and sameDesc(v, b) and not leadsTo(from)[v] then
        return v
    end
end

-- Non-Euclidean link (decision step 2): the single nearby room with this
-- fingerprint whose way back toward us is not already linked elsewhere.
local function acrossAreas(from, b, opp)
    local c = candidates(b.fingerprint)
    local id = #c == 1 and c[1]
    if id and id ~= from and getRoomArea(id) ~= getRoomArea(from)
        and not getRoomExits(id)[opp] and sameDesc(id, b) then
        return id
    end
end

local function near(from, fp, opp, dir, blk)
    if not rmap.settings.nearMerge then return nil end
    local x, y, z = getRoomCoordinates(from)
    local d = rmap.settings.dirs[dir]
    local ex, ey, ez = x + d.dx, y + d.dy, z + d.dz     -- the cell the exit points at
    local taken = leadsTo(from)
    local hit
    local all = candidates(fp)
    -- a fingerprint on many rooms (a forest, a marsh) proves nothing: a
    -- duplicate is easy to merge by hand, a false merge breaks paths
    if #all > 1 then return nil end
    for _, id in ipairs(all) do
        local a, b, c = getRoomCoordinates(id)
        local back = getRoomExits(id)[opp]
        -- the room already linked behind us is never "ahead" (a
        -- corridor of identical rooms would fold back on itself)
        if id ~= from and getRoomArea(id) == getRoomArea(from)
            and frame(id) == frame(from)
            and sameDesc(id, blk)
            and (not back or back == from)
            and not taken[id]
            -- a look-alike right beside the free expected cell is a
            -- neighbour in the layout, not a fold back onto itself
            and not (c == ez and math.max(math.abs(a - ex), math.abs(b - ey)) <= 1)
            -- layout drift is small: a fold lands two cells from where the
            -- exit points; a look-alike farther off is a coincidence
            and c == ez and math.max(math.abs(a - ex), math.abs(b - ey)) == 2 then
            if hit then return nil end               -- ambiguous
            hit = id
        end
    end
    return hit
end

-- The way back to a new room is linked on the strength of its exits line
-- alone. The game need not honour it (a swimming current only runs one
-- way), so such links are listed in user data "bl" on the room they leave
-- until a real step along them is seen.
local function inferred(id, dir)
    return (" " .. getRoomUserData(id, "bl") .. " "):find(" " .. dir .. " ", 1, true)
end

local function setInferred(id, dir, on)
    local list = {}
    for d in getRoomUserData(id, "bl"):gmatch("%S+") do
        if d ~= dir then list[#list + 1] = d end
    end
    if on then list[#list + 1] = dir end
    setRoomUserData(id, "bl", table.concat(list, " "))
end

-- The move along `dir` from `from` was refused: if that link was only
-- inferred from an exits line, remove it and turn it back into a stub.
function B.reject(from, dir)
    local d = rmap.settings.dirs[dir]
    if not (d and inferred(from, dir) and getRoomExits(from)[dir]) then return end
    setExit(from, -1, d.num)
    setExitStub(from, d.num, true)
    setInferred(from, dir, false)
end

-- peer: a `peer` preview from `from` (rmap scan): new rooms are stubs and
-- the way back is left as a soft exit stub, never a real link.
function B.advance(from, dir, b, peer)
    local d = rmap.settings.dirs[dir]
    local to, linked = neighbor(from, dir)
    -- An unlinked room on the expected cell is only a coordinate guess;
    -- a different room there means the map does not fit the grid, so
    -- ignore it (links, not cells, are the truth).
    if to and not linked and B.fp(to) ~= b.fingerprint then to = nil end
    if to and not linked and frame(to) ~= frame(from) then to = nil end
    if to and not linked and not sameDesc(to, b) then to = nil end
    -- ...and a look-alike whose way back already leads to another room is
    -- that room's neighbour, not ours (a forest of identical rooms)
    if to and not linked then
        local back = getRoomExits(to)[d.opp]
        if back and back ~= from then to = nil end
    end
    -- an inferred way back that led somewhere else was wrong: drop it
    if to and linked and B.fp(to) ~= b.fingerprint and not peer
        and inferred(from, dir) then
        setExit(from, -1, d.num)
        setExitStub(from, d.num, true)
        to = nil
    end
    -- a preview must not fold two look-alike neighbours into one room:
    -- only a real link (or the cell guess above) may reuse a room
    to = to or (not peer and near(from, b.fingerprint, d.opp, dir, b)) or nil
    if to then
        if B.fp(to) ~= b.fingerprint then return nil end
        link(from, to, dir)
        if not peer then
            confirm(to)
            setInferred(from, dir, false)
        end
        return to
    end
    -- A room in another area that is the only one with this fingerprint and
    -- has no way back yet is the room we walked into (a guild or hub reached
    -- from outside): link it instead of making a twin. Not for previews.
    local far = not peer and acrossAreas(from, b, d.opp)
    if far then
        link(from, far, dir)
        confirm(far)
        setInferred(from, dir, false)
        link(far, from, d.opp)
        setInferred(far, d.opp, true)
        return far
    end
    local x, y, z = getRoomCoordinates(from)
    x, y, z = freeCell(x + d.dx, y + d.dy, z + d.dz,
        reservedFor(from, dir), x, y, areaFor(from))
    to = create(b, x, y, z, peer, from)
    B.created[#B.created + 1] = { id = to, from = from, dir = dir }
    link(from, to, dir)
    if not peer then setInferred(from, dir, false) end
    for _, ex in ipairs(b.exits) do
        if ex == d.opp and not peer then
            link(to, from, d.opp)
            setInferred(to, d.opp, true)
        end
    end
    stub(to, b)
    return to
end

-- Freeform command (gate, leave, sungate...) that landed in a different
-- room: a special exit to a known or new room.
function B.special(from, cmd, b, peer)
    -- unverified: getSpecialExitsSwap(id) returns {command = roomId}
    local to = getSpecialExitsSwap(from)[cmd]
    -- a walked move may land in a known room; a preview never merges by
    -- fingerprint alone (look-alike rooms are different rooms)
    if not to and not peer then
        -- a freeform exit has no geometry to check a guess against, and a
        -- fingerprint seen once proves nothing (identical tents in two camps):
        -- only a way back to the room we came in from is taken for a known room
        to = cameFrom(from, b)
    end
    -- a peered neighbour that looks like this room is another room, not a loop
    if to == from then to = nil end
    if to then
        if B.fp(to) ~= b.fingerprint then return nil end
        if not peer then confirm(to) end
    else
        local x, y, z = getRoomCoordinates(from)
        -- nearest free cell beside the room, off its cardinal exits' cells
        -- a room whose only exit is vertical sits on the other level of its
        -- origin (attic -> down), a real alignment like a vertical verb
        local dz = rmap.settings.freeformDz[cmd] or 0
        local only = #b.exits == 1 and rmap.settings.dirs[b.exits[1]]
        if dz == 0 and only and only.dz ~= 0 then dz = -only.dz end
        x, y, z = freeCell(x, y, z + dz,
            reservedFor(from), x, y, areaFor(from))
        -- a vertical verb (climb) is drawn exactly one layer up, a real
        -- alignment, so it keeps the frame; any other freeform exit does not
        to = create(b, x, y, z, peer, from, dz == 0)
        B.created[#B.created + 1] = { id = to, from = from, cmd = cmd }
        stub(to, b)
    end
    addSpecialExit(from, to, cmd)
    return to
end

-- The room a known special exit of `from` leads to when `b` is its block,
-- else nil (twin rooms: same fingerprint, different room).
function B.known(from, cmd, b)
    local to = getSpecialExitsSwap(from)[cmd]
    if to and to ~= from and B.fp(to) == b.fingerprint then return to end
end

-- Read-only B.advance/B.special for when mapping is off: a known link
-- (cardinal or special) or a unique fingerprint match, nothing written.
function B.follow(from, key, b)
    local to = getRoomExits(from)[key] or getSpecialExitsSwap(from)[key]
    if to and B.fp(to) == b.fingerprint then return to end
    return B.find(b.fingerprint)
end

-- Orphan room for an explicit sync (`rmap where`); reuses a unique match.
function B.adopt(b)
    local to = B.find(b.fingerprint)
    if to then return to end
    local x = 0
    while roomAt(x, 0, 0) do x = x + 1 end
    to = create(b, x, 0, 0)
    -- a place not linked to anything mapped gets its own area (named after
    -- its first room), so unrelated places never share one grid and grow
    -- into each other; a pinned `rmap area` still wins
    if not rmap.settings.areaPinned then
        local name, n = b.name, 1
        while getAreaTable()[name] do n = n + 1; name = b.name .. " (" .. n .. ")" end
        setRoomArea(to, addAreaName(name))
        setRoomCoordinates(to, 0, 0, 0)
    end
    B.created[#B.created + 1] = { id = to }
    stub(to, b)
    return to
end

-- Remove exactly the newest auto-created room and the link that led to
-- it; the exit it came through goes back to a stub. Returns its record.
function B.undo()
    local e = table.remove(B.created)
    if not e then return nil end
    if e.dir then
        local n = rmap.settings.dirs[e.dir].num
        -- unverified: setExit(from, -1, dir) removes the exit
        setExit(e.from, -1, n)
        setExitStub(e.from, n, true)
    elseif e.cmd then
        -- unverified: removeSpecialExit(id, command) exists
        removeSpecialExit(e.from, e.cmd)
    end
    e.name = getRoomName(e.id)
    -- unverified: deleteRoom also drops exits other rooms hold into it
    deleteRoom(e.id)
    return e
end

-- 60_speedwalk: doSpeedWalk() contract and stepping engine.
-- Contract (docs/design.md): reads speedWalkDir/speedWalkPath; confirmed
-- per step (send, then wait for a resolved block); aborts on move-fail.
-- Mudlet calls the global doSpeedWalk() after a path is computed
-- (gotoRoom, map clicks): speedWalkDir is the list of commands,
-- speedWalkPath the list of room ids each step should land in. It is
-- the one global outside `rmap` (set at start, cleared by rmap.stop).
-- A job is one command sequence at a time, tracked in rmap.job.

local T = rmap.track

-- Shared guard for every job that sends commands (speedwalk, scan, where).
function rmap.canRun()
    if T.following then
        rmap.out("refused while following someone", "skip")
    elseif rmap.job then
        rmap.out("busy with " .. rmap.job, "skip")
    else
        return true
    end
end

function rmap.speedwalk()
    if not rmap.canRun() then return end
    local dirs, path = speedWalkDir, speedWalkPath
    -- unverified: speedWalkDir/speedWalkPath are tables set by Mudlet
    -- (path entries may be strings), and speedWalkPath[i] is the room
    -- reached after step i (the start room is not listed)
    if type(dirs) ~= "table" or #dirs == 0 then return end
    rmap.job = "speedwalk"
    rmap.jobId = (rmap.jobId or 0) + 1
    local id = rmap.jobId
    -- a late callback of a cancelled walk must not step or clear a newer job
    local function live() return rmap.job == "speedwalk" and rmap.jobId == id end
    local i = 0
    local function step()
        if not live() then return end
        i = i + 1
        if i > #dirs then
            rmap.job = nil
            rmap.out("speedwalk: arrived", "ok")
            return
        end
        T.exec(dirs[i], function(b, why)
            if not live() then return end
            local want = path and tonumber(path[i])
            if b and T.pos and (not want or T.pos == want) then
                return step()
            end
            rmap.job = nil
            rmap.out("speedwalk stopped at step " .. i .. " ("
                .. dirs[i] .. "): " .. (why or "unexpected room"), "skip")
        end)
    end
    step()
end

rmap.inits[#rmap.inits + 1] = function()
    -- remember the profile's own doSpeedWalk (if any); rmap.stop restores it
    if doSpeedWalk ~= rmap.speedwalk then rmap.prevSpeedWalk = doSpeedWalk end
    doSpeedWalk = rmap.speedwalk
end

-- 70_ui: the map pane (container "rmap.map") and the public API for the GUI.
-- Contract (retromud-mudlet-gui doc/design.md): the mapper owns the pane and
-- raises rmap.onUiReady(name); the GUI moves it. Methods return plain values,
-- or nil and a reason; they run the same code as the matching `rmap` alias.

local T = rmap.track
local NAME = "rmap.map"

local function build()
    if not (Adjustable and Adjustable.Container and Geyser and Geyser.Mapper) then return end
    local ok, box = pcall(function()
        local old = Geyser.windowList and Geyser.windowList[NAME]
        if old then return old end                 -- script re-run: reuse, never duplicate
        local c = Adjustable.Container:new({ name = NAME, titleText = "Map",
            x = "60%", y = "0", width = "40%", height = "50%" })
        Geyser.Mapper:new({ name = "rmap.mapper", x = 0, y = 0,
            width = "100%", height = "100%" }, c)
        return c
    end)
    if ok and box then
        rmap.pane = box
        -- rmap.stop hides the pane on uninstall, and a rebuilt or reused pane
        -- comes back hidden (seen live after an update): always show it
        pcall(box.show, box)
        raiseEvent("rmap.onUiReady", NAME)
    end
end

rmap.api = {
    version = 1,
    state = function() return T.state() end,
    position = function() return T.where() end,
    isMapping = function() return rmap.mapping end,
    busy = function() return rmap.job end,
    container = function() return rmap.pane and NAME or nil end,
    start = function() rmap.commands.start() return true end,
    stop = function() rmap.commands.stop() return true end,
    where = function()
        if not rmap.canRun() then return nil, "busy" end
        rmap.commands.where() return true
    end,
    scan = function()
        if not rmap.mapping then return nil, "mapping is off" end
        if not rmap.canRun() then return nil, "busy" end
        rmap.commands.scan() return true
    end,
    undo = function()
        if rmap.commands.undo() then return true end
        return nil, "nothing to undo, or busy"
    end,
}

rmap.inits[#rmap.inits + 1] = build

-- Mudlet's own generic mapper also reads the prompt and room text, and it
-- fights this one for the map. Remove it; Package Manager can bring it back.
rmap.inits[#rmap.inits + 1] = function()
    if not (getPackages and uninstallPackage) then return end
    for _, pkg in ipairs(getPackages()) do
        if pkg == "generic_mapper" then
            uninstallPackage(pkg)
            rmap.out("removed Mudlet's generic_mapper (it competes with this mapper)", "skip")
        end
    end
end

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

-- generated by build.py from seeds/*.json
rmap.seedIndex = {
    ["A forest spring ~ Druid training room|adv,east,north,south,southeast,tree"] = "druid",
    ["Abjurer Quarters|west"] = "abjurer",
    ["Alchemist Joining Room|guild,north"] = "alchemist",
    ["Apprentices' Chambers|north"] = "mage",
    ["Assassin Training room|east,northeast"] = "assassin",
    ["Biomancer Library|south"] = "biomancer",
    ["Chamber of Necromantic Studies|advguild,north"] = "necromancer",
    ["Chapel of Arcane Study|west"] = "cultist",
    ["Fighter training room|adv,west"] = "fighter",
    ["Jomsviking Training Area|adv"] = "jomsviking",
    ["Monk Training Area|adv,east,north,northeast,northwest,south,southeast,southwest,west"] = "monk",
    ["Psionicist training room|down"] = "psionicist",
    ["Ranger Training Hall|adv-guild,west"] = "ranger",
    ["Sentinel Practice Room|adv,south"] = "sentinel",
    ["Sikkarian Temple|adv,east,north,south,west"] = "paladin",
    ["Stage|north,suthnas"] = "bard",
    ["Templar Training Hall|adv,east"] = "templar",
    ["Training Cavern|guild,north,south"] = "fallen",
    ["Training room.|adv-guild,south"] = "merchant",
}
rmap.seedData = {
    ["abjurer"] = { area = "Abjurer", rooms = {
        {1, "Abjurer Quarters", 0, 0, 0, {["west"] = 2}, {}, {["bl"] = "", ["fp"] = "Abjurer Quarters|west", ["source"] = "walk", ["start"] = "1"}},
        {2, "Hallway", -1, 0, 0, {["northeast"] = 3, ["northwest"] = 4, ["east"] = 1, ["south"] = 5}, {}, {["bl"] = "", ["fp"] = "Hallway|east,northeast,northwest,south", ["source"] = "walk"}},
        {3, "Abjurer Quarters", 0, 1, 0, {["southwest"] = 2}, {}, {["bl"] = "", ["fp"] = "Abjurer Quarters|southwest", ["source"] = "walk"}},
        {4, "Abjurer Quarters", -2, 1, 0, {["southeast"] = 2}, {}, {["bl"] = "", ["fp"] = "Abjurer Quarters|southeast", ["source"] = "walk"}},
        {5, "Hallway", -1, -1, 0, {["north"] = 2, ["west"] = 6}, {}, {["bl"] = "", ["fp"] = "Hallway|north,west", ["source"] = "walk"}},
        {6, "Meditation Room", -2, -1, 0, {["east"] = 5, ["west"] = 7}, {}, {["bl"] = "", ["fp"] = "Meditation Room|east,west", ["source"] = "walk"}},
        {7, "Kitchen", -3, -1, 0, {["east"] = 6}, {}, {["bl"] = "", ["fp"] = "Kitchen|east", ["source"] = "walk"}},
    } },
    ["alchemist"] = { area = "Alchemist", rooms = {
        {1, "Alchemist Joining Room", 0, 0, 0, {["north"] = 2}, {}, {["bl"] = "", ["fp"] = "Alchemist Joining Room|guild,north", ["named_exits"] = "guild", ["source"] = "walk", ["start"] = "1"}},
        {2, "Pathway Through the Colony", 0, 1, 0, {["east"] = 3, ["west"] = 30, ["south"] = 1}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,south,west", ["source"] = "walk"}},
        {3, "Pathway Through the Colony", 1, 1, 0, {["north"] = 29, ["east"] = 4, ["west"] = 2, ["south"] = 28}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,north,south,west", ["source"] = "walk"}},
        {4, "Pathway Through the Colony", 2, 1, 0, {["north"] = 7, ["east"] = 5, ["west"] = 3, ["south"] = 8}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,north,south,west", ["source"] = "walk"}},
        {5, "Alchemist Wares", 3, 1, 0, {["east"] = 6, ["west"] = 4}, {}, {["bl"] = "", ["fp"] = "Alchemist Wares|east,west", ["source"] = "walk"}},
        {6, "Component cases", 4, 1, 0, {["west"] = 5}, {}, {["bl"] = "", ["fp"] = "Component cases|west", ["source"] = "walk"}},
        {7, "The Geologist's Home", 2, 2, 0, {["south"] = 4}, {}, {["bl"] = "", ["fp"] = "The Geologist's Home|south", ["source"] = "walk"}},
        {8, "Pathway Through the Colony", 2, 0, 0, {["north"] = 4, ["east"] = 9, ["west"] = 28, ["south"] = 10}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,north,south,west", ["source"] = "walk"}},
        {9, "The Brewer's Home", 3, 0, 0, {["west"] = 8}, {}, {["bl"] = "", ["fp"] = "The Brewer's Home|west", ["source"] = "walk"}},
        {10, "Pathway Through the Colony", 2, -1, 0, {["north"] = 8, ["east"] = 11, ["west"] = 27, ["south"] = 12}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,north,south,west", ["source"] = "walk"}},
        {11, "The Soggy Scientist", 3, -1, 0, {["west"] = 10}, {}, {["bl"] = "", ["fp"] = "The Soggy Scientist|west", ["source"] = "walk"}},
        {12, "Pathway Through the Colony", 2, -2, 0, {["north"] = 10, ["east"] = 13, ["west"] = 26, ["south"] = 14}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,north,south,west", ["source"] = "walk"}},
        {13, "The Glassblower's Home", 3, -2, 0, {["west"] = 12}, {}, {["bl"] = "", ["fp"] = "The Glassblower's Home|west", ["source"] = "walk"}},
        {14, "Pathway Through the Colony", 2, -3, 0, {["north"] = 12, ["east"] = 15, ["west"] = 25, ["south"] = 16}, {}, {["bl"] = "", ["fp"] = "Pathway Through the Colony|east,north,south,west", ["source"] = "walk"}},
        {15, "Alchemist Advancement", 3, -3, 0, {["west"] = 14}, {}, {["bl"] = "", ["fp"] = "Alchemist Advancement|west", ["source"] = "walk"}},
        {16, "The Tower Entrance", 2, -4, 0, {["north"] = 14, ["east"] = 17, ["west"] = 24, ["south"] = 18}, {}, {["bl"] = "", ["fp"] = "The Tower Entrance|east,north,south,west", ["source"] = "walk"}},
        {17, "Student's Quarters", 3, -4, 0, {["west"] = 16}, {}, {["bl"] = "", ["fp"] = "Student's Quarters|west", ["source"] = "walk"}},
        {18, "Tower Stairs", 2, -5, 0, {["north"] = 16, ["up"] = 19}, {}, {["bl"] = "", ["fp"] = "Tower Stairs|north,up", ["source"] = "walk"}},
        {19, "Tower Stairs", 2, -5, 1, {["east"] = 20, ["west"] = 23, ["up"] = 21, ["down"] = 18}, {}, {["bl"] = "", ["fp"] = "Tower Stairs|down,east,up,west", ["source"] = "walk"}},
        {20, "Student Laboratory", 3, -5, 1, {["west"] = 19}, {}, {["bl"] = "", ["fp"] = "Student Laboratory|west", ["source"] = "walk"}},
        {21, "Tower Stairs", 2, -5, 2, {["east"] = 22, ["down"] = 19}, {}, {["bl"] = "", ["fp"] = "Tower Stairs|down,east", ["source"] = "walk"}},
        {22, "Fancy laboratory", 3, -5, 2, {["west"] = 21}, {}, {["bl"] = "", ["fp"] = "Fancy laboratory|west", ["source"] = "walk"}},
        {23, "Student Laboratory", 1, -5, 1, {["east"] = 19}, {}, {["bl"] = "", ["fp"] = "Student Laboratory|east", ["source"] = "walk"}},
        {24, "Servant's Quarters", 1, -4, 0, {["east"] = 16}, {}, {["bl"] = "", ["fp"] = "Servant's Quarters|east", ["source"] = "walk"}},
        {25, "Alchemist Check Room", 1, -3, 0, {["east"] = 14}, {}, {["bl"] = "", ["fp"] = "Alchemist Check Room|east", ["source"] = "walk"}},
        {26, "Laboratory and Home of the Philosopher", 1, -2, 0, {["east"] = 12}, {}, {["bl"] = "", ["fp"] = "Laboratory and Home of the Philosopher|east", ["source"] = "walk"}},
        {27, "The Slugmaker's Home", 1, -1, 0, {["east"] = 10}, {}, {["bl"] = "", ["fp"] = "The Slugmaker's Home|east", ["source"] = "walk"}},
        {28, "Training Room for Alchemy", 1, 0, 0, {["north"] = 3, ["east"] = 8}, {}, {["bl"] = "", ["fp"] = "Training Room for Alchemy|east,north", ["source"] = "walk"}},
        {29, "The Botanist's Home", 1, 2, 0, {["south"] = 3}, {}, {["bl"] = "", ["fp"] = "The Botanist's Home|south", ["source"] = "walk"}},
        {30, "End of King's Road", -1, 1, 0, {["east"] = 2}, {}, {["bl"] = "", ["fp"] = "End of King's Road|east,out", ["named_exits"] = "out", ["source"] = "walk"}},
    } },
    ["assassin"] = { area = "Assassin", rooms = {
        {1, "Assassin Training room", 0, 0, 0, {["northeast"] = 20, ["east"] = 2}, {}, {["bl"] = "", ["fp"] = "Assassin Training room|east,northeast", ["source"] = "walk", ["start"] = "1"}},
        {2, "Open pit", 1, 0, 0, {["west"] = 1, ["down"] = 3}, {}, {["bl"] = "", ["fp"] = "Open pit|down,west", ["source"] = "walk"}},
        {3, "Open pit", 1, 0, -1, {["east"] = 4, ["west"] = 61, ["up"] = 2}, {}, {["bl"] = "", ["fp"] = "Open pit|east,up,west", ["source"] = "walk"}},
        {4, "Open pit", 2, 0, -1, {["north"] = 12, ["east"] = 5, ["west"] = 3, ["up"] = 18}, {}, {["bl"] = "", ["fp"] = "Open pit|east,north,up,west", ["source"] = "walk"}},
        {5, "Adventurer Training Room", 3, 0, -1, {["west"] = 4, ["south"] = 6}, {}, {["bl"] = "", ["fp"] = "Adventurer Training Room|south,west", ["source"] = "walk"}},
        {6, "Winding Tunnel", 3, -1, -1, {["north"] = 5, ["east"] = 7, ["west"] = 9}, {}, {["bl"] = "", ["fp"] = "Winding Tunnel|east,north,west", ["source"] = "walk"}},
        {7, "Supervisor's Room", 4, -1, -1, {["east"] = 8, ["west"] = 6}, {}, {["bl"] = "", ["fp"] = "Supervisor's Room|east,west", ["source"] = "walk"}},
        {8, "Assassin Check Room", 5, -1, -1, {["west"] = 7}, {}, {["bl"] = "", ["fp"] = "Assassin Check Room|west", ["source"] = "walk"}},
        {9, "Study Room", 2, -1, -1, {["east"] = 6, ["south"] = 10}, {}, {["bl"] = "", ["fp"] = "Study Room|east,south", ["source"] = "walk"}},
        {10, "Recreation Hall", 2, -2, -1, {["north"] = 9, ["west"] = 11}, {}, {["bl"] = "", ["fp"] = "Recreation Hall|north,west", ["source"] = "walk"}},
        {11, "A tiny library", 1, -2, -1, {["east"] = 10}, {}, {["bl"] = "", ["fp"] = "A tiny library|east", ["source"] = "walk"}},
        {12, "Winding Tunnel", 2, 1, -1, {["north"] = 13, ["south"] = 4}, {}, {["bl"] = "", ["fp"] = "Winding Tunnel|north,south", ["source"] = "walk"}},
        {13, "Winding Tunnel", 2, 2, -1, {["northwest"] = 14, ["south"] = 12}, {}, {["bl"] = "", ["fp"] = "Winding Tunnel|northwest,south", ["source"] = "walk"}},
        {14, "Winding Tunnel", 1, 3, -1, {["west"] = 15, ["southeast"] = 13}, {}, {["bl"] = "", ["fp"] = "Winding Tunnel|southeast,west", ["source"] = "walk"}},
        {15, "Winding Tunnel", 0, 3, -1, {["north"] = 16, ["east"] = 14}, {}, {["bl"] = "", ["fp"] = "Winding Tunnel|east,north", ["source"] = "walk"}},
        {16, "Winding Tunnel", 0, 4, -1, {["west"] = 17, ["south"] = 15}, {}, {["bl"] = "", ["fp"] = "Winding Tunnel|south,west", ["source"] = "walk"}},
        {17, "A hole in the mountain", -1, 4, -1, {["east"] = 17}, {}, {["bl"] = "", ["fp"] = "A hole in the mountain|leave", ["named_exits"] = "leave", ["source"] = "walk"}},
        {18, "Open pit", 2, 0, 0, {["north"] = 19, ["down"] = 4}, {}, {["bl"] = "", ["fp"] = "Open pit|down,north", ["source"] = "walk"}},
        {19, "Long Tunnel", 2, 1, 0, {["west"] = 20, ["south"] = 18}, {}, {["bl"] = "", ["fp"] = "Long Tunnel|south,west", ["source"] = "walk"}},
        {20, "Long Tunnel", 1, 1, 0, {["north"] = 21, ["east"] = 19, ["southwest"] = 1}, {}, {["bl"] = "", ["fp"] = "Long Tunnel|east,north,southwest", ["source"] = "walk"}},
        {21, "Guildmaster's Office", 1, 2, 0, {["west"] = 59, ["south"] = 20, ["up"] = 22}, {}, {["bl"] = "", ["fp"] = "Guildmaster's Office|south,up,west", ["source"] = "walk"}},
        {22, "Central Passage", 1, 2, 1, {["east"] = 23, ["west"] = 41, ["down"] = 21}, {}, {["bl"] = "", ["fp"] = "Central Passage|down,east,west", ["source"] = "walk"}},
        {23, "Shadow of Man Joining", 2, 2, 1, {["east"] = 24, ["west"] = 22}, {}, {["bl"] = "", ["fp"] = "Shadow of Man Joining|east,west", ["source"] = "walk"}},
        {24, "Shadow of Man Advancement", 3, 2, 1, {["east"] = 25, ["west"] = 23}, {}, {["bl"] = "", ["fp"] = "Shadow of Man Advancement|east,west", ["source"] = "walk"}},
        {25, "Shadow of Man Training", 4, 2, 1, {["west"] = 24, ["south"] = 26}, {}, {["bl"] = "", ["fp"] = "Shadow of Man Training|south,west", ["source"] = "walk"}},
        {26, "Shadow of Steel Joining", 4, 1, 1, {["north"] = 25, ["west"] = 27}, {}, {["bl"] = "", ["fp"] = "Shadow of Steel Joining|north,west", ["source"] = "walk"}},
        {27, "Shadow of Steel Advancement", 3, 1, 1, {["east"] = 26, ["west"] = 28}, {}, {["bl"] = "", ["fp"] = "Shadow of Steel Advancement|east,west", ["source"] = "walk"}},
        {28, "Shadow of Steel Training", 2, 1, 1, {["east"] = 27, ["south"] = 29}, {}, {["bl"] = "", ["fp"] = "Shadow of Steel Training|east,south", ["source"] = "walk"}},
        {29, "Shadow of Time Joining", 2, 0, 1, {["north"] = 28, ["east"] = 30}, {}, {["bl"] = "", ["fp"] = "Shadow of Time Joining|east,north", ["source"] = "walk"}},
        {30, "Shadow of Time Advancement", 3, 0, 1, {["east"] = 31, ["west"] = 29}, {}, {["bl"] = "", ["fp"] = "Shadow of Time Advancement|east,west", ["source"] = "walk"}},
        {31, "Shadow of Time Training", 4, 0, 1, {["west"] = 30, ["south"] = 32}, {}, {["bl"] = "", ["fp"] = "Shadow of Time Training|south,west", ["source"] = "walk"}},
        {32, "Shadow of Blood Joining", 4, -1, 1, {["north"] = 31, ["west"] = 33}, {}, {["bl"] = "", ["fp"] = "Shadow of Blood Joining|north,west", ["source"] = "walk"}},
        {33, "Shadow of Blood Advancement", 3, -1, 1, {["east"] = 32, ["west"] = 34}, {}, {["bl"] = "", ["fp"] = "Shadow of Blood Advancement|east,west", ["source"] = "walk"}},
        {34, "Shadow of Blood Training", 2, -1, 1, {["east"] = 33, ["south"] = 35}, {}, {["bl"] = "", ["fp"] = "Shadow of Blood Training|east,south", ["source"] = "walk"}},
        {35, "Shadow of Vengeance Joining", 2, -2, 1, {["north"] = 34, ["east"] = 36}, {}, {["bl"] = "", ["fp"] = "Shadow of Vengeance Joining|east,north", ["source"] = "walk"}},
        {36, "Shadow of Vengeance Advancement", 3, -2, 1, {["east"] = 37, ["west"] = 35}, {}, {["bl"] = "", ["fp"] = "Shadow of Vengeance Advancement|east,west", ["source"] = "walk"}},
        {37, "Shadow of Vengeance Training", 4, -2, 1, {["west"] = 36, ["south"] = 38}, {}, {["bl"] = "", ["fp"] = "Shadow of Vengeance Training|south,west", ["source"] = "walk"}},
        {38, "Shadow of Death Joining", 4, -3, 1, {["north"] = 37, ["west"] = 39}, {}, {["bl"] = "", ["fp"] = "Shadow of Death Joining|north,west", ["source"] = "walk"}},
        {39, "Shadow of Death Advancement", 3, -3, 1, {["east"] = 38, ["west"] = 40}, {}, {["bl"] = "", ["fp"] = "Shadow of Death Advancement|east,west", ["source"] = "walk"}},
        {40, "Shadow of Death Training", 2, -3, 1, {["east"] = 39}, {}, {["bl"] = "", ["fp"] = "Shadow of Death Training|east", ["source"] = "walk"}},
        {41, "Ghost Initiate Joining", 0, 2, 1, {["east"] = 22, ["west"] = 42}, {}, {["bl"] = "", ["fp"] = "Ghost Initiate Joining|east,west", ["source"] = "walk"}},
        {42, "Ghost Initiate Advancement", -1, 2, 1, {["east"] = 41, ["west"] = 43}, {}, {["bl"] = "", ["fp"] = "Ghost Initiate Advancement|east,west", ["source"] = "walk"}},
        {43, "Ghost Initiate Training", -2, 2, 1, {["east"] = 42, ["south"] = 44}, {}, {["bl"] = "", ["fp"] = "Ghost Initiate Training|east,south", ["source"] = "walk"}},
        {44, "Ghost Apprentice Joining", -2, 1, 1, {["north"] = 43, ["east"] = 45}, {}, {["bl"] = "", ["fp"] = "Ghost Apprentice Joining|east,north", ["source"] = "walk"}},
        {45, "Ghost Apprentice Advancement", -1, 1, 1, {["east"] = 46, ["west"] = 44}, {}, {["bl"] = "", ["fp"] = "Ghost Apprentice Advancement|east,west", ["source"] = "walk"}},
        {46, "Ghost Apprentice Training", 0, 1, 1, {["west"] = 45, ["south"] = 47}, {}, {["bl"] = "", ["fp"] = "Ghost Apprentice Training|south,west", ["source"] = "walk"}},
        {47, "Ghost Novice Joining", 0, 0, 1, {["north"] = 46, ["west"] = 48}, {}, {["bl"] = "", ["fp"] = "Ghost Novice Joining|north,west", ["source"] = "walk"}},
        {48, "Ghost Novice Advancement", -1, 0, 1, {["east"] = 47, ["west"] = 49}, {}, {["bl"] = "", ["fp"] = "Ghost Novice Advancement|east,west", ["source"] = "walk"}},
        {49, "Ghost Novice Training", -2, 0, 1, {["east"] = 48, ["south"] = 50}, {}, {["bl"] = "", ["fp"] = "Ghost Novice Training|east,south", ["source"] = "walk"}},
        {50, "Ghost Veteran Joining", -2, -1, 1, {["north"] = 49, ["east"] = 51}, {}, {["bl"] = "", ["fp"] = "Ghost Veteran Joining|east,north", ["source"] = "walk"}},
        {51, "Ghost Veteran Advancement", -1, -1, 1, {["east"] = 52, ["west"] = 50}, {}, {["bl"] = "", ["fp"] = "Ghost Veteran Advancement|east,west", ["source"] = "walk"}},
        {52, "Ghost Veteran Training", 0, -1, 1, {["west"] = 51, ["south"] = 53}, {}, {["bl"] = "", ["fp"] = "Ghost Veteran Training|south,west", ["source"] = "walk"}},
        {53, "Ghost Elite Joining", 0, -2, 1, {["north"] = 52, ["west"] = 54}, {}, {["bl"] = "", ["fp"] = "Ghost Elite Joining|north,west", ["source"] = "walk"}},
        {54, "Ghost Elite Advancement", -1, -2, 1, {["east"] = 53, ["west"] = 55}, {}, {["bl"] = "", ["fp"] = "Ghost Elite Advancement|east,west", ["source"] = "walk"}},
        {55, "Ghost Elite Training", -2, -2, 1, {["east"] = 54, ["south"] = 56}, {}, {["bl"] = "", ["fp"] = "Ghost Elite Training|east,south", ["source"] = "walk"}},
        {56, "Ghost Master Joining", -2, -3, 1, {["north"] = 55, ["east"] = 57}, {}, {["bl"] = "", ["fp"] = "Ghost Master Joining|east,north", ["source"] = "walk"}},
        {57, "Ghost Master Advancement", -1, -3, 1, {["east"] = 58, ["west"] = 56}, {}, {["bl"] = "", ["fp"] = "Ghost Master Advancement|east,west", ["source"] = "walk"}},
        {58, "Ghost Master Training", 0, -3, 1, {["west"] = 57}, {}, {["bl"] = "", ["fp"] = "Ghost Master Training|west", ["source"] = "walk"}},
        {59, "Daiyu's Study", 0, 2, 0, {["north"] = 60, ["east"] = 21}, {}, {["bl"] = "", ["fp"] = "Daiyu's Study|east,north", ["source"] = "walk"}},
        {60, "Daiyu's Bedroom", 0, 3, 0, {["south"] = 59}, {}, {["bl"] = "", ["fp"] = "Daiyu's Bedroom|south", ["source"] = "walk"}},
        {61, "Horace's Adventurer's Supply Shop", 0, 0, -1, {["east"] = 3, ["west"] = 62}, {}, {["bl"] = "", ["fp"] = "Horace's Adventurer's Supply Shop|east,west", ["source"] = "walk"}},
        {62, "Lefty's Stall", -1, 0, -1, {["east"] = 61, ["west"] = 63}, {}, {["bl"] = "", ["fp"] = "Lefty's Stall|east,west", ["source"] = "walk"}},
        {63, "Herbal Stall", -2, 0, -1, {["east"] = 62}, {}, {["bl"] = "", ["fp"] = "Herbal Stall|east", ["source"] = "walk"}},
    } },
    ["bard"] = { area = "Bard", rooms = {
        {1, "Stage", 0, 0, 0, {["north"] = 2}, {}, {["bl"] = "", ["fp"] = "Stage|north,suthnas", ["named_exits"] = "suthnas", ["source"] = "walk", ["start"] = "1"}},
        {2, "Drunken Wench Tavern", 0, 1, 0, {["south"] = 2}, {"east", "north", "west"}, {["bl"] = "", ["fp"] = "Drunken Wench Tavern|east,north,south,west", ["source"] = "walk"}},
    } },
    ["biomancer"] = { area = "Biomancer", rooms = {
        {1, "Biomancer Library", 0, 0, 0, {["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Biomancer Library|south", ["source"] = "walk", ["start"] = "1"}},
        {2, "Biomancer Entrance", 0, -1, 0, {["north"] = 1, ["up"] = 4}, {"east"}, {["bl"] = "north", ["fp"] = "Biomancer Entrance|east,north,up", ["source"] = "walk"}},
        {3, "Biomancer Check Room", 0, 0, 2, {["south"] = 5}, {}, {["bl"] = "", ["fp"] = "Biomancer Check Room|south", ["source"] = "walk"}},
        {4, "Initiation Room", 0, -1, 1, {["up"] = 5, ["down"] = 2, ["college"] = 8}, {}, {["bl"] = "down", ["fp"] = "Initiation Room|adv,college,down,up", ["source"] = "walk"}},
        {5, "Biomancers' Lecture Hall", 0, -1, 2, {["north"] = 3, ["up"] = 6, ["down"] = 4}, {}, {["bl"] = "", ["fp"] = "Biomancers' Lecture Hall|down,north,up", ["source"] = "walk"}},
        {6, "Advancement Room", 0, -1, 3, {["up"] = 7, ["down"] = 5}, {}, {["bl"] = "", ["fp"] = "Advancement Room|down,up", ["source"] = "walk"}},
        {7, "Mantikor's Medical Supplies", 0, -1, 4, {["down"] = 6}, {}, {["bl"] = "", ["fp"] = "Mantikor's Medical Supplies|down", ["source"] = "walk"}},
        {8, "The Lobby of the Biomantic College", -1, -1, 1, {["north"] = 27, ["east"] = 26, ["west"] = 28, ["up"] = 9, ["out"] = 4}, {}, {["bl"] = "", ["fp"] = "The Lobby of the Biomantic College|east,north,out,up,west", ["source"] = "walk"}},
        {9, "A very clean hallway", -1, -1, 2, {["north"] = 11, ["east"] = 10, ["west"] = 14, ["south"] = 13, ["up"] = 17, ["down"] = 8}, {}, {["bl"] = "", ["fp"] = "A very clean hallway|down,east,north,south,up,west", ["source"] = "walk"}},
        {10, "A recovery ward", 0, -2, 2, {["north"] = 12, ["west"] = 9}, {}, {["bl"] = "", ["fp"] = "A recovery ward|north,west", ["source"] = "walk"}},
        {11, "A very clean hallway", -1, 0, 2, {["east"] = 12, ["south"] = 9}, {}, {["bl"] = "", ["fp"] = "A very clean hallway|east,south", ["source"] = "walk"}},
        {12, "A recovery ward", 1, -2, 2, {["west"] = 11, ["south"] = 10}, {}, {["bl"] = "", ["fp"] = "A recovery ward|south,west", ["source"] = "walk"}},
        {13, "A testing room", -1, -2, 2, {["north"] = 9, ["east"] = 15}, {}, {["bl"] = "", ["fp"] = "A testing room|east,north", ["source"] = "walk"}},
        {14, "A surgery prep room", -2, -1, 2, {["north"] = 16, ["east"] = 9}, {}, {["bl"] = "", ["fp"] = "A surgery prep room|east,north", ["source"] = "walk"}},
        {15, "Advanced Studies Admissions Room", -1, -3, 2, {["west"] = 13}, {}, {["bl"] = "", ["fp"] = "Advanced Studies Admissions Room|west", ["source"] = "walk"}},
        {16, "An operating room", -2, 0, 2, {["south"] = 14}, {}, {["bl"] = "", ["fp"] = "An operating room|south", ["source"] = "walk"}},
        {17, "Medicus Tonstrinus Joining", -1, -1, 3, {["north"] = 19, ["east"] = 18, ["west"] = 21, ["south"] = 20, ["down"] = 9}, {}, {["bl"] = "", ["fp"] = "Medicus Tonstrinus Joining|down,east,north,south,west", ["source"] = "walk"}},
        {18, "Medicus Tonstrinus Advancement", 0, -2, 3, {["north"] = 22, ["west"] = 17, ["south"] = 25}, {}, {["bl"] = "", ["fp"] = "Medicus Tonstrinus Advancement|north,south,west", ["source"] = "walk"}},
        {19, "Medicus Chirurgus Joining", -1, 0, 3, {["east"] = 22, ["west"] = 23, ["south"] = 17}, {}, {["bl"] = "", ["fp"] = "Medicus Chirurgus Joining|east,south,west", ["source"] = "walk"}},
        {20, "Medicus Medice Joining", -1, -2, 3, {["north"] = 17, ["east"] = 25, ["west"] = 24}, {}, {["bl"] = "", ["fp"] = "Medicus Medice Joining|east,north,west", ["source"] = "walk"}},
        {21, "Medicus Tonstrinus Training", -2, -1, 3, {["north"] = 23, ["east"] = 17, ["south"] = 24}, {}, {["bl"] = "", ["fp"] = "Medicus Tonstrinus Training|east,north,south", ["source"] = "walk"}},
        {22, "Medicus Chirurgus Advancement", 1, -2, 3, {["west"] = 19, ["south"] = 18}, {}, {["bl"] = "south", ["fp"] = "Medicus Chirurgus Advancement|south,west", ["source"] = "walk"}},
        {23, "Medicus Chirurgus Training", -2, 0, 3, {["east"] = 19, ["south"] = 21}, {}, {["bl"] = "", ["fp"] = "Medicus Chirurgus Training|east,south", ["source"] = "walk"}},
        {24, "Medicus Medice Training", -2, -2, 3, {["north"] = 21, ["east"] = 20}, {}, {["bl"] = "", ["fp"] = "Medicus Medice Training|east,north", ["source"] = "walk"}},
        {25, "Medicus Medice Advancement", -1, -3, 3, {["north"] = 18, ["west"] = 20}, {}, {["bl"] = "", ["fp"] = "Medicus Medice Advancement|north,west", ["source"] = "walk"}},
        {26, "Dormitory Wing", -1, -2, 1, {["east"] = 29, ["west"] = 8}, {}, {["bl"] = "", ["fp"] = "Dormitory Wing|east,west", ["source"] = "walk"}},
        {27, "Main Hall of the Library", -1, 0, 1, {["east"] = 30, ["west"] = 31, ["south"] = 8}, {}, {["bl"] = "", ["fp"] = "Main Hall of the Library|east,south,west", ["source"] = "walk"}},
        {28, "The Administrative Wing of the College", -2, -1, 1, {["east"] = 8}, {}, {["bl"] = "", ["fp"] = "The Administrative Wing of the College|east", ["source"] = "walk"}},
        {29, "Dormitory Wing", 0, -2, 1, {["west"] = 26}, {}, {["bl"] = "", ["fp"] = "Dormitory Wing|west", ["source"] = "walk"}},
        {30, "East Wing of the Library", 0, 0, 1, {["west"] = 27}, {}, {["bl"] = "", ["fp"] = "East Wing of the Library|west", ["source"] = "walk"}},
        {31, "West Wing of the Library", -2, 0, 1, {["east"] = 27}, {}, {["bl"] = "", ["fp"] = "West Wing of the Library|east", ["source"] = "walk"}},
    } },
    ["cultist"] = { area = "Cultist", rooms = {
        {1, "Chapel of Arcane Study", 0, 0, 0, {["west"] = 2}, {}, {["bl"] = "", ["fp"] = "Chapel of Arcane Study|west", ["source"] = "walk", ["start"] = "1"}},
        {2, "The nave", -1, 0, 0, {["north"] = 3, ["east"] = 1, ["west"] = 11}, {}, {["bl"] = "", ["fp"] = "The nave|east,north,west", ["source"] = "walk"}},
        {3, "A Hallway", -1, 1, 0, {["north"] = 4, ["south"] = 2}, {}, {["bl"] = "", ["fp"] = "A Hallway|north,south", ["source"] = "walk"}},
        {4, "A shallow pool", -1, 2, 0, {["south"] = 3, ["up"] = 5}, {}, {["bl"] = "", ["fp"] = "A shallow pool|south,up", ["source"] = "walk"}},
        {5, "Vile Heart Joining", -1, 2, 1, {["east"] = 6, ["down"] = 4}, {}, {["bl"] = "", ["fp"] = "Vile Heart Joining|down,east", ["source"] = "walk"}},
        {6, "Vile Heart Advancement", 0, 2, 1, {["east"] = 7, ["west"] = 5}, {}, {["bl"] = "", ["fp"] = "Vile Heart Advancement|east,west", ["source"] = "walk"}},
        {7, "Vile Heart Training", 1, 2, 1, {["north"] = 8, ["west"] = 6}, {}, {["bl"] = "", ["fp"] = "Vile Heart Training|north,west", ["source"] = "walk"}},
        {8, "Vile Soul Joining", 1, 3, 1, {["east"] = 9, ["south"] = 7}, {}, {["bl"] = "", ["fp"] = "Vile Soul Joining|east,south", ["source"] = "walk"}},
        {9, "Vile Soul Advancement", 2, 3, 1, {["east"] = 10, ["west"] = 8}, {}, {["bl"] = "", ["fp"] = "Vile Soul Advancement|east,west", ["source"] = "walk"}},
        {10, "Vile Soul Training", 3, 3, 1, {["west"] = 9}, {}, {["bl"] = "", ["fp"] = "Vile Soul Training|west", ["source"] = "walk"}},
        {11, "Altar Room", -2, 0, 0, {["east"] = 2, ["west"] = 12}, {}, {["bl"] = "", ["fp"] = "Altar Room|east,west", ["source"] = "walk"}},
        {12, "Altar of Repentence", -3, 0, 0, {["east"] = 11}, {}, {["bl"] = "", ["fp"] = "Altar of Repentence|east", ["source"] = "walk"}},
    } },
    ["druid"] = { area = "Druid", rooms = {
        {1, "A forest spring ~ Druid training room", 0, 0, 0, {["north"] = 4, ["east"] = 2, ["south"] = 6, ["southeast"] = 7}, {}, {["bl"] = "", ["fp"] = "A forest spring ~ Druid training room|adv,east,north,south,southeast,tree", ["named_exits"] = "adv,tree", ["source"] = "walk", ["start"] = "1"}},
        {2, "The circle of redwoods", 1, 0, 0, {["north"] = 3, ["west"] = 1}, {}, {["bl"] = "", ["fp"] = "The circle of redwoods|north,west", ["source"] = "walk"}},
        {3, "Alcove in the forest ~ Druid Check Room", 1, 1, 0, {["west"] = 4, ["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Alcove in the forest ~ Druid Check Room|south,west", ["source"] = "walk"}},
        {4, "A circle of standing stones ~ Level advancement", 0, 1, 0, {["north"] = 5, ["east"] = 3, ["south"] = 1}, {}, {["bl"] = "", ["fp"] = "A circle of standing stones ~ Level advancement|east,north,south", ["source"] = "walk"}},
        {5, "Circle of Life", 0, 2, 0, {["south"] = 4}, {}, {["bl"] = "", ["fp"] = "Circle of Life|south", ["source"] = "walk"}},
        {6, "A small wooded path ~ Druid guild", 0, -1, 0, {["north"] = 1}, {"west"}, {["bl"] = "", ["fp"] = "A small wooded path ~ Druid guild|north,west", ["source"] = "walk"}},
        {7, "A small wooden shack ~ Guild store", 1, -1, 0, {["northwest"] = 1}, {}, {["bl"] = "", ["fp"] = "A small wooden shack ~ Guild store|northwest", ["source"] = "walk"}},
    } },
    ["fallen"] = { area = "Fallen", rooms = {
        {1, "Training Cavern", 0, 0, 0, {["north"] = 2, ["south"] = 3}, {}, {["bl"] = "", ["fp"] = "Training Cavern|guild,north,south", ["named_exits"] = "guild", ["source"] = "walk", ["start"] = "1"}},
        {2, "Altar Room", 0, 1, 0, {["south"] = 1}, {}, {["bl"] = "", ["fp"] = "Altar Room|south", ["source"] = "walk"}},
        {3, "Upper Caverns", 0, -1, 0, {["north"] = 1, ["east"] = 4, ["west"] = 8, ["south"] = 7}, {}, {["bl"] = "", ["fp"] = "Upper Caverns|east,north,south,west", ["source"] = "walk"}},
        {4, "Blademaster", 1, -1, 0, {["north"] = 5, ["west"] = 3}, {}, {["bl"] = "", ["fp"] = "Blademaster|north,west", ["source"] = "walk"}},
        {5, "Blademaster Advancement Alcove", 1, 0, 0, {["north"] = 6, ["south"] = 4}, {}, {["bl"] = "", ["fp"] = "Blademaster Advancement Alcove|north,south", ["source"] = "walk"}},
        {6, "Blademaster Training Cavern", 1, 1, 0, {["south"] = 5}, {}, {["bl"] = "", ["fp"] = "Blademaster Training Cavern|south", ["source"] = "walk"}},
        {7, "Ranking", 0, -2, 0, {["north"] = 3}, {}, {["bl"] = "", ["fp"] = "Ranking|north", ["source"] = "walk"}},
        {8, "Upper Caverns", -1, -1, 0, {["north"] = 25, ["east"] = 3, ["west"] = 27, ["south"] = 26, ["down"] = 9}, {"northwest"}, {["bl"] = "", ["fp"] = "Upper Caverns|down,east,north,northwest,south,west", ["source"] = "walk"}},
        {9, "Practice Cavern", -1, -1, -1, {["north"] = 18, ["northeast"] = 16, ["east"] = 15, ["south"] = 23, ["southeast"] = 21, ["up"] = 8, ["down"] = 10}, {}, {["bl"] = "", ["fp"] = "Practice Cavern|down,east,north,northeast,south,southeast,up", ["source"] = "walk"}},
        {10, "Lower Caverns", -1, -1, -2, {["northeast"] = 11, ["west"] = 13, ["southeast"] = 12, ["up"] = 9}, {}, {["bl"] = "", ["fp"] = "Lower Caverns|northeast,southeast,up,west", ["source"] = "walk"}},
        {11, "Entrance to the Underground", 0, 0, -2, {["southwest"] = 10}, {}, {["bl"] = "", ["fp"] = "Entrance to the Underground|southwest,underground", ["named_exits"] = "underground", ["source"] = "walk"}},
        {12, "Repentance Room", 0, -2, -2, {["northwest"] = 10}, {}, {["bl"] = "", ["fp"] = "Repentance Room|northwest", ["source"] = "walk"}},
        {13, "A long, dark corridor", -2, -1, -2, {["east"] = 10, ["down"] = 14}, {}, {["bl"] = "", ["fp"] = "A long, dark corridor|down,east", ["source"] = "walk"}},
        {14, "Shadowlord's Chambers", -2, -1, -3, {["up"] = 13}, {}, {["bl"] = "", ["fp"] = "Shadowlord's Chambers|up", ["source"] = "walk"}},
        {15, "Practice Cavern", 0, -1, -1, {["north"] = 16, ["northwest"] = 18, ["west"] = 9, ["south"] = 21, ["southwest"] = 23}, {}, {["bl"] = "", ["fp"] = "Practice Cavern|north,northwest,south,southwest,west", ["source"] = "walk"}},
        {16, "Practice Cavern", 0, 0, -1, {["northeast"] = 17, ["west"] = 18, ["south"] = 15, ["southwest"] = 9}, {}, {["bl"] = "", ["fp"] = "Practice Cavern|northeast,south,southwest,west", ["source"] = "walk"}},
        {17, "Fallen Check-In", 1, 1, -1, {["southwest"] = 16}, {}, {["bl"] = "", ["fp"] = "Fallen Check-In|southwest", ["source"] = "walk"}},
        {18, "Practice Cavern", -1, 0, -1, {["north"] = 19, ["east"] = 16, ["west"] = 20, ["south"] = 9, ["southeast"] = 15}, {}, {["bl"] = "", ["fp"] = "Practice Cavern|east,north,south,southeast,west", ["source"] = "walk"}},
        {19, "Fallen Barracks", -1, 1, -1, {["south"] = 18}, {}, {["bl"] = "", ["fp"] = "Fallen Barracks|south", ["source"] = "walk"}},
        {20, "Cavern Entrance", -2, 0, -1, {["east"] = 18}, {}, {["bl"] = "", ["fp"] = "Cavern Entrance|east,out", ["named_exits"] = "out", ["source"] = "walk"}},
        {21, "Practice Cavern", 0, -2, -1, {["north"] = 15, ["northwest"] = 9, ["east"] = 22, ["west"] = 23}, {}, {["bl"] = "", ["fp"] = "Practice Cavern|east,north,northwest,west", ["source"] = "walk"}},
        {22, "Supplies", 1, -2, -1, {["west"] = 21}, {}, {["bl"] = "", ["fp"] = "Supplies|west", ["source"] = "walk"}},
        {23, "Practice Cavern", -1, -2, -1, {["north"] = 9, ["northeast"] = 15, ["east"] = 21, ["south"] = 24}, {}, {["bl"] = "", ["fp"] = "Practice Cavern|east,north,northeast,south", ["source"] = "walk"}},
        {24, "Fallen Barracks", -1, -3, -1, {["north"] = 23}, {}, {["bl"] = "", ["fp"] = "Fallen Barracks|north", ["source"] = "walk"}},
        {25, "Avatar's Alcove", -1, 0, 0, {["south"] = 8}, {}, {["bl"] = "", ["fp"] = "Avatar's Alcove|south", ["source"] = "walk"}},
        {26, "Resting Room", -1, -2, 0, {["north"] = 8}, {}, {["bl"] = "", ["fp"] = "Resting Room|north", ["source"] = "walk"}},
        {27, "War Room", -2, -1, 0, {["east"] = 8}, {}, {["bl"] = "", ["fp"] = "War Room|east", ["source"] = "walk"}},
    } },
    ["fighter"] = { area = "Fighter", rooms = {
        {1, "Fighter training room", 0, 0, 0, {["west"] = 2}, {}, {["bl"] = "", ["fp"] = "Fighter training room|adv,west", ["named_exits"] = "adv", ["source"] = "walk", ["start"] = "1"}},
        {2, "Great hall", -1, 0, 0, {["north"] = 3, ["east"] = 1, ["west"] = 33, ["south"] = 26}, {}, {["bl"] = "", ["fp"] = "Great hall|east,north,south,west", ["source"] = "walk"}},
        {3, "Small hallway", -1, 1, 0, {["north"] = 4, ["west"] = 24, ["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Small hallway|north,south,west", ["source"] = "walk"}},
        {4, "Small hallway", -1, 2, 0, {["east"] = 5, ["south"] = 3}, {"west"}, {["bl"] = "", ["fp"] = "Small hallway|east,south,west", ["source"] = "walk"}},
        {5, "Hallway leading to the battle grounds", 0, 2, 0, {["north"] = 6, ["west"] = 4}, {}, {["bl"] = "", ["fp"] = "Hallway leading to the battle grounds|north,west", ["source"] = "walk"}},
        {6, "Entrance to the battle grounds", 0, 3, 0, {["east"] = 7, ["west"] = 18, ["south"] = 5}, {}, {["bl"] = "", ["fp"] = "Entrance to the battle grounds|east,south,west", ["source"] = "walk"}},
        {7, "East of the battle ground entrance", 1, 3, 0, {["north"] = 14, ["east"] = 8, ["west"] = 6}, {}, {["bl"] = "", ["fp"] = "East of the battle ground entrance|east,north,west", ["source"] = "walk"}},
        {8, "East of the battle ground entrance", 2, 3, 0, {["east"] = 9, ["west"] = 7}, {}, {["bl"] = "", ["fp"] = "East of the battle ground entrance|east,west", ["source"] = "walk"}},
        {9, "Southeast corner of the battle grounds", 3, 3, 0, {["north"] = 10, ["west"] = 8}, {}, {["bl"] = "", ["fp"] = "Southeast corner of the battle grounds|north,west", ["source"] = "walk"}},
        {10, "Between the far east wall and the east stone column", 3, 4, 0, {["north"] = 11, ["south"] = 9}, {}, {["bl"] = "", ["fp"] = "Between the far east wall and the east stone column|north,south", ["source"] = "walk"}},
        {11, "Northeast corner of the battle grounds", 3, 5, 0, {["west"] = 12, ["south"] = 10}, {}, {["bl"] = "", ["fp"] = "Northeast corner of the battle grounds|south,west", ["source"] = "walk"}},
        {12, "Near the northeast corner of the battle grounds", 2, 5, 0, {["east"] = 11, ["west"] = 13}, {}, {["bl"] = "", ["fp"] = "Near the northeast corner of the battle grounds|east,west", ["source"] = "walk"}},
        {13, "Battle ground room", 1, 5, 0, {["east"] = 12, ["west"] = 15, ["south"] = 14}, {}, {["bl"] = "", ["fp"] = "Battle ground room|east,south,west", ["source"] = "walk"}},
        {14, "Between the two stone columns", 1, 4, 0, {["north"] = 13, ["south"] = 7}, {}, {["bl"] = "", ["fp"] = "Between the two stone columns|north,south", ["source"] = "walk"}},
        {15, "Battle ground room", 0, 5, 0, {["east"] = 13, ["west"] = 16}, {}, {["bl"] = "", ["fp"] = "Battle ground room|east,west", ["source"] = "walk"}},
        {16, "Battle ground room", -1, 5, 0, {["east"] = 15, ["west"] = 23, ["south"] = 17}, {}, {["bl"] = "", ["fp"] = "Battle ground room|east,south,west", ["source"] = "walk"}},
        {17, "Between the two stone columns", -1, 4, 0, {["north"] = 16, ["south"] = 18}, {}, {["bl"] = "", ["fp"] = "Between the two stone columns|north,south", ["source"] = "walk"}},
        {18, "West of the battle ground entrance", -1, 3, 0, {["north"] = 17, ["east"] = 6, ["west"] = 19}, {}, {["bl"] = "", ["fp"] = "West of the battle ground entrance|east,north,west", ["source"] = "walk"}},
        {19, "West of the battle ground entrance", -2, 3, 0, {["east"] = 18, ["west"] = 20}, {}, {["bl"] = "", ["fp"] = "West of the battle ground entrance|east,west", ["source"] = "walk"}},
        {20, "Southwest corner of the battle grounds", -3, 3, 0, {["north"] = 21, ["east"] = 19}, {}, {["bl"] = "", ["fp"] = "Southwest corner of the battle grounds|east,north", ["source"] = "walk"}},
        {21, "Between the far west wall and the west stone column", -3, 4, 0, {["north"] = 22, ["south"] = 20}, {}, {["bl"] = "", ["fp"] = "Between the far west wall and the west stone column|north,south", ["source"] = "walk"}},
        {22, "Northwest corner of the battle grounds", -3, 5, 0, {["east"] = 23, ["south"] = 21}, {}, {["bl"] = "", ["fp"] = "Northwest corner of the battle grounds|east,south", ["source"] = "walk"}},
        {23, "Near the northwest corner of the battle grounds", -2, 5, 0, {["east"] = 16, ["west"] = 22}, {}, {["bl"] = "", ["fp"] = "Near the northwest corner of the battle grounds|east,west", ["source"] = "walk"}},
        {24, "Temple of Honor", -2, 1, 0, {["east"] = 3, ["west"] = 25}, {}, {["bl"] = "", ["fp"] = "Temple of Honor|east,west", ["source"] = "walk"}},
        {25, "The Chamber of the Battlelord", -3, 1, 0, {["east"] = 24}, {}, {["bl"] = "", ["fp"] = "The Chamber of the Battlelord|east", ["source"] = "walk"}},
        {26, "Inner keep", -1, -1, 0, {["north"] = 2, ["west"] = 32, ["south"] = 27}, {}, {["bl"] = "", ["fp"] = "Inner keep|north,south,west", ["source"] = "walk"}},
        {27, "Outside of the fighter fortress", -1, -2, 0, {["north"] = 26, ["east"] = 28, ["west"] = 31, ["south"] = 30}, {}, {["bl"] = "", ["fp"] = "Outside of the fighter fortress|east,north,south,west", ["source"] = "walk"}},
        {28, "Newbie shop", 0, -2, 0, {["east"] = 29, ["west"] = 27}, {}, {["bl"] = "", ["fp"] = "Newbie shop|east,west", ["source"] = "walk"}},
        {29, "Fighter Check Room", 1, -2, 0, {["west"] = 28}, {}, {["bl"] = "", ["fp"] = "Fighter Check Room|west", ["source"] = "walk"}},
        {30, "Barracks", -1, -3, 0, {["north"] = 27}, {}, {["bl"] = "", ["fp"] = "Barracks|north", ["source"] = "walk"}},
        {31, "Outside of the fighter fortress", -2, -2, 0, {["east"] = 27, ["west"] = 35}, {}, {["bl"] = "", ["fp"] = "Outside of the fighter fortress|east,west", ["source"] = "walk"}},
        {32, "Fighter Advancement room", -2, -1, 0, {["east"] = 26}, {}, {["bl"] = "", ["fp"] = "Fighter Advancement room|east", ["source"] = "walk"}},
        {33, "Fighter shop", -2, 0, 0, {["east"] = 2, ["west"] = 34}, {}, {["bl"] = "", ["fp"] = "Fighter shop|east,west", ["source"] = "walk"}},
        {34, "Fighter guild kitchen", -3, 0, 0, {["east"] = 33}, {}, {["bl"] = "", ["fp"] = "Fighter guild kitchen|east", ["source"] = "walk"}},
        {35, "Path of the Sun Dragon", -3, -2, 0, {["east"] = 31}, {"north", "south"}, {["bl"] = "", ["fp"] = "Path of the Sun Dragon|east,north,south", ["outside"] = "1", ["source"] = "walk"}},
    } },
    ["jomsviking"] = { area = "Jomsviking", rooms = {
        {1, "Jomsviking Training Area", 0, 0, 0, {}, {}, {["bl"] = "", ["fp"] = "Jomsviking Training Area|adv", ["named_exits"] = "adv", ["source"] = "walk", ["start"] = "1"}},
    } },
    ["mage"] = { area = "Mage", rooms = {
        {1, "Apprentices' Chambers", 0, 0, 0, {["north"] = 2}, {}, {["bl"] = "", ["fp"] = "Apprentices' Chambers|north", ["source"] = "walk", ["start"] = "1"}},
        {2, "Mage Check Room", 0, 1, 0, {["south"] = 1}, {}, {["bl"] = "", ["fp"] = "Mage Check Room|south", ["source"] = "walk"}},
    } },
    ["merchant"] = { area = "Merchant", rooms = {
        {1, "Training room.", 0, 0, 0, {["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Training room.|adv-guild,south", ["named_exits"] = "adv-guild", ["source"] = "walk", ["start"] = "1"}},
        {2, "Short hallway", 0, -1, 0, {["north"] = 1, ["east"] = 3, ["west"] = 34, ["south"] = 29}, {}, {["bl"] = "", ["fp"] = "Short hallway|east,north,south,west", ["source"] = "walk"}},
        {3, "Merchant's Guild Central Office", 1, -1, 0, {["north"] = 11, ["east"] = 4, ["west"] = 2, ["up"] = 14}, {}, {["bl"] = "", ["fp"] = "Merchant's Guild Central Office|east,north,up,west", ["source"] = "walk"}},
        {4, "Merchant Check Office", 2, -1, 0, {["north"] = 5, ["west"] = 3, ["south"] = 8}, {}, {["bl"] = "", ["fp"] = "Merchant Check Office|north,south,west", ["source"] = "walk"}},
        {5, "Joining room of the Equipment Safehands guild.", 2, 0, 0, {["north"] = 6, ["south"] = 4}, {}, {["bl"] = "", ["fp"] = "Joining room of the Equipment Safehands guild.|north,south", ["source"] = "walk"}},
        {6, "Advancement room of the Equipment Safehands guild", 2, 1, 0, {["north"] = 7, ["south"] = 5}, {}, {["bl"] = "", ["fp"] = "Advancement room of the Equipment Safehands guild|north,south", ["source"] = "walk"}},
        {7, "Training room of the Equipment Safehands guild", 2, 2, 0, {["south"] = 6}, {}, {["bl"] = "", ["fp"] = "Training room of the Equipment Safehands guild|south", ["source"] = "walk"}},
        {8, "Joining room of the Equipment Safeguard guild.", 2, -2, 0, {["north"] = 4, ["south"] = 9}, {}, {["bl"] = "", ["fp"] = "Joining room of the Equipment Safeguard guild.|north,south", ["source"] = "walk"}},
        {9, "Advancement room of the Equipment Safeguard guild", 2, -3, 0, {["north"] = 8, ["south"] = 10}, {}, {["bl"] = "", ["fp"] = "Advancement room of the Equipment Safeguard guild|north,south", ["source"] = "walk"}},
        {10, "Training room of the Equipment Safeguard guild", 2, -4, 0, {["north"] = 9}, {}, {["bl"] = "", ["fp"] = "Training room of the Equipment Safeguard guild|north", ["source"] = "walk"}},
        {11, "Salesman Joining", 1, 0, 0, {["east"] = 12, ["south"] = 3}, {}, {["bl"] = "", ["fp"] = "Salesman Joining|east,south", ["source"] = "walk"}},
        {12, "Salesman Advancement", 3, 0, 0, {["east"] = 13, ["west"] = 11}, {}, {["bl"] = "", ["fp"] = "Salesman Advancement|east,west", ["source"] = "walk"}},
        {13, "Salesman Training", 4, 0, 0, {["west"] = 12}, {}, {["bl"] = "", ["fp"] = "Salesman Training|west", ["source"] = "walk"}},
        {14, "Entrance to the Merchant Council.", 1, -1, 1, {["north"] = 16, ["east"] = 15, ["down"] = 3}, {}, {["bl"] = "", ["fp"] = "Entrance to the Merchant Council.|down,east,north", ["source"] = "walk"}},
        {15, "Join room of the Merchant Council.", 2, -1, 1, {["west"] = 14}, {}, {["bl"] = "", ["fp"] = "Join room of the Merchant Council.|west", ["source"] = "walk"}},
        {16, "Rotundum meeting place", 1, 0, 1, {["north"] = 25, ["northeast"] = 26, ["northwest"] = 27, ["east"] = 17, ["west"] = 28, ["south"] = 14}, {}, {["bl"] = "", ["fp"] = "Rotundum meeting place|east,north,northeast,northwest,south,west", ["source"] = "walk"}},
        {17, "Training room of the Merchant Council", 2, 0, 1, {["east"] = 18, ["west"] = 16}, {}, {["bl"] = "", ["fp"] = "Training room of the Merchant Council|east,west", ["source"] = "walk"}},
        {18, "The library of the Merchant Council", 3, 0, 1, {["north"] = 19, ["west"] = 17, ["south"] = 22}, {}, {["bl"] = "", ["fp"] = "The library of the Merchant Council|north,south,west", ["source"] = "walk"}},
        {19, "Joining room of the Gem cutters guild.", 3, 1, 1, {["north"] = 20, ["south"] = 18}, {}, {["bl"] = "", ["fp"] = "Joining room of the Gem cutters guild.|north,south", ["source"] = "walk"}},
        {20, "Advancement room of the Gem Cutters guild", 3, 2, 1, {["north"] = 21, ["south"] = 19}, {}, {["bl"] = "", ["fp"] = "Advancement room of the Gem Cutters guild|north,south", ["source"] = "walk"}},
        {21, "Training room of the Gem Cutters guild", 3, 3, 1, {["south"] = 20}, {}, {["bl"] = "", ["fp"] = "Training room of the Gem Cutters guild|south", ["source"] = "walk"}},
        {22, "Joining room of the Gem polishers guild.", 3, -1, 1, {["north"] = 18, ["south"] = 23}, {}, {["bl"] = "", ["fp"] = "Joining room of the Gem polishers guild.|north,south", ["source"] = "walk"}},
        {23, "Advancement room of the Gem Polishers guild", 3, -2, 1, {["north"] = 22, ["south"] = 24}, {}, {["bl"] = "", ["fp"] = "Advancement room of the Gem Polishers guild|north,south", ["source"] = "walk"}},
        {24, "Training room of the Gem Polishers guild", 3, -3, 1, {["north"] = 23}, {}, {["bl"] = "", ["fp"] = "Training room of the Gem Polishers guild|north", ["source"] = "walk"}},
        {25, "Voting chambers of the council of merchants.", 1, 1, 1, {["south"] = 16}, {}, {["bl"] = "", ["fp"] = "Voting chambers of the council of merchants.|south", ["source"] = "walk"}},
        {26, "Council shop", 2, 1, 1, {["southwest"] = 16}, {}, {["bl"] = "", ["fp"] = "Council shop|southwest", ["source"] = "walk"}},
        {27, "Chambers of Trade.", 0, 1, 1, {["southeast"] = 16}, {}, {["bl"] = "", ["fp"] = "Chambers of Trade.|southeast", ["source"] = "walk"}},
        {28, "Advancement room of the Merchant Council", 0, 0, 1, {["east"] = 16}, {}, {["bl"] = "", ["fp"] = "Advancement room of the Merchant Council|east", ["source"] = "walk"}},
        {29, "A large fancy room", 0, -2, 0, {["north"] = 2, ["east"] = 30, ["west"] = 33}, {"south"}, {["bl"] = "", ["fp"] = "A large fancy room|east,north,south,west", ["source"] = "walk"}},
        {30, "Advancement room", 1, -2, 0, {["west"] = 29, ["south"] = 31}, {}, {["bl"] = "", ["fp"] = "Advancement room|south,west", ["source"] = "walk"}},
        {31, "The Chamber of the Master Merchants", 1, -3, 0, {["north"] = 30, ["up"] = 32}, {}, {["bl"] = "", ["fp"] = "The Chamber of the Master Merchants|north,up", ["source"] = "walk"}},
        {32, "Salmoneous' chamber", 1, -3, 1, {["down"] = 31}, {}, {["bl"] = "", ["fp"] = "Salmoneous' chamber|down", ["source"] = "walk"}},
        {33, "Merchant board room.", -1, -2, 0, {["east"] = 29}, {}, {["bl"] = "", ["fp"] = "Merchant board room.|east", ["source"] = "walk"}},
        {34, "Merchant joining room.", -1, -1, 0, {["east"] = 2}, {"north"}, {["bl"] = "", ["fp"] = "Merchant joining room.|east,north", ["source"] = "walk"}},
    } },
    ["monk"] = { area = "Monk", rooms = {
        {1, "Monk Training Area", 0, 0, 0, {["north"] = 5, ["northeast"] = 4, ["northwest"] = 8, ["east"] = 2, ["west"] = 7, ["south"] = 11, ["southeast"] = 12, ["southwest"] = 10}, {}, {["bl"] = "", ["fp"] = "Monk Training Area|adv,east,north,northeast,northwest,south,southeast,southwest,west", ["named_exits"] = "adv", ["source"] = "walk", ["start"] = "1"}},
        {2, "Monks' Practice Area", 1, 0, 0, {["north"] = 4, ["northwest"] = 5, ["east"] = 3, ["west"] = 1, ["south"] = 12, ["southwest"] = 11}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|east,north,northwest,south,southwest,west", ["source"] = "walk"}},
        {3, "Monastery entrance", 2, 0, 0, {["east"] = 23, ["west"] = 2}, {}, {["bl"] = "", ["fp"] = "Monastery entrance|east,west", ["source"] = "walk"}},
        {4, "Monks' Practice Area", 1, 1, 0, {["west"] = 5, ["south"] = 2, ["southwest"] = 1}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|south,southwest,west", ["source"] = "walk"}},
        {5, "Monks' Practice Area", 0, 1, 0, {["north"] = 6, ["east"] = 4, ["west"] = 8, ["south"] = 1, ["southeast"] = 2, ["southwest"] = 7}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|east,north,south,southeast,southwest,west", ["source"] = "walk"}},
        {6, "Monk initiation chamber", 0, 2, 0, {["south"] = 5}, {"down"}, {["bl"] = "", ["fp"] = "Monk initiation chamber|down,south", ["source"] = "walk"}},
        {7, "Monks' Practice Area", -1, 0, 0, {["north"] = 8, ["northeast"] = 5, ["east"] = 1, ["west"] = 22, ["south"] = 10, ["southeast"] = 11}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|east,north,northeast,south,southeast,west", ["source"] = "walk"}},
        {8, "Monks' Practice Area", -1, 1, 0, {["east"] = 5, ["west"] = 9, ["south"] = 7, ["southeast"] = 1}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|east,south,southeast,west", ["source"] = "walk"}},
        {9, "Monk Check Room", -2, 1, 0, {["east"] = 8}, {}, {["bl"] = "", ["fp"] = "Monk Check Room|east", ["source"] = "walk"}},
        {10, "Monks' Practice Area", -1, -1, 0, {["north"] = 7, ["northeast"] = 1, ["east"] = 11}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|east,north,northeast", ["source"] = "walk"}},
        {11, "Monks' Practice Area", 0, -1, 0, {["north"] = 1, ["northeast"] = 2, ["northwest"] = 7, ["east"] = 12, ["west"] = 10, ["south"] = 13}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|east,north,northeast,northwest,south,west", ["source"] = "walk"}},
        {12, "Monks' Practice Area", 1, -1, 0, {["north"] = 2, ["northwest"] = 1, ["west"] = 11}, {}, {["bl"] = "", ["fp"] = "Monks' Practice Area|north,northwest,west", ["source"] = "walk"}},
        {13, "Stone corridor", 0, -2, 0, {["north"] = 11, ["south"] = 14}, {}, {["bl"] = "", ["fp"] = "Stone corridor|north,south", ["source"] = "walk"}},
        {14, "Stone corridor", 0, -3, 0, {["north"] = 13, ["east"] = 15, ["west"] = 21, ["south"] = 16}, {}, {["bl"] = "", ["fp"] = "Stone corridor|east,north,south,west", ["source"] = "walk"}},
        {15, "Monastic cell", 1, -3, 0, {["west"] = 14}, {}, {["bl"] = "", ["fp"] = "Monastic cell|west", ["source"] = "walk"}},
        {16, "Stone corridor", 0, -4, 0, {["north"] = 14, ["east"] = 17, ["west"] = 20, ["south"] = 18}, {}, {["bl"] = "", ["fp"] = "Stone corridor|east,north,south,west", ["source"] = "walk"}},
        {17, "Monastic cell", 1, -4, 0, {["west"] = 16}, {}, {["bl"] = "", ["fp"] = "Monastic cell|west", ["source"] = "walk"}},
        {18, "Ablution pool", 0, -5, 0, {["north"] = 16, ["south"] = 19}, {}, {["bl"] = "", ["fp"] = "Ablution pool|north,south", ["source"] = "walk"}},
        {19, "Grandmaster's chamber", 0, -6, 0, {["north"] = 18}, {}, {["bl"] = "", ["fp"] = "Grandmaster's chamber|north", ["source"] = "walk"}},
        {20, "Monastic cell", -1, -4, 0, {["east"] = 16}, {}, {["bl"] = "", ["fp"] = "Monastic cell|east", ["source"] = "walk"}},
        {21, "Monastic cell", -1, -3, 0, {["east"] = 14}, {}, {["bl"] = "", ["fp"] = "Monastic cell|east", ["source"] = "walk"}},
        {22, "Monk advancement", -2, 0, 0, {["east"] = 7}, {}, {["bl"] = "", ["fp"] = "Monk advancement|east", ["source"] = "walk"}},
        {23, "North Vigor Street", 3, 0, 0, {["west"] = 3}, {"north", "south"}, {["bl"] = "", ["fp"] = "North Vigor Street|north,south,west", ["outside"] = "1", ["source"] = "walk"}},
    } },
    ["necromancer"] = { area = "Necromancer", rooms = {
        {1, "Chamber of Necromantic Studies", 0, 0, 0, {["north"] = 2}, {}, {["bl"] = "", ["fp"] = "Chamber of Necromantic Studies|advguild,north", ["named_exits"] = "advguild", ["source"] = "walk", ["start"] = "1"}},
        {2, "A Medium Hallway", 0, 1, 0, {["north"] = 6, ["east"] = 3, ["west"] = 7, ["south"] = 1}, {}, {["bl"] = "", ["fp"] = "A Medium Hallway|east,north,south,stairs,west", ["named_exits"] = "stairs", ["source"] = "walk"}},
        {3, "A Medium Hallway", 1, 1, 0, {["north"] = 4, ["west"] = 2, ["south"] = 5}, {}, {["bl"] = "", ["fp"] = "A Medium Hallway|north,south,west", ["source"] = "walk"}},
        {4, "Necromancer Testing and Advancement", 1, 2, 0, {["south"] = 3}, {}, {["bl"] = "", ["fp"] = "Necromancer Testing and Advancement|south", ["source"] = "walk"}},
        {5, "Necromancer Check Room", 1, 0, 0, {["north"] = 3}, {}, {["bl"] = "", ["fp"] = "Necromancer Check Room|north", ["source"] = "walk"}},
        {6, "Admissions Office", 0, 2, 0, {["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Admissions Office|south", ["source"] = "walk"}},
        {7, "The Grand Hall", -1, 1, 0, {["north"] = 8, ["east"] = 2, ["west"] = 10}, {}, {["bl"] = "", ["fp"] = "The Grand Hall|east,leave,north,west", ["named_exits"] = "leave", ["source"] = "walk"}},
        {8, "Bottom of a Stairway", -1, 2, 0, {["south"] = 7, ["up"] = 9}, {}, {["bl"] = "", ["fp"] = "Bottom of a Stairway|south,up", ["source"] = "walk"}},
        {9, "Top of a Stairway", -1, 2, 1, {["down"] = 8}, {}, {["bl"] = "", ["fp"] = "Top of a Stairway|down,enter", ["named_exits"] = "enter", ["source"] = "walk"}},
        {10, "A Short Hallway", -2, 1, 0, {["north"] = 11, ["east"] = 7, ["west"] = 12}, {}, {["bl"] = "", ["fp"] = "A Short Hallway|east,north,stairs,west", ["named_exits"] = "stairs", ["source"] = "walk"}},
        {11, "A Small Shop", -2, 2, 0, {["south"] = 10}, {}, {["bl"] = "", ["fp"] = "A Small Shop|south", ["source"] = "walk"}},
        {12, "A Boardroom", -3, 1, 0, {["east"] = 10}, {}, {["bl"] = "", ["fp"] = "A Boardroom|east", ["source"] = "walk"}},
    } },
    ["paladin"] = { area = "Paladin", rooms = {
        {1, "Sikkarian Temple", 0, 0, 0, {["north"] = 4, ["east"] = 2, ["west"] = 8, ["south"] = 6}, {}, {["bl"] = "", ["fp"] = "Sikkarian Temple|adv,east,north,south,west", ["named_exits"] = "adv", ["source"] = "walk", ["start"] = "1"}},
        {2, "The Holy Library", 1, 0, 0, {["east"] = 3, ["west"] = 1}, {}, {["bl"] = "", ["fp"] = "The Holy Library|east,west", ["source"] = "walk"}},
        {3, "Ranking Room", 2, 0, 0, {["west"] = 2}, {}, {["bl"] = "", ["fp"] = "Ranking Room|west", ["source"] = "walk"}},
        {4, "Paladins' Board Room", 0, 1, 0, {["east"] = 5, ["south"] = 1}, {}, {["bl"] = "", ["fp"] = "Paladins' Board Room|east,south", ["source"] = "walk"}},
        {5, "Paladin Check Room", 1, 1, 0, {["west"] = 4}, {}, {["bl"] = "", ["fp"] = "Paladin Check Room|west", ["source"] = "walk"}},
        {6, "Advancement Room", 0, -1, 0, {["north"] = 1, ["up"] = 7}, {}, {["bl"] = "", ["fp"] = "Advancement Room|north,up", ["source"] = "walk"}},
        {7, "Coronation Room", 0, -1, 1, {["down"] = 6}, {}, {["bl"] = "", ["fp"] = "Coronation Room|down", ["source"] = "walk"}},
        {8, "Hall of Initiation", -1, 0, 0, {["north"] = 9, ["east"] = 1}, {"south"}, {["bl"] = "", ["fp"] = "Hall of Initiation|east,north,south", ["source"] = "walk"}},
        {9, "Chamber of Honor", -1, 1, 0, {["south"] = 8}, {}, {["bl"] = "", ["fp"] = "Chamber of Honor|south", ["source"] = "walk"}},
    } },
    ["psionicist"] = { area = "Psionicist", rooms = {
        {1, "Psionicist training room", 0, 0, 0, {["down"] = 2}, {}, {["bl"] = "", ["fp"] = "Psionicist training room|down", ["source"] = "walk", ["start"] = "1"}},
        {2, "Psionicist Guild", 0, 0, -1, {}, {"east", "north", "northeast", "northwest", "south", "southeast", "southwest", "up", "west"}, {["bl"] = "", ["fp"] = "Psionicist Guild|castle,east,enter,north,northeast,northwest,south,southeast,southwest,up,west", ["named_exits"] = "castle,enter", ["outside"] = "1", ["source"] = "walk"}},
    } },
    ["ranger"] = { area = "Ranger", rooms = {
        {1, "Ranger Training Hall", 0, 0, 0, {["west"] = 2}, {}, {["bl"] = "", ["fp"] = "Ranger Training Hall|adv-guild,west", ["named_exits"] = "adv-guild", ["source"] = "walk", ["start"] = "1"}},
        {2, "Top of Woodhaven", -1, 0, 0, {["north"] = 10, ["east"] = 1, ["west"] = 12, ["south"] = 11, ["down"] = 3}, {}, {["bl"] = "", ["fp"] = "Top of Woodhaven|down,east,north,south,west", ["source"] = "walk"}},
        {3, "Ranger's Lounge", -1, 0, -1, {["northeast"] = 7, ["northwest"] = 8, ["south"] = 9, ["up"] = 2, ["down"] = 4}, {}, {["bl"] = "", ["fp"] = "Ranger's Lounge|down,northeast,northwest,south,up", ["source"] = "walk"}},
        {4, "Ranger joining room", -1, 0, -2, {["up"] = 3, ["down"] = 5}, {}, {["bl"] = "", ["fp"] = "Ranger joining room|down,up", ["source"] = "walk"}},
        {5, "Entrance to Woodhaven", -1, 0, -3, {["up"] = 4, ["down"] = 6}, {}, {["bl"] = "", ["fp"] = "Entrance to Woodhaven|down,up", ["source"] = "walk"}},
        {6, "Base of a giant oak tree", -1, 0, -4, {["up"] = 6}, {}, {["bl"] = "", ["fp"] = "Base of a giant oak tree|path", ["named_exits"] = "path", ["source"] = "walk"}},
        {7, "Ranger's Emporium", 0, 1, -1, {["southwest"] = 3}, {}, {["bl"] = "", ["fp"] = "Ranger's Emporium|southwest", ["source"] = "walk"}},
        {8, "Herbal Library", -2, 1, -1, {["southeast"] = 3}, {}, {["bl"] = "", ["fp"] = "Herbal Library|southeast", ["source"] = "walk"}},
        {9, "Ranger Check Room", -1, -1, -1, {["north"] = 3}, {}, {["bl"] = "", ["fp"] = "Ranger Check Room|north", ["source"] = "walk"}},
        {10, "Ranger Command Chamber", -1, 1, 0, {["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Ranger Command Chamber|south", ["source"] = "walk"}},
        {11, "Master Ranger's quarters", -1, -1, 0, {["north"] = 2}, {}, {["bl"] = "", ["fp"] = "Master Ranger's quarters|north", ["source"] = "walk"}},
        {12, "Ranger Advancment room", -2, 0, 0, {["east"] = 2}, {}, {["bl"] = "", ["fp"] = "Ranger Advancment room|east", ["source"] = "walk"}},
    } },
    ["sentinel"] = { area = "Sentinel", rooms = {
        {1, "Sentinel Practice Room", 0, 0, 0, {["south"] = 2}, {}, {["bl"] = "", ["fp"] = "Sentinel Practice Room|adv,south", ["named_exits"] = "adv", ["source"] = "walk", ["start"] = "1"}},
        {2, "Swearing In Room", 0, -1, 0, {["north"] = 1, ["east"] = 3, ["west"] = 10, ["south"] = 6, ["up"] = 8}, {}, {["bl"] = "", ["fp"] = "Swearing In Room|east,north,south,up,west", ["source"] = "walk"}},
        {3, "Law Room - The Pillar of Law", 1, -1, 0, {["north"] = 4, ["west"] = 2, ["south"] = 5}, {"east"}, {["bl"] = "", ["fp"] = "Law Room - The Pillar of Law|east,north,south,west", ["source"] = "walk"}},
        {4, "Retromud's Most Wanted", 1, 0, 0, {["south"] = 3}, {}, {["bl"] = "", ["fp"] = "Retromud's Most Wanted|south", ["source"] = "walk"}},
        {5, "Sentinel Check Room", 1, -2, 0, {["north"] = 3}, {}, {["bl"] = "", ["fp"] = "Sentinel Check Room|north", ["source"] = "walk"}},
        {6, "Promotion Room", 0, -2, 0, {["north"] = 2, ["south"] = 7}, {}, {["bl"] = "", ["fp"] = "Promotion Room|north,south", ["source"] = "walk"}},
        {7, "Chamber of the Ancients", 0, -3, 0, {["north"] = 6}, {}, {["bl"] = "", ["fp"] = "Chamber of the Ancients|north", ["source"] = "walk"}},
        {8, "Sentinel File Room", 0, -1, 1, {["north"] = 9, ["down"] = 2}, {}, {["bl"] = "", ["fp"] = "Sentinel File Room|down,north", ["source"] = "walk"}},
        {9, "Interrogation Room", 0, 0, 1, {["south"] = 8}, {}, {["bl"] = "", ["fp"] = "Interrogation Room|south", ["source"] = "walk"}},
        {10, "Gilgal's Sentinel Wares", -1, -1, 0, {["east"] = 2}, {}, {["bl"] = "", ["fp"] = "Gilgal's Sentinel Wares|east", ["source"] = "walk"}},
    } },
    ["templar"] = { area = "Templar", rooms = {
        {1, "Templar Training Hall", 0, 0, 0, {["east"] = 2}, {}, {["bl"] = "", ["fp"] = "Templar Training Hall|adv,east", ["named_exits"] = "adv", ["source"] = "walk", ["start"] = "1"}},
        {2, "In the sanctuary", 1, 0, 0, {["northeast"] = 3, ["west"] = 1, ["south"] = 12, ["southeast"] = 11, ["southwest"] = 14}, {}, {["bl"] = "", ["fp"] = "In the sanctuary|northeast,south,southeast,southwest,west", ["source"] = "walk"}},
        {3, "Templar Initiation Room", 2, 1, 0, {["east"] = 4, ["southeast"] = 8, ["southwest"] = 2}, {}, {["bl"] = "", ["fp"] = "Templar Initiation Room|east,southeast,southwest", ["source"] = "walk"}},
        {4, "Templar Antechamber", 3, 1, 0, {["north"] = 6, ["east"] = 5, ["west"] = 3, ["southeast"] = 7}, {}, {["bl"] = "", ["fp"] = "Templar Antechamber|east,north,southeast,west", ["source"] = "walk"}},
        {5, "Holy Library", 4, 1, 0, {["west"] = 4}, {}, {["bl"] = "", ["fp"] = "Holy Library|west", ["source"] = "walk"}},
        {6, "Temple of the Saints", 3, 2, 0, {["south"] = 4}, {}, {["bl"] = "", ["fp"] = "Temple of the Saints|south", ["source"] = "walk"}},
        {7, "Templar Advancement Room", 4, 0, 0, {["northwest"] = 4, ["west"] = 8}, {}, {["bl"] = "", ["fp"] = "Templar Advancement Room|northwest,west", ["source"] = "walk"}},
        {8, "In the sanctuary", 3, 0, 0, {["northwest"] = 3, ["east"] = 7, ["south"] = 9, ["southwest"] = 11}, {}, {["bl"] = "", ["fp"] = "In the sanctuary|east,northwest,south,southwest", ["source"] = "walk"}},
        {9, "In the sanctuary", 3, -2, 0, {["north"] = 8, ["northwest"] = 11, ["east"] = 10, ["southwest"] = 13}, {}, {["bl"] = "", ["fp"] = "In the sanctuary|east,north,northwest,southwest", ["source"] = "walk"}},
        {10, "Holy Library", 4, -2, 0, {["west"] = 9}, {}, {["bl"] = "", ["fp"] = "Holy Library|west", ["source"] = "walk"}},
        {11, "In a large pool", 2, -1, 0, {["northeast"] = 8, ["northwest"] = 2, ["southeast"] = 9, ["southwest"] = 12}, {}, {["bl"] = "", ["fp"] = "In a large pool|northeast,northwest,southeast,southwest", ["source"] = "walk"}},
        {12, "In the sanctuary", 1, -1, 0, {["north"] = 2, ["northeast"] = 11, ["southeast"] = 13}, {"west"}, {["bl"] = "", ["fp"] = "In the sanctuary|north,northeast,southeast,west", ["source"] = "walk"}},
        {13, "Entrance to the Order of the Knights Templar", 2, -2, 0, {["northeast"] = 9, ["northwest"] = 12}, {"south"}, {["bl"] = "", ["fp"] = "Entrance to the Order of the Knights Templar|northeast,northwest,south", ["source"] = "walk"}},
        {14, "Templar Check Room", 0, -1, 0, {["northeast"] = 2}, {}, {["bl"] = "", ["fp"] = "Templar Check Room|northeast", ["source"] = "walk"}},
    } },
}
