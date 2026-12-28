-- ============================================================================
-- HD2 REPLAY HOT-RELOAD LOADER (Plain Lua 5.1)
-- Packed into data\9ba626afa44a3aa3.patch_0.
-- Loads replay\player.lua and replay\recorder.lua directly from disk.
--
-- Controls:
--   F6          -> Hot-reload player.lua (+ recorder.lua if loaded)
--   F12         -> Toggle background match + top-down terrain recording
--   Shift + F12 -> Standalone top-down terrain capture
-- Logs: %LOCALAPPDATA%\hd2dumps\loader.log
-- ============================================================================

local G = _G
local S = rawget(G, 'stingray') or {}
local os_ = rawget(G, 'os')
local io_ = rawget(G, 'io')
local pcall, type, tostring = pcall, type, tostring
local setmetatable, setfenv, loadstring = setmetatable, setfenv, loadstring

local MOD_ROOT = [[@@MOD_ROOT@@]]
local REPLAY_PATH = [[@@REPLAY_PATH@@]]
local RECORDER_PATH = [[@@RECORDER_PATH@@]]

local DUMP_DIR = ''
if type(os_) == 'table' and type(os_.getenv) == 'function' then
    local ok, d = pcall(os_.getenv, 'LOCALAPPDATA')
    if ok and type(d) == 'string' and d ~= '' then
        DUMP_DIR = d .. '\\hd2dumps\\'
    end
end
local LOG_FILE = DUMP_DIR .. 'loader.log'

local function log(msg)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ok, f = pcall(io_.open, LOG_FILE, 'a')
    if ok and f then
        local ts = (type(os_) == 'table' and os_.date) and os_.date('%H:%M:%S') or '??:??:??'
        f:write('[' .. ts .. '] ' .. tostring(msg) .. '\n')
        f:flush()
        f:close()
    end
end

do
    if type(io_) == 'table' and type(io_.open) == 'function' then
        local ok, f = pcall(io_.open, LOG_FILE, 'w')
        if ok and f then f:close() end
    end
end

local fg = { env = nil, failed = false }
local bg_rec = nil

local function get_main_world()
    local app = S.Application
    if app and type(app.main_world) == 'function' then
        local ok, w = pcall(app.main_world)
        if ok and w then return w end
    end
    return nil
end

local function load_recorder()
    if bg_rec and type(bg_rec.stop) == 'function' then
        pcall(bg_rec.stop, get_main_world())
    end
    bg_rec = nil
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then
        log('ERR: io.open unavailable for recorder')
        return nil
    end
    local ok_f, f = pcall(io_.open, RECORDER_PATH, 'r')
    if not (ok_f and f) then
        log('ERR: cannot open ' .. RECORDER_PATH)
        return nil
    end
    local src = f:read('*a')
    f:close()
    if type(src) ~= 'string' or #src == 0 then
        log('ERR: empty recorder ' .. RECORDER_PATH)
        return nil
    end
    local chunk, cerr = loadstring(src, '@RECORDER')
    if not chunk then
        log('SYNTAX ERR [RECORDER]: ' .. tostring(cerr))
        return nil
    end
    local env = setmetatable({ HD2_MOD_ROOT = MOD_ROOT }, { __index = G })
    setfenv(chunk, env)
    local ok_r, mod = pcall(chunk)
    if not ok_r or type(mod) ~= 'table' then
        log('LOAD ERR [RECORDER]: ' .. tostring(mod))
        return nil
    end
    bg_rec = mod
    log('LOADED [RECORDER] (' .. #src .. ' bytes) from ' .. RECORDER_PATH)
    return bg_rec
end

local function unload_player()
    if fg.env and type(fg.env.shutdown) == 'function' then
        pcall(fg.env.shutdown)
    end
    fg.env = nil
    fg.failed = false
end

local function load_player()
    unload_player()
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then
        log('ERR: io.open unavailable')
        return
    end
    local ok_f, f = pcall(io_.open, REPLAY_PATH, 'r')
    if not (ok_f and f) then
        log('ERR: cannot open ' .. REPLAY_PATH)
        return
    end
    local src = f:read('*a')
    f:close()
    if type(src) ~= 'string' or #src == 0 then
        log('ERR: empty file ' .. REPLAY_PATH)
        return
    end

    local chunk, cerr = loadstring(src, '@REPLAY')
    if not chunk then
        log('SYNTAX ERR [REPLAY]: ' .. tostring(cerr))
        return
    end

    local env = setmetatable({ HD2_MOD_ROOT = MOD_ROOT }, { __index = G })
    setfenv(chunk, env)
    local ok_r, rerr = pcall(chunk)
    if not ok_r then
        log('LOAD ERR [REPLAY]: ' .. tostring(rerr))
        return
    end

    fg.env = env
    fg.failed = false
    if type(env.init) == 'function' then
        local ok_i, ierr = pcall(env.init)
        if not ok_i then log('INIT ERR [REPLAY]: ' .. tostring(ierr)) end
    end
    log('LOADED [REPLAY] (' .. #src .. ' bytes) from ' .. REPLAY_PATH)
end

local key_cache = {}
local function get_key_id(kb, name, fallback)
    local id = key_cache[name]
    if id ~= nil then return id or nil end
    if type(kb.button_index) == 'function' then
        local v = kb.button_index(name)
        if v and v >= 0 then key_cache[name] = v; return v end
    end
    if type(kb.button_id) == 'function' then
        local v = kb.button_id(name)
        if v and v >= 0 then key_cache[name] = v; return v end
    end
    key_cache[name] = fallback or false
    return fallback
end

local function is_down(kb, id)
    if not id or type(kb.button) ~= 'function' then return false end
    local v = kb.button(id)
    return type(v) == 'number' and v > 0.5
end

load_player()

function init() end

function shutdown()
    if bg_rec and type(bg_rec.stop) == 'function' then
        pcall(bg_rec.stop, get_main_world())
    end
    unload_player()
    log('SHUTDOWN')
end

function render()
    if bg_rec and type(bg_rec.render) == 'function' then
        pcall(bg_rec.render)
    end
    if fg.env and not fg.failed and type(fg.env.render) == 'function' then
        pcall(fg.env.render)
    end
end

function update(dt)
    local kb = S.Keyboard
    if kb ~= nil and type(kb.pressed) == 'function' then
        local f6_id = get_key_id(kb, 'f6', kb.F6 or 19)
        if f6_id and kb.pressed(f6_id) == true then
            if bg_rec ~= nil then
                load_recorder()
            end
            load_player()
            return
        end

        local f12_id = get_key_id(kb, 'f12', kb.F12 or 25)
        if f12_id and kb.pressed(f12_id) == true then
            local shift = is_down(kb, get_key_id(kb, 'left shift'))
                or is_down(kb, get_key_id(kb, 'right shift'))
                or is_down(kb, get_key_id(kb, 'shift'))
            local rec = bg_rec or load_recorder()
            if rec then
                if shift and type(rec.capture_terrain) == 'function' then
                    local ok_c, res = pcall(rec.capture_terrain, get_main_world())
                    if ok_c then
                        local st = (type(rec.status_text) == 'function') and rec.status_text() or tostring(res)
                        log('RECORDER Shift+F12: ' .. tostring(st))
                    else
                        log('RECORDER TERRAIN ERR: ' .. tostring(res))
                    end
                elseif not shift and type(rec.toggle) == 'function' then
                    local ok_t, res = pcall(rec.toggle, get_main_world())
                    if ok_t then
                        local st = (type(rec.status_text) == 'function') and rec.status_text() or tostring(res)
                        log('RECORDER F12: ' .. tostring(st))
                    else
                        log('RECORDER ERR: ' .. tostring(res))
                    end
                end
            end
        end
    end

    if bg_rec and type(bg_rec.is_recording) == 'function' then
        local ok_is, is_rec = pcall(bg_rec.is_recording)
        if ok_is and is_rec and type(bg_rec.update) == 'function' then
            local ok_u, uerr = pcall(bg_rec.update, dt, get_main_world())
            if not ok_u then
                log('RECORDER UPDATE ERR: ' .. tostring(uerr))
                if type(bg_rec.stop) == 'function' then
                    pcall(bg_rec.stop, get_main_world())
                end
            end
        end
    end

    if fg.env and not fg.failed and type(fg.env.update) == 'function' then
        local ok, err = pcall(fg.env.update, dt)
        if not ok then
            fg.failed = true
            log('RUNTIME ERR [REPLAY]: ' .. tostring(err) .. ' (paused; fix & hit F6)')
        end
    end
end
