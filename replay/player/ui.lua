-- ============================================================================
-- HD2 REPLAY PLAYER - UI, LOGGING & RLE 5x7 TOAST BANNER
-- ============================================================================

local G = _G
local S = rawget(G, 'stingray') or {}
local math_ = rawget(G, 'math') or {}
local string_ = rawget(G, 'string') or {}
local os_ = rawget(G, 'os')
local io_ = rawget(G, 'io')

local type, tostring, pcall = type, tostring, pcall
local floor, max = math_.floor, math_.max
local sub, upper, fmt = string_.sub, string_.upper, string_.format

local DUMP_DIR = ''
if type(os_) == 'table' and type(os_.getenv) == 'function' then
    local ok, d = pcall(os_.getenv, 'LOCALAPPDATA')
    if ok and type(d) == 'string' and d ~= '' then
        DUMP_DIR = d .. '\\hd2dumps\\'
    end
end

local LOG_FILE = DUMP_DIR .. 'player_log.txt'

local function plog(msg, reset)
    if type(io_) ~= 'table' or type(io_.open) ~= 'function' then return end
    local ok, f = pcall(io_.open, LOG_FILE, reset and 'w' or 'a')
    if ok and f then
        local ts = (type(os_) == 'table' and os_.date) and os_.date('%H:%M:%S') or '??:??:??'
        f:write('[' .. ts .. '] ' .. tostring(msg) .. '\n')
        f:flush()
        f:close()
    end
end

local GLYPHS = {
  ['A']='01110100011000111111100011000110001',['B']='11110100011000111110100011000111110',
  ['C']='01110100011000010000100001000101110',['D']='11100100101000110001100011001011100',
  ['E']='11111100001000011110100001000011111',['F']='11111100001000011110100001000010000',
  ['G']='01110100011000010111100011000101111',['H']='10001100011000111111100011000110001',
  ['I']='01110001000010000100001000010001110',['J']='00111000100001000010000101001001100',
  ['K']='10001100101010011000101001001010001',['L']='10000100001000010000100001000011111',
  ['M']='10001110111010110101100011000110001',['N']='10001100011100110101100111000110001',
  ['O']='01110100011000110001100011000101110',['P']='11110100011000111110100001000010000',
  ['Q']='01110100011000110001101011001001101',['R']='11110100011000111110101001001010001',
  ['S']='01111100001000001110000010000111110',['T']='11111001000010000100001000010000100',
  ['U']='10001100011000110001100011000101110',['V']='10001100011000110001100010101000100',
  ['W']='10001100011000110101101011010101010',['X']='10001100010101000100010101000110001',
  ['Y']='10001100010101000100001000010000100',['Z']='11111000010001000100010001000011111',
  ['0']='01110100011001110101110011000101110',['1']='00100011000010000100001000010001110',
  ['2']='01110100010000100010001000100011111',['3']='11110000100010000010000011000101110',
  ['4']='00010001100101010010111110001000010',['5']='11111100001111000001000011000101110',
  ['6']='00110010001000011110100011000101110',['7']='11111000010001000100010000100001000',
  ['8']='01110100011000101110100011000101110',['9']='01110100011000101111000010001001100',
  [' ']='00000000000000000000000000000000000',[':']='00000011000110000000011000110000000',
  ['-']='00000000000000011111000000000000000',['+']='00000001000010011111001000010000000',
  ['[']='01110010000100001000010000100001110',[']']='01110000100001000010000100001001110',
  ['(']='00010001000100001000010000010000010',[')']='01000001000001000010000100010001000',
  ['|']='00100001000010000100001000010000100',['.']='00000000000000000000000000110001100',
  ['/']='00001000010001000100010001000010000'
}

local glyph_cache = {}
local function get_glyph_spans(ch)
    local spans = glyph_cache[ch]
    if spans then return spans end
    local bits = GLYPHS[ch] or GLYPHS[upper(ch)] or GLYPHS[' ']
    spans = {}
    for row = 0, 6 do
        local y = 6 - row
        local col = 0
        while col <= 4 do
            local idx = row * 5 + col + 1
            if sub(bits, idx, idx) == '1' then
                local start_c = col
                while col <= 4 and sub(bits, row * 5 + col + 1, row * 5 + col + 1) == '1' do
                    col = col + 1
                end
                spans[#spans + 1] = { x = start_c, y = y, w = col - start_c }
            else
                col = col + 1
            end
        end
    end
    glyph_cache[ch] = spans
    return spans
end

local cached_gui = nil

local function drop_gui(w)
    if cached_gui then
        if w and S.World and type(S.World.destroy_gui) == 'function' then
            pcall(S.World.destroy_gui, w, cached_gui)
        end
        cached_gui = nil
    end
end

-- Clear the GUI reference without a World* call. Use this after Application.main_world() frees the old world.
local function reset_gui()
    cached_gui = nil
end

local function draw_toast(w, text, mode_tag)
    if not cached_gui then
        local ok_g, g = pcall(S.World.create_screen_gui, w, 'immediate')
        if not (ok_g and g) then return end
        cached_gui = g
    end
    local gui = cached_gui

    local screen_w, screen_h = 1920, 1080
    local app = S.Application
    if app and type(app.back_buffer_size) == 'function' then
        local ok_r, bw_s, bh_s = pcall(app.back_buffer_size)
        if ok_r and type(bw_s) == 'number' and type(bh_s) == 'number' then
            screen_w, screen_h = bw_s, bh_s
        end
    end

    local bw = #text * 12 + 30
    local bh = 34
    local bx = max(10, floor((screen_w - bw) * 0.5))
    local by = max(10, screen_h - bh - 36)

    local c_bg = S.Color(225, 10, 14, 22)
    local c_border
    if mode_tag == 'play' then
        c_border = S.Color(255, 85, 235, 110)
    elseif mode_tag == 'pause' then
        c_border = S.Color(255, 250, 200, 60)
    else
        c_border = S.Color(255, 130, 185, 255)
    end
    local c_txt = S.Color(255, 255, 255, 255)
    local gui_rect, v3, v2 = S.Gui.rect, S.Vector3, S.Vector2

    gui_rect(gui, v3(bx - 2, by - 2, 955), v2(bw + 4, bh + 4), c_border)
    gui_rect(gui, v3(bx, by, 956), v2(bw, bh), c_bg)

    local cx = bx + 15
    for i = 1, #text do
        local spans = get_glyph_spans(sub(text, i, i))
        for j = 1, #spans do
            local sp = spans[j]
            gui_rect(gui, v3(cx + sp.x * 2, by + 10 + sp.y * 2, 957), v2(sp.w * 2, 2), c_txt)
        end
        cx = cx + 12
    end
end

local function fmt_clock(sec)
    local s = max(0, floor(sec))
    return fmt('%02d:%02d', floor(s / 60), s % 60)
end

return {
    DUMP_DIR = DUMP_DIR,
    plog = plog,
    draw_toast = draw_toast,
    drop_gui = drop_gui,
    reset_gui = reset_gui,
    fmt_clock = fmt_clock,
}
