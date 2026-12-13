-- 查词浮层（P1）：点击正文里的词 → 浮出一张小卡片。
--
-- 卡片只显示词库能给的东西：单词 / 音标 / 词性 + 释义 / 所属科目 / 出现在
-- 多少份词表里。不做输入框、不做翻页，Esc 或点卡片外面关闭。
-- 词库按需 mmap（core.vocab_api 里 getd() 的懒挂载），第一次查词才付代价。
local ffi = require("ffi")
local txt = require("ui.txt")

local M = {}
M.__index = M

local function px(n, s) return math.floor(n * s + 0.5) end

local function api()
    local ok, m = pcall(require, "core.vocab_api")
    if ok then return m end
    ok, m = pcall(require, "vocab_api")
    return ok and m or nil
end

function M.new(ctx)
    return setmetatable({
        ctx = ctx,
        open = false,
        lines = {},          -- { tex, w, h, gap }（gap 画在该行之前）
        word = nil,
        res = nil,
        anchor = nil,        -- { x, y, w, h } 屏幕坐标（已乘 ui_scale）
        x = 0, y = 0, w = 0, h = 0,
    }, M)
end

function M:destroy()
    local sdl = self.ctx.sdl
    for _, t in ipairs(self.lines) do
        if t.tex then sdl.destroy_texture(t.tex) end
    end
    self.lines = {}
end

function M:close()
    self:destroy()
    self.open = false
    self.res, self.word, self.anchor = nil, nil, nil
    if self.ctx.v then self.ctx.v.dirty = true end
end

function M:inside(x, y)
    return self.open and x >= self.x and x <= self.x + self.w
        and y >= self.y and y <= self.y + self.h
end

-- 折行：按卡片内宽把释义切成若干行
local function wrap(text, maxw, ctx, font)
    return txt.wrap_line(text, maxw, ctx.ttf, font, ctx.utf8_chars)
end

function M:build()
    local ctx = self.ctx
    local v, theme = ctx.v, ctx.get_theme()
    local f_body, f_title, f_page = ctx.get_fonts()
    local s = v.ui_scale
    local pad = px(14, s)
    local W, H = ctx.get_wh()
    local cw = math.min(px(470, s), W - px(24, s))
    local inner = cw - pad * 2
    local r = self.res or {}

    local lines = {}
    local function add(text, font, color, gap)
        if not text or text == "" then return end
        local tex, w, h = v.make_text(text, font, color)
        if tex and h then lines[#lines + 1] = { tex = tex, w = w, h = h, gap = gap or 0 } end
    end

    add(r.word or self.word, f_title, theme.ink, 0)
    if r.phon and r.phon ~= "" then add(r.phon, f_page, theme.muted, 3) end

    local def = r.def or ""
    local pos = r.pos or ""
    -- 词库释义本身常带词性（"n. 算法"），别前缀成 "n  n. 算法"
    if pos ~= "" and def ~= "" and def:sub(1, #pos + 1):lower() == (pos .. ".") then
        pos = ""
    end
    if pos ~= "" then
        def = (def ~= "") and (pos .. "  " .. def) or pos
    end
    if def ~= "" then
        local first = true
        for _, ln in ipairs(wrap(def, inner, ctx, f_body)) do
            add(ln, f_body, theme.ink, first and 5 or 0)
            first = false
        end
    elseif r.found == false then
        add("词库里没有这个词", f_body, theme.muted, 5)
    end

    -- 元信息每项独立成行：混在一行里会被折行从数字中间截断
    local meta = {}
    if r.ns and #r.ns > 0 then meta[#meta + 1] = table.concat(r.ns, " · ") end
    if r.votes and r.votes > 1 then meta[#meta + 1] = string.format("%d 份词表收录", r.votes) end
    if r.direct == false then meta[#meta + 1] = "词形变化命中（原形 " .. (r.word or "") .. "）" end
    local first_meta = true
    for _, item in ipairs(meta) do
        for _, ln in ipairs(wrap(item, inner, ctx, f_page)) do
            add(ln, f_page, theme.muted, first_meta and 5 or 0)
            first_meta = false
        end
    end

    add("Esc 关闭 · C 本页覆盖率", f_page, theme.muted, 6)

    self.lines, self.w = lines, cw
    local h = pad * 2
    for _, t in ipairs(lines) do h = h + t.h + t.gap end
    self.h = h

    -- 定位：优先贴词的右侧（不挡正文），右侧放不下就放左侧，都放不下才上下夹
    local a = self.anchor
    local gap, margin = px(10, s), px(8, s)
    local ax = a and a.x or margin
    local ay = a and a.y or 0
    local ah = a and a.h or 0
    local x
    if ax + (a and a.w or 0) + gap + cw <= W - margin then
        x = ax + (a and a.w or 0) + gap
    elseif ax - gap - cw >= margin then
        x = ax - gap - cw
    else
        x = math.max(margin, math.min(W - cw - margin, ax))
    end
    local y = ay + ah / 2 - h / 2
    if y + h > H - margin then y = H - margin - h end
    if y < margin then y = margin end
    self.x, self.y = math.floor(x), math.floor(y)
end

-- 查词：word 来自 rd_word_at，anchor 是该词的屏幕矩形（x/y/w/h，含 ui_scale）
-- 返回 true 表示已处理（要么打开，要么同一个词二次点击关掉）
function M:show(word, anchor)
    if not word or word == "" then return false end
    if self.open and self.word == word then
        self:close()
        return true
    end
    local A = api()
    if not A then return false end
    local ok, res = pcall(A.lookup, { word = word })
    if not ok or type(res) ~= "table" or not res.ok then return false end

    self:destroy()
    self.word, self.res, self.anchor = word, res, anchor
    self.open = true
    self:build()
    self.ctx.v.dirty = true
    return true
end

function M:draw()
    local ctx = self.ctx
    local ren, sdl = ctx.ren, ctx.sdl
    local theme = ctx.get_theme()
    local s = ctx.v.ui_scale

    local box = ffi.new("SDL_Rect")
    box.x, box.y, box.w, box.h = self.x, self.y, self.w, self.h
    sdl.set_draw_color(ren, theme.card[1], theme.card[2], theme.card[3], 255)
    sdl.render_fill_rect(ren, box)
    sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
    sdl.render_draw_rect(ren, box)

    local pad = px(14, s)
    local y = self.y + pad
    for _, t in ipairs(self.lines) do
        y = y + t.gap
        local dr = ffi.new("SDL_Rect")
        dr.x, dr.y, dr.w, dr.h = self.x + pad, y, t.w, t.h
        sdl.render_copy(ren, t.tex, nil, dr)
        y = y + t.h
    end
end

-- 主题 / 字号变了：卡片颜色和字体都来自旧主题，纹理必须重做
function M:refresh()
    if not self.open then return end
    self:destroy()
    self:build()
    if self.ctx.v then self.ctx.v.dirty = true end
end

-- 当前页覆盖率（C 键）
function M:coverage()
    local A = api()
    if not A then return end
    local ok, res = pcall(A.coverage, {})
    if not ok or type(res) ~= "table" or not res.ok then
        self.ctx.show_toast("覆盖率统计失败", 2)
        return
    end
    self.ctx.show_toast(string.format("本页 %d 词：认识 %d（%.1f%%）",
        res.total or 0, res.known or 0, res.percent or 0), 3)
end

return M
