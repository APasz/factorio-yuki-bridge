-- Run from the mod root with lua tests/control_spec.lua (Lua 5.2+).
local handlers, events, broadcasts, logs = {}, {}, {}, {}
local dispatch, help, encoded, response, reply
local exchange = ">>>eA==<<<"
local settings = { map_gen_settings = { seed = 42 }, map_settings = {} }
local player = { name = "Test", valid = true, chat_color = { r = 1 }, print = function(text) reply = text end }
local print_skip = { never = 0 }
local game = {
    tick = 1,
    ticks_played = 1,
    connected_players = { player },
    surfaces = {},
    forces = {},
    get_player = function(index) return (index == 1 or index == player.name) and player or nil end,
    get_map_exchange_string = function() return exchange end,
    print = function(text, options)
        if options and options.skip == print_skip.never or text ~= broadcasts[#broadcasts] then
            table.insert(broadcasts, text)
        end
        if text:sub(1, #player.name + 2) == player.name .. ": " then
            assert(options.color == player.chat_color)
        end
    end,
}
local helpers = {
    -- Capture the tables at the serialization boundary without a JSON dependency.
    table_to_json = function(data)
        encoded = data
        return "{}"
    end,
    write_file = function(path, _, append, target)
        assert(path == "yuki/events.ndjson" and append and target == 0)
        table.insert(events, encoded)
    end,
    parse_map_exchange_string = function(value)
        assert(value == exchange)
        return settings
    end,
}
local env = setmetatable({
    game = game,
    helpers = helpers,
    storage = {},
    log = function(line) table.insert(logs, line) end,
    defines = { print_skip = print_skip, events = setmetatable({}, { __index = function(_, name) return name end }) },
    script = {
        active_mods = {},
        on_event = function(name, handler) handlers[name] = handler end,
        on_init = function(handler) handlers.init = handler end,
        on_configuration_changed = function(handler) handlers.changed = handler end,
    },
    commands = {
        add_command = function(name, description, handler)
            assert(name == "yuki")
            help, dispatch = description, handler
        end,
    },
    rcon = { print = function() response = encoded end },
}, { __index = _G })
assert(loadfile("control.lua", "t", env))()

local function run(parameter)
    response = nil
    dispatch({ parameter = parameter })
    assert(response and response.kind == "command_result")
    assert(response.ok == (response.result ~= nil) and response.ok == (response.error == nil))
    return response
end

local capabilities = run("capabilities").result
local limits = capabilities.limits
assert(limits.command_bytes == 1500 and limits.map_exchange_bytes == 262144)
assert(limits.speaker_bytes == 64 and limits.message_bytes == 500)
assert(run("unknown").error == help)
for _, name in ipairs(capabilities.commands) do
    assert(help:find(name, 1, true))
end
for _, action in ipairs({ "say Alice|Hello", "map-exchange", "parse-map-exchange " .. exchange }) do
    response, reply = nil, nil
    dispatch({ player_index = 1, parameter = "--request-id test " .. action })
    assert(reply:find("server console", 1, true) and not response)
end
assert(#events == 0 and #broadcasts == 0)

local export = run("--request-id a_1.2:b-c map-exchange")
assert(export.ok and export.request_id == "a_1.2:b-c")
assert(export.result.map_exchange_string == exchange and export.result.exchange_settings == settings)
assert(not run("map-exchange extra").ok)
assert(not run("--request-id bad! say Alice|Hello").ok)
assert(not run("--request-id missing").ok)
local longest_id = string.rep("a", capabilities.request_correlation.max_id_length)
assert(run("--request-id " .. longest_id .. " capabilities").request_id == longest_id)
assert(not run("--request-id " .. longest_id .. "x capabilities").ok)
assert(not run("parse-map-exchange bad").ok)
assert(run("parse-map-exchange >>>eA==\r\n<<<").ok)
local parse = helpers.parse_map_exchange_string
helpers.parse_map_exchange_string = function() return settings end
for _, invalid in ipairs({ ">>>AAAAA<<<", ">>>==AA<<<", ">>>====<<<", ">>>A+?A<<<" }) do
    assert(not run("parse-map-exchange " .. invalid).ok)
end
helpers.parse_map_exchange_string = parse
local at_limit = "capabilities" .. string.rep(" ", limits.command_bytes - #"capabilities")
assert(run(at_limit).ok and not run(at_limit .. " ").ok)
assert(run(string.rep("x", limits.command_bytes + 1)).command == "unknown")
exchange = ">>>" .. string.rep("A", 4096) .. "<<<"
local parsed = run("--request-id large parse-map-exchange " .. exchange)
assert(parsed.result == settings and parsed.request_id == "large")
exchange = ">>>" .. string.rep("A", limits.map_exchange_bytes) .. "<<<"
assert(not run("parse-map-exchange " .. exchange).ok)
exchange = ">>>eA==<<<"
assert(#events == 0)

handlers.init()
assert(events[1].kind == "mapgen_snapshot" and events[1].exchange_settings == settings)
game.surfaces = {
    {
        index = 3,
        name = "custom",
        map_gen_settings = {},
        get_map_exchange_string = function() error("private data") end,
    },
    {
        index = 1,
        name = "nauvis",
        map_gen_settings = { seed = 42 },
        get_map_exchange_string = function() return exchange end,
    },
}
handlers.on_player_joined_game()
assert(events[2].trigger == "first_player_joined" and events[2].sequence == 2)
assert(events[2].map_exchange_string == exchange and #events[2].surfaces == 2)
assert(events[2].surfaces[1].settings.seed == 42 and events[2].surfaces[1].map_exchange_string == exchange)
assert(events[2].surfaces[2].surface.name == "custom" and events[2].surfaces[2].map_exchange_string == nil)
assert(not table.concat(logs):find("private data", 1, true))
game.connected_players[2] = player
handlers.on_player_joined_game()
assert(#events == 2)
helpers.parse_map_exchange_string = function() error("private data") end
for _, action in ipairs({ "map-exchange", "parse-map-exchange " .. exchange }) do
    local failed = run(action)
    assert(not failed.ok and not failed.error:find("private data", 1, true))
end
handlers.changed()
assert(events[3].kind == "error" and not events[3].error:find("private data", 1, true))
helpers.parse_map_exchange_string = function() return { map_settings = {} } end
assert(not run("map-exchange").ok)

for _, char in ipairs({ "é", "猫", "🌍" }) do
    for offset = 0, #char do
        local prefix = string.rep("a", limits.message_bytes - offset)
        local expected = offset == #char and prefix .. char or prefix
        local text = prefix .. char .. "!"
        handlers.on_console_chat({ message = text, player_index = 1 })
        assert(events[#events].message == expected)
        local speaker = string.rep("b", limits.speaker_bytes - 1)
        local result = run("say " .. speaker .. char .. "|" .. text).result
        assert(result.speaker == speaker and events[#events].message == expected)
        assert(broadcasts[#broadcasts] == speaker .. ": " .. expected)
    end
end
assert(run("say Alice|one\ntwo").ok and events[#events].message == "one two")
for _, name in ipairs({ "Alice", player.name }) do
    local repeated = "say " .. name .. "|" .. string.rep("a", limits.message_bytes)
    local before = #broadcasts
    assert(run(repeated).ok and run(repeated).ok)
    assert(#broadcasts == before + 2, "Factorio suppressed a repeated chunk")
end
local function force(name, total)
    local function zero() return 0 end
    return {
        name = name,
        get_evolution_factor = function() return total end,
        get_evolution_factor_by_pollution = zero,
        get_evolution_factor_by_time = zero,
        get_evolution_factor_by_killing_spawners = zero,
    }
end
game.forces = { enemy = force("enemy", 0.7), player = force("player", 0.1) }
local evolution = run("--request-id test evolution").result
assert(evolution.force == "enemy" and evolution.request_id == "test")
assert(events[#events] == evolution and logs[#logs] == "[Yuki] evolution " .. evolution.event_id)
dispatch({ player_index = 1, parameter = "evolution player" })
assert(events[#events].player_index == 1 and events[#events].by == player.name)
local all_event = run("evolution all").result
assert(events[#events] == all_event and logs[#logs] == "[Yuki] evolution " .. all_event.event_id)
local all = all_event.forces
assert(#all == 2)
for _, result in ipairs(all) do
    assert(#result.surfaces == 2)
    assert(result.surfaces[1].evolution.total == (result.force == "enemy" and 0.7 or 0.1))
end
assert(not run("evolution missing").ok and events[#events].kind == "error")
print("Bridge command and event checks passed")
