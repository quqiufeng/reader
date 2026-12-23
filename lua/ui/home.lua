-- 启动首页：上半 = 阅读历史，下半 = 单词库封面（最难前 10 + 更多）
-- 更多 → 全部词表分页；点卡片 → 词表详情（难度/词数/学习进度/开始学习）
local list = require("ui.list")
local txt = require("ui.txt")

-- 辞典封面模板（core/vocab_card.lua）+ libpng 解码（ffi/png.lua）。
-- 首页/更多页画小图（420x580），详情页画大图（840x1168）；
-- 模板/解码任一步不可用时回落程序化绘制。
local ok_png, png = pcall(require, "ffi.png")
if not ok_png then png = nil end
local vcard
local function card_mod()
    if vcard ~= nil then return vcard or nil end
    local ok, m = pcall(require, "core.vocab_card")
    if not ok then ok, m = pcall(require, "vocab_card") end
    vcard = ok and m or false
    return vcard or nil
end
local COVER_CACHE_MAX = 48   -- LRU 上限（纹理 ≈1 MB/张）
local hint_done = false
local function ensure_linear(ctx)
    if hint_done then return end
    hint_done = true
    if ctx.sdl.set_hint then ctx.sdl.set_hint("SDL_RENDER_SCALE_QUALITY", "1") end
end

local M = {}
M.__index = M

local function px(n, s) return math.floor(n * s + 0.5) end

local function hex(h)
    return { math.floor(h / 65536) % 256, math.floor(h / 256) % 256, h % 256, 255 }
end

local NS_COLOR = {
    ["其他（更多）"] = 0x4f5b7a, ["新世纪英专"] = 0x7d4a5c, ["考研"] = 0x2f6f6b,
    ["专八"] = 0x64468a, ["托福"] = 0x8a6234, ["大学英语"] = 0x3a6485,
    ["高考"] = 0x2f7a4c, ["雅思"] = 0x8a4242, ["新概念英语"] = 0x46788a,
    ["商务英语"] = 0x6b6440, ["四级"] = 0x3a4f8a, ["考博"] = 0x8a5634,
    ["六级"] = 0x46634a, ["专四"] = 0x7a4665, ["扇贝英语（IT）"] = 0x356b6b,
    ["全国各大教材版本中小学同步"] = 0x8a7a42, ["国际英语"] = 0x54478a,
    ["研究生"] = 0x46635a, ["中考"] = 0x6b5638,
}
local FALLBACK = hex(0x4a5568)

local function ns_color(ns) return hex(NS_COLOR[ns] or 0x4a5568) end

local api_cache
local function api()
    if api_cache ~= nil then return api_cache or nil end
    local ok, m = pcall(require, "core.vocab_api")
    if not ok then ok, m = pcall(require, "vocab_api") end
    api_cache = ok and m or false
    return api_cache or nil
end

function M.new(ctx)
    return setmetatable({
        ctx = ctx, open = false, mode = "home",
        books = {}, book_sel = 1, book_first = 1,
        decks = {}, deck_total = 0, deck_page = 1, deck_pages = 1,
        page_items = {}, per = 12,
        texts = {}, rects = {}, hits = {}, images = {},
        covers = {}, cover_order = {},
    }, M)
end

function M:clear()
    local sdl = self.ctx.sdl
    for _, t in ipairs(self.texts) do
        if t.tex then sdl.destroy_texture(t.tex) end
    end
    for _, k in ipairs({ "title", "count" }) do
        local tex = self[k .. "_tex"]
        if tex then sdl.destroy_texture(tex); self[k .. "_tex"] = nil end
    end
    self.texts, self.rects, self.hits, self.images = {}, {}, {}, {}
end

function M:destroy()
    self:clear()
    local sdl = self.ctx.sdl
    for _, e in pairs(self.covers) do
        if e.tex then sdl.destroy_texture(e.tex) end
    end
    self.covers, self.cover_order = {}, {}
    self.books, self.decks, self.page_items, self.detail = {}, {}, {}, nil
    self.open = false
end

function M:add_text(text, font, color, x, y)
    if not text or text == "" then return 0, 0 end
    local tex, w, h = self.ctx.v.make_text(text, font, color)
    if not tex then return 0, 0 end
    self.texts[#self.texts + 1] = { tex = tex, w = w, h = h, x = x, y = y }
    return w, h
end

function M:add_rect(x, y, w, h, color)
    self.rects[#self.rects + 1] = { x = x, y = y, w = w, h = h, color = color }
end

function M:add_hit(x, y, w, h, action, arg)
    self.hits[#self.hits + 1] = { x = x, y = y, w = w, h = h, action = action, arg = arg }
end

function M:set_title(title, count)
    local ctx = self.ctx
    local f_body, f_title, f_page = ctx.get_fonts()
    local theme = ctx.get_theme()
    if self.title_tex then ctx.sdl.destroy_texture(self.title_tex) end
    if self.count_tex then ctx.sdl.destroy_texture(self.count_tex) end
    self.title_tex, self.title_w, self.title_h = ctx.v.make_text(title, f_title, theme.ink)
    if count then
        self.count_tex, self.count_w, self.count_h = ctx.v.make_text(count, f_page, theme.muted)
    else
        self.count_tex, self.count_w, self.count_h = nil, 0, 0
    end
end

-- 截断到 maxw（按字符，带省略号）
function M:fit(text, font, maxw)
    local ctx = self.ctx
    text = tostring(text or "")
    if ctx.ttf.size(font, text) <= maxw then return text end
    local out = ""
    for ch in ctx.utf8_chars(text) do
        if ctx.ttf.size(font, out .. ch .. "…") > maxw then break end
        out = out .. ch
    end
    return out .. "…"
end

-- 取词表封面 PNG 的 SDL 纹理（LRU 缓存）。
-- 文件不存在就现画一张（模板出图 ≈50 ms/张，落盘后下次直接复用）。
function M:cover_tex(name, size, it)
    local ctx = self.ctx
    local W = card_mod()
    if not W then return nil end
    local path = W.cover_path(name, size)
    local e = self.covers[path]
    if e then return e end
    local okf = io.open(path, "rb")
    if okf then okf:close()
    else
        local r = W.ensure_cover(name, size, { ns = it and it.ns, score = it and it.score,
                                               words = it and it.words, kind = it and it.kind })
        if not (r and r.ok) then return nil end
    end
    if not (png and png.to_texture) then return nil end
    ensure_linear(ctx)
    local t, err = png.to_texture(ctx.sdl, ctx.ren, path)
    if not t then
        print("cover load failed: " .. tostring(err) .. " " .. tostring(path))
        return nil
    end
    e = { tex = t.tex, w = t.w, h = t.h, pixels = t.pixels, path = path }
    self.covers[path] = e
    self.cover_order[#self.cover_order + 1] = path
    -- LRU 淘汰（不淘汰当前帧引用的）
    while #self.cover_order > COVER_CACHE_MAX do
        local old = table.remove(self.cover_order, 1)
        local oe = self.covers[old]
        if oe and not oe.used then
            if oe.tex then ctx.sdl.destroy_texture(oe.tex) end
            self.covers[old] = nil
        else
            self.cover_order[#self.cover_order + 1] = old
            break
        end
    end
    return e
end

-- 按比例把封面图填进 (x,y,w,h)（只缩不放，居中）
function M:draw_cover(name, it, x, y, w, h, theme, size)
    size = (size == "small") and "small" or "large"
    for _, e in pairs(self.covers) do e.used = false end
    local e = self:cover_tex(name, size, it)
    if not e then
        self:draw_card(it, x, y, w, h, theme)
        return false
    end
    e.used = true
    local k = math.min(w / e.w, h / e.h)
    local dw, dh = math.floor(e.w * k), math.floor(e.h * k)
    local dx = x + math.floor((w - dw) / 2)
    local dy = y + math.floor((h - dh) / 2)
    self.images[#self.images + 1] = { tex = e.tex, x = dx, y = dy, w = dw, h = dh }
    return true
end

-- 词表封面（程序化：科目色块 + 书脊 + 折行标题 + 难度/词数）
function M:draw_card(it, x, y, w, h, theme)
    local ctx, s = self.ctx, self.ctx.v.ui_scale
    local _, _, f_page = ctx.get_fonts()
    local col = ns_color(it.ns)
    local spine = { math.floor(col[1] * 0.65), math.floor(col[2] * 0.65),
                    math.floor(col[3] * 0.65), 255 }
    self:add_rect(x, y, w, h, col)
    self:add_rect(x, y, px(9, s), h, spine)
    self:add_rect(x, y + h - 1, w, 1, theme.line)
    self:add_rect(x, y, w, px(3, s), { 255, 255, 255, 40 })
    local white = { 246, 246, 246, 255 }
    local soft = { 225, 228, 235, 255 }
    local pad = px(16, s)
    local tx, tw = x + pad + px(4, s), w - pad * 2 - px(4, s)
    local lines = txt.wrap_line(it.name or "", tw, ctx.ttf, f_page, ctx.utf8_chars)
    local ty = y + px(12, s)
    for i = 1, math.min(#lines, 4) do
        local _, hh = self:add_text(lines[i], f_page, white, tx, ty)
        ty = ty + hh + px(2, s)
    end
    local one = string.format("%.1f", tonumber(it.score) or 0)
    _, _ = self:add_text("难度 " .. one, f_page, soft, tx, y + h - px(26, s) - px(18, s))
    self:add_text(string.format("%d 词", tonumber(it.words) or 0), f_page, soft, tx,
        y + h - px(18, s) - px(8, s))
end

-- 扫描阅读历史（复用书库扫描，按 updated 降序）
function M:scan_books()
    local ctx = self.ctx
    local lib = ctx.lib
    if lib then
        lib:scan()
        self.books = lib.items or {}
    else
        self.books = {}
    end
end

function M:load_decks()
    local A = api()
    if not A then self.decks, self.deck_total = {}, 0; return end
    local ok, r = pcall(A.decks, { per = 10, page = 1 })
    if ok and r and r.ok then
        self.decks, self.deck_total = r.items or {}, r.total or 0
    else
        self.decks, self.deck_total = {}, 0
    end
end

function M:load_page(page)
    local A = api()
    if not A then return end
    local ok, r = pcall(A.decks, { per = self.per, page = page })
    if ok and r and r.ok then
        self.page_items = r.items or {}
        self.deck_page, self.deck_pages = r.page or 1, r.pages or 1
        self.deck_total = r.total or self.deck_total
    end
end

function M:show()
    local ctx = self.ctx
    ctx.close_panels()
    ctx.save_progress()
    ctx.close_book()
    self.mode = "home"
    self.open = true
    self.book_sel, self.book_first = 1, 1
    self.detail = nil
    self:scan_books()
    self:load_decks()
    self:rebuild()
    if ctx.sdl.stop_text_input then ctx.sdl.stop_text_input() end
end

function M:close()
    self:clear()
    self.open = false
end

function M:back_to_home()
    self.mode = "home"
    self:rebuild()
end

function M:open_more()
    self.mode = "more"
    self:load_page(1)
    self:rebuild()
end

function M:open_detail(name)
    local A = api()
    local d
    if A then
        local ok, r = pcall(A.deck_detail, { name = name })
        if ok and r and r.ok then d = r else print("deck_detail failed: " .. tostring(ok) .. " " .. tostring(r and (r.error or r.ok))) end
    end
    if not d then
        self.ctx.show_toast("词表读取失败", 2)
        return
    end
    self.detail = d
    self.mode = "detail"
    self:rebuild()
end

function M:start_study(name)
    local ctx = self.ctx
    name = name or (self.detail and self.detail.name)
    if not name then return end
    self.return_deck = name
    self:clear()
    self.open = false
    if ctx.start_review then ctx.start_review(name) end
end

-- 从复习面板返回：重新打开刚才那份词表的详情页
function M:reopen_detail()
    local name = self.return_deck
    if not name then return false end
    self.return_deck = nil
    self.open = true
    -- 重新拉一次 deck_detail，刷新学习进度
    local A = api()
    local d
    if A then
        local ok, r = pcall(A.deck_detail, { name = name })
        if ok and r and r.ok then d = r end
    end
    if not d then
        self.open = true
        self.mode = "detail"
        if self.detail and self.detail.name == name then
            self:rebuild()
            return true
        end
        self.open = false
        return false
    end
    self.detail = d
    self.mode = "detail"
    self:rebuild()
    return true
end

-- ---- 布局 ----

function M:build_home()
    local ctx, s = self.ctx, self.ctx.v.ui_scale
    local W, H = ctx.get_wh()
    local theme = ctx.get_theme()
    local f_body, _, f_page = ctx.get_fonts()
    local pad = px(48, s)
    local inner = W - pad * 2

    for _, b in ipairs(self.books) do
        if b.format == nil then b.format = "BOOK" end
    end

    local mid = math.floor(H * 0.46)
    self:add_rect(px(40, s), mid, W - px(80, s), 1, theme.line)

    -- 上半：阅读历史
    local y = px(112, s)
    self:add_text("阅读历史", f_body, theme.ink, pad, y)
    local hint_r = "更多 ›"
    local hw = ctx.ttf.size(f_page, hint_r)
    self:add_text(hint_r, f_page, theme.muted, W - pad - hw, y + px(4, s))
    self:add_hit(W - pad - hw - px(10, s), y - px(2, s), hw + px(20, s), px(30, s), "bookmore")
    y = y + px(34, s)
    self:add_text("清空历史", f_page, theme.muted, W - pad - hw - px(24, s) -
        ctx.ttf.size(f_page, "清空历史"), y - px(30, s))
    local cw = ctx.ttf.size(f_page, "清空历史")
    self:add_hit(W - pad - hw - px(24, s) - cw - px(8, s), y - px(34, s), cw + px(16, s), px(28, s), "clear")

    self.book_top = y
    self.book_line_h = px(38, s)
    self.book_visible = math.max(1, math.floor((mid - px(10, s) - y) / self.book_line_h))
    local sel, first, last = list.range(#self.books, self.book_sel, self.book_visible)
    self.book_sel, self.book_first = sel, first
    for i = first, last do
        local it = self.books[i]
        local ry = y + (i - first) * self.book_line_h
        if i == sel then
            self:add_rect(px(40, s), ry - px(4, s), W - px(80, s), self.book_line_h, theme.sel)
            self:add_rect(px(40, s), ry - px(4, s), px(4, s), self.book_line_h, theme.ink)
        end
        local label = string.format("%s   %s", it.format or "", it.name or it.path)
        label = self:fit(label, f_page, inner - px(40, s))
        self:add_text(label, f_page, (i == sel) and theme.ink or theme.text, px(56, s), ry)
        self:add_rect(px(40, s), ry + self.book_line_h - 1, W - px(80, s), 1, theme.line)
        self:add_hit(px(40, s), ry - px(4, s), W - px(80, s), self.book_line_h, "book", i)
    end
    if #self.books == 0 then
        self:add_text("暂无阅读历史 · 打开一本书开始阅读", f_page, theme.muted, px(56, s), y)
    end

    -- 下半：单词库
    local sy = mid + px(16, s)
    self:add_text("单词库", f_body, theme.ink, pad, sy)
    local mw, mh = ctx.ttf.size(f_page, "更多 ›")
    self:add_text("更多 ›", f_page, theme.ink, W - pad - mw, sy + px(4, s))
    self:add_hit(W - pad - mw - px(10, s), sy - px(2, s), mw + px(20, s), px(30, s), "more")
    local sub = string.format("最难前 10 · 共 %d 份词表", self.deck_total)
    self:add_text(sub, f_page, theme.muted, pad + ctx.ttf.size(f_body, "单词库") + px(14, s),
        sy + px(4, s))

    local gy = sy + px(36, s)
    local gh = H - px(96, s) - gy
    local cols, rows, gap = 5, 2, px(14, s)
    local cw2 = math.floor((inner - gap * (cols - 1)) / cols)
    local ch2 = math.floor((gh - gap * (rows - 1)) / rows)
    if ch2 > cw2 * 1.5 then ch2 = math.floor(cw2 * 1.5) end
    for i = 1, math.min(#self.decks, cols * rows) do
        local it = self.decks[i]
        local c = (i - 1) % cols
        local r = math.floor((i - 1) / cols)
        local x = pad + c * (cw2 + gap)
        local yy = gy + r * (ch2 + gap)
        self:draw_cover(it.name, it, x, yy, cw2, ch2, theme, "small")
        self:add_hit(x, yy, cw2, ch2, "deck", it.name)
    end
    if #self.decks == 0 then
        self:add_text("词库未挂载（缺少 vocab-data）", f_page, theme.muted, px(56, s), gy)
    end
end

function M:build_more()
    local ctx, s = self.ctx, self.ctx.v.ui_scale
    local W, H = ctx.get_wh()
    local theme = ctx.get_theme()
    local f_body, _, f_page = ctx.get_fonts()
    local pad = px(48, s)
    local inner = W - pad * 2

    local gy = px(116, s)
    local gh = H - px(140, s) - gy
    local cols, rows, gap = 4, 3, px(16, s)
    local cw = math.floor((inner - gap * (cols - 1)) / cols)
    local ch = math.floor((gh - gap * (rows - 1)) / rows)
    if ch > cw * 1.45 then ch = math.floor(cw * 1.45) end
    for i = 1, math.min(#self.page_items, cols * rows) do
        local it = self.page_items[i]
        local c = (i - 1) % cols
        local r = math.floor((i - 1) / cols)
        local x = pad + c * (cw + gap)
        local yy = gy + r * (ch + gap)
        self:draw_cover(it.name, it, x, yy, cw, ch, theme, "small")
        self:add_hit(x, yy, cw, ch, "deck", it.name)
    end

    -- 页脚：上一页 / 页码 / 下一页
    local fy = H - px(120, s)
    local left, right = "‹ 上一页", "下一页 ›"
    local lw, rw = ctx.ttf.size(f_page, left), ctx.ttf.size(f_page, right)
    local active_prev = self.deck_page > 1
    local active_next = self.deck_page < self.deck_pages
    self:add_text(left, f_page, active_prev and theme.ink or theme.muted, pad, fy)
    self:add_hit(pad - px(8, s), fy - px(6, s), lw + px(16, s), px(30, s), "page", -1)
    self:add_text(right, f_page, active_next and theme.ink or theme.muted, W - pad - rw, fy)
    self:add_hit(W - pad - rw - px(8, s), fy - px(6, s), rw + px(16, s), px(30, s), "page", 1)
    local num = string.format("第 %d / %d 页 · 共 %d 份", self.deck_page, self.deck_pages, self.deck_total)
    local nw = ctx.ttf.size(f_page, num)
    self:add_text(num, f_page, theme.muted, math.floor((W - nw) / 2), fy)
end

function M:build_detail()
    local ctx, s = self.ctx, self.ctx.v.ui_scale
    local W, H = ctx.get_wh()
    local theme = ctx.get_theme()
    local f_body, _, f_page = ctx.get_fonts()
    local d = self.detail
    local pad = px(48, s)
    local top = px(120, s)

    -- 左：封面
    local cov_w = math.floor((W - pad * 2) * 0.34)
    local cov_h = math.min(math.floor(cov_w * 1.40), H - top - px(150, s))
    self:draw_cover(d.name, { name = d.name, ns = d.ns, score = d.score, words = d.words },
        pad, top, cov_w, cov_h, theme, "large")

    -- 右：信息
    local x0 = pad + cov_w + px(36, s)
    local tw = W - pad - x0
    local y = top
    local lines = txt.wrap_line(d.name or "", tw, ctx.ttf, f_body, ctx.utf8_chars)
    for i = 1, math.min(#lines, 3) do
        local _, hh = self:add_text(lines[i], f_body, theme.ink, x0, y)
        y = y + hh + px(4, s)
    end
    y = y + px(10, s)
    local function row(k, v, col)
        local kw = self:add_text(k, f_page, theme.muted, x0, y)
        self:add_text(v, f_page, col or theme.text, x0 + px(90, s), y)
        y = y + px(30, s)
        return kw
    end
    row("难度", string.format("%.2f", tonumber(d.score) or 0))
    row("词数", string.format("%d 词", tonumber(d.words) or 0))
    row("科目", tostring(d.ns or "-"))
    row("类型", tostring(d.kind or "-"))
    row("排名", string.format("第 %d 难 / 共 %d 份", tonumber(d.rank) or 0, tonumber(d.rank_total) or 0))

    y = y + px(6, s)
    self:add_text("学习进度", f_page, theme.muted, x0, y)
    y = y + px(26, s)
    local bar_w, bar_h = tw, px(12, s)
    self:add_rect(x0, y, bar_w, bar_h, theme.line)
    local pct = math.max(0, math.min(100, tonumber(d.percent) or 0))
    if pct > 0 then
        self:add_rect(x0, y, math.floor(bar_w * pct / 100), bar_h, theme.ink)
    end
    y = y + bar_h + px(8, s)
    self:add_text(string.format("已学 %d / %d 词（%d%%）· 到期 %d",
        tonumber(d.learned) or 0, tonumber(d.words) or 0, pct, tonumber(d.due) or 0),
        f_page, theme.text, x0, y)
    y = y + px(34, s)

    -- 开始学习按钮
    local bw, bh = px(200, s), px(52, s)
    self:add_rect(x0, y, bw, bh, theme.sel)
    self:add_rect(x0, y, bw, bh, theme.ink) -- 边框加粗：四边细条
    self:add_rect(x0 + 1, y + 1, bw - 2, bh - 2, theme.sel)
    local lbl = "开始学习 ›"
    local lw, lh = ctx.ttf.size(f_body, lbl)
    self:add_text(lbl, f_body, theme.ink, x0 + math.floor((bw - lw) / 2),
        y + math.floor((bh - lh) / 2))
    self:add_hit(x0, y, bw, bh, "study", d.name)
    self.btn_study = { x = x0, y = y, w = bw, h = bh }
end

function M:rebuild()
    self:clear()
    local ctx = self.ctx
    local W, H = ctx.get_wh()
    local f_body, _, f_page = ctx.get_fonts()
    local theme = ctx.get_theme()
    if self.mode == "home" then
        self:set_title("首页", string.format("%d 本书 · %d 份词表", #self.books, self.deck_total))
        self:build_home()
        local hint = "↑/↓ 选择 · Enter 打开 · 点卡片进入词表 · O 打开新书 · Esc 退出"
        self.hint_tex, self.hint_w, self.hint_h = ctx.v.make_text(hint, f_page, theme.muted)
    elseif self.mode == "more" then
        self:set_title("单词库", string.format("共 %d 份词表 · 第 %d / %d 页",
            self.deck_total, self.deck_page, self.deck_pages))
        self:build_more()
        self.hint_tex, self.hint_w, self.hint_h = ctx.v.make_text(
            "点封面看详情 · 点页脚翻页 · Esc 返回首页", f_page, theme.muted)
    else
        local d = self.detail or {}
        self:set_title("词表详情", string.format("第 %d / %d 难", tonumber(d.rank) or 0,
            tonumber(d.rank_total) or 0))
        self:build_detail()
        self.hint_tex, self.hint_w, self.hint_h = ctx.v.make_text(
            "Enter 开始学习 · Esc 返回", f_page, theme.muted)
    end
    self.ui_w, self.ui_h = W, H
    ctx.v.dirty = true
end

function M:refresh()
    if not self.open then return end
    self:rebuild()
end

function M:draw()
    local ctx, s = self.ctx, self.ctx.v.ui_scale
    local W, H = ctx.get_wh()
    local theme = ctx.get_theme()
    ctx.panel.frame(ctx.ren, W, H, theme, s,
        self.title_tex, self.title_w, self.title_h,
        self.count_tex, self.count_w, self.count_h)
    for _, r in ipairs(self.rects) do
        ctx.set_color(r.color)
        local rc = ctx.ffi.new("SDL_Rect")
        rc.x, rc.y, rc.w, rc.h = r.x, r.y, r.w, r.h
        ctx.sdl.render_fill_rect(ctx.ren, rc)
    end
    for _, im in ipairs(self.images) do
        local rc = ctx.ffi.new("SDL_Rect")
        rc.x, rc.y, rc.w, rc.h = im.x, im.y, im.w, im.h
        ctx.sdl.render_copy(ctx.ren, im.tex, nil, rc)
    end
    for _, t in ipairs(self.texts) do
        local rc = ctx.ffi.new("SDL_Rect")
        rc.x, rc.y, rc.w, rc.h = t.x, t.y, t.w, t.h
        ctx.sdl.render_copy(ctx.ren, t.tex, nil, rc)
    end
    ctx.panel.hint(ctx.ren, H, s, self.hint_tex, self.hint_w, self.hint_h)
end

-- ---- 交互 ----

function M:hit_at(x, y)
    for _, h in ipairs(self.hits) do
        if x >= h.x and x < h.x + h.w and y >= h.y and y < h.y + h.h then return h end
    end
    return nil
end

function M:mouse_down(x, y, button)
    if not self.open then return false end
    if button == 3 then
        if self.mode ~= "home" then self:back_to_home() end
        return true
    end
    if button ~= 1 then return true end
    local h = self:hit_at(x, y)
    if h then self:activate_hit(h) end
    return true
end

function M:activate_hit(h)
    if h.action == "book" then
        self:open_book_item(h.arg)
    elseif h.action == "bookmore" then
        self.ctx.lib:show()
    elseif h.action == "clear" then
        self.ctx.lib:clear_history()
        self:scan_books(); self:rebuild()
    elseif h.action == "more" then
        self:open_more()
    elseif h.action == "deck" then
        self:open_detail(h.arg)
    elseif h.action == "study" then
        self:start_study(h.arg)
    elseif h.action == "page" then
        local p = (self.deck_page or 1) + h.arg
        if p >= 1 and p <= (self.deck_pages or 1) then
            self:load_page(p); self:rebuild()
        end
    end
end

function M:open_book_item(i)
    local it = self.books[i]
    if not it then return end
    local ctx = self.ctx
    self:clear()
    self.open = false
    local ok, err = ctx.open_book(it.path)
    if not ok then
        print("open failed: " .. tostring(err))
        self.ctx.show_toast("打开失败", 2)
        self:show()
    end
end

function M:key(k, mod)
    local ctx = self.ctx
    local sdl = ctx.sdl
    if self.mode == "home" then
        if k == sdl.SDLK_UP then
            if #self.books > 0 then
                self.book_sel = math.max(1, self.book_sel - 1); self:rebuild()
            end
        elseif k == sdl.SDLK_DOWN then
            if #self.books > 0 then
                self.book_sel = math.min(#self.books, self.book_sel + 1); self:rebuild()
            end
        elseif k == sdl.SDLK_RETURN then
            self:open_book_item(self.book_sel)
        elseif k == sdl.SDLK_ESCAPE or k == sdl.SDLK_Q then
            ctx.quit()
        elseif k == sdl.SDLK_O then
            ctx.choose_book()
        elseif k == sdl.SDLK_S then
            ctx.open_settings()
        elseif k == sdl.SDLK_DELETE then
            self.ctx.lib:remove_history(self.book_sel)
            self:scan_books(); self:rebuild()
        elseif k == sdl.SDLK_R then
            if #self.decks > 0 then self:open_detail(self.decks[1].name) end
        end
    elseif self.mode == "more" then
        if k == sdl.SDLK_ESCAPE then self:back_to_home()
        elseif k == sdl.SDLK_LEFT or k == sdl.SDLK_PAGEUP then
            if self.deck_page > 1 then self:load_page(self.deck_page - 1); self:rebuild() end
        elseif k == sdl.SDLK_RIGHT or k == sdl.SDLK_PAGEDOWN then
            if self.deck_page < self.deck_pages then self:load_page(self.deck_page + 1); self:rebuild() end
        elseif k == sdl.SDLK_Q then ctx.quit()
        end
    elseif self.mode == "detail" then
        if k == sdl.SDLK_ESCAPE then self:back_to_home()
        elseif k == sdl.SDLK_RETURN or k == sdl.SDLK_SPACE then
            self:start_study()
        elseif k == sdl.SDLK_Q then ctx.quit()
        end
    end
end

return M
