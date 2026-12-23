package.path = "./lua/?.lua;./lua/?/init.lua;" .. package.path

local ffi = require("ffi")
ffi.cdef[[
unsigned int getuid(void);
]]
local sdl = require("ffi.sdl2")
local ttf = require("ffi.sdl2_ttf")
local rd = require("ffi.reader")
local automation = require("core.automation")
local library = require("core.library")

local initial_book = READER_BOOK or ""
local shot = READER_SCREENSHOT or ""
local initial_page = tonumber(READER_PAGE or "")
local zoom = tonumber(READER_ZOOM or "1.2") or 1.2
local frames = tonumber(READER_FRAMES or "0") or 0
local forced_ui_scale = tonumber(os.getenv("READER_UI_SCALE") or "")

sdl.set_hint("SDL_MOUSE_FOCUS_CLICKTHROUGH", "1")
if not sdl.init() then error("SDL_Init failed") end
if not ttf.init() then error("TTF_Init failed") end

local W, H = 900, 1200
local v = {
    win_w = W, win_h = H, win_x = 0, win_y = 0,
    -- 默认双栏（PDF/EPUB 等有版面的格式打开即左右两页；TXT 重排无版面仍单栏）。
    -- 双语不是常驻状态，双击正文才把右栏换成译文。
    fs = false, max = false, dual = true, auto_dual = false, sy = 0,
    reflow = false, pending_layout = false,
    zoom = 1.0, pan_x = 0,
    scale_x = 1, scale_y = 1, ui_scale = nil,
    dragging = false, drag_x = 0, drag_y = 0,
    cursor_arrow = nil, cursor_hand = nil, hover = false, hover_t = 0,
    dirty = true, had_event = false, drew = false,
    resize_pending = false, resize_due = 0, sync_at = 0,
    resize_last_w = nil, resize_last_h = nil, force_reload = false,
    startup_sync = false, startup_at = 0,
    resize_target_w = nil, resize_target_h = nil, scale_ready = false,
    p2 = nil, p2w = 0, p2h = 0, p2_label = nil,
    bil = false,
    last_browse_dir = nil,
    toast = nil, toast_tex = nil, toast_w = 0, toast_h = 0, toast_until = 0,
    dialog = nil,
    rects = {}, links = {},
    tex = nil, tex_w = 0, tex_h = 0, line_texs = {},
    save_pending = false, save_due = 0,
}
-- 4 屏纹理：当前屏 + 预热的下一屏（双栏各 2 页），留余量翻回上一屏
v.pcache = require("ui.page_cache").new(sdl, 8)

-- kmsdrm 下窗口尺寸决定 SDL 挑哪个显示模式：小窗会被匹到 1080p 等非桌面模式。
-- 建窗前 sdl.get_current_display_mode() 返回的还是 kmsdrm 初始化默认值（1080p），
-- 用它建窗会先拿 1080p 的 fb 去配 2560x1440，内核 check 失败回 -ENOSPC
-- （fb 尺寸与请求模式不符）。这里取 connector 首选模式（索引 0），
-- 保证首次 SetCrtc 的 fb 与模式一致。
local video_driver = sdl.get_current_video_driver and sdl.get_current_video_driver() or nil
-- SDL 返回的是大写的 "KMSDRM"；原来跟小写比永远不相等，整段 kmsdrm 逻辑变死代码，
-- 窗口退回 900x1200 让 SDL 自己匹模式（常匹到 1080p/1536），画面就被上采样发虚。
local kmsdrm = type(video_driver) == "string" and video_driver:lower() == "kmsdrm"
if kmsdrm then
    -- 注意：不能写 `local dw, dh = f and f()`，`and` 只返回第一个值，dh 恒为 nil
    local dw, dh
    if sdl.get_preferred_display_mode then dw, dh = sdl.get_preferred_display_mode() end
    if not (dw and dh and dw > 0 and dh > 0) then
        dw, dh = sdl.get_current_display_mode()
    end
    if dw and dh and dw > 0 and dh > 0 then W, H = dw, dh end
end

-- 先隐藏建窗（kmsdrm 直接显示）：等布局/字体/首页数据都就绪、首帧画完再 show，
-- 否则 SDL 在第一次 present 之前窗口区域是未绘制的，桌面会从里面露出来。
local reveal_later = not kmsdrm
local win = assert(sdl.create_window("reader", W, H,
    sdl.WINDOW_RESIZABLE + (reveal_later and sdl.WINDOW_HIDDEN or sdl.WINDOW_SHOWN)),
    "SDL_CreateWindow failed")
v.win_x, v.win_y = sdl.get_window_position(win)
local icon = sdl.load_bmp("assets/icons/native-reader.bmp")
if icon ~= nil then
    sdl.set_window_icon(win, icon)
    sdl.free_surface(icon)
end
local ren = assert(sdl.create_renderer(win), "SDL_CreateRenderer failed")
local function sync_scale()
    if v.scale_ready then return end
    local ww, wh = sdl.get_window_size(win)
    local ow, oh = sdl.get_renderer_output_size(ren)
    if ww and wh and ww > 0 and wh > 0 and ow and oh then
        v.scale_x, v.scale_y = ow / ww, oh / wh
        if forced_ui_scale and forced_ui_scale > 0 then
            v.ui_scale = forced_ui_scale
        elseif not v.ui_scale then
            v.ui_scale = v.scale_x
        end
        v.scale_ready = true
    end
end
sync_scale()
v.window_target_size = function()
    return v.view.target_size(win, sdl, v.scale_x, v.scale_y, W, H)
end
ffi.cdef[[
typedef struct { long tv_sec; long tv_usec; } reader_timeval;
int gettimeofday(reader_timeval *tv, void *tz);
]]
v.now = function()
    local tv = ffi.new("reader_timeval")
    ffi.C.gettimeofday(tv, nil)
    return tonumber(tv.tv_sec) + tonumber(tv.tv_usec) / 1000000
end
local function S(n)
    return math.floor(n * (v.ui_scale or 1) + 0.5)
end
v.cursor_arrow = sdl.create_system_cursor(sdl.SYSTEM_CURSOR_ARROW)
v.cursor_hand = sdl.create_system_cursor(sdl.SYSTEM_CURSOR_HAND)
if v.cursor_arrow then sdl.set_cursor(v.cursor_arrow) end

local font_regular = os.getenv("READER_FONT")
    or "assets/fonts/TsangerJinKai02-W04.ttf"
local font_bold = os.getenv("READER_FONT_BOLD")
    or "assets/fonts/TsangerJinKai02-W05.ttf"

local home = os.getenv("HOME") or "."
local data_base = os.getenv("XDG_DATA_HOME") or (home .. "/.local/share")
local data_dir = data_base .. "/native-reader"
os.execute(("mkdir -p %q"):format(data_dir))
local state_file = data_dir .. "/state.lua"
local settings_file = data_dir .. "/settings.lua"

local themes = require("ui.themes")
local store = require("ui.store")
local panel = require("ui.panel")
local renderer = require("ui.renderer")
v.view = require("ui.view")
v.layout = require("ui.layout").new(rd)
v.content = require("ui.content")
local window_file = data_dir .. "/window.lua"
local wgeo = store.load(window_file)
if wgeo and wgeo.w and wgeo.h and wgeo.w >= 480 and wgeo.h >= 480 then
    if not kmsdrm then
        -- 桌面可用区（不含面板）：存下来的几何按它夹一遍。
        -- 以前没夹：最大化过的窗口存成 max=0 + 整屏尺寸/坐标，下次以普通窗
        -- 还原时标题栏被顶到屏幕外、窗口超出桌面 ——「界面和桌面错乱」。
        local ux, uy, uw, uh = 0, 0, nil, nil
        if sdl.get_display_usable_bounds then ux, uy, uw, uh = sdl.get_display_usable_bounds() end
        if not (uw and uh and uw > 0 and uh > 0) then
            -- 注意：不能写 `local sw, sh = f and f() or nil, nil`，`and/or` 只回第一个值
            local sw, sh
            if sdl.get_desktop_display_mode then sw, sh = sdl.get_desktop_display_mode() end
            uw, uh = sw, sh
        end
        local w0, h0 = math.floor(wgeo.w), math.floor(wgeo.h)
        if uw and uh and uw > 0 and uh > 0 then
            -- 存的尺寸已经占满可用区（≥96%）→ 当最大化处理，别按普通窗还原
            if not (wgeo.full and wgeo.full ~= 0)
               and (not (wgeo.max and wgeo.max ~= 0))
               and w0 >= uw * 0.96 and h0 >= uh * 0.96 then
                wgeo.max = 1
            end
            -- 普通窗留出标题栏/边框余量，免得贴着屏幕边
            local lim_w, lim_h = uw, uh
            if not (wgeo.max and wgeo.max ~= 0) then
                lim_w = math.max(480, uw - 16)
                lim_h = math.max(480, uh - 48)
            end
            if w0 > lim_w then w0 = lim_w end
            if h0 > lim_h then h0 = lim_h end
        end
        W, H = w0, h0
        v.win_w, v.win_h = W, H
        sdl.set_window_size(win, W, H)
        if not (wgeo.max and wgeo.max ~= 0) and not (wgeo.full and wgeo.full ~= 0) then
            local wx = math.floor(tonumber(wgeo.x) or 0)
            local wy = math.floor(tonumber(wgeo.y) or 0)
            if uw and uh and uw > 0 and uh > 0 then
                -- 夹进可用区（留标题栏高度，否则 WM 把标题栏塞到屏幕外）
                wx = math.max(ux, math.min(wx, ux + uw - W - 16))
                wy = math.max(uy + 28, math.min(wy, uy + uh - H - 16))
            end
            if wx > 0 or wy > 0 then
                sdl.set_window_position(win, wx, wy)
                v.win_x, v.win_y = wx, wy
            end
        end
    end
    if wgeo.full and wgeo.full ~= 0 then
        v.fs = true
        -- kmsdrm 下再叫一次 SDL_SetWindowFullscreen(FULLSCREEN_DESKTOP) 会把显示
        -- 模式打回 display->desktop_mode —— 那是 SDL 初始化时从上一个进程留下的
        -- crtc 模式读来的（常年 1080p），整屏就降到 1080p 再被显示器上采样，发虚。
        -- 窗口建立时已按 connector 首选模式占满屏幕，这里只需置逻辑全屏状态。
        if not kmsdrm then sdl.set_window_fullscreen(win, true) end
    elseif wgeo.max and wgeo.max ~= 0 then
        v.max = true
        sdl.maximize_window(win)
    end
    if (v.fs or v.max) then
        v.startup_sync = true
        v.startup_at = v.now() + 0.30
    end
end
local THEMES = themes.THEMES
local THEME_ORDER = themes.ORDER
local THEME_NAMES = themes.NAMES
local FONT_ORDER = themes.FONT_ORDER
local LINE_ORDER = themes.LINE_ORDER
local MARGIN_ORDER = themes.MARGIN_ORDER

local settings = {
    theme = "light",
    font_size = 22,
    line_factor = 1.6,
    margin = 72,
    -- 双语翻译后端：auto=本机优先(本机不行再走 API) / local=只本机
    --               api=只走 OpenAI 兼容 HTTP / off=关
    trans_backend = "auto",
    trans_api_key = "",
    trans_api_model = "deepseek-chat",
    -- 英文词标注：off=关闭 / core=高质量词 / hit=词库命中 / new=生词
    underline = "core",
    min_level = 4.5,
}
for k, val in pairs(store.load(settings_file)) do settings[k] = val end
if not THEMES[settings.theme] then settings.theme = "light" end
settings.font_size = tonumber(settings.font_size) or 22
settings.line_factor = tonumber(settings.line_factor) or 1.6
settings.margin = tonumber(settings.margin) or 72
if settings.trans_backend ~= "auto" and settings.trans_backend ~= "api"
    and settings.trans_backend ~= "local" and settings.trans_backend ~= "off" then
    settings.trans_backend = "auto"
end
-- 旧版本可能存了 trans_api_url，忽略即可：端点固定在 ffi/api.ENDPOINT
settings.trans_api_url = nil
settings.trans_api_key = settings.trans_api_key or ""
settings.trans_api_model = settings.trans_api_model or "deepseek-chat"
do
    local WM = require("ui.word_mark")
    local ok = false
    for _, m in ipairs(WM.ORDER) do if m == settings.underline then ok = true end end
    if not ok then settings.underline = "core" end
    -- 难度下限：只接受 0..10 的数值，非法值回默认（高中以上）
    local lv = tonumber(settings.min_level)
    if not lv or lv < 0 or lv > 10 then lv = 4.5 end
    settings.min_level = lv
end

-- 翻译后端按设置接入（API 未填 key 时 setup 内部会保持不可用）
local trans_cfg_sync
do
    local ok, T = pcall(require, "ffi/trans")
    if ok and T and T.setup then
        trans_cfg_sync = function()
            T.setup({
                backend = settings.trans_backend,
                key = settings.trans_api_key,
                model = settings.trans_api_model,
            })
        end
        trans_cfg_sync()
    end
end
v.last_line = settings.line_factor
v.last_margin = settings.margin
v.last_theme = settings.theme

local theme = THEMES[settings.theme]
local body_size = settings.font_size

local f_title = ttf.open(font_bold, S(26))
local f_page = ttf.open(font_regular, S(18))
local f_body = ttf.open(font_regular, S(body_size))
if not f_title then f_title = f_page end
if not f_page then f_page = f_title end
if not f_body then f_body = f_page end

local function set_color(c)
    sdl.set_draw_color(ren, c[1], c[2], c[3], c[4] or 255)
end

local progress = store.load(state_file)

local R
local render
local chrome
local settingsctl
local running = true

local title_text = ""

local function teardown_pages()
    if render then render:teardown() end
    if chrome then chrome:destroy() end
end

local toc

local bm

local st

local wordbox, wmark

local rev        -- 复习面板（R）

local homeui      -- 启动首页（历史 + 单词库）

local lib
local remote

local browser

local function book_rec()
    local rec = progress[R.book]
    if not rec then
        rec = {}
        progress[R.book] = rec
    end
    return rec
end

function v.save_progress(force)
    if not R.book then return end
    local rec = book_rec()
    rec.page = R.page
    rec.updated = os.time()
    if R.chapter_mode and R.chapters and #R.chapters > 0 then
        rec.chapter = R.chapter_idx
    else
        rec.chapter = nil
    end
    if force then
        store.save_state(state_file, progress)
        v.save_pending = false
        v.save_due = 0
    elseif not v.save_pending then
        v.save_pending = true
        v.save_due = v.now() + 1.0
    end
end

function v.make_text(text, font, c)
    if not font then return nil, 0, 0 end
    local w, h = ttf.size(font, text)
    local t = ttf.render_texture(ren, font, text, c[1], c[2], c[3], c[4] or 255)
    return t, w, h
end

local toast = require("ui.toast").new({
    sdl = sdl, ffi = ffi, ren = ren, S = S, set_color = set_color,
    make_text = v.make_text, f_page = f_page,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    now = v.now, v = v,
})
v.show_toast = function(text, seconds) toast:show(text, seconds) end

header = require("ui.header").new({
    v = v, sdl = sdl, ffi = ffi, S = S,
    get_theme = function() return theme end,
    get_font = function() return f_page end,
    get_w = function() return W end,
    get_wh = function() return W, H end,
    set_color = set_color,
})
local function rebuild_header_actions() header:rebuild() end
rebuild_header_actions()

local textutil = require("ui.text")
local utf8_chars = textutil.utf8_chars
local truncate_utf8 = textutil.truncate_utf8

chrome = require("ui.chrome").new({
    v = v, sdl = sdl, ffi = ffi, S = S, ttf = ttf, utf8_chars = utf8_chars,
    get_title = function() return title_text end,
    get_reader = function() return R end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_theme = function() return theme end,
    get_w = function() return W end,
    get_h = function() return H end,
    get_title_max_w = function()
        return (header.st_x or W) - S(24) - S(16)
    end,
})
v.refresh_text = function() chrome:refresh() end

local epub = require("ui.epub")
local txtmod = require("ui.txt")

local function txt_line_height()
    return txtmod.line_height(S(settings.font_size), settings.line_factor)
end

toc = require("ui.toc").new({
    v = v, rd = rd, sdl = sdl, ttf = ttf, panel = panel, S = S, ren = ren,
    get_reader = function() return R end,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_is_txt = function() return R.is_txt end,
    get_total = function() return R.total end,
    get_doc = function() return R.doc end,
    close_others = function() bm:close(); st:close() end,
})

bm = require("ui.bookmarks").new({
    v = v, sdl = sdl, ttf = ttf, panel = panel, S = S, ren = ren,
    get_reader = function() return R end,
    store = store, state_file = state_file,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_book = function() return R.book end,
    get_page = function() return R.page end,
    get_total = function() return R.total end,
    get_progress = function() return progress end,
    book_rec = book_rec,
    close_others = function() toc:close(); st:close() end,
})

local function close_book()
    toc:close()
    bm:close()
    st:close()
    v.save_progress(true)
    R:close()
    teardown_pages()
    v.sy = 0
    v.prefetch = nil
    v.pending_layout = false
    v.reflow = false
    v.layout:reset()
    v.content_sig_value = nil
end

local function invert_rgba(pixels, w, h, stride)
    local p = ffi.cast("uint8_t*", pixels)
    for y = 0, h - 1 do
        local base = y * stride
        for x = 0, w - 1 do
            local i = base + x * 4
            p[i] = 255 - p[i]
            p[i + 1] = 255 - p[i + 1]
            p[i + 2] = 255 - p[i + 2]
        end
    end
end

v.spread_mode = function()
    if v.bil then return R.doc ~= nil end
    return (v.fs or v.dual) and not R.is_txt and R.doc ~= nil
end

v.view_metrics = function()
    local spread = v.spread_mode()
    local top = v.fs and 0 or S(59)
    local bottom = v.fs and S(42) or S(50)
    local avail_h = H - top - bottom
    local target_w
    if spread then
        local side, gap = S(16), S(5)
        target_w = math.floor((W - 2 * side - gap) / 2)
    else
        target_w = math.max(160, W - S(48))
    end
    return spread, top, bottom, avail_h, target_w
end

v.page_bg_rgb = function()
    if not v.reflow or settings.theme == "dark" then return nil end
    local p = theme.paper
    return p[1], p[2], p[3]
end

local function url_decode(s)
    return (s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end))
end

R = require("ui.reader").new({
    v = v, rd = rd, ttf = ttf, ffi = ffi, S = S, settings = settings,
    epub = epub, txtmod = txtmod, utf8_chars = utf8_chars,
    truncate_utf8 = truncate_utf8,
    get_w = function() return W end,
    get_h = function() return H end,
    get_font_body = function() return f_body end,
    get_progress = function() return progress end,
    save_progress = function() v.save_progress() end,
    refresh_text = function() v.refresh_text() end,
    load_page = function(n, k) return v.load_page(n, k) end,
    close_panels = function() v.close_panels() end,
    reset_book = function() close_book() end,
    teardown_pages = function() teardown_pages() end,
    set_title = function(t) title_text = t end,
})
v.open_book = function(path, start)
    local ok, err = R:open_book(path, start)
    if not ok and err then v.show_toast(tostring(err), 5) end
    return ok, err
end
v.open_chapter = function(idx, p) return R:open_chapter(idx, p) end
v.normalize_book_path = function(path) return R:normalize(path) end

local bil = require("ui.bilingual")

render = require("ui.render").new({
    v = v, rd = rd, sdl = sdl, ttf = ttf, ffi = ffi, ren = ren, S = S, settings = settings,
    bil = bil,
    get_reader = function() return R end,
    -- 当前阅读页的正文，直接用现成的语义接口 reader.text（TXT 走 pages，
    -- 其余格式走 rd.page_text），双语不为取文本另写一份。
    get_page_text = function(n)
        if not remote then return nil end
        local r = remote:call("reader.text", { page = n + 1 })
        return r and r.text or nil
    end,
    get_w = function() return W end,
    get_h = function() return H end,
    get_font_body = function() return f_body end,
    get_theme = function() return theme end,
    invert_rgba = function(pixels, w, h, stride) invert_rgba(pixels, w, h, stride) end,
})
v.content_sig = function() return render:content_sig() end
v.max_scroll = function() return render:max_scroll() end
v.relayout = function(frac) return render:relayout(frac) end
v.load_links = function(idx) return render:load_links(idx) end
v.render_into = function(idx, tw) return render:render_into(idx, tw) end
v.load_page = function(n, keep) return render:load_page(n, keep) end

local function draw_page()
    -- 标注缓存键：布局签名 + 主题（换字号/主题页面内容变了，标记必须重算）
    local wm_sig = tostring(v.content_sig_value) .. ":" .. tostring(settings.theme)
        .. ":" .. tostring(settings.min_level)
    v.content.draw({
        sdl = sdl, ffi = ffi, ren = ren, W = W, H = H, S = S,
        set_color = set_color,
        is_txt = R.is_txt, settings = settings, theme = theme,
        line_texs = v.line_texs, tex = v.tex, tex_w = v.tex_w, tex_h = v.tex_h,
        v = v, page = R.page, total = R.total,
        txt_line_height = txt_line_height,
        chrome = chrome,
        header = header,
        wordmarks = function(idx)
            -- 双栏：右页是同一文档的下一页（双语时右页是译文，不标）
            local ok = idx == R.page
                or (v.p2 and not v.bil and idx == R.page + 1)
            if not ok then return nil end
            return wmark:marks(idx, wm_sig)
        end,
    })
end

local function cycle(list, value, delta)
    local idx = 1
    for i, v in ipairs(list) do
        if v == value then idx = i end
    end
    idx = ((idx - 1 + delta) % #list) + 1
    return list[idx]
end

local function apply_settings() return settingsctl:apply() end

st = require("ui.settings").new({
    v = v, sdl = sdl, ttf = ttf, panel = panel, ren = ren, S = S,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_settings = function() return settings end,
    get_list_layout = function() return toc.top, toc.line_h end,
    close_others = function() toc:close(); bm:close() end,
    apply = function() apply_settings() end,
})

wordbox = require("ui.wordbox").new({
    v = v, sdl = sdl, ttf = ttf, ren = ren, S = S, ffi = ffi,
    -- v 是视图状态表（没有 book/page），书名页号得问 reader 实例 R
    get_reader = function() return R end,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    utf8_chars = utf8_chars,
    show_toast = function(text, secs) v.show_toast(text, secs) end,
})

-- 英文词标注（红色下划线）：判定 + 缓存，绘制在 ui/content.lua
wmark = require("ui.word_mark").new({
    rd = rd,
    get_reader = function() return R end,
    get_settings = function() return settings end,
})

rev = require("ui.review").new({
    v = v, sdl = sdl, ttf = ttf, ffi = ffi, ren = ren, S = S,
    utf8_chars = utf8_chars,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_reader = function() return R end,
    show_toast = function(text, secs) v.show_toast(text, secs) end,
    load_page = function(page) v.load_page(page) end,
    open_book = function(path) return v.open_book(path) end,
    close_panels = function() v.close_panels() end,
})

-- 复习面板从词表详情进来时，关闭（返回按钮/Esc）要回到词表详情页
rev.ctx.reopen_home_detail = function() return homeui and homeui:reopen_detail() end

lib = require("ui.bookshelf").new({
    v = v, sdl = sdl, ttf = ttf, panel = panel, ffi = ffi, ren = ren, S = S,
    set_color = set_color, library = library, rd = rd,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_home = function() return home end,
    get_progress = function() return progress end,
    save_state = function() store.save_state(state_file, progress) end,
    save_progress = function() v.save_progress() end,
    close_book = function() close_book() end,
    open_book = function(path, start) return v.open_book(path, start) end,
    close_others = function() toc:close(); bm:close(); st:close() end,
    open_settings = function() st:show() end,
    choose_book = function() v.choose_book() end,
    quit = function() running = false end,
})

homeui = require("ui.home").new({
    v = v, sdl = sdl, ttf = ttf, panel = panel, ffi = ffi, ren = ren, S = S,
    set_color = set_color, lib = lib,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    utf8_chars = utf8_chars,
    save_progress = function() v.save_progress() end,
    close_book = function() close_book() end,
    open_book = function(path, start) return v.open_book(path, start) end,
    close_panels = function() v.close_panels() end,
    choose_book = function() v.choose_book() end,
    open_settings = function() st:show() end,
    show_toast = function(text, secs) v.show_toast(text, secs) end,
    start_review = function(deck) rev:show(true, deck, { from_home = true }) end,
    quit = function() running = false end,
})
lib.home = homeui

settingsctl = require("ui.settings_apply").new({
    v = v, settings = settings, ttf = ttf, S = S,
    font_regular = font_regular, themes = THEMES,
    get_reader = function() return R end,
    get_body_size = function() return body_size end,
    set_body_size = function(n) body_size = n end,
    get_font_body = function() return f_body end,
    set_font_body = function(f) f_body = f end,
    get_font_page = function() return f_page end,
    get_theme = function() return theme end,
    set_theme = function(t) theme = t end,
    rebuild_header = function() rebuild_header_actions() end,
    save_settings = function() store.save_settings(settings_file, settings) end,
    get_st = function() return st end,
    get_lib = function() return lib end,
    get_wordbox = function() return wordbox end,
})

browser = require("ui.browser").new({
    v = v, rd = rd, sdl = sdl, ttf = ttf, panel = panel, ffi = ffi, ren = ren, S = S,
    get_theme = function() return theme end,
    get_wh = function() return W, H end,
    get_fonts = function() return f_body, f_title, f_page end,
    get_home = function() return home end,
    get_book = function() return R.book end,
    get_last_dir = function() return v.last_browse_dir end,
    set_last_dir = function(d) v.last_browse_dir = d end,
    open_book = function(path, start) return v.open_book(path, start) end,
    close_others = function() toc:close(); bm:close(); st:close() end,
    close_library = function() if lib.open then lib:close() end end,
    mark_dirty = function() v.dirty = true end,
})
v.open_browser = function(start) browser:show(start) end

local filedialog = require("ui.file_dialog").new({
    v = v, home = home,
    open_browser = function() v.open_browser() end,
    open_book = function(path, start) return v.open_book(path, start) end,
    show_toast = function(text, secs) v.show_toast(text, secs) end,
    now = function() return v.now() end,
})
v.choose_book = function() filedialog:choose() end

local nav = require("ui.nav").new({
    v = v, settings = settings, S = S,
    get_reader = function() return R end,
    get_w = function() return W end,
    apply_settings = function() apply_settings() end,
    rebuild_header = function() rebuild_header_actions() end,
    cycle = cycle, theme_order = THEME_ORDER,
    lib = lib, toc = toc, bm = bm, st = st, browser = browser,
})
local function turn(delta) return nav:turn(delta) end
v.scroll_by = function(dy) return nav:scroll(dy) end
v.set_zoom = function(z) return nav:zoom(z) end
v.pan = function(dx) return nav:pan(dx) end
local function toggle_dual() nav:toggle_dual() end

-- 双语并排：左栏原文不动，右栏换成当前页段的译文。
-- on = true/false 显式设置，nil 则取反。
-- 补译排进队列，由主循环每次译一段（见 bil_tick）：
-- 一次译 8 段要几秒，直接在双击回调里同步翻会把界面钉住。
local bil_queue, bil_next = nil, 0

local function bil_ctx()
    return { v = v, rd = rd, settings = settings,
             get_reader = function() return R end,
             get_page_text = render.ctx.get_page_text }
end

-- 只把「还不在缓存里」的段落排进队列；已缓存的当场就能画出来。
local function bil_queue_rebuild(page)
    bil_queue = nil
    if not bil.available() then return end
    local paras = bil.page_paras(bil_ctx(), page)
    if #paras == 0 then return end
    local have = bil.translate(paras, { cached_only = true })
    local todo = {}
    for i = 1, #paras do
        if not have[i] then todo[#todo + 1] = paras[i] end
    end
    if #todo == 0 then return end
    bil_queue = { page = page, todo = todo, total = #paras, done = #paras - #todo }
    bil_next = v.now() + 0.05
end

-- 异步批次的落点：等 HTTP 回来时上一批已经过期（换页/关双语）就丢弃
local bil_api = nil

local function bil_tick()
    if not v.bil then bil_queue, bil_api = nil, nil; return end
    local page = R.page
    if bil_queue and bil_queue.page ~= page then bil_queue, bil_api = nil, nil end
    if not bil_queue then
        if not R.book then return end
        bil_queue_rebuild(page)
        if not bil_queue then return end
    end

    -- HTTP 后端：整页一次提交，之后每帧只 poll，不阻塞主循环
    -- bil_queue.api：本机优先模式下本机这段没译出来，剩下的一起转给在线
    if bil.api_mode() or bil_queue.api then
        if not bil_api then
            local rc = bil.submit_async(bil_queue.todo)
            if rc ~= 0 then
                if rc == -2 then
                    v.show_toast("API 后端未就绪：设置里填 API 地址和 Key", 4)
                    bil_queue = nil
                end
                return
            end
            bil_api = { page = page, list = bil_queue.todo }
            return
        end
        local arr, err = bil.poll_async()
        if arr == nil and err == nil then return end -- 还在跑
        local cur = bil_api
        bil_api = nil
        if err then
            v.show_toast("翻译失败：" .. tostring(err):sub(1, 60), 4)
            bil_queue = nil
            v.dirty = true
            return
        end
        bil.cache_put(cur.list, arr)
        bil_queue.done = bil_queue.total
        bil_queue = nil
        if R.page == page then
            v.load_page(page)
            v.dirty = true
        end
        v.show_toast(string.format("译好了 %d 段", #cur.list), 2)
        return
    end

    local now = v.now()
    if now < bil_next then return end
    local item = table.remove(bil_queue.todo, 1)
    if not item then bil_queue = nil; return end
    -- no_fallback：逐段循环里不许同步等 HTTP，否则一段卡 90 秒
    bil.translate({ item }, { no_fallback = true })
    -- 本机这段没译出来（模型忙/输出空）：剩下的整批交给在线后端异步跑
    local have = bil.translate({ item }, { cached_only = true })
    if not have[1] then
        if bil.api_ready() then
            table.insert(bil_queue.todo, 1, item)
            bil_queue.api = true
            v.show_toast("本机译不出，剩下的改用在线 API", 3)
            return
        end
    end
    bil_queue.done = bil_queue.done + 1
    -- 每译好一段重排一次右栏，肉眼能看到译文一段段长出来
    v.load_page(page)
    v.dirty = true
    if #bil_queue.todo == 0 then
        v.show_toast(string.format("译文 %d/%d 段", bil_queue.done, bil_queue.total), 2)
        bil_queue = nil
    else
        bil_next = now + 0.2
    end
end
v.bil_tick = bil_tick

local function toggle_bil(on)
    local want = (on == nil) and (not v.bil) or (on and true or false)
    local restore_page
    if want and not bil.available() then
        v.show_toast(bil.api_mode() and "双语需要翻译后端：设置里填 API 地址和 Key"
            or "双语需要翻译后端：本机模型未就绪（或改用在线 API）", 6)
        v.dirty = true
        return v.bil
    end
    if want and not v.bil then
        v.bil_prev_dual = v.dual
        v.bil_page = R.page      -- 记下单栏的页码，退出双语时回到同一处
        -- 双语从单栏起步：先关掉双栏（双页）语义，再叠一层译文。
        -- 双页那两个位子是「原文左页 + 原文右页」，和双语的「原文 + 译文」
        -- 是两回事，混在一起页码和翻页步进都会错乱。
        v.dual = false
        v.bil = true
        bil_queue = nil          -- 交给主循环补译，双击不阻塞
    elseif not want then
        v.bil = false
        v.dual = false          -- 退出双语回到单栏（不还原进入前的双页状态）
        bil_queue = nil
        restore_page = v.bil_page   -- 见下面：必须等重排成单栏之后再跳
    end
    v.p2_label = v.bil and "译" or nil
    v.sy = 0
    v.pending_layout = v.reflow
    pcall(rebuild_header_actions)
    if R.book then v.load_page(R.page) end
    -- 双语期间原文按半幅重排，页码空间不同（488 页 <-> 756 页）。退出双语必须
    -- 等 load_page 把它排回单栏之后再跳，否则 goto 会按旧的半幅页码算，
    -- 落到完全不同的地方（实测 90 -> 58）。
    if restore_page and R.book then
        remote:call("reader.goto", { page = restore_page })
        R.page = restore_page
        v.load_page(restore_page)
    end
    v.refresh_text()
    v.dirty = true
    return v.bil
end
v.toggle_bil = toggle_bil
local function toggle_eye() nav:toggle_eye() end
local function go_back(allow_window) return nav:go_back(allow_window) end

local winmod = require("ui.window").new({
    v = v, sdl = sdl, win = win, lib = lib, S = S,
    get_reader = function() return R end,
    get_w = function() return W end,
    get_h = function() return H end,
    set_wh = function(w, h) W, H = w, h end,
    sync_scale = function() sync_scale() end,
    rebuild_header = function() rebuild_header_actions() end,
})
v.toggle_fs = function() return winmod:toggle_fs() end
v.toggle_max = function() return winmod:toggle_max() end
v.ensure_content_size = function() return winmod:ensure_content_size() end
local function apply_resize(nw, nh) return winmod:apply_resize(nw, nh) end

v.close_panels = function()
    if wordbox.open then wordbox:close() end
    if rev.open then rev:close() end
    if toc.open then toc:close() end
    if bm.open then bm:close() end
    if st.open then st:close() end
    if browser.open then browser:close() end
    if lib.open then
        lib:close()
    end
    if homeui.open then
        homeui:close()
    end
end

-- 当前最上层界面：给自动化 state 用的 panel 字段（顺序与渲染一致）
local function current_panel()
    return renderer.kind({
        browser = browser.open,
        toc = toc.open,
        bookmarks = bm.open,
        settings = st.open,
        library = lib.open,
        review = rev.open,
        home = homeui.open,
    })
end

local function render_frame()
    local kind = current_panel()
    renderer.draw(kind, {
        browser = function() browser:draw() end,
        toc = function() toc:draw() end,
        bookmarks = function() bm:draw() end,
        settings = function() st:draw() end,
        library = function() lib:draw() end,
        review = function() rev:draw() end,
        home = function() homeui:draw() end,
        content = draw_page,
    })
    if wordbox.open then wordbox:draw() end
    render:draw_preview(ren)
    toast:draw()
end

local function draw()
    render_frame()
    sdl.render_present(ren)
end

if v.startup_sync and shot == "" then
    v.pending_initial = { book = initial_book, page = initial_page }
elseif initial_book ~= "" then
    local ok, err = v.open_book(initial_book, initial_page)
    if not ok then error("open failed: " .. tostring(err)) end
else
    homeui:show()
end

local screenshot = require("ui.screenshot").new({
    v = v, rd = rd, sdl = sdl, ren = ren, S = S, settings = settings,
    get_w = function() return W end,
    get_h = function() return H end,
    get_page = function() return R.page end,
    get_tex = function() return v.tex, v.tex_w end,
    get_is_txt = function() return R.is_txt end,
    get_doc = function() return R.doc end,
    get_book = function() return R.book end,
    get_theme = function() return theme end,
    invert_rgba = function(pixels, w, h, stride) invert_rgba(pixels, w, h, stride) end,
    -- 截图走「重渲染 + 拼像素」，英文词标注得自己画进缓冲
    paint_marks = function(pixels, w, h, stride, idx)
        wmark:paint_rgba(pixels, w, h, stride, idx,
            tostring(v.content_sig_value) .. ":" .. tostring(settings.theme))
    end,
    draw = function() draw() end,
    show_toast = function(text, secs) v.show_toast(text, secs) end,
})
local pagemd = require("ui.page_md").new({
    v = v, rd = rd, S = S, settings = settings, reader = R,
    get_page = function() return R.page end,
    get_total = function() return R.total end,
    get_is_txt = function() return R.is_txt end,
    get_pages = function() return R.pages end,
    get_doc = function() return R.doc end,
    get_book = function() return R.book end,
    show_toast = function(text, secs) v.show_toast(text, secs) end,
})
v.markdown_path = function() return pagemd:path() end
v.save_page_markdown = function(path) return pagemd:take(path) end

v.snapshot_path = function() return screenshot:path() end
v.save_content_snapshot = function(path) return screenshot:save_content(path) end
v.take_snapshot = function() return screenshot:take() end

local input = require("ui.input").new({
    v = v, sdl = sdl, rd = rd, S = S, header = header,
    browser = browser, toc = toc, bm = bm, st = st, lib = lib,
    wordbox = wordbox, rev = rev, home = homeui,
    settings = settings,
    apply_settings = function() apply_settings() end,
    get_page = function() return R.page end,
    get_tex_h = function() return v.tex_h end,
    get_is_txt = function() return R.is_txt end,
    get_doc = function() return R.doc end,
    get_w = function() return W end,
    get_h = function() return H end,
    turn = function(n) turn(n) end,
    go_back = function(allow) go_back(allow) end,
    toggle_dual = function() toggle_dual() end,
    toggle_bil = function(on) return toggle_bil(on) end,
    toggle_eye = function() toggle_eye() end,
    choose_book = function() v.choose_book() end,
    take_snapshot = function() v.take_snapshot() end,
    save_page_markdown = function(path) return v.save_page_markdown(path) end,
    show_image = function(page, img)
        if render:preview(page, img) then
            v.show_toast("滚轮缩放 · 拖动平移 · Esc/右键关闭", 3)
        end
    end,
    close_preview = function() render:close_preview() end,
    preview_zoom = function(d) render:preview_zoom(d) end,
    preview_pan = function(dx, dy) render:preview_pan(dx, dy) end,
    preview_reset = function() render:preview_reset() end,
    quit = function() running = false end,
})

remote = require("ui.remote").new({
    v = v, rd = rd, settings = settings, lib = lib, toc = toc, bm = bm, st = st,
    rev = rev, home = homeui, reader = R,
    get_page = function() return R.page end,
    get_total = function() return R.total end,
    get_book = function() return R.book end,
    get_is_txt = function() return R.is_txt end,
    get_pages = function() return R.pages end,
    get_doc = function() return R.doc end,
    get_w = function() return W end,
    get_h = function() return H end,
    validate_theme = function(t) return THEMES[t] ~= nil end,
    turn = function(n) turn(n) end,
    toggle_dual = function() toggle_dual() end,
    toggle_eye = function() toggle_eye() end,
    close_book = function() close_book() end,
    open_book = function(path, pg) return v.open_book(path, pg) end,
    apply_settings = function() apply_settings() end,
    draw = function() draw() end,
    capture = function(path)
        render_frame()
        local ok = sdl.capture(ren, W, H, path, rd)
        sdl.render_present(ren)
        return ok
    end,
    quit = function() running = false end,
    get_panel = function() return current_panel() end,
})

-- 双语语义入口（不动 lua/ui/remote.lua：那是和盒子端共用的一条链路）
local function pair_state()
    return { ok = true, on = v.bil and true or false,
             target = bil.target, backend = bil.available() }
end
local orig_call = remote.call
remote.call = function(self, fn, args)
    if fn == "pair.toggle" then
        toggle_bil(args and args.on)
        return pair_state()
    elseif fn == "pair.state" then
        return pair_state()
    elseif fn == "pair.translate" then
        local n = (args and args.page) or R.page
        local r = bil.translate_page({ v = v, rd = rd, settings = settings,
                                       get_reader = function() return R end,
                                       get_page_text = render.ctx.get_page_text },
                                     n, args and args.count)
        if v.bil then v.load_page(R.page) end
        return { ok = true, done = r.done, total = r.total, miss = r.miss }
    end
    return orig_call(self, fn, args)
end

local orig_click = remote.click
remote.click = function(self, id)
    if id == "app.bil" then
        toggle_bil(nil)
        return { ok = true, on = v.bil and true or false }
    end
    return orig_click(self, id)
end

-- 词库语义入口（P0-4）：vocab.stats / lookup / search / coverage / attach / memo.*
-- 惰性 require + 惰性 mmap，启动不付代价；vocab.coverage 不给 text 时自动取当前页正文。
local orig_call_vocab = remote.call
remote.call = function(self, fn, args)
    if type(fn) == "string" and fn:sub(1, 6) == "vocab." then
        local okr, API = pcall(require, "core.vocab_api")
        if not okr then
            okr, API = pcall(require, "vocab_api")
        end
        if not okr then
            return { ok = false, error = "vocab_api unavailable: " .. tostring(API) }
        end
        local op = fn:sub(7):gsub("[%.%-]", "_")   -- vocab.memo.add → memo_add
        local h = API[op]
        if not h then
            return { ok = false, error = "unknown vocab fn: " .. fn }
        end
        local a = type(args) == "table" and args or {}
        -- 覆盖率：允许 {page=N} 指定页，省略 text 时由这里补齐正文
        if op == "coverage" and not a.text then
            local targs = {}
            if a.page then targs.page = a.page end
            local t = orig_call_vocab(self, "reader.text", targs)
            if not t or not t.ok then
                return { ok = false, error = "no page text available" }
            end
            a = {}
            for k, x in pairs(type(args) == "table" and args or {}) do a[k] = x end
            a.text = t.text or ""
            a.text_page = t.page
        end
        local okc, r = pcall(h, a)
        if not okc then
            return { ok = false, error = tostring(r) }
        end
        return r
    end
    return orig_call_vocab(self, fn, args)
end

local server = nil
if shot == "" then
    local sock = os.getenv("READER_AUTOMATION_SOCK")
        or "/tmp/native-reader-automation.sock"
    local ok_srv, s = pcall(automation.start, sock, {
        actions = function() return remote:actions() end,
        state = function() return remote:state() end,
        click = function(id)
            local r = remote:click(id)
            v.dirty = true
            return r
        end,
        call = function(fn, args)
            local r = remote:call(fn, args)
            v.dirty = true
            return r
        end,
    })
    if ok_srv then
        server = s
        print("[reader] automation: " .. sock)
    else
        io.stderr:write("[reader] automation disabled: " .. tostring(s) .. "\n")
    end
end

local function cleanup()
    if server then server:stop(); server = nil end
    if browser.open then browser:close() end
    close_book()
    if lib.open then lib:destroy() end
    if homeui then homeui:destroy() end
    header:destroy()
    toast:clear()
    local seen = {}
    for _, f in ipairs({ f_title, f_page, f_body }) do
        if f and not seen[f] then
            seen[f] = true
            ttf.close(f)
        end
    end
    local wx, wy = sdl.get_window_position(win)
    if v.fs or v.max then
        wx, wy = v.win_x, v.win_y
    end
    local sw, sh = v.win_w, v.win_h
    -- 存之前也夹一遍可用区：最大化/全屏时 v.win_x/y 可能是上次的位置（甚至负值），
    -- 存出去下次恢复就会把标题栏顶到屏幕外。
    if sdl.get_display_usable_bounds and not kmsdrm then
        local ux, uy, uw, uh = sdl.get_display_usable_bounds()
        if uw and uh and uw > 0 and uh > 0 then
            if wx then
                wx = math.max(ux, math.min(math.floor(wx), ux + uw - 16))
            end
            if wy then
                wy = math.max(uy + 28, math.min(math.floor(wy), uy + uh - 48))
            end
            if sw then sw = math.min(sw, uw) end
            if sh then sh = math.min(sh, uh) end
        end
    end
    store.save_window(window_file, {
        w = sw, h = sh, x = wx, y = wy,
        max = v.max and 1 or 0, full = v.fs and 1 or 0,
    })
    ttf.quit()
    sdl.destroy_renderer(ren)
    sdl.destroy_window(win)
    sdl.free_cursor(v.cursor_hand); v.cursor_hand = nil
    sdl.free_cursor(v.cursor_arrow); v.cursor_arrow = nil
    sdl.quit()
end

if shot ~= "" then
    for _ = 1, math.max(1, frames) do
        draw()
        sdl.delay(16)
    end
    if sdl.capture(ren, W, H, shot, rd) then
        print("screenshot: " .. shot)
    else
        io.stderr:write("screenshot failed\n")
    end
    cleanup()
    os.exit(0)
end

local loop = require("ui.loop").new({
    sdl = sdl, ffi = ffi, v = v,
    input = input, filedialog = filedialog, toast = toast, lib = lib, home = homeui,
    bil_tick = function() return bil_tick() end,
    get_reader = function() return R end,
    is_running = function() return running end,
    get_server = function() return server end,
    set_wh = function(w, h) W, H = w, h end,
    rebuild_header = function() rebuild_header_actions() end,
    open_book = function(path, page) return v.open_book(path, page) end,
    load_page = function(n, k) return v.load_page(n, k) end,
    refresh_text = function() v.refresh_text() end,
    apply_resize = function(nw, nh) return apply_resize(nw, nh) end,
    save_state = function() store.save_state(state_file, progress) end,
    draw = function() draw() end,
})
-- 首帧先画好，再显示窗口（避免打开瞬间窗口里露出桌面）
if reveal_later then
    draw()
    sdl.show_window(win)
    if v.max then sdl.maximize_window(win) end
    if v.fs then sdl.set_window_fullscreen(win, true) end
    sdl.raise_window(win)
    v.dirty = true
end
loop:run()
cleanup()
