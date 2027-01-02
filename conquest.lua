-- =============================================================================
--  conquest 3.0  --  automated Conquest point purchases for FFXI (Windower 4)
--
--  Original keystroke addon by CylonPlays. This version drives the NPC through
--  the game's dialog packets instead of faking keypresses.
--
--  WHY
--  ---
--  The old version pressed Enter/Down/Up on a fixed timer and hoped the menu was
--  where it expected. That breaks under lag, breaks with FastCS, and needed a
--  whole duplicate file (conquest30fps.lua) just to retune the delays.
--
--  This version advances only when a *packet arrives*. There are no keypresses,
--  no input blocking, and no guessed delay between actions. Timeouts exist only
--  to detect failure, never to pace work.
--
--  PACKET CONTRACT
--  ---------------
--  Cross-checked against two independently working addons -- Brax's Sparks.lua
--  and DiscipleOfEris' NpcInteract.lua -- which agree on all of the below:
--
--    out 0x01A  poke NPC        { Target, Target Index, Category=0, Param=0 }
--    in  0x032  NPC menu        { NPC, NPC Index, Zone, Menu ID }   (interact 1)
--    in  0x034  NPC menu        { NPC, NPC Index, Zone, Menu ID }   (interact 2)
--    out 0x05B  choose option   { Target, Option Index, _unknown1, Target Index,
--                                 Automated Message, _unknown2, Zone, Menu ID }
--    in  0x052  NPC release
--    in  0x05C  dialog information
--
--  THE ONE THING THAT IS NOT A PACKET
--  -----------------------------------
--  Resetting the dialog between purchases cannot be done with an injected
--  packet. A PacketViewer capture of a real run proved it: an injected 0x05B
--  byte-identical to a real Escape press gets no server response at all, while
--  the real keypress gets the menu resent within a second. So the addon presses
--  Escape through Windower's setkey (see press_escape) and then waits for the
--  menu packet that comes back.
--
--  THE ONE THING YOU NEED TO KNOW
--  ------------------------------
--  The 0x032/0x034 menu packets carry the NPC, zone and Menu ID -- but NOT the
--  text of the menu options. There is no way to read "I want to spend my
--  conquest points" off the wire. So the option indices for each step must be
--  captured once per NPC+item.
--
--  `//cq learn` does that for you: it watches the packets *you* send while you
--  buy the item by hand, then watches your inventory. When the item lands it
--  knows which sequence of choices bought it, and saves that. You never read a
--  hex value or guess an index.
--
--  Everything else -- NPC id, NPC index, zone, Menu ID -- is resolved live from
--  packets at runtime and deliberately NOT stored, so recipes survive relogs,
--  zoning and respawns. Only the opaque option indices are recorded.
--
--  `//cq debug on` (the default) logs every packet in and out to conquest.log.
--  The packet flow itself was verified against a PacketViewer capture of a real
--  run; anything the capture could not show is noted at the code that handles it.
-- =============================================================================

_addon.name     = 'conquest'
_addon.author   = 'CylonPlays'
_addon.version  = '3.3.1'
_addon.commands = { 'conquest', 'cq' }

require('coroutine')   -- installs coroutine.sleep / coroutine.schedule

-- Windower's libraries RETURN their module; they do not install globals.
-- Capture every return value explicitly.
local packets = require('packets')
local config  = require('config')
local res     = require('resources')
local logger  = require('logger')

-- Fail loudly and specifically if a library is missing, instead of crashing
-- deeper in with an unhelpful "attempt to index a nil value".
for _, dep in ipairs({ { 'config', config }, { 'packets', packets }, { 'resources', res } }) do
    if type(dep[2]) ~= 'table' then
        error(('%s: the Windower "%s" library did not load'):format(_addon.name, dep[1]), 0)
    end
end

-- Logging must never fail silently. A diagnostic that quietly does nothing is
-- worse than no diagnostic: several rounds of blind debugging came from exactly
-- that. So resolve ONE writable path at load, prove it by writing to it, and
-- report the outcome in chat at startup. There is no silent-failure branch.
local log_path, log_note

do
    local candidates = {}
    local ok_ap, ap = pcall(function() return windower.addon_path end)
    if ok_ap and type(ap) == 'string' and ap ~= '' then
        candidates[#candidates + 1] = ap .. 'conquest.log'
    end
    local ok_wp, wp = pcall(function()
        if windower.get_windower_path then return windower.get_windower_path() end
    end)
    if ok_wp and type(wp) == 'string' and wp ~= '' then
        candidates[#candidates + 1] = wp .. 'conquest.log'
    end
    candidates[#candidates + 1] = 'conquest.log'

    -- io is not guaranteed to exist in every Lua runtime, so check before use
    -- rather than assuming it. Without it we degrade to chat-only logging and
    -- say so, instead of dying at load.
    local have_io = (type(io) == 'table' and type(io.open) == 'function')
    if have_io then
        for _, cand in ipairs(candidates) do
            local h = io.open(cand, 'a')
            if h then
                h:close()
                log_path = cand
                break
            end
        end
    end
    if not log_path then
        log_note = have_io
            and 'no writable directory found for conquest.log'
            or 'this Lua runtime has no io library; logging to file is unavailable'
    end
end

-- Windower's logger is a convenience; the verified file above is the reliable
-- path. Try the library, then the file, and never let either break the addon.
local function log_at(level, msg)
    local l = logger
    if type(l) == 'table' and type(l[level]) == 'function' then
        if pcall(l[level], msg) then return end
    end
    if not log_path then return end
    if type(io) ~= 'table' or type(io.open) ~= 'function' then return end
    pcall(function()
        local f = io.open(log_path, 'a')
        if not f then return end
        f:write(('%s [%s] %s\n'):format(os.date('%Y-%m-%d %H:%M:%S'), level, msg))
        f:close()
    end)
end

-- Windower runs on LuaJIT (5.1), where unpack is a global; newer Lua moved it
-- into the table. Support both so the offline test suite can use the same code.
local unpack = table.unpack or unpack

-- =============================================================================
-- PACKET IDS
-- =============================================================================

local PKT = {
    IN_MENU_1  = 0x032,  -- NPC interaction response ("interact 1")
    IN_MENU_2  = 0x034,  -- NPC interaction response ("interact 2")
    IN_RELEASE = 0x052,  -- NPC released us
    IN_DIALOG  = 0x05C,  -- dialog information
    OUT_POKE   = 0x01A,  -- poke an NPC / start an interaction
    OUT_CHOICE = 0x05B,  -- pick a dialog option
}

local NPC_INTERACTION_CATEGORY = 0

-- =============================================================================
-- SETTINGS
-- =============================================================================

-- Only SCALAR settings go through Windower's config library. Recipes live in
-- their own file below: the config library serialises to XML and an empty table
-- does not survive that round trip, which is what produced
--   libs/xml.lua:387: "type" is not defined for numbers
-- at load time. Owning the recipe format removes that whole class of failure.

local defaults = {
    -- Seconds to wait for the next menu packet before giving up on a step.
    menu_timeout = 10,
    -- Seconds to wait for the item to appear after the final choice.
    item_timeout = 20,
    -- Seconds to wait for a human to finish a manual purchase while learning.
    learn_timeout = 180,
    -- Pause between two items. The state machine does not need it -- it is
    -- there so a run does not look robotic: purchases land on a steady beat
    -- instead of back-to-back. Deliberate; tune to taste.
    gap = 6.0,
    -- How many times to re-poke if the NPC ignores us. A poke issued in the
    -- same second as an NPC release is silently dropped, so retrying is more
    -- reliable than waiting for an arbitrary settle period.
    poke_attempts = 4,
    -- Pause between poke attempts.
    poke_retry_delay = 1.5,
    -- Seconds to wait for the menu the server resends after the Escape reset.
    -- A real capture shows it arriving within ~1s; this value only costs time
    -- on the failure path, where the menu never comes.
    escape_menu_wait = 2.5,
    -- Echo every packet to the log. Leave on until things work.
    debug = true,
}

local settings
do
    local ok, loaded = pcall(config.load, defaults)
    -- A corrupt or unreadable saved config must not stop the addon loading.
    settings = (ok and type(loaded) == 'table') and loaded or {}
end

-- Normalise anything the config library may have mangled on the round trip.
for key, want in pairs(defaults) do
    local got = settings[key]
    if type(want) == 'number' then
        if type(got) ~= 'number' then settings[key] = want end
    elseif type(want) == 'boolean' then
        if got ~= nil and type(got) ~= 'boolean' then settings[key] = want end
    end
end

-- Migrate a settings file still pinned to an old gap default. A saved value
-- shadows the new default forever, and these exact values were past defaults
-- rather than deliberate choices -- so anyone carrying an old config over
-- gets the current pacing without editing data/settings.xml by hand.
-- Anyone who wants a different pause can set any other value.
if settings.gap == 1.0 or settings.gap == 3.0 then settings.gap = defaults.gap end

-- =============================================================================
-- RECIPE STORE
-- =============================================================================
-- A flat, pipe-delimited file the addon writes and reads itself. No XML, no
-- eval of file contents, no serializer edge cases.
--
--   npc_id|item_key|item_id|item_name|npc_name|option:unknown1,option:unknown1

local recipes = {}
local recipes_path = nil

local function recipe_file_path()
    if recipes_path then return recipes_path end
    local ok, ap = pcall(function() return windower.addon_path end)
    if ok and type(ap) == 'string' and ap ~= '' then
        recipes_path = ap .. 'conquest_recipes.txt'
    else
        recipes_path = 'conquest_recipes.txt'
    end
    return recipes_path
end

-- Pipes and newlines would corrupt the format. Item names should not contain
-- them, but strip rather than trust.
local function sanitize(value)
    return tostring(value or ''):gsub('[|\r\n]', ' ')
end

local function load_recipes()
    local out = {}
    if type(io) ~= 'table' or type(io.open) ~= 'function' then return out end
    local f = io.open(recipe_file_path(), 'r')
    if not f then return out end

    for line in f:lines() do
        if line:sub(1, 1) ~= '#' and line:find('|') then
            local npc_id, item_key, item_id, item_name, npc_name, steps =
                line:match('^([^|]*)|([^|]*)|([^|]*)|([^|]*)|([^|]*)|(.*)$')
            if npc_id and item_key and item_key ~= '' then
                local list = {}
                for pair in (steps or ''):gmatch('[^,]+') do
                    local opt, unk = pair:match('^([^:]*):(.*)$')
                    if opt and opt ~= '' then
                        list[#list + 1] = {
                            option   = tonumber(opt) or opt,
                            unknown1 = tonumber(unk) or unk,
                        }
                    end
                end
                out[npc_id] = out[npc_id] or {}
                out[npc_id][item_key] = {
                    item_id   = tonumber(item_id),
                    item_name = item_name,
                    npc_name  = (npc_name ~= '' and npc_name) or nil,
                    steps     = list,
                }
            end
        end
    end
    f:close()
    return out
end

local function save_recipes()
    if type(io) ~= 'table' or type(io.open) ~= 'function' then
        log_at('error', 'no io library; recipes cannot be persisted')
        return
    end
    local ok, err = pcall(function()
        local lines = { '# conquest recipes -- written by the addon, safe to edit' }
        for npc_id, by_item in pairs(recipes) do
            for item_key, r in pairs(by_item) do
                local steps = {}
                for _, st in ipairs(r.steps or {}) do
                    steps[#steps + 1] = ('%s:%s'):format(tostring(st.option), tostring(st.unknown1))
                end
                lines[#lines + 1] = table.concat({
                    sanitize(npc_id), sanitize(item_key), sanitize(r.item_id),
                    sanitize(r.item_name), sanitize(r.npc_name),
                    table.concat(steps, ','),
                }, '|')
            end
        end
        local f = assert(io.open(recipe_file_path(), 'w'))
        f:write(table.concat(lines, '\n') .. '\n')
        f:close()
    end)
    if not ok then
        log_at('error', 'could not save recipes: ' .. tostring(err))
    end
end

recipes = load_recipes()

-- =============================================================================
-- RUNTIME STATE
-- =============================================================================

local stopped_flag = false
local busy         = false   -- a session coroutine owns the NPC right now
local released_at  = 0       -- os.clock() of the last 0x052, or 0 if never
local pending_menu = nil     -- most recent 0x032/0x034, consumed by the driver
local learn_active = nil     -- { item, baseline, recorded, deadline }

local ctx = { target = nil, target_index = nil, zone = nil, menu_id = nil }

-- =============================================================================
-- UTILITIES
-- =============================================================================

local function now() return os.clock() end

local function stopped() return stopped_flag end

local function say(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or fmt
    windower.add_to_chat(207, 'cq: ' .. msg)
    log_at('log', msg)
end

local function warn(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or fmt
    windower.add_to_chat(167, 'cq: ' .. msg)
    log_at('log', 'WARN ' .. msg)
end

local function fail(fmt, ...)
    local msg = select('#', ...) > 0 and string.format(fmt, ...) or fmt
    windower.add_to_chat(167, 'cq: ' .. msg)
    log_at('error', msg)
end

local function dbg(...)
    if not settings.debug then return end
    local parts = {}
    for i = 1, select('#', ...) do
        local v = select(i, ...)
        parts[i] = (type(v) == 'table') and table.concat(v, ' ') or tostring(v)
    end
    log_at('log', table.concat(parts, ' '))
end

-- Collapse whitespace, lowercase, unify curly quotes. Conquest item names are
-- full of apostrophes that the wiki renders as U+2019 but people type as U+0027.
-- Each curly quote is replaced as a whole UTF-8 sequence; stripping the raw
-- bytes individually would eat unrelated multibyte characters too.
local function normalize(s)
    s = tostring(s or ''):lower()
    s = s:gsub('\226\128\153', "'") -- right single quote  (the common case)
    s = s:gsub('\226\128\152', "'") -- left single quote
    s = s:gsub('\226\128\162', "'") -- modifier letter apostrophe
    s = s:gsub('[^%w%s\']+', ' ')
    s = s:gsub('%s+', ' ')
    return (s:gsub('^%s*(.-)%s*$', '%1'))
end

-- Split a normalized name into words. normalize() has already turned periods
-- into spaces, so "Mrc.Cpt. Scythe" becomes mrc, cpt, scythe.
local function tokenize(s)
    local out = {}
    for w in tostring(s):gmatch("[%w']+") do out[#out + 1] = w end
    return out
end

-- =============================================================================
-- ITEM RESOLUTION
-- =============================================================================
-- Conquest rewards are ordinary items, so Windower's own item database already
-- knows every name. The index is built lazily on first use, not at addon load.

local item_index, item_index_built, item_index_count = nil, false, 0

-- Secondary index: final word -> candidate list. The last word of a Conquest
-- item is its type (Scythe, Gun, Halberd) and survives abbreviation intact, so
-- it is the reliable anchor for bridging "Mercenary Captain's Scythe" to the
-- client's "Mrc.Cpt. Scythe".
local by_last = {}

local function index_entry(id, it)
    if type(it) ~= 'table' then return end
    for _, field in ipairs({ 'name', 'en' }) do
        local n = it[field]
        if type(n) == 'string' and #n > 0 then
            local k = normalize(n)
            if not item_index[k] then
                item_index[k] = id
                item_index_count = item_index_count + 1

                local toks = tokenize(k)
                if #toks > 0 then
                    local last = toks[#toks]
                    by_last[last] = by_last[last] or {}
                    by_last[last][#by_last[last] + 1] = { name = k, id = id, toks = toks }
                end
            end
        end
    end
end

local function build_item_index()
    if item_index_built then return end
    item_index_built = true
    item_index = {}

    local ok, items = pcall(function() return res.items end)
    if not ok or type(items) ~= 'table' then
        warn('could not read the item database; name lookup is unavailable')
        return
    end

    local scanned = 0
    for id, it in pairs(items) do
        if type(id) == 'number' then index_entry(id, it) end
        scanned = scanned + 1
    end

    -- pairs() saw nothing, so the table is lazy-loaded: scan by numeric index.
    if scanned == 0 then
        pcall(function()
            for id = 0, 65535 do index_entry(id, items[id]) end
        end)
    end

    dbg(('item index built: %d names'):format(item_index_count))
end

-- Score how well a candidate matches a query. The final word must match -- that
-- is the item type, and it is the part FFXI does not abbreviate. From there a
-- whole-word agreement is worth most and a matching initial worth less, which
-- is just enough to line "Mercenary Captain's" up with the client's "Mrc.Cpt.".
local function token_score(qtoks, ctoks)
    if #qtoks == 0 or #ctoks == 0 then return 0 end
    if qtoks[#qtoks] ~= ctoks[#ctoks] then return 0 end

    local score, matched = 10, 0
    for i = 1, math.min(#qtoks, #ctoks) - 1 do
        if qtoks[i] == ctoks[i] then
            matched = matched + 2
        elseif qtoks[i]:sub(1, 1) == ctoks[i]:sub(1, 1) then
            matched = matched + 1
        end
    end
    return score + matched * 5 - math.abs(#qtoks - #ctoks)
end

-- Best abbreviation-tolerant match. Returns nil rather than guessing when two
-- candidates score the same, because buying the wrong item is worse than being
-- asked to type more.
local function best_token_match(key)
    local qtoks = tokenize(key)
    if #qtoks == 0 then return nil end

    local candidates = by_last[qtoks[#qtoks]]
    if not candidates then return nil end

    local best, best_score, ties = nil, 0, 0
    for _, c in ipairs(candidates) do
        local s = token_score(qtoks, c.toks)
        if s > best_score then
            best, best_score, ties = c, s, 1
        elseif s == best_score and s > 0 then
            ties = ties + 1
        end
    end
    if best and ties == 1 then return best end
    return nil, ties, best
end

-- Returns id, display_name  |  nil, reason
local function resolve_item(query)
    build_item_index()

    local numeric = tonumber(query)
    if numeric then
        local ok, it = pcall(function() return res.items[numeric] end)
        if ok and type(it) == 'table' then return numeric, (it.name or it.en or tostring(numeric)) end
        return nil, ('no item with id %s'):format(tostring(query))
    end

    local key = normalize(query)
    if key == '' then return nil, 'empty item name' end

    if item_index and item_index[key] then
        local id = item_index[key]
        local ok, it = pcall(function() return res.items[id] end)
        if ok and type(it) == 'table' then return id, (it.name or it.en or tostring(id)) end
        return id, tostring(id)
    end

    -- Substring fallback, but only when it is unambiguous.
    local hits = {}
    for name, id in pairs(item_index or {}) do
        if name:find(key, 1, true) then hits[#hits + 1] = { name = name, id = id } end
    end
    if #hits == 1 then
        return hits[1].id, hits[1].name
    elseif #hits > 1 then
        table.sort(hits, function(a, b) return a.name < b.name end)
        local shown = {}
        for i = 1, math.min(15, #hits) do shown[i] = hits[i].name end
        return nil, ('"%s" is ambiguous (%d matches): %s%s')
            :format(query, #hits, table.concat(shown, ', '), #hits > 15 and ', ...' or '')
    end

    -- Abbreviation-tolerant match. The client stores "Mrc.Cpt. Scythe" where the
    -- wiki and every player say "Mercenary Captain's Scythe", so this is the
    -- path that actually matters for Conquest rewards.
    local fuzzy, fuzzy_ties, fuzzy_best = best_token_match(key)
    if fuzzy then
        dbg(('fuzzy match: "%s" -> %s'):format(query, fuzzy.name))
        return fuzzy.id, fuzzy.name
    elseif fuzzy_ties and fuzzy_ties > 1 then
        return nil, ('"%s" could be %s -- be more specific'):format(query, fuzzy_best.name)
    end

    if item_index_count == 0 then
        local ok, items = pcall(function() return res.items end)
        local t = (ok and type(items)) or 'error'
        return nil, ('the item database came back empty (res.items is %s) -- run //cq diag'):format(t)
    end
    return nil, ('no item matching "%s" (%d names indexed) -- run //cq diag')
        :format(query, item_index_count)
end

-- =============================================================================
-- INVENTORY
-- =============================================================================

local BAGS = { 0, 2, 3, 4 } -- inventory, satchel, sack, case

-- Count every copy of an item id across readable bags. Conquest weapons do not
-- stack, so ten Musketeer Guns means ten slots -- a count delta is the only
-- reliable success signal, and it works for stackable goods too.
local function count_item(item_id)
    local total = 0
    for _, bag in ipairs(BAGS) do
        local ok, items = pcall(windower.ffxi.get_items, bag)
        if ok and type(items) == 'table' then
            for _, slot in pairs(items) do
                if type(slot) == 'table' and slot.id == item_id then
                    total = total + (slot.count or 1)
                end
            end
        end
    end
    return total
end

local function free_slots()
    local n = 0
    local ok, items = pcall(windower.ffxi.get_items, 0)
    if ok and type(items) == 'table' then
        for _, entry in pairs(items) do
            if type(entry) ~= 'table' or (entry.id or 0) == 0 then n = n + 1 end
        end
    end
    return n
end

-- =============================================================================
-- NPC LOOKUP
-- =============================================================================
-- Nobody should have to type an NPC name. Prefer whoever is targeted; fall back
-- to the closest NPC in range.

local function find_npc(name)
    local wanted = name and normalize(name) or nil

    local target = windower.ffxi.get_mob_by_target('t')
    if type(target) == 'table' and target.is_npc and target.id then
        if not wanted or normalize(target.name):find(wanted, 1, true) then
            return target
        end
    end

    local me = windower.ffxi.get_mob_by_target('me')
    local best, best_dist
    for _, mob in pairs(windower.ffxi.get_mob_array() or {}) do
        if type(mob) == 'table' and mob.id and mob.is_npc then
            local d = 99999
            if me and me.x and mob.x then
                local dx, dy = mob.x - me.x, mob.y - me.y
                d = math.sqrt(dx * dx + dy * dy)
            end
            if d < 10 then
                local match = (not wanted) or normalize(mob.name or ''):find(wanted, 1, true) ~= nil
                if match and (not best_dist or d < best_dist) then
                    best, best_dist = mob, d
                end
            end
        end
    end
    return best
end

-- =============================================================================
-- PACKET SENDING
-- =============================================================================

local function send_poke(npc)
    dbg(('out 0x01A poke %s (id %s, idx %s)'):format(tostring(npc.name), tostring(npc.id), tostring(npc.index)))
    -- pcalled HERE rather than around the session: this does not yield, so it
    -- is a legal boundary, and a Windower failure is reported instead of thrown.
    local ok, err = pcall(function()
        packets.inject(packets.new('outgoing', PKT.OUT_POKE, {
            ['Target']       = npc.id,
            ['Target Index'] = npc.index,
            ['Category']     = NPC_INTERACTION_CATEGORY,
            ['Param']        = 0,
        }))
    end)
    if not ok then
        return false, ('could not poke the NPC: %s'):format(tostring(err))
    end
    return true
end

-- Only the two opaque values come from the recipe. Target, Target Index, Zone
-- and Menu ID all come from the menu packet that just arrived, so a recipe
-- cannot go stale when the NPC respawns or you relog.
local function send_choice(step, i, total)
    if not (ctx.target and ctx.target_index and ctx.menu_id) then
        return false, 'no menu context'
    end
    dbg(('out 0x05B choice %d/%d option=%s unknown1=%s menu_id=%s'):format(
        i, total, tostring(step.option), tostring(step.unknown1), tostring(ctx.menu_id)))

    local ok, err = pcall(function()
        packets.inject(packets.new('outgoing', PKT.OUT_CHOICE, {
            ['Target']           = ctx.target,
            ['Option Index']     = step.option,
            ['_unknown1']        = step.unknown1,
            ['Target Index']     = ctx.target_index,
            ['Automated Message'] = false,
            ['_unknown2']        = 0,
            ['Zone']             = ctx.zone,
            ['Menu ID']          = ctx.menu_id,
        }))
    end)
    if not ok then
        return false, ('could not send the choice: %s'):format(tostring(err))
    end
    return true
end

-- =============================================================================
-- MENU WAITING
-- =============================================================================
-- The driver sleeps in short slices purely to notice that a menu packet has
-- landed. It never advances on elapsed time, which is the whole point.

local function wait_menu(timeout)
    local deadline = now() + (timeout or settings.menu_timeout)
    while not stopped() do
        if pending_menu then
            local m = pending_menu
            pending_menu = nil
            return m
        end
        if now() > deadline then return nil, 'timed out waiting for the NPC menu' end
        coroutine.sleep(0.05)
    end
    return nil, 'stopped'
end

local function wait_item(item_id, baseline, timeout)
    local deadline = now() + (timeout or settings.item_timeout)
    while not stopped() do
        if count_item(item_id) > baseline then return true end
        if now() > deadline then return false, 'no item received' end
        coroutine.sleep(0.25)
    end
    return false, 'stopped'
end

-- =============================================================================
-- RECIPES
-- =============================================================================

local function recipe_key(npc_id, item_name)
    return tostring(npc_id), normalize(item_name)
end

local function get_recipe(npc_id, item_name)
    local by_npc = recipes[recipe_key(npc_id)]
    if not by_npc then return nil end
    return by_npc[recipe_key(npc_id, item_name)] or by_npc[normalize(item_name)]
end

local function save_recipe(npc_id, npc_name, item, recorded)
    local nk, ik = recipe_key(npc_id, item.name)
    recipes[nk] = recipes[nk] or {}

    local steps = {}
    for i, s in ipairs(recorded) do
        steps[i] = { option = s.option, unknown1 = s.unknown1 }
    end

    recipes[nk][ik] = {
        item_id   = item.id,
        item_name = item.name,
        npc_name  = npc_name,
        steps     = steps,
        captured  = os.time(),
    }
    save_recipes()
    return #steps
end

-- =============================================================================
-- SESSIONS
-- =============================================================================

-- One purchase: poke, walk the recipe, confirm the item landed.
-- Wait for the first menu after a poke, then send every recorded step.
--
-- The old version waited for a menu packet before EACH step, on the assumption
-- that the server sends one per choice. It does not: a menu packet arrives when
-- the dialog changes LEVEL, and consecutive choices inside the same menu share
-- one Menu ID. Conquest purchases click through several options within a single
-- menu, so waiting per step blocked forever on step 2 -- the log showed the
-- first choice sent, then a timeout, with no second menu ever arriving.
--
-- So: wait once for the dialog to open, then fire the steps in order. The
-- server queues them. If a step's Menu ID turns out to be stale the send still
-- goes out with the context we have, which is what a human clicking quickly
-- would do anyway.
-- Outgoing packets are injected straight from the session coroutine. A
-- PacketViewer capture of a real run shows the direct injections -- the poke
-- and both recipe choices, including the choices sent right after a menu
-- packet arrives -- reaching the game. The send queue that used to live here
-- was a workaround for an injection error that never reproduced once sends
-- were logged; it is gone, and any send failure is still reported by the
-- pcalls at the call sites.

-- Reset an open NPC dialog with a REAL Escape keypress.
--
-- This is the hardest-won fact in the addon. Between purchases the dialog has
-- to be reset, and the obvious packet approach does not work. A PacketViewer
-- capture of a real run (2027-01-01) contains the addon's injected close and a
-- real Escape press with byte-identical payloads:
--
--   5B 0A .. 8E 50 0F 01 00 00 00 40 8E 00 00 00 F5 00 FB 7F   (both)
--
-- and opposite outcomes:
--
--   injected close  -> no server response at all; the window stays open and
--                      every poke after it is ignored (4 for 4)
--   real Escape     -> the server resends the menu (0x034) within ~1 second
--
-- Same bytes, different delivery: a keypress runs through the client's input
-- system, which resets the client's own dialog state as well as the wire
-- traffic; an injected packet does neither. So the close is a keypress after
-- all -- Windower's setkey, the one place the addon touches the input system.
-- It stays event-driven: after the Escape the driver waits for the menu packet
-- the server sends back, never for a fixed timer.
local function press_escape()
    local ok, err = pcall(function()
        -- down, a short beat, up -- a tap the client can actually see.
        windower.send_command('setkey escape down; wait 0.1; setkey escape up;')
    end)
    if not ok then
        return false, ('could not press Escape: %s'):format(tostring(err))
    end
    dbg('sent Escape to reset the dialog')
    return true
end

-- Open the dialog for the next purchase and return the menu packet.
--
-- Each attempt: reset any dialog the previous purchase left open with a real
-- Escape, then wait for the menu the server resends (the capture shows it
-- arriving within ~1s). If no menu comes -- the dialog was already closed, or
-- the reset did not take -- fall back to poking the NPC, which opens a fresh
-- dialog. Retries cover a poke dropped in the same second as an NPC release.
local function poke_until_menu(npc)
    for attempt = 1, settings.poke_attempts do
        if stopped() then return nil, 'stopped' end

        -- A dialog left open by the previous purchase makes the server ignore
        -- the poke. Clear it with a real Escape first.
        local esc, eerr = press_escape()
        if not esc then return nil, eerr end

        -- The Escape usually brings the menu straight back on its own. Wait
        -- for that packet rather than guessing how long the reset takes.
        pending_menu = nil
        local menu = wait_menu(settings.escape_menu_wait)
        if menu then return menu end

        -- No menu back yet: poke and wait the full timeout.
        local pok, perr = send_poke(npc)
        if not pok then return nil, perr end

        menu = wait_menu()
        if menu then return menu end

        if attempt < settings.poke_attempts then
            dbg(('attempt %d/%d got no menu; retrying'):format(attempt, settings.poke_attempts))
            coroutine.sleep(settings.poke_retry_delay)
        else
            return nil, 'timed out waiting for the NPC menu'
        end
    end
    return nil, 'no menu after several attempts'
end

local function run_one(npc, steps, item)
    -- Deliberately NOT clearing ctx here: send_choice needs the target, zone
    -- and Menu ID, and they are the same across purchases in one run. (They
    -- are refreshed from each fresh menu packet anyway.)
    local baseline = count_item(item.id)

    local menu, err = poke_until_menu(npc)
    if not menu then return false, err end

    ctx.target       = menu.npc       or ctx.target
    ctx.target_index = menu.npc_index or ctx.target_index
    ctx.zone         = menu.zone      or ctx.zone
    ctx.menu_id      = menu.menu_id   or ctx.menu_id

    for i, step in ipairs(steps) do
        local ok, serr = send_choice(step, i, #steps)
        if not ok then return false, serr end
    end

    -- Final choice sent. The purchase either produced the item or it did not.
    return wait_item(item.id, baseline, settings.item_timeout)
end

-- `count` means "buy this many", not "end up holding this many" -- so re-running
-- after an interrupted run tops you up rather than silently doing nothing.
-- count == 0 means "buy until the primary inventory is full" (//cq buyall);
-- 0 is a safe sentinel because start() hands arguments through a vararg list,
-- and a nil in the middle would make that list's length undefined.
local function buy_session(item, count, recipe, npc)
    local steps = recipe.steps or {}
    if #steps == 0 then
        fail('recipe for "%s" has no steps -- re-run //cq learn', item.name)
        return
    end

    local until_full = (count == 0)
    -- Progress denominator: the requested count, or the free slots at start.
    local total = until_full and free_slots() or count

    local acquired = 0
    while true do
        if stopped() then break end

        -- Buy until the requested count -- or until the last free slot.
        if until_full then
            if free_slots() <= 0 then break end
        elseif acquired >= count then
            break
        end

        local room = free_slots()
        if room <= 0 then
            -- For a fixed-count run this is unexpected; for buyall it is the
            -- goal, so only the former complains.
            if not until_full then fail('inventory is full -- free up space and run it again') end
            break
        end

        local ok, err = run_one(npc, steps, item)
        if not ok then
            -- A stop is not a failure; anything else is worth reporting.
            if err ~= 'stopped' then
                if until_full then fail('%s -- bought %d x %s so far', err, acquired, item.name)
                else fail('%s -- bought %d of %d', err, acquired, count) end
            end
            break
        end

        acquired = acquired + 1
        say('bought %d/%d  %s', acquired, total, item.name)

        local more
        if until_full then more = free_slots() > 0 else more = acquired < count end
        if more then coroutine.sleep(settings.gap) end
    end

    if until_full then
        if acquired == 0 then
            if not stopped() then say('inventory is already full -- nothing bought') end
        elseif stopped() then
            say('stopped -- bought %d x %s', acquired, item.name)
        else
            say('inventory full -- %d x %s', acquired, item.name)
        end
    elseif acquired == count then
        say('finished -- %d x %s', acquired, item.name)
    elseif acquired > 0 then
        say('bought %d of %d %s', acquired, count, item.name)
    end
end

-- Record a recipe by watching a human buy the item once.
local function learn_session(item)
    local baseline = count_item(item.id)
    learn_active = {
        item     = item,
        baseline = baseline,
        recorded = {},
        deadline = now() + settings.learn_timeout,
    }

    say('learning "%s" -- buy it at the NPC by hand, exactly how you want it bought.', item.name)
    say('every choice you make is being recorded; I will save it when the item lands.')

    local ok = true
    while not stopped() do
        if count_item(item.id) > baseline then break end
        if now() > learn_active.deadline then
            ok = false
            break
        end
        coroutine.sleep(0.2)
    end

    local recorded = learn_active.recorded
    local npc_id   = learn_active.npc_id
    learn_active = nil

    if stopped() then
        warn('learning cancelled')
        return
    end
    if not ok then
        warn('timed out without receiving "%s" -- nothing saved', item.name)
        return
    end
    if #recorded == 0 then
        warn('saw no menu choices -- nothing saved. Did you actually talk to the NPC?')
        return
    end

    -- The NPC is whichever one the player actually sent choices to, which is
    -- more reliable than guessing from proximity.
    local npc = npc_id and windower.ffxi.get_mob_by_id(npc_id) or find_npc()
    local n = save_recipe(npc_id or (npc and npc.id), npc and npc.name, item, recorded)
    say('saved %d step(s) for "%s". Now try: //cq buy 1 %s', n, item.name, item.name)
end

-- =============================================================================
-- CHUNK HANDLERS
-- =============================================================================

windower.register_event('outgoing chunk', function(id, original, modified, injected, blocked)
    if id ~= PKT.OUT_CHOICE then return end

    local ok, p = pcall(packets.parse, 'outgoing', modified)
    if not ok or type(p) ~= 'table' then return end

    -- send_choice already logs the choices we send; only log the player's own
    -- here, otherwise every injected choice appears twice in the log.
    --
    -- Dump EVERY field, not just the three we happen to know about. The whole
    -- point of this diagnostic is to find a field we are NOT setting that the
    -- real Escape packet carries, so a partial dump would defeat it.
    if not injected then
        local names = {}
        for k in pairs(p) do names[#names + 1] = tostring(k) end
        table.sort(names)
        local parts = {}
        for _, k in ipairs(names) do
            local v = p[k]
            parts[#parts + 1] = ('%s=%s(%s)'):format(k, tostring(v), type(v))
        end
        dbg(('out 0x05B (player) ALL FIELDS: %s'):format(table.concat(parts, ' ')))
    end

    -- While learning we only want choices the player made by hand.
    if learn_active and not injected then
        learn_active.recorded[#learn_active.recorded + 1] = {
            option   = p['Option Index'],
            unknown1 = p['_unknown1'],
        }
        -- Remember which NPC they were talking to, so the recipe is keyed to it.
        learn_active.npc_id = learn_active.npc_id or p['Target']
        dbg(('learn: recorded choice #%d'):format(#learn_active.recorded))
    end
end)

windower.register_event('incoming chunk', function(id, data, modified, injected, blocked)
    if id ~= PKT.IN_MENU_1 and id ~= PKT.IN_MENU_2 then return end

    -- Windower passes the raw packet bytes as `data`; `modified` is a parsed
    -- table only after the library has processed it. Parse `data` ourselves.
    local ok, p = pcall(packets.parse, 'incoming', data)
    if not ok or type(p) ~= 'table' then return end

    -- Always keep the freshest menu; the driver consumes it when it is ready.
    pending_menu = {
        npc       = p['NPC'],
        npc_index = p['NPC Index'],
        zone      = p['Zone'],
        menu_id   = p['Menu ID'],
    }

    dbg(('in 0x%03X menu npc=%s idx=%s zone=%s menu_id=%s'):format(
        id, tostring(p['NPC']), tostring(p['NPC Index']),
        tostring(p['Zone']), tostring(p['Menu ID'])))
end)

windower.register_event('incoming chunk', function(id, data, modified, injected, blocked)
    if id == PKT.IN_RELEASE then
        released_at = now()
        dbg('in 0x052 NPC release')
    elseif id == PKT.IN_DIALOG then dbg('in 0x05C dialog information') end
end)

-- =============================================================================
-- COMMANDS
-- =============================================================================

local function join_args(args, from)
    local parts = {}
    for i = from or 1, #args do parts[#parts + 1] = tostring(args[i]) end
    return table.concat(parts, ' ')
end

-- Accepts "10 mercenary captain's scythe" and "mercenary captain's scythe 10".
local function split_count(args)
    local raw = join_args(args)
    local first = tonumber(args[1])
    if first then return join_args(args, 2), first end

    local head, tail = raw:match('^(.-)%s+(%d+)$')
    if head and tail then return head, tonumber(tail) end
    return raw, 1
end

-- Release everything a session owns. Kept separate so a wedged session can be
-- cleared by hand via //cq reset.
local function finish_session()
    busy, stopped_flag = false, false
    pending_menu = nil
    learn_active = nil
end

-- A crashed session could leave busy stuck true. If the previous run has gone
-- quiet for this long, assume it died and let a new one start.
local STALE_AFTER = 120
local session_started = 0

local function start(fn, ...)
    if busy and (now() - session_started) < STALE_AFTER then
        warn('already running -- //cq stop first')
        return
    end
    if busy then warn('previous run looks dead; resetting') end

    busy = true
    stopped_flag = false
    session_started = now()

    -- Capture the varargs here; the scheduled closure is not itself vararg.
    local args = { ... }

    -- NO pcall around fn. pcall is a C call, and LuaJIT (Lua 5.1, which
    -- Windower uses) cannot yield across one. fn calls coroutine.sleep to wait
    -- for menu packets, so wrapping it aborted every wait with
    -- "attempt to yield across metamethod/C-call boundary".
    --
    -- Risky operations that do not yield are pcalled at their own call sites
    -- instead (packets.inject, windower.ffxi.get_items, packets.parse), so an
    -- unexpected failure is still reported rather than thrown.
    coroutine.schedule(function()
        fn(unpack(args))
        finish_session()
    end, 0)
end

local function cmd_help()
    say('conquest 3.0 -- packet-driven Conquest purchases')
    say('  //cq buy <count> <item>    buy from the NPC you have targeted')
    say('  //cq buyall <item>         buy until the inventory is full')
    say('  //cq learn <item>          record a recipe by buying it once by hand')
    say('  //cq list                  show saved recipes')
    say('  //cq forget <item>         delete a saved recipe')
    say('  //cq find <text>           look a name up in the item database')
    say('  //cq diag                  dump the item database shape (for bugs)')
    say('  //cq stop                  abort')
    say('  //cq reset                  clear a wedged session')
    say('  //cq debug on|off          log every packet to conquest.log')
    say('')
    say('No recipe yet? Run //cq learn first -- then //cq buy works forever.')
end

windower.register_event('addon command', function(command, ...)
    local args = { ... }
    command = command and command:lower() or 'help'

    if command == 'help' then
        cmd_help()

    elseif command == 'stop' then
        stopped_flag = true
        warn('stopping')

    elseif command == 'reset' then
        -- Force-clear a session that died without cleaning up after itself.
        stopped_flag, busy = false, false
        pending_menu, learn_active = nil, nil
        say('session state cleared')

    elseif command == 'close' then
        -- Reset an open NPC dialog by hand -- the same real-Escape reset a buy
        -- run uses between purchases. Useful if the dialog is ever stuck.
        local esc, eerr = press_escape()
        if not esc then
            warn('%s', eerr)
        else
            say('Escape sent -- the dialog should reset and the NPC menu reappear.')
        end

    elseif command == 'debug' then
        local v = (args[1] or ''):lower()
        settings.debug = (v == 'on') or (v ~= 'off' and not settings.debug)
        config.save(settings)
        say('debug %s', settings.debug and 'on' or 'off')

    elseif command == 'list' then
        local any = false
        for npc_id, by_item in pairs(recipes or {}) do
            for key, r in pairs(by_item) do
                any = true
                say('%s  [%s]  %d step(s)%s',
                    r.item_name or key, r.npc_name or ('npc ' .. tostring(npc_id)),
                    #(r.steps or {}), r.item_id and ('  id ' .. tostring(r.item_id)) or '')
            end
        end
        if not any then say('no recipes saved yet -- use //cq learn <item>') end

    elseif command == 'where' then
        -- Show where things actually are, to debug missing logs.
        say('logger: %s', type(logger))
        if type(logger) == 'table' then
            local fields = {}
            for k in pairs(logger) do fields[#fields+1] = k end
            table.sort(fields)
            say('logger fields: %s', table.concat(fields, ', '))
        end
        say('config: %s', type(config))
        say('packets: %s', type(packets))
        say('busy: %s', tostring(busy))
        say('debug: %s', tostring(settings.debug))

    elseif command == 'diag' then
        -- Dumps the shape of Windower's item database. Run this if name lookup
        -- fails; it distinguishes "table is empty", "table is lazy-loaded" and
        -- "names live in a different field".
        local rt = type(res)
        local items = (rt == 'table') and res.items or nil
        say('res is %s, res.items is %s', rt, type(items))

        if type(items) == 'table' then
            local n = 0
            for _, v in pairs(items) do
                if type(v) == 'table' then n = n + 1 end
            end
            say('pairs(res.items) yields %d table entries', n)
            say('built name index holds %d names', item_index_count)

            -- A direct read succeeds even when pairs() sees nothing, which is
            -- how a lazy-loaded (metatable) resource table reveals itself.
            local shown = 0
            for _, probe in ipairs({ 0, 1, 100, 1000, 4096, 15079, 30000 }) do
                local ok, v = pcall(function() return items[probe] end)
                if ok and type(v) == 'table' and shown < 4 then
                    shown = shown + 1
                    local fields = {}
                    for k in pairs(v) do fields[#fields + 1] = tostring(k) end
                    table.sort(fields)
                    say('  items[%d] name=%s en=%s', probe,
                        tostring(v.name), tostring(v.en))
                    say('    fields: %s', table.concat(fields, ','))
                end
            end
            if shown == 0 then
                say('  direct reads of items[0..30000] returned nothing')
            end
        end
        say('next: //cq find mercenary')

    elseif command == 'find' then
        local id, name_or_err = resolve_item(join_args(args))
        if id then say('%s  (id %d)', name_or_err, id) else warn('%s', name_or_err) end

    elseif command == 'forget' then
        local q = join_args(args)
        local id = resolve_item(q)
        local removed = 0
        for npc_id, by_item in pairs(recipes or {}) do
            for key, r in pairs(by_item) do
                if (id and r.item_id == id) or key == normalize(q) then
                    by_item[key] = nil
                    removed = removed + 1
                end
            end
            -- Drop the NPC entry once it is empty so the config does not rot.
            if next(by_item) == nil then recipes[npc_id] = nil end
        end
        save_recipes()
        if removed > 0 then say('forgot %d recipe(s)', removed)
        else warn('no recipe for "%s"', q) end

    elseif command == 'learn' then
        local q = join_args(args)
        local id, name = resolve_item(q)
        if not id then warn('%s', name) return end
        start(learn_session, { id = id, name = name })

    elseif command == 'buy' then
        local q, count = split_count(args)
        count = math.floor(tonumber(count) or 1)
        if count < 1 then warn('bad count'); return end
        count = math.min(count, 999)

        local id, name = resolve_item(q)
        if not id then warn('%s', name) return end

        local npc = find_npc()
        if not npc then warn('no NPC in range -- target one first') return end

        local recipe = get_recipe(npc.id, name) or get_recipe(npc.id, q)
        if not recipe then
            warn('no recipe for "%s" at %s', name, npc.name)
            warn('run  //cq learn %s  once and it saves automatically', name)
            return
        end

        local room = free_slots()
        if room < math.min(count, 50) then
            warn('only %d free slot(s) for %d item(s)', room, count)
        end

        start(buy_session, { id = id, name = name }, count, recipe, npc)

    elseif command == 'buyall' then
        -- Fill every free primary-inventory slot, one purchase at a time.
        -- count 0 is buy_session's "until full" sentinel (see its comment).
        local q = join_args(args)
        local id, name = resolve_item(q)
        if not id then warn('%s', name) return end

        local npc = find_npc()
        if not npc then warn('no NPC in range -- target one first') return end

        local recipe = get_recipe(npc.id, name) or get_recipe(npc.id, q)
        if not recipe then
            warn('no recipe for "%s" at %s', name, npc.name)
            warn('run  //cq learn %s  once and it saves automatically', name)
            return
        end

        local room = free_slots()
        if room <= 0 then
            warn('inventory is already full')
            return
        end

        say('buying until the inventory is full -- %d free slot(s)', room)
        start(buy_session, { id = id, name = name }, 0, recipe, npc)

    else
        warn('unknown command "%s" -- try //cq help', command)
    end
end)

-- Drop transient state so a half-finished session never runs against the wrong
-- NPC after a zone change or relog.
windower.register_event('zone change', function()
    stopped_flag, busy, pending_menu, learn_active = false, false, nil, nil
end)

windower.register_event('logout', function()
    stopped_flag, busy, pending_menu, learn_active = false, false, nil, nil
end)

say('loaded -- //cq help. Run //cq learn <item> before your first //cq buy.')
if log_path then
    say('logging to %s', log_path)
else
    warn('%s -- debugging will be blind', log_note or 'log file unavailable')
end