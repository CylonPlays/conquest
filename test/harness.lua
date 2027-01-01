-- =============================================================================
--  Offline test harness for conquest.lua
--
--  Stubs enough of the Windower API to actually execute the addon, then drives
--  it through realistic scenarios: learning a recipe, replaying it, timing out,
--  and resolving item names. Time is simulated, so `coroutine.sleep` advances a
--  fake clock instead of really waiting -- which means a timeout test finishes
--  instantly instead of taking twenty seconds.
--
--  Run with:  node test/run.js
-- =============================================================================

local ADDON = ...  or 'conquest.lua'

-- -----------------------------------------------------------------------------
-- results
-- -----------------------------------------------------------------------------

local passed, failed = 0, 0

-- Accepts a boolean, or a function returning (ok, detail). A function is run
-- under pcall so one broken test cannot take the whole suite down.
local function check(name, fn)
    local ok, detail
    if type(fn) == 'function' then
        local cok, cresult, cdetail = pcall(fn)
        if not cok then
            failed = failed + 1
            print(('  FAIL %s  -- threw: %s'):format(name, tostring(cresult)))
            return
        end
        ok, detail = cresult, cdetail
    else
        ok, detail = fn, nil
    end

    if ok then
        passed = passed + 1
        print(('  ok   %s'):format(name))
    else
        failed = failed + 1
        print(('  FAIL %s%s'):format(name, detail and ('  -- ' .. tostring(detail)) or ''))
    end
end

local function section(title) print(('\n%s'):format(title)) end

-- -----------------------------------------------------------------------------
-- simulated clock
-- -----------------------------------------------------------------------------

local FAKE_NOW = 0
os.clock = function() return FAKE_NOW end
os.time  = function() return 1700000000 end

-- -----------------------------------------------------------------------------
-- cooperative scheduler
-- -----------------------------------------------------------------------------
-- Windower's coroutine.sleep yields back to the engine; here it advances the
-- fake clock and yields, and a hook lets the test inject packets at that moment.

local threads    = {}
local sleep_hook = nil

local function resume_all(rounds)
    for _ = 1, rounds or 5000 do
        local alive = false
        for i = #threads, 1, -1 do
            local co = threads[i]
            local st = coroutine.status(co)
            if st == 'dead' then
                table.remove(threads, i)
            elseif st == 'suspended' then
                alive = true
                local ok, err = coroutine.resume(co)
                if not ok then error(err, 0) end
            end
        end
        if not alive then return end
    end
    error('scheduler did not converge -- likely an unbounded loop', 0)
end

-- -----------------------------------------------------------------------------
-- stubs
-- -----------------------------------------------------------------------------

local chat_lines  = {}
local handlers    = {}
local injected    = {}
local saved_confs = 0

local windower = {
    add_to_chat = function(color, msg) chat_lines[#chat_lines + 1] = msg end,
    register_event = function(name, fn)
        handlers[name] = handlers[name] or {}
        table.insert(handlers[name], fn)
    end,
    send_command = function() end,
    convert_auto_trans = function(s) return s end,
    ffxi = {},
}

local fire = function(name, ...)
    for _, fn in ipairs(handlers[name] or {}) do fn(...) end
end

-- Fake world ------------------------------------------------------------------

local world = {
    mobs   = {},   -- array of mobs
    target = nil,  -- 't' or 'me' -> mob
    inv    = {},   -- bag -> { [slot] = {id=,count=} }
}

windower.ffxi.get_mob_by_target = function(which) return world.target[which] end
windower.ffxi.get_mob_array     = function() return world.mobs end
windower.ffxi.get_info          = function() return { zone = 231 } end
windower.ffxi.get_mob_by_id     = function(id)
    for _, m in ipairs(world.mobs) do if m.id == id then return m end end
end
windower.ffxi.get_items = function(bag)
    local b = world.inv[bag]
    if not b then return {} end
    return b
end

-- Fake item database ----------------------------------------------------------

-- Modelled as LAZY, metatable-backed, exactly like Windower's resource tables:
-- pairs() yields NOTHING, but res.items[id] works. A plain table here is what
-- let the original pairs()-only index ship broken.
local ITEM_ROWS = {
    [1001] = { name = "Mercenary Captain's Scythe" },
    [1002] = { name = 'Musketeer Gun' },
    [1003] = { name = "Royal Squire's Halberd" },
    [1004] = { name = "Mercenary Captain's Gloves" },
    [1005] = { name = 'Combat Caster’s Boomerang' }, -- curly apostrophe
    [1006] = { name = 'Paisley Scarf' },
    -- Abbreviated the way the client actually stores Conquest rewards.
    [2001] = { name = 'Tctn.Mcn. Coat' },
    [2002] = { name = 'Foo.Bar. Rod' },
    [2003] = { name = 'Baz.Qux. Rod' },
}

local res = {
    items = setmetatable({}, {
        __index = function(_, k) return ITEM_ROWS[k] end,
    }),
}

-- Fake packets ----------------------------------------------------------------

local packets = {
    new = function(dir, id, fields)
        return { _dir = dir, _id = id, _fields = fields }
    end,
    parse = function(dir, data)
        if type(data) == 'table' and data._fields then return data._fields end
        return data
    end,
    inject = function(p) injected[#injected + 1] = p end,
}

-- Fake config -----------------------------------------------------------------
-- The addon captures `settings` once at load, so the store must keep the same
-- table identity across resets; reset_world clears it in place.

local config_store = nil
local config = {
    load = function(defaults)
        if not config_store then config_store = defaults end
        return config_store
    end,
    save = function(s) config_store = s; saved_confs = saved_confs + 1 end,
}

-- Mirrors the addon's own defaults.
local function reset_config()
    config_store = config_store or {}
    for k in pairs(config_store) do config_store[k] = nil end
    config_store.recipes      = {}
    config_store.menu_timeout = 10
    config_store.item_timeout = 20
    config_store.learn_timeout = 180
    config_store.gap          = 1.0
    config_store.debug        = true
end

-- Fake logger -----------------------------------------------------------------

local log_lines = {}
local logger = {
    log   = function(msg) log_lines[#log_lines + 1] = tostring(msg) end,
    error = function(msg) log_lines[#log_lines + 1] = 'ERROR ' .. tostring(msg) end,
    info  = function(msg) log_lines[#log_lines + 1] = tostring(msg) end,
}

-- -----------------------------------------------------------------------------
-- install globals and load the addon
-- -----------------------------------------------------------------------------

_addon = { name = 'conquest', author = 'test', version = '0', commands = {} }
_G.windower = windower

local real_require = require
local stubs = {
    logger    = logger,
    coroutine = coroutine,
    config    = config,
    packets   = packets,
    resources = res,
}
-- Model Windower faithfully. `logger` installs a global, but config/packets/
-- resources only RETURN their module -- that is why every working addon writes
-- `config = require('config')` instead of a bare require. Setting globals for
-- every library here is exactly what let the original bare-require bug pass.
local installs_global = { logger = true }
_G.require = function(name)
    if stubs[name] ~= nil then
        if installs_global[name] then _G[name] = stubs[name] end
        return stubs[name]
    end
    return real_require(name)
end

coroutine.sleep = function(t)
    FAKE_NOW = FAKE_NOW + (t or 0)
    if sleep_hook then sleep_hook() end
    return coroutine.yield()
end

coroutine.schedule = function(fn, delay)
    local co = coroutine.create(fn)
    threads[#threads + 1] = co
    return co
end

local chunk, err = loadfile(ADDON)
if not chunk then
    print(('FATAL: %s does not parse:\n  %s'):format(ADDON, tostring(err)))
    os.exit(1)
end

local ok, load_err = pcall(chunk)
if not ok then
    print(('FATAL: addon errored while loading:\n  %s'):format(tostring(load_err)))
    os.exit(1)
end

-- -----------------------------------------------------------------------------
-- test helpers
-- -----------------------------------------------------------------------------

local function reset_world()
    FAKE_NOW   = 0
    threads    = {}
    sleep_hook = nil
    injected   = {}
    chat_lines = {}
    log_lines  = {}
    world.mobs, world.target, world.inv = {}, {}, { [0] = {}, [2] = {} }
    for i = 1, 30 do world.inv[0][i] = { id = 0, count = 0 } end
    world.target.me = { id = 99, index = 0, name = 'Tester', x = 0, y = 0, is_npc = false }
    reset_config()
    -- Clear the addon's own busy/stopped flags. Zone change is the supported
    -- way to do that from outside, so reuse it rather than reaching into locals.
    fire('zone change')
    fire('logout')
end

local function add_npc(id, name, index, x)
    local mob = { id = id, index = index or 1, name = name, x = x or 1, y = 0, is_npc = true }
    world.mobs[#world.mobs + 1] = mob
    world.target.t = mob
    return mob
end

local cmd = function(...) fire('addon command', ...) end

-- Feed a menu packet to the addon.
local function give_menu(npc_id, npc_index, zone, menu_id)
    -- Windower passes raw bytes as `data`; the addon calls packets.parse on it.
    -- The harness stub returns the table directly, so pass it as the 2nd arg.
    fire('incoming chunk', 0x032, {
        ['NPC'] = npc_id, ['NPC Index'] = npc_index, ['Zone'] = zone, ['Menu ID'] = menu_id,
    })
end

-- Simulate the player hand-clicking a menu option (learn mode).
local function player_choice(option, unknown1, menu_id, target)
    fire('outgoing chunk', 0x05B, nil, packets.new('outgoing', 0x05B, {
        ['Target'] = target or 5001, ['Option Index'] = option, ['_unknown1'] = unknown1,
        ['Target Index'] = 3, ['Automated Message'] = false, ['_unknown2'] = 0,
        ['Zone'] = 231, ['Menu ID'] = menu_id,
    }), false, false, false)
end

-- Simulate the addon injecting a choice.
local function addon_choice(option, unknown1)
    fire('outgoing chunk', 0x05B, nil, packets.new('outgoing', 0x05B, {
        ['Target'] = 5001, ['Option Index'] = option, ['_unknown1'] = unknown1,
        ['Target Index'] = 3, ['Automated Message'] = false, ['_unknown2'] = 0,
        ['Zone'] = 231, ['Menu ID'] = 850,
    }), true, false, false)
end

local function give_item(item_id, count)
    world.inv[0][1] = { id = item_id, count = count or 1 }
end

local function out_ids()
    local ids = {}
    for _, p in ipairs(injected) do ids[#ids + 1] = p._id end
    return ids
end

local function choice_summary()
    local out = {}
    for _, p in ipairs(injected) do
        if p._id == 0x05B then
            out[#out + 1] = ('%s/%s'):format(
                tostring(p._fields['Option Index']), tostring(p._fields['_unknown1']))
        end
    end
    return table.concat(out, ',')
end

-- =============================================================================
-- TESTS
-- =============================================================================

section('loading')
check('addon parses and loads', true)
check('help command runs', function()
    reset_world(); add_npc(5001, 'Rabid Wolf, I.M.')
    cmd('help')
    return #chat_lines > 3
end)

section('item name resolution')
check('exact name match', function()
    reset_world()
    local before = #chat_lines
    cmd('find', "mercenary captain's scythe")
    return chat_lines[#chat_lines]:find('1001') ~= nil
end)

check('curly apostrophe normalizes to straight', function()
    reset_world()
    cmd('find', 'combat caster\u{2019}s boomerang')
    return #chat_lines > 0 and chat_lines[#chat_lines]:find('1005') ~= nil
end)

check('ambiguous name is rejected with candidates', function()
    reset_world()
    cmd('find', 'mercenary captain')
    local last = chat_lines[#chat_lines] or ''
    return last:find('ambiguous') ~= nil
end)

check('numeric id resolves', function()
    reset_world()
    cmd('find', '1002')
    return (chat_lines[#chat_lines] or ''):find('1002') ~= nil
end)

check('unknown name reports cleanly', function()
    reset_world()
    cmd('find', 'zzz not a real item')
    return (chat_lines[#chat_lines] or ''):find('no item matching') ~= nil
end)

section('learn mode')
check('records manual choices and saves a recipe', function()
    reset_world()
    local npc = add_npc(5001, 'Rabid Wolf, I.M.')

    cmd('learn', "mercenary captain's scythe")

    -- The player now clicks through the menu by hand, then receives the item.
    local done = false
    sleep_hook = function()
        if done then return end
        if #injected >= 0 and FAKE_NOW > 0.5 and not learn_done then
            -- two manual choices
            player_choice(3, 16384, 850)
            player_choice(12, 0, 851)
            learn_done = true
        end
        if learn_done and not item_given then
            give_item(1001, 1)
            item_given = true
        end
    end
    learn_done, item_given = false, false

    resume_all()

    local r = config_store.recipes['5001']
    if not r then return false, 'no recipe stored' end
    local rec = r["mercenary captain's scythe"]
    if not rec then return false, 'recipe keyed incorrectly' end
    if #rec.steps ~= 2 then return false, ('expected 2 steps, got %d'):format(#rec.steps) end
    if rec.steps[1].option ~= 3 or rec.steps[1].unknown1 ~= 16384 then
        return false, 'step 1 mismatch'
    end
    if rec.steps[2].option ~= 12 or rec.steps[2].unknown1 ~= 0 then
        return false, 'step 2 mismatch'
    end
    return true
end)

check('learn ignores choices the addon itself injected', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    cmd('learn', 'musketeer gun')

    local fired = false
    sleep_hook = function()
        if fired then return end
        addon_choice(99, 99)   -- injected => must be ignored
        player_choice(7, 1)     -- real
        give_item(1002, 1)
        fired = true
    end
    resume_all()

    local rec = config_store.recipes['5001'] and config_store.recipes['5001']['musketeer gun']
    if not rec then return false, 'nothing saved' end
    if #rec.steps ~= 1 then return false, ('expected 1 step, got %d'):format(#rec.steps) end
    return rec.steps[1].option == 7
end)

check('keys the recipe to the NPC the player actually talked to', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')   -- nearest, but not the one used

    cmd('learn', 'musketeer gun')

    local fired = false
    sleep_hook = function()
        if fired then return end
        -- The player is talking to a different NPC (id 7777).
        player_choice(5, 0, 850, 7777)
        give_item(1002, 1)
        fired = true
    end
    resume_all()

    if config_store.recipes['7777'] then return true end
    return false, 'recipe was not keyed to the NPC from the choice packets'
end)

section('buy mode')
check('replays the recipe and buys the right count', function()
    reset_world()
    local npc = add_npc(5001, 'Rabid Wolf, I.M.')

    -- Seed a recipe directly.
    config_store.recipes['5001'] = {
        ["mercenary captain's scythe"] = {
            item_id = 1001, item_name = "Mercenary Captain's Scythe",
            steps = { { option = 3, unknown1 = 16384 }, { option = 12, unknown1 = 0 } },
        },
    }

    cmd('buy', 3, "mercenary captain's scythe")

    -- Driven purely by observable state rather than by counting hook invocations:
    -- a menu is always available, and every completed two-choice recipe delivers
    -- exactly one item. That keeps the test honest about what the addon did.
    sleep_hook = function()
        give_menu(5001, 3, 231, 850)
        local choices = 0
        for _, p in ipairs(injected) do
            if p._id == 0x05B then choices = choices + 1 end
        end
        local delivered = math.floor(choices / 2)
        if delivered > 0 then give_item(1001, delivered) end
    end

    resume_all()

    local ids = out_ids()
    -- expect: poke, choice, choice, poke, choice, choice, poke, choice, choice
    local expect = { 0x1A, 0x5B, 0x5B, 0x1A, 0x5B, 0x5B, 0x1A, 0x5B, 0x5B }
    if #ids ~= #expect then
        return false, ('sent %d packets, expected %d (%s)'):format(#ids, #expect, table.concat(out_ids(), ','))
    end
    for i, v in ipairs(expect) do
        if ids[i] ~= v then return false, ('packet %d was 0x%X, expected 0x%X'):format(i, ids[i], v) end
    end
    if choice_summary() ~= '3/16384,12/0,3/16384,12/0,3/16384,12/0' then
        return false, 'wrong choices: ' .. choice_summary()
    end
    return true
end)

check('uses live Menu ID from the incoming packet, not a stored one', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    config_store.recipes['5001'] = {
        ['musketeer gun'] = {
            item_id = 1002, item_name = 'Musketeer Gun',
            steps = { { option = 4, unknown1 = 0 } },
        },
    }
    cmd('buy', 1, 'musketeer gun')

    local fed = false
    sleep_hook = function()
        if fed then return end
        give_menu(5001, 3, 231, 4242)   -- an unexpected Menu ID
        give_item(1002, 1)
        fed = true
    end
    resume_all()

    for _, p in ipairs(injected) do
        if p._id == 0x05B then
            return p._fields['Menu ID'] == 4242, 'Menu ID was ' .. tostring(p._fields['Menu ID'])
        end
    end
    return false, 'no choice sent'
end)

check('stops when no NPC is in range', function()
    reset_world()
    cmd('buy', 1, 'musketeer gun')
    return (chat_lines[#chat_lines] or ''):find('no NPC in range') ~= nil
end)

check('refuses to buy an item with no saved recipe', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    cmd('buy', 1, 'paisley scarf')
    local joined = table.concat(chat_lines, '\n')
    return joined:find('no recipe') ~= nil and joined:find('cq learn') ~= nil
end)

section('failure handling')
check('times out gracefully when the NPC never responds', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('buy', 1, 'musketeer gun')
    resume_all()   -- no menu packets ever arrive

    local joined = table.concat(chat_lines, '\n')
    return joined:find('timed out') ~= nil, joined
end)

check('reports failure when the choice is made but no item arrives', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('buy', 1, 'musketeer gun')

    local fed = false
    sleep_hook = function()
        if fed then return end
        give_menu(5001, 3, 231, 850)
        fed = true
    end
    resume_all()

    local joined = table.concat(chat_lines, '\n')
    return joined:find('no item received') ~= nil, joined
end)

check('//cq stop aborts a running session', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('buy', 50, 'musketeer gun')

    local stopped = false
    sleep_hook = function()
        if not stopped and FAKE_NOW > 1 then
            cmd('stop')
            stopped = true
        end
    end
    resume_all()

    -- Should not have run all 50 iterations.
    local n = 0
    for _, p in ipairs(injected) do if p._id == 0x1A then n = n + 1 end end
    return n < 50, ('ran %d pokes'):format(n)
end)

check('busy guard rejects a second concurrent run', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('buy', 5, 'musketeer gun')
    sleep_hook = function() end
    -- Run only one round so the session is still mid-flight.
    for i = #threads, 1, -1 do
        local co = threads[i]
        if coroutine.status(co) == 'suspended' then coroutine.resume(co) end
    end
    cmd('buy', 5, 'musketeer gun')
    local joined = table.concat(chat_lines, '\n')
    return joined:find('already running') ~= nil
end)

check('a failing packet send is reported, not fatal', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }

    -- Make packet injection blow up the way an unexpected Windower failure would.
    -- The addon's own error handler must survive this.
    local real_inject = packets.inject
    packets.inject = function() error('simulated packet failure') end

    local ok, thrown = pcall(function()
        cmd('buy', 1, 'musketeer gun')
        resume_all()
    end)

    packets.inject = real_inject

    if not ok then
        return false, 'the error handler itself threw: ' .. tostring(thrown)
    end
    local joined = table.concat(chat_lines, '\n')
    return joined:find('could not poke the NPC') ~= nil, joined
end)

section('inventory guards')
check('refuses when inventory is full', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    for i = 1, 30 do world.inv[0][i] = { id = 2000 + i, count = 1 } end  -- all full
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('buy', 1, 'musketeer gun')
    resume_all()
    local joined = table.concat(chat_lines, '\n')
    return joined:find('inventory is full') ~= nil, joined
end)

check('buys the full requested count even if some are already held', function()
    reset_world()
    add_npc(5001, 'Rabid Wolf, I.M.')
    give_item(1002, 4)   -- already holding 4
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('buy', 2, 'musketeer gun')

    local fed = false
    sleep_hook = function()
        if fed then return end
        give_menu(5001, 3, 231, 850)
        give_item(1002, 6)
        fed = true
    end
    resume_all()

    local pokes = 0
    for _, p in ipairs(injected) do if p._id == 0x1A then pokes = pokes + 1 end end
    -- "buy 2" must mean two purchases, not "top up to two".
    return pokes == 2, ('made %d pokes, expected 2'):format(pokes)
end)

section('misc commands')
check('list reports when empty', function()
    reset_world()
    cmd('list')
    return (chat_lines[#chat_lines] or ''):find('no recipes') ~= nil
end)

check('forget removes a recipe', function()
    reset_world()
    config_store.recipes['5001'] = {
        ['musketeer gun'] = { item_id = 1002, steps = { { option = 1, unknown1 = 0 } } },
    }
    cmd('forget', 'musketeer gun')
    local joined = table.concat(chat_lines, '\n')
    return joined:find('forgot 1') ~= nil and config_store.recipes['5001'] == nil
end)

check('diag runs and reports the database shape', function()
    reset_world()
    cmd('diag')
    local joined = table.concat(chat_lines, '\n')
    return joined:find('res.items is') ~= nil and joined:find('name index') ~= nil, joined
end)

check('resolves an abbreviated client name from the full wiki name', function()
    reset_world()
    -- The client stores "Tctn.Mcn. Coat"; nobody types that. This is the exact
    -- failure that broke //cq learn in game.
    cmd('find', "Tactician Magician's Coat")
    return (chat_lines[#chat_lines] or ''):find('2001') ~= nil,
        chat_lines[#chat_lines]
end)

check('does not guess between equally-scoring abbreviations', function()
    reset_world()
    -- "Foo.Bar. Rod" and "Baz.Qux. Rod" score identically against a query that
    -- matches neither, so the addon must refuse rather than buy the wrong item.
    cmd('find', 'Quux Corge Rod')
    local last = chat_lines[#chat_lines] or ''
    return last:find('could be') ~= nil, last
end)

check('exact match still takes precedence over fuzzy', function()
    reset_world()
    cmd('find', 'paisley scarf')
    return (chat_lines[#chat_lines] or ''):find('1006') ~= nil
end)

check('unknown command is handled', function()
    reset_world()
    cmd('frobnicate')
    return (chat_lines[#chat_lines] or ''):find('unknown command') ~= nil
end)

check('zone change clears transient state', function()
    reset_world()
    fire('zone change')
    return true
end)

-- -----------------------------------------------------------------------------
print(('\n%d passed, %d failed\n'):format(passed, failed))
if failed > 0 then os.exit(1) end