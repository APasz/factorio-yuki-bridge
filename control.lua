local MOD = "yuki-bridge"
local OUT_FILE = "yuki/events.ndjson"
local PROTOCOL_VERSION = 3
local REQUEST_ID_MAX_LEN = 64
local REQUEST_ID_PATTERN = "^[A-Za-z0-9][A-Za-z0-9._:-]*$"
local COMMAND_MAX_BYTES = 1500
local EXCHANGE_MAX_BYTES = 262144
local NAME_MAX_BYTES = 64
local MESSAGE_MAX_BYTES = 500
local INVALID_EXCHANGE = "Invalid map exchange string."

local function ensure_stream_state()
    if type(storage.yuki_bridge_sequence) ~= "number" then
        storage.yuki_bridge_sequence = 0
    end

    if type(storage.yuki_bridge_stream_id) ~= "string" or storage.yuki_bridge_stream_id == "" then
        storage.yuki_bridge_stream_id = string.format("%s-%d-%d", MOD, game.tick, game.ticks_played)
    end
end

local function add_protocol_metadata(data)
    data.schema_version = PROTOCOL_VERSION
    data.mod = MOD
    data.mod_version = script.active_mods[MOD] or "unknown"
    data.tick = game.tick
end

local function command_response(command, action, request_id, result, error_message)
    if command.player_index then
        local player = game.get_player(command.player_index)
        if player then
            player.print("[Yuki] " .. (error_message or "Done!"))
        end
        return
    end

    local response = {
        kind = "command_result",
        command = action,
        request_id = request_id,
        ok = result ~= nil,
        result = result,
        error = error_message,
    }
    add_protocol_metadata(response)
    rcon.print(helpers.table_to_json(response))
end

local function clean(value, max_bytes)
    if #value > max_bytes then
        -- The first excluded byte must start a character, never a UTF-8 continuation.
        while max_bytes > 0 do
            local byte = value:byte(max_bytes + 1)
            if byte < 0x80 or byte >= 0xC0 then
                break
            end
            max_bytes = max_bytes - 1
        end
        value = value:sub(1, max_bytes)
    end
    return (value:gsub("[\r\n]", " "))
end

local function player_name(player_index)
    if not player_index then
        return nil
    end

    local player = game.get_player(player_index)
    return player and player.name or nil
end

local function get_player_chat_color(name)
    local player = game.get_player(name)

    if player and player.valid then
        return player.chat_color
    end

    return nil
end

local function position_summary(position)
    if not position then
        return nil
    end

    return {
        x = position.x or position[1],
        y = position.y or position[2],
    }
end

local function entity_summary(entity)
    if not entity or not entity.valid then
        return nil
    end

    return {
        name = entity.name,
        type = entity.type,
        force = entity.force and entity.force.name or nil,
        surface = entity.surface and entity.surface.name or nil,
        position = entity.position and position_summary(entity.position) or nil,
    }
end

local function emit(kind, data)
    ensure_stream_state()

    storage.yuki_bridge_sequence = storage.yuki_bridge_sequence + 1
    add_protocol_metadata(data)
    data.kind = kind
    data.stream_id = storage.yuki_bridge_stream_id
    data.sequence = storage.yuki_bridge_sequence
    data.event_id = string.format("%s:%d", data.stream_id, data.sequence)

    local line = helpers.table_to_json(data)

    if kind == "mapgen_snapshot" or kind == "evolution" then
        -- Per-surface payloads can be large and the log is replicated on every peer.
        local trigger = data.trigger and " " .. data.trigger or ""
        log("[Yuki] " .. kind .. " " .. data.event_id .. trigger)
    else
        log("[Yuki] " .. line)
    end

    helpers.write_file(OUT_FILE, line .. "\n", true, 0)

    return data
end

local function parse_command_header(raw)
    -- Bound token matching and avoid copying a large exchange just to inspect its command.
    local header = #raw > COMMAND_MAX_BYTES and raw:sub(1, COMMAND_MAX_BYTES) or raw
    local request_id, start
    if header:match("^%-%-request%-id") then
        request_id, start = header:match("^%-%-request%-id%s+(%S+)%s+()")
        if not request_id or start > #header then
            return nil, nil, nil, "Usage: --request-id <id> must be followed by a Yuki command."
        end
        if #request_id > REQUEST_ID_MAX_LEN then
            return nil, nil, nil, "Request ID must be " .. REQUEST_ID_MAX_LEN .. " characters or fewer."
        end

        if not request_id:match(REQUEST_ID_PATTERN) then
            return nil, nil, nil, "Request ID must use only letters, digits, '.', '_', ':', or '-'."
        end
    end

    local action, parameter_start = header:match("^(%S+)%s*()", start or 1)
    if #raw > #header and parameter_start and parameter_start > #header then
        return nil, nil, request_id, "Command too long."
    end
    return action, parameter_start, request_id
end

local SAY_ARGUMENTS = "Speaker|message"

local function bridge_say(raw, request_id)
    local speaker, message = raw:match("^([^|]+)|(.+)$")
    if not speaker or not message then
        return nil, "Usage: /yuki say " .. SAY_ARGUMENTS
    end

    speaker = clean(speaker, NAME_MAX_BYTES)
    message = clean(message, MESSAGE_MAX_BYTES)

    local color = get_player_chat_color(speaker)
    -- Adjacent chunks of a single Discord message can be identical.
    game.print(speaker .. ": " .. message, { color = color, skip = defines.print_skip.never })

    local emitted = emit("bridge_message", {
        source = "rcon",
        speaker = speaker,
        message = message,
        matched_player = color ~= nil,
        request_id = request_id,
    })

    return {
        event_id = emitted.event_id,
        speaker = speaker,
        matched_player = color ~= nil,
    }
end

local function surface_summary(surface)
    local planet, platform = surface.planet, surface.platform
    return {
        name = surface.name,
        index = surface.index,
        planet = planet and planet.valid and planet.name or nil,
        platform = platform and platform.valid and platform.name or nil,
    }
end

local function autoplace_controls_summary(controls)
    local summaries = {}

    if type(controls) ~= "table" then
        return summaries
    end

    for name, control in pairs(controls) do
        table.insert(summaries, {
            name = name,
            frequency = control.frequency,
            size = control.size,
            richness = control.richness,
        })
    end

    table.sort(summaries, function(left, right) return left.name < right.name end)

    return summaries
end

local function starting_points_summary(points)
    local summaries = {}

    if type(points) ~= "table" then
        return summaries
    end

    for _, point in ipairs(points) do
        table.insert(summaries, position_summary(point))
    end

    return summaries
end

local function parse_exchange(value)
    local ok, settings = pcall(helpers.parse_map_exchange_string, value)
    if
        ok
        and type(settings) == "table"
        and type(settings.map_gen_settings) == "table"
        and type(settings.map_settings) == "table"
    then
        return settings
    end
    return nil, INVALID_EXCHANGE
end

local function game_exchange()
    -- Surface strings include resolved autoplace and cliff overrides specific to that surface.
    local ok, exchange = pcall(game.get_map_exchange_string)
    if not ok or type(exchange) ~= "string" or #exchange > EXCHANGE_MAX_BYTES then
        return nil, "Unable to export the current map exchange string."
    end
    local settings = parse_exchange(exchange)
    if not settings then
        return nil, "Unable to decode the current map exchange string."
    end
    return {
        map_exchange_string = exchange,
        exchange_settings = settings,
    }
end

local function mapgen_surface_summary(surface)
    local settings = surface.map_gen_settings
    local ok, exchange = pcall(surface.get_map_exchange_string)
    if not ok or type(exchange) ~= "string" or exchange == "" then
        -- An optional surface export must not discard the game-wide snapshot.
        log("[Yuki] Unable to export the map exchange string for surface " .. surface.index)
        exchange = nil
    end

    return {
        surface = surface_summary(surface),
        map_exchange_string = exchange,
        settings = {
            seed = settings.seed,
            width = settings.width,
            height = settings.height,
            starting_area = settings.starting_area,
            starting_points = starting_points_summary(settings.starting_points),
            peaceful_mode = settings.peaceful_mode,
            no_enemies_mode = settings.no_enemies_mode,
            default_enable_all_autoplace_controls = settings.default_enable_all_autoplace_controls,
            autoplace_controls = autoplace_controls_summary(settings.autoplace_controls),
        },
    }
end

local function emit_mapgen_snapshot(trigger)
    local snapshot, err = game_exchange()
    if not snapshot then
        emit("error", { command = "map-exchange", error = err, by = MOD, trigger = trigger })
        return
    end

    local surfaces = {}

    for _, surface in pairs(game.surfaces) do
        table.insert(surfaces, mapgen_surface_summary(surface))
    end

    table.sort(surfaces, function(left, right) return left.surface.index < right.surface.index end)

    snapshot.surfaces = surfaces
    snapshot.trigger = trigger
    emit("mapgen_snapshot", snapshot)
end

local snapshot_triggers = {}

local function snapshot_handler(trigger, condition)
    table.insert(snapshot_triggers, trigger)
    return function()
        if not condition or condition() then
            emit_mapgen_snapshot(trigger)
        end
    end
end

script.on_init(snapshot_handler("initialized"))
script.on_configuration_changed(snapshot_handler("configuration_changed"))
script.on_event(defines.events.on_surface_created, snapshot_handler("surface_created"))
script.on_event(defines.events.on_surface_deleted, snapshot_handler("surface_deleted"))
script.on_event(defines.events.on_surface_imported, snapshot_handler("surface_imported"))
script.on_event(defines.events.on_surface_renamed, snapshot_handler("surface_renamed"))
-- Refresh after an empty period even if the startup RCON request was unavailable.
script.on_event(
    defines.events.on_player_joined_game,
    snapshot_handler("first_player_joined", function() return #game.connected_players == 1 end)
)

local function evolution_for_force(force, summaries)
    local surfaces = {}

    for _, surface in pairs(game.surfaces) do
        table.insert(surfaces, {
            surface = summaries and summaries[surface.index] or surface_summary(surface),
            evolution = {
                total = force.get_evolution_factor(surface),
                pollution = force.get_evolution_factor_by_pollution(surface),
                time = force.get_evolution_factor_by_time(surface),
                spawner_kills = force.get_evolution_factor_by_killing_spawners(surface),
            },
        })
    end

    return { force = force.name, surfaces = surfaces }
end

local function evolution(parameter, request_id, player_index)
    local force_name = parameter == "" and "enemy" or clean(parameter, NAME_MAX_BYTES)
    local by = player_name(player_index) or "rcon"
    local payload
    if force_name == "all" then
        local forces, summaries = {}, {}
        for _, surface in pairs(game.surfaces) do
            summaries[surface.index] = surface_summary(surface)
        end
        for _, force in pairs(game.forces) do
            table.insert(forces, evolution_for_force(force, summaries))
        end
        payload = { forces = forces }
    else
        local force = game.forces[force_name]
        if not force then
            local err = "Unknown force: " .. force_name
            emit("error", { command = "evolution", error = err, by = by, request_id = request_id })
            return nil, err
        end
        payload = evolution_for_force(force)
    end

    payload.by = by
    payload.player_index = player_index
    payload.request_id = request_id
    return emit("evolution", payload)
end

local command_names = {}

local function capabilities()
    return {
        schema_version = PROTOCOL_VERSION,
        event_envelope = {
            "schema_version",
            "event_id",
            "stream_id",
            "sequence",
            "tick",
            "mod",
            "mod_version",
            "kind",
        },
        commands = command_names,
        limits = {
            command_bytes = COMMAND_MAX_BYTES,
            map_exchange_bytes = EXCHANGE_MAX_BYTES,
            speaker_bytes = NAME_MAX_BYTES,
            message_bytes = MESSAGE_MAX_BYTES,
        },
        events = {
            "bridge_message",
            "chat",
            "error",
            "evolution",
            "mapgen_snapshot",
            "player_died",
            "research_finished",
        },
        automatic_events = {
            mapgen_snapshot = {
                delivery = "event_stream",
                triggers = snapshot_triggers,
            },
        },
        request_correlation = {
            argument = "--request-id <id>",
            id_pattern = REQUEST_ID_PATTERN,
            max_id_length = REQUEST_ID_MAX_LEN,
            response_field = "request_id",
            event_field = "request_id",
        },
        factorio_version = script.active_mods.base or "unknown",
    }
end

local function export_exchange(parameter)
    if parameter ~= "" then
        return nil, "Usage: /yuki map-exchange"
    end
    return game_exchange()
end

local function parse_exchange_command(parameter)
    -- Clipboard exports can wrap lines. Leave decoding to Factorio.
    if parameter:find("%s") then
        parameter = parameter:gsub("%s", "")
    end
    local first, after = parameter:match("^>>>()[%w+/]+=?=?()<<<$")
    if not first or (after - first) % 4 ~= 0 then
        return nil, INVALID_EXCHANGE
    end
    return parse_exchange(parameter)
end

---@class BridgeCommand
---@field run fun(parameter: string, request_id: string?, player_index: number?): table?, string?
---@field arguments? string
---@field server_only? boolean
---@field max_parameter_bytes? integer

---@type table<string, BridgeCommand>
local command_specs = {}
local usage_parts = {}

---@param name string
---@param spec BridgeCommand
local function register_command(name, spec)
    command_specs[name] = spec
    table.insert(command_names, name)
    local usage = name .. (spec.arguments and " " .. spec.arguments or "")
    table.insert(usage_parts, usage .. (spec.server_only and " (server only)" or ""))
end

register_command("capabilities", { run = capabilities })
register_command("say", { run = bridge_say, arguments = SAY_ARGUMENTS, server_only = true })
register_command("evolution", { run = evolution, arguments = "[enemy|all|force]" })
register_command("map-exchange", { run = export_exchange, server_only = true })
register_command("parse-map-exchange", {
    run = parse_exchange_command,
    arguments = "<string>",
    server_only = true,
    max_parameter_bytes = EXCHANGE_MAX_BYTES,
})

local usage = "Usage: /yuki [--request-id <id>] " .. table.concat(usage_parts, " | ")

commands.add_command("yuki", usage, function(command)
    local raw = command.parameter or ""
    local action, start, request_id, err = parse_command_header(raw)
    if err then
        return command_response(command, "unknown", request_id, nil, err)
    end

    local spec = command_specs[action]
    if spec and spec.server_only and command.player_index then
        return command_response(command, action, request_id, nil, "This command requires the server console.")
    end

    if spec and spec.max_parameter_bytes then
        if #raw - start + 1 > spec.max_parameter_bytes then
            return command_response(command, action, request_id, nil, "Command too long.")
        end
    elseif #raw > COMMAND_MAX_BYTES then
        return command_response(command, spec and action or "unknown", request_id, nil, "Command too long.")
    end

    if action == "mapgen" then
        return command_response(
            command,
            action,
            request_id,
            nil,
            "Map generation settings are published automatically as mapgen_snapshot events. Do not use /c or /silent-command."
        )
    end
    if not spec then
        return command_response(command, action or "unknown", request_id, nil, usage)
    end

    local result, error_message = spec.run(raw:sub(start), request_id, command.player_index)
    command_response(command, action, request_id, result, error_message)
end)

script.on_event(defines.events.on_player_died, function(event)
    local player = game.get_player(event.player_index)

    emit("player_died", {
        player = player and player.name or nil,
        player_index = event.player_index,
        surface = player and player.surface and player.surface.name or nil,
        position = player and player.position and position_summary(player.position) or nil,
        cause = entity_summary(event.cause),
    })
end)

script.on_event(defines.events.on_research_finished, function(event)
    local research = event.research

    emit("research_finished", {
        technology = research and research.name or nil,
        localised_name = research and research.localised_name or nil,
        level = research and research.level or nil,
        force = research and research.force and research.force.name or nil,
        by_script = event.by_script,
    })
end)

script.on_event(
    defines.events.on_console_chat,
    function(event)
        emit("chat", {
            source = "factorio",
            player = player_name(event.player_index) or "server",
            player_index = event.player_index,
            message = clean(event.message, MESSAGE_MAX_BYTES),
        })
    end
)
