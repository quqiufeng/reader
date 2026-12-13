-- 查词浮层（P1）：点击正文里的词 → 浮出一张小卡片。
--
-- 卡片显示：单词 / 音标 / 中文释义 /（变形命中提示）/ 「加入待记忆」按钮。
-- 不显示"属于哪份词表"——用户只看中文意思；想知道词汇量有 C 键覆盖率。
-- 不做输入框、不做翻页，Esc 或点卡片外面关闭。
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
    self.btn = nil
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

    -- 变形命中提示（abandoned → abandon）：一行，不算"词表信息"
    if r.direct == false and r.found ~= false then
        add("原形 " .. (r.word or ""), f_page, theme.muted, 4)
    end

    -- 待记忆按钮：卡片上唯一可点的东西，状态决定文案（加入 / 已在）
    local in_memo = self:in_memo()
    local btn = in_memo and "√ 已在待记忆（点此移除）" or "＋ 加入待记忆"
    local btex, bw, bh = v.make_text(btn, f_body, in_memo and theme.muted or theme.ink)
    if btex then
        lines[#lines + 1] = { tex = btex, w = bw, h = bh, gap = 8, btn = true }
    end

    add("Esc 关闭 · A 待记忆 · C 本页覆盖率", f_page, theme.muted, 6)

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

    -- 按钮命中区：按 draw 的同一套 y 累加算出来，四周各放宽 pad/2 好点
    local ty = self.y + pad
    for _, t in ipairs(lines) do
        ty = ty + t.gap
        if t.btn then
            local e = math.floor(px(6, s))
            self.btn = { x = self.x + pad - e, y = ty - e,
                         w = math.max(t.w, self.w - pad * 2) + e * 2, h = t.h + e * 2 }
            break
        end
        ty = ty + t.h
    end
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
    -- 按钮先铺一层底纹，鼠标在卡片上时更明显
    if self.btn then
        local br = ffi.new("SDL_Rect")
        local e = math.floor(px(6, s))
        br.x, br.y = self.btn.x, self.btn.y
        br.w, br.h = self.btn.w, self.btn.h
        sdl.set_draw_color(ren, theme.sel[1], theme.sel[2], theme.sel[3], 255)
        sdl.render_fill_rect(ren, br)
        sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
        sdl.render_draw_rect(ren, br)
    end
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

-- 当前词是否已在待记忆（走 vocab.memo.has，未挂载时静默 false）
function M:in_memo()
    if not self.word then return false end
    local A = api()
    if not A then return false end
    local ok, r = pcall(A.memo_has, { word = self.word })
    return ok and type(r) == "table" and r.has == true
end

-- 加入 / 移出待记忆（卡片按钮和 A 键都走这里）
-- 记下书名与页号，将来复习队列能跳回原句
function M:toggle_memo()
    if not self.word then return end
    local A = api()
    if not A then
        self.ctx.show_toast("词库未挂载", 2)
        return
    end
    -- 书名 / 页号从 reader 实例取（ctx.v 只是视图状态表）；
    -- page 存 1 基，将来复习队列能跳回原文
    local R = self.ctx.get_reader and self.ctx.get_reader() or nil
    local book = (R and R.book) or ""
    local page = ((R and R.page) or 0) + 1
    local ok, r = pcall(A.memo_toggle, { word = self.word, book = book, page = page })
    if not ok or type(r) ~= "table" or not r.ok then
        self.ctx.show_toast("待记忆写入失败", 2)
        return
    end
    local added = (r.removed ~= true)
    if added then
        self.ctx.show_toast(string.format("已加入待记忆 · %s（共 %d 词）",
            self.word, r.count or 0), 2)
    else
        self.ctx.show_toast(string.format("已移出待记忆 · %s（剩 %d 词）",
            self.word, r.count or 0), 2)
    end
    self:refresh()   -- 按钮文案要跟着变
end

-- 点卡片里的按钮？（input 里鼠标按下先问这里）
function M:hit_button(x, y)
    local b = self.btn
    if not (self.open and b) then return false end
    return x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h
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
