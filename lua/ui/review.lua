-- 复习面板（R）：把今天该背的词过一遍，三档反馈，直到全部通过。
--
-- 数据在 core.vocab_api 的 session 层（会话状态挂在那边，关面板不丢进度）：
--   session{}        开一轮，返回当前词 + 进度
--   session_grade{}  评分（again 的词本轮结束再问一次）→ 下一个词
--   session_next{}   跳过当前词（不评分）
--
-- 面板只负责三件事：把词画清楚（词 / 音标 / 释义 / 出处）、把三档按钮
-- 摆出来、把进度说清楚。不查词、不算间隔 —— 那是词库与调度的活。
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

-- 三档反馈（人只会分这三种，再细分按钮就没人看）：
--   没记住 → 忘得干净，10 分钟后本轮再来一次，ease 降档
--   还模糊 → 有点印象，当天再考一次（新词）/ 间隔只涨 1.2 倍（老词）
--   已经记住 → 按 SM-2 正常推进（1 → 6 → ×ease）
-- 评分结果直接改这个词的 interval / ease / lapses，也就是记忆曲线上的权重；
-- 下次取词按 worth() 排序，权重变了队列顺序自然就变。
local GRADES = {
    { key = "1", name = "没记住", grade = "again", hint = "10 分钟后再来" },
    { key = "2", name = "还模糊", grade = "hard", hint = "当天再考一次 / 间隔 ×1.2" },
    { key = "3", name = "已经记住", grade = "good", hint = "按间隔推进" },
}
M.GRADES = GRADES

function M.new(ctx)
    return setmetatable({
        ctx = ctx,
        open = false,
        res = nil,        -- 最近一次 session* 的返回
        lines = {},       -- 文字纹理 { tex, w, h, gap, color }
        btns = {},        -- 按钮命中区 { x, y, w, h, i }
        x = 0, y = 0, w = 0, h = 0,
        flash = nil,      -- 评分后的短提示（"认识 · 3 天后"）
    }, M)
end

function M:destroy()
    local sdl = self.ctx.sdl
    for _, t in ipairs(self.lines) do
        if t.tex then sdl.destroy_texture(t.tex) end
    end
    self.lines, self.btns = {}, {}
end

function M:close()
    self:destroy()
    self.open = false
    self.res, self.flash = nil, nil
    if self.ctx.v then self.ctx.v.dirty = true end
end

function M:inside(x, y)
    return self.open and x >= self.x and x <= self.x + self.w
        and y >= self.y and y <= self.y + self.h
end

-- 当前词 / 进度（面板与自动化都从这里读）
function M:current()
    return self.res and self.res.word or nil
end

function M:progress()
    return self.res and self.res.progress or nil
end

local function wrap(text, maxw, ctx, font)
    return txt.wrap_line(text, maxw, ctx.ttf, font, ctx.utf8_chars)
end

-- 把 res 画成一屏：标题进度 / 词 / 音标 / 释义 / 出处 / 按钮 / 提示
function M:build()
    local ctx = self.ctx
    local v, theme = ctx.v, ctx.get_theme()
    local f_body, f_title, f_page = ctx.get_fonts()
    local s = v.ui_scale
    local pad = px(26, s)
    local W, H = ctx.get_wh()
    local cw = math.min(px(720, s), W - px(48, s))
    local inner = cw - pad * 2
    local r = self.res or {}
    local w = r.word
    local p = r.progress or {}

    local lines = {}
    local function add(text, font, color, gap)
        if not text or text == "" then return end
        local tex, tw, th = v.make_text(text, font, color)
        if tex and th then lines[#lines + 1] = { tex = tex, w = tw, h = th, gap = gap or 0 } end
    end

    -- 标题行：复习 + 进度（第几轮 / 已过 / 还剩）
    local head = "复习"
    if p.total and p.total > 0 then
        local bits = { string.format("%d / %d", p.pass or 0, p.total) }
        if (p.round or 1) > 1 then bits[#bits + 1] = string.format("第 %d 轮", p.round) end
        if (p.left or 0) > 0 then bits[#bits + 1] = string.format("剩 %d", p.left) end
        head = head .. "   " .. table.concat(bits, " · ")
    end
    add(head, f_page, theme.muted, 0)

    if r.done or not w then
        add("本轮完成", f_title, theme.ink, px(14, s))
        add(string.format("共过 %d 个词 · %d 轮", p.total or 0, p.round or 1),
            f_body, theme.ink, px(8, s))
        add("R 再开一轮 · Esc 关闭", f_page, theme.muted, px(10, s))
        self.lines, self.w = lines, cw
        local h = pad * 2
        for _, t in ipairs(lines) do h = h + t.h + t.gap end
        self.h = h
        self.x = math.floor((W - cw) / 2)
        self.y = math.floor((H - h) / 2)
        self.btns = {}
        return
    end

    -- 词本身最大字号；音标次之
    add(w.word, f_title, theme.ink, px(14, s))
    if w.phon and w.phon ~= "" then add(w.phon, f_page, theme.muted, px(4, s)) end

    local def = w.def or ""
    local pos = w.pos or ""
    -- 释义里若已带词性（"n. 算法"），就别再前缀一次
    if pos ~= "" and def ~= "" and def:sub(1, #pos + 1):lower() == (pos .. ".") then
        pos = ""
    end
    if pos ~= "" then def = (def ~= "") and (pos .. "  " .. def) or pos end
    if def ~= "" then
        local first = true
        for _, ln in ipairs(wrap(def, inner, ctx, f_body)) do
            add(ln, f_body, theme.ink, first and px(10, s) or 0)
            first = false
        end
    elseif w.found == false then
        add("词库里没有这个词", f_body, theme.muted, px(10, s))
    end

    -- 出处：当初在哪儿点的它，能跳回去就跳回去
    if w.book and w.book ~= "" then
        local base = w.book:match("([^/\\]+)$") or w.book
        add(string.format("出自 %s · 第 %d 页", base, w.page or 0),
            f_page, theme.muted, px(10, s))
    end

    -- 评分结果的短反馈（上一词）：一眼看到「这一档给了多久」
    if self.flash then add(self.flash, f_page, theme.muted, px(8, s)) end

    add("1 没记住 · 2 还模糊 · 3 已经记住   |   空格跳过 · G 回到原文 · Esc 关闭",
        f_page, theme.muted, px(14, s))

    self.lines, self.w = lines, cw
    local body_h = pad * 2
    for _, t in ipairs(lines) do body_h = body_h + t.h + t.gap end
    -- 底部按钮条：一排四个，等宽
    local btn_h = px(44, s)
    local bh = body_h + btn_h + px(16, s)
    self.h = bh
    self.x = math.floor((W - cw) / 2)
    self.y = math.floor((H - bh) / 2)

    local nbtn = #GRADES
    local bw = math.floor((cw - pad * 2 - px(12, s) * (nbtn - 1)) / nbtn)
    local by = self.y + body_h + px(8, s)
    self.btns = {}
    for i = 1, nbtn do
        self.btns[i] = {
            x = self.x + pad + (i - 1) * (bw + px(12, s)),
            y = by, w = bw, h = btn_h, i = i,
        }
    end
end

-- 开面板 / 开新一轮：已有未完成会话就接着上（关掉再开不用从头背）
function M:show(restart)
    local ctx = self.ctx
    local A = api()
    if not A then
        ctx.show_toast("词库未挂载", 2)
        return
    end
    local ok, res = pcall(A.session, { restart = restart and true or nil })
    if not ok or type(res) ~= "table" or not res.ok then
        ctx.show_toast("复习队列读取失败", 2)
        return
    end
    ctx.close_panels()
    self:destroy()
    self.res, self.flash = res, nil
    self.open = true
    self:build()
    ctx.v.dirty = true
end

function M:toggle()
    if self.open then self:close() else self:show(false) end
end

-- 给当前词打分 → 下一个词（again 的词会在本轮末尾再出现一次）
function M:grade(g)
    if not self.open then return end
    local ctx = self.ctx
    local A = api()
    if not A then return end
    local word = self:current()
    local ok, res = pcall(A.session_grade, { grade = g, word = word and word.word })
    if not ok or type(res) ~= "table" or not res.ok then
        ctx.show_toast("评分失败：" .. tostring(not ok and res or res.error), 2)
        return
    end
    self:destroy()
    self.res = res
    self.flash = nil
    if res.graded then
        local gd = res.graded
        -- 用 interval（天，可为小数）而不是 due_in_days：后者取整后
        -- 「还模糊」的 4 小时会被说成「10 分钟后」（踩过）
        local iv = tonumber(gd.interval) or tonumber(gd.due_in_days) or 0
        local hours = iv * 24
        local when
        if hours < 1 then when = string.format("%d 分钟后", math.max(1, math.floor(hours * 60 + 0.5)))
        elseif hours < 20 then when = string.format("%d 小时后", math.floor(hours + 0.5))
        elseif iv < 2 then when = "明天"
        else when = string.format("%d 天后", math.floor(iv + 0.5)) end
        -- gd.grade 是数字 0..3（resolve_grade 的返回），别拿档名去比
        -- easy(3) 仍可由 Agent 评分，但面板上只有三档 → 别让下标越界
        local gname = (GRADES[(tonumber(gd.grade) or 2) + 1] or { name = "简单" }).name
        self.flash = string.format("%s · %s · %s", gname, when, gd.word or "")
        if gd.leech then self.flash = self.flash .. " · 顽固词" end
    end
    self:build()
    ctx.v.dirty = true
  end

-- 跳过当前词（不评分，不进 again 队列）
function M:skip()
    if not self.open then return end
    local A = api()
    if not A then return end
    local ok, res = pcall(A.session_next, {})
    if not ok or type(res) ~= "table" or not res.ok then return end
    self:destroy()
    self.res, self.flash = res, nil
    self:build()
    self.ctx.v.dirty = true
end

-- 跳回这个词当初出现的原书页（有书名页号才有效）
function M:jump()
    local w = self:current()
    if not (w and w.book and w.page and w.page > 0) then
        self.ctx.show_toast("这个词没有原文页码", 2)
        return
    end
    local ctx = self.ctx
    local R = ctx.get_reader and ctx.get_reader() or nil
    local page = w.page - 1                      -- memo 存 1 基，reader 用 0 基
    self:close()
    -- 记的是书路径；不是当前这本就先打开它再翻页
    if not (R and R.book == w.book) then
        if not ctx.open_book then
            ctx.show_toast("先打开这本书再跳到第 " .. w.page .. " 页", 2)
            return
        end
        ctx.open_book(w.book)
        R = ctx.get_reader and ctx.get_reader() or nil
        if not (R and R.book == w.book) then
            ctx.show_toast("打不开原书：" .. w.book, 2)
            return
        end
    end
    ctx.load_page(page)
end

function M:key(k)
    local sdl = self.ctx.sdl
    if k == sdl.SDLK_ESCAPE or k == sdl.SDLK_R then self:close()
    elseif k == sdl.SDLK_1 then self:grade("again")
    elseif k == sdl.SDLK_2 then self:grade("hard")
    elseif k == sdl.SDLK_3 then self:grade("good")
    elseif k == sdl.SDLK_SPACE then self:skip()
    elseif k == sdl.SDLK_G then self:jump()
    end
end

-- 鼠标点在哪个按钮上（0 基坐标已乘过 ui_scale）→ 直接评分
function M:mouse_down(x, y, button)
    if button ~= 1 then return false end
    if not self:inside(x, y) then
        self:close()
        return true
    end
    for _, b in ipairs(self.btns) do
        if x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h then
            self:grade(GRADES[b.i].grade)
            return true
        end
    end
    return true
end

function M:draw()
    local ctx = self.ctx
    local ren, sdl = ctx.ren, ctx.sdl
    local theme = ctx.get_theme()
    local s = ctx.v.ui_scale
    local W, H = ctx.get_wh()

    -- 模态：整屏铺 paper（和目录/设置面板一致），面板浮在中间
    sdl.set_draw_color(ren, theme.paper[1], theme.paper[2], theme.paper[3], 255)
    local bg = ffi.new("SDL_Rect")
    bg.x, bg.y, bg.w, bg.h = 0, 0, W, H
    sdl.render_fill_rect(ren, bg)

    local box = ffi.new("SDL_Rect")
    box.x, box.y, box.w, box.h = self.x, self.y, self.w, self.h
    sdl.set_draw_color(ren, theme.card[1], theme.card[2], theme.card[3], 255)
    sdl.render_fill_rect(ren, box)
    sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
    sdl.render_draw_rect(ren, box)

    local pad = px(26, s)
    local y = self.y + pad
    for _, t in ipairs(self.lines) do
        y = y + t.gap
        local dr = ffi.new("SDL_Rect")
        dr.x, dr.y, dr.w, dr.h = self.x + pad, y, t.w, t.h
        sdl.render_copy(ren, t.tex, nil, dr)
        y = y + t.h
    end

    -- 四个评分按钮（有命中区就画，位置与 build 一致）
    for _, b in ipairs(self.btns) do
        local r = ffi.new("SDL_Rect")
        r.x, r.y, r.w, r.h = b.x, b.y, b.w, b.h
        sdl.set_draw_color(ren, theme.sel[1], theme.sel[2], theme.sel[3], 255)
        sdl.render_fill_rect(ren, r)
        sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
        sdl.render_draw_rect(ren, r)
        local g = GRADES[b.i]
        local tex, tw, th = self.ctx.v.make_text(g.key .. "  " .. g.name, ctx.get_fonts(), theme.ink)
        if tex then
            local tr = ffi.new("SDL_Rect")
            tr.x = b.x + math.floor((b.w - tw) / 2)
            tr.y = b.y + math.floor((b.h - th) / 2)
            tr.w, tr.h = tw, th
            sdl.render_copy(ren, tex, nil, tr)
            sdl.destroy_texture(tex)
        end
    end
end

-- 主题 / 字号变了：纹理与按钮区都要重做
function M:refresh()
    if not self.open then return end
    self:destroy()
    self:build()
    if self.ctx.v then self.ctx.v.dirty = true end
end

return M
