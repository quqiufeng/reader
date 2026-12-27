-- 复习面板（学习界面）：左边单词卡片图，右边三档反馈（记得 / 不记得 / 模糊）。
--
-- 数据在 core.vocab_api 的 session 层（会话状态挂在那边，关面板不丢进度）：
--   session{}        开一轮，返回当前词 + 进度
--   session_grade{}  评分（again 的词本轮结束再问一次）→ 下一个词
--   session_next{}   跳过当前词（不评分）
--
-- 左图走 core.vocab_card 的单词卡片模板（词/音标/词性+释义/科目/出处），
-- 缓存 PNG 落 ~/.local/share/native-reader/cards，解码走 ffi/png.lua；
-- 模板/解码不可用或词不在词库时，左栏回落成文字排版。
local ffi = require("ffi")
local txt = require("ui.txt")

local ok_png, png = pcall(require, "ffi.png")
if not ok_png then png = nil end

local M = {}
M.__index = M

local function px(n, s) return math.floor(n * s + 0.5) end

local function api()
    local ok, m = pcall(require, "core.vocab_api")
    if ok then return m end
    ok, m = pcall(require, "vocab_api")
    return ok and m or nil
end

local vcard
local function card_mod()
    if vcard ~= nil then return vcard or nil end
    local ok, m = pcall(require, "core.vocab_card")
    if not ok then ok, m = pcall(require, "vocab_card") end
    vcard = ok and m or false
    return vcard or nil
end

local hint_done = false
local function ensure_linear(ctx)
    if hint_done then return end
    hint_done = true
    if ctx.sdl.set_hint then ctx.sdl.set_hint("SDL_RENDER_SCALE_QUALITY", "2") end
end

-- 三档反馈（人只会分这三种，再细分按钮就没人看）：
--   记得(y)    → 按 SM-2 正常推进（1 → 6 → ×ease）
--   不记得(n)  → 忘得干净，本轮末尾再来一次，ease 降档
--   模糊(空格) → 有点印象，当天再考一次（新词）/ 间隔只涨 1.2 倍（老词）
-- 评分结果直接改这个词的 interval / ease / lapses，也就是记忆曲线上的权重；
-- 下次取词按 worth() 排序，权重变了队列顺序自然就变。
local function mixc(a, b, t)
    return { a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t, a[3] + (b[3] - a[3]) * t }
end

local GRADES = {
    { key = "y", badge = "Y", name = "记得", grade = "good", hint = "按间隔推进",
      accent = { 46, 125, 92 } },
    { key = "n", badge = "N", name = "不记得", grade = "again", hint = "本轮末尾再来一次",
      accent = { 178, 74, 60 } },
    { key = "space", badge = "空格", name = "模糊", grade = "hard", hint = "当天再考一次 / 间隔 ×1.2",
      accent = { 168, 122, 38 } },
}
M.GRADES = GRADES

function M.new(ctx)
    return setmetatable({
        ctx = ctx,
        open = false,
        res = nil,        -- 最近一次 session* 的返回
        lines = {},       -- 文字条目 { tex, w, h, x, y, color }
        btns = {},        -- 按钮命中区 { x, y, w, h, i, label = {tex,w,h}, badge = {tex,w,h} }
        cards = {},       -- 单词卡纹理缓存 word → { tex, w, h }
        card_order = {},  -- LRU 顺序
        x = 0, y = 0, w = 0, h = 0,
        img = nil,        -- 本帧左栏卡片图 { tex, x, y, w, h }（卡片不可用时为 nil）
        flash = nil,      -- 评分后的短提示（"记得 · 3 天后"）
    }, M)
end

local function drop_tex(sdl, list)
    for _, t in ipairs(list) do
        if t.tex then sdl.destroy_texture(t.tex) end
    end
end

function M:drop_cards()
    local sdl = self.ctx.sdl
    for _, e in pairs(self.cards) do
        if e.tex then sdl.destroy_texture(e.tex) end
    end
    self.cards, self.card_order = {}, {}
end

function M:destroy()
    local sdl = self.ctx.sdl
    drop_tex(sdl, self.lines)
    if self.back and self.back.label and self.back.label.tex then
        sdl.destroy_texture(self.back.label.tex)
    end
    self.back = nil
    for _, b in ipairs(self.btns) do
        if b.label and b.label.tex then sdl.destroy_texture(b.label.tex) end
        if b.badge and b.badge.tex then sdl.destroy_texture(b.badge.tex) end
    end
    self.lines, self.btns = {}, {}
    self.img = nil
end

function M:close(reason)
    local from_home = self.from_home
    self.from_home = nil
    self:destroy()
    self:drop_cards()
    self.open = false
    self.res, self.flash = nil, nil
    -- 只有用户主动返回（返回按钮 / Esc / R / 点面板外）才回到词表详情；
    -- close_panels、跳原文等其它关闭路径不动首页
    if from_home and reason == "back" and self.ctx.reopen_home_detail then
        self.ctx.reopen_home_detail()
    end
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

-- 取当前词的单词卡片纹理：按**显示像素宽度**原尺寸出图（scale = 目标宽 / 420），
-- 图上像素 1:1 贴到屏幕，字才不糊（先出 420 再放大/缩小都会发虚）。
function M:card_tex(w, want_w)
    local word = w and w.word
    if not word or word == "" then return nil end
    local key = want_w and (word .. "|" .. want_w) or word
    local e = self.cards[key]
    if e then return e.tex, e.w, e.h end
    local W = card_mod()
    if not W or not (png and png.to_texture) then return nil end
    local base = W.card_path(word, "study")
    local path = base
    local sc = 1
    if want_w and want_w > 80 then
        sc = want_w / 420
        path = base:gsub("%.png$", ("_%d.png"):format(want_w))
    end
    local fh = io.open(path, "rb")
    if fh then
        fh:close()
    else
        local lookup = nil
        if w.found then
            lookup = { word = w.word, phon = w.phon, pos = w.pos, def = w.def,
                       ns = w.ns, direct = w.direct }
        end
        local r = W.wordcard({ word = word, out = path, scale = sc, variant = "study",
                               lookup = lookup, book = w.book, page = w.page })
        if not (r and r.ok) then return nil end
    end
    ensure_linear(self.ctx)
    local t, err = png.to_texture(self.ctx.sdl, self.ctx.ren, path)
    if not t then
        print("wordcard load failed: " .. tostring(err) .. " " .. tostring(path))
        return nil
    end
    e = { tex = t.tex, w = t.w, h = t.h }
    self.cards[key] = e
    local order = self.card_order
    order[#order + 1] = key
    while #order > 12 do
        local old = table.remove(order, 1)
        local oe = self.cards[old]
        if oe and old ~= key then
            if oe.tex then self.ctx.sdl.destroy_texture(oe.tex) end
            self.cards[old] = nil
        else
            order[#order + 1] = old
            break
        end
    end
    return e.tex, e.w, e.h
end

-- 把 res 画成一屏：左 = 单词卡片（或文字回落），右 = 三档按钮，顶 = 进度
function M:build()
    local ctx = self.ctx
    local v, theme = ctx.v, ctx.get_theme()
    local f_body, f_title, f_page = ctx.get_fonts()
    local s = v.ui_scale
    local pad = px(56, s)
    local W, H = ctx.get_wh()
    local r = self.res or {}
    local w = r.word
    local p = r.progress or {}

    local function add(text, font, color, x, y)
        if not text or text == "" then return end
        local tex, tw, th = v.make_text(text, font, color)
        if tex and th then
            self.lines[#self.lines + 1] = { tex = tex, w = tw, h = th, x = x, y = y }
        end
    end

    -- 左上角返回按钮（= Esc 关闭）
    self.back = nil

    -- 标题行：复习 + 进度（第几轮 / 已过 / 还剩）
    local head = "复习"
    if p.total and p.total > 0 then
        local bits = { string.format("%d / %d", p.pass or 0, p.total) }
        if (p.round or 1) > 1 then bits[#bits + 1] = string.format("第 %d 轮", p.round) end
        if (p.left or 0) > 0 then bits[#bits + 1] = string.format("剩 %d", p.left) end
        head = head .. "   " .. table.concat(bits, " · ")
    end
    local hx = pad
    local bh0 = px(40, s)
    local bw0 = px(104, s)
    local btex, bwid, bhei = v.make_text("← 返回", f_page, theme.ink)
    self.back = { x = hx, y = px(22, s), w = bw0, h = bh0, label = { tex = btex, w = bwid, h = bhei } }
    add(head, f_page, theme.muted, hx + bw0 + px(20, s), px(32, s))

    -- 进度条：标题下面一条细线，走完了整条变实
    self.pbar = nil
    if p.total and p.total > 0 then
        local frac = math.max(0, math.min(1, (p.pass or 0) / p.total))
        self.pbar = { x = hx + bw0 + px(20, s), y = px(64, s),
                      w = math.min(px(300, s), W - pad * 2 - bw0 - px(20, s)),
                      h = px(5, s), frac = frac }
    end

    if r.done or not w then
        -- 本轮完成：居中一张小卡（沿用原来的收尾屏）
        local cw = math.min(px(720, s), W - px(48, s))
        local inner = cw - px(26, s) * 2
        local y = px(140, s)
        local top = y
        add("本轮完成", f_title, theme.ink, px(60, s), y)
        y = y + px(60, s)
        add(string.format("共过 %d 个词 · %d 轮", p.total or 0, p.round or 1),
            f_body, theme.ink, px(60, s), y)
        y = y + px(46, s)
        add("R 再开一轮 · Esc 关闭", f_page, theme.muted, px(60, s), y)
        self.x, self.y = px(60, s), top
        self.w, self.h = math.min(px(680, s), W - px(120, s)), y + px(60, s) - top
        self.btns, self.img, self.pbar = {}, nil, nil
        return
    end

    local top = px(92, s)
    local ch = H - top - px(72, s)
    -- 两栏自适应：占满可用宽度，左卡按可用高度尽量放大，右栏按钮跟着窗口尺寸长。
    -- 左边界就是内容块左边（返回按钮 / 标题同一线），不居中。
    local cw = W - pad * 2
    local gapx = math.max(px(48, s), math.min(px(140, s), math.floor(cw * 0.045)))
    -- 右栏按钮宽度上限：至少给左卡留 52% 的宽度
    local rw = math.max(px(320, s), math.min(px(620, s), math.floor(cw * 0.26)))
    local lw = cw - gapx - rw
    local bx = pad
    local rx = bx + lw + gapx

    -- 左栏：单词卡片 PNG（按显示尺寸原尺寸出图，1:1 贴图，不缩放）
    -- 先按「可用高 × 0.78」估一个宽度出图，拿到真实高宽比后按可用高放大/缩小再出一次，
    -- 这样卡片始终贴着整屏高度、不会缩在角落里。
    local want_w = math.min(lw, math.floor(ch * 0.78))
    local tex, iw, ih = self:card_tex(w, want_w)
    if tex and iw and ih and iw > 0 and ih > 0 then
        local fit = math.min(lw, math.floor(ch * iw / ih))
        if fit >= 160 and math.abs(fit - want_w) > 2 then
            local t2, iw2, ih2 = self:card_tex(w, fit)
            if t2 and iw2 and ih2 and iw2 > 0 and ih2 > 0 then tex, iw, ih = t2, iw2, ih2 end
        end
    end
    if tex and iw and ih and iw > 0 and ih > 0 then
        local k = math.min(lw / iw, ch / ih, 1.0)
        local dw, dh = math.floor(iw * k + 0.5), math.floor(ih * k + 0.5)
        self.img = { tex = tex, x = bx, y = top + math.floor((ch - dh) / 2),
                     w = dw, h = dh }
        -- 右栏紧贴卡片右边（卡片比栏窄时不留大空档），按钮宽度吃掉右侧剩余空间
        -- （上限 760 逻辑像素，太宽按钮就像一条横幅）
        rx = bx + dw + gapx
        rw = math.max(px(280, s), math.min(px(460, s), W - pad - rx))
    else
        -- 回落：左栏自己排版（词 / 音标 / 释义 / 出处）
        local lx = bx
        local inner = lw - px(24, s)
        local y = top + px(8, s)
        add(w.word, f_title, theme.ink, lx, y)
        y = y + px(56, s)
        if w.phon and w.phon ~= "" then
            add(w.phon, f_page, theme.muted, lx, y)
            y = y + px(36, s)
        end
        local def = w.def or ""
        local pos = w.pos or ""
        if pos ~= "" and def ~= "" and def:sub(1, #pos + 1):lower() == (pos .. ".") then pos = "" end
        if pos ~= "" then def = (def ~= "") and (pos .. "  " .. def) or pos end
        if def ~= "" then
            for _, ln in ipairs(wrap(def, inner, ctx, f_body)) do
                add(ln, f_body, theme.ink, lx, y)
                y = y + px(36, s)
            end
        elseif w.found == false then
            add("词库里没有这个词", f_body, theme.muted, lx, y)
            y = y + px(36, s)
        end
        if w.book and w.book ~= "" then
            local base = w.book:match("([^/\\]+)$") or w.book
            add(string.format("出自 %s · 第 %d 页", base, w.page or 0),
                f_page, theme.muted, lx, y)
        end
    end

    -- 右栏：三档按钮竖排 + 下方提示，整组垂直居中
    local nbtn = #GRADES
    -- 按钮高度跟着可用高度长：小窗保持 84，2K 桌面上放大到 ~128
    local bh = math.max(px(84, s), math.min(px(128, s), math.floor(ch * 0.12)))
    local gap = math.max(px(18, s), math.floor(bh * 0.22))
    local total = bh * nbtn + gap * (nbtn - 1)
    local hint_gap = math.max(px(26, s), math.floor(bh * 0.22))
    local hint_h = (self.flash and px(34, s) or 0) + px(66, s)
    local group_h = total + hint_gap + hint_h
    local by0 = top + math.max(0, math.floor((ch - group_h) / 2))
    -- 按钮配色：纸面底（不铺大片纯色），左侧一条强调色竖线 + 同色细边框 + 同色文字
    local dark_paper = (theme.paper[1] + theme.paper[2] + theme.paper[3]) < 330
    self.btns = {}
    for i = 1, nbtn do
        local g = GRADES[i]
        local a = g.accent
        local b = {
            x = rx, y = by0 + (i - 1) * (bh + gap), w = rw, h = bh, i = i,
        }
        b.accent = a
        b.bg = mixc(theme.card, a, dark_paper and 0.20 or 0.10)
        b.border = mixc(theme.line, a, 0.55)
        b.fg = dark_paper and mixc(a, { 255, 255, 255 }, 0.28) or mixc(a, { 0, 0, 0 }, 0.22)
        b.badge_fg = theme.muted
        local ltex, lw2, lh2 = v.make_text(g.name, f_title, b.fg)
        b.label = { tex = ltex, w = lw2, h = lh2 }
        local btex2, bw2, bh2 = v.make_text(g.badge, f_page, b.badge_fg)
        b.badge = { tex = btex2, w = bw2, h = bh2 }
        self.btns[i] = b
    end

    -- 按钮下方的反馈 / 快捷键提示
    local hint_y = by0 + total + hint_gap
    if self.flash then
        add(self.flash, f_page, theme.ink, rx, hint_y)
        hint_y = hint_y + px(32, s)
    end
    add("Y 记得 · N 不记得 · 空格 模糊", f_page, theme.muted, rx, hint_y)
    add("→ 跳过 · G 回到原文 · Esc 返回", f_page, theme.muted, rx, hint_y + px(30, s))

    self.x, self.y = 0, 0
    self.w, self.h = W, H
end

-- 开面板 / 开新一轮：已有未完成会话就接着上（关掉再开不用从头背）
function M:show(restart, deck, opts)
    local ctx = self.ctx
    local A = api()
    if not A then
        ctx.show_toast("词库未挂载", 2)
        return
    end
    self.deck = deck
    self.from_home = opts and opts.from_home or nil
    local ok, res = pcall(A.session, { restart = restart and true or nil, deck = deck })
    if not ok or type(res) ~= "table" or not res.ok then
        self.from_home = nil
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
        local gname = "简单"
        for _, gg in ipairs(GRADES) do
            if gg.grade == gd.grade_name then gname = gg.name end
        end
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
    if k == sdl.SDLK_ESCAPE or k == sdl.SDLK_R then self:close("back")
    elseif k == sdl.SDLK_y then self:grade("good")      -- 记得
    elseif k == sdl.SDLK_n then self:grade("again")     -- 不记得
    elseif k == sdl.SDLK_SPACE then self:grade("hard")  -- 模糊
    elseif k == sdl.SDLK_1 then self:grade("good")      -- 数字键别名（旧习惯）
    elseif k == sdl.SDLK_2 then self:grade("again")
    elseif k == sdl.SDLK_3 then self:grade("hard")
    elseif k == sdl.SDLK_RIGHT or k == sdl.SDLK_k then self:skip()
    elseif k == sdl.SDLK_G then self:jump()
    end
end

-- 鼠标点在哪个按钮上（0 基坐标已乘过 ui_scale）→ 直接评分
function M:mouse_down(x, y, button)
    if button ~= 1 then return false end
    if not self:inside(x, y) then
        self:close("back")
        return true
    end
    local bk = self.back
    if bk and x >= bk.x and x <= bk.x + bk.w and y >= bk.y and y <= bk.y + bk.h then
        self:close("back")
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

    -- 整屏铺 paper（和目录/设置面板一致）
    sdl.set_draw_color(ren, theme.paper[1], theme.paper[2], theme.paper[3], 255)
    local bg = ffi.new("SDL_Rect")
    bg.x, bg.y, bg.w, bg.h = 0, 0, W, H
    sdl.render_fill_rect(ren, bg)

    -- 返回按钮
    local bk = self.back
    if bk then
        local r = ffi.new("SDL_Rect")
        r.x, r.y, r.w, r.h = bk.x, bk.y, bk.w, bk.h
        sdl.set_draw_color(ren, theme.card[1], theme.card[2], theme.card[3], 255)
        sdl.render_fill_rect(ren, r)
        sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
        sdl.render_draw_rect(ren, r)
        if bk.label and bk.label.tex then
            local tr = ffi.new("SDL_Rect")
            tr.x = bk.x + math.floor((bk.w - bk.label.w) / 2)
            tr.y = bk.y + math.floor((bk.h - bk.label.h) / 2)
            tr.w, tr.h = bk.label.w, bk.label.h
            sdl.render_copy(ren, bk.label.tex, nil, tr)
        end
    end

    -- 进度条
    if self.pbar then
        local pb = self.pbar
        local r = ffi.new("SDL_Rect")
        r.x, r.y, r.w, r.h = pb.x, pb.y, pb.w, pb.h
        sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
        sdl.render_fill_rect(ren, r)
        local fw = math.floor(pb.w * pb.frac + 0.5)
        if fw > 0 then
            local c = mixc(theme.line, theme.ink, 0.65)
            r.w = fw
            sdl.set_draw_color(ren, c[1], c[2], c[3], 255)
            sdl.render_fill_rect(ren, r)
        end
    end

    -- 左栏卡片图 + 细边框
    if self.img then
        local r = ffi.new("SDL_Rect")
        r.x, r.y, r.w, r.h = self.img.x, self.img.y, self.img.w, self.img.h
        sdl.render_copy(ren, self.img.tex, nil, r)
        sdl.set_draw_color(ren, theme.line[1], theme.line[2], theme.line[3], 255)
        sdl.render_draw_rect(ren, r)
    end

    -- 文字条目（绝对定位）
    for _, t in ipairs(self.lines) do
        local dr = ffi.new("SDL_Rect")
        dr.x, dr.y, dr.w, dr.h = t.x, t.y, t.w, t.h
        sdl.render_copy(ren, t.tex, nil, dr)
    end

    -- 右栏三档按钮（纸面底 + 左侧强调色竖线）
    for _, b in ipairs(self.btns) do
        local r = ffi.new("SDL_Rect")
        r.x, r.y, r.w, r.h = b.x, b.y, b.w, b.h
        local bgc = b.bg or theme.sel
        sdl.set_draw_color(ren, bgc[1], bgc[2], bgc[3], 255)
        sdl.render_fill_rect(ren, r)
        if b.accent then
            local bar = ffi.new("SDL_Rect")
            bar.x, bar.y, bar.w, bar.h = b.x, b.y, px(5, s), b.h
            sdl.set_draw_color(ren, b.accent[1], b.accent[2], b.accent[3], 255)
            sdl.render_fill_rect(ren, bar)
        end
        local bd = b.border or theme.line
        sdl.set_draw_color(ren, bd[1], bd[2], bd[3], 255)
        sdl.render_draw_rect(ren, r)
        if b.label and b.label.tex then
            local tr = ffi.new("SDL_Rect")
            tr.x = b.x + px(30, s)
            tr.y = b.y + math.floor((b.h - b.label.h) / 2)
            tr.w, tr.h = b.label.w, b.label.h
            sdl.render_copy(ren, b.label.tex, nil, tr)
        end
        if b.badge and b.badge.tex then
            -- 右侧键位小方框
            local pad = px(16, s)
            local bw = math.max(b.badge.w + px(20, s), px(56, s))
            local bh2 = math.min(b.h - px(24, s), px(38, s))
            local br = ffi.new("SDL_Rect")
            br.x = b.x + b.w - bw - pad
            br.y = b.y + math.floor((b.h - bh2) / 2)
            br.w, br.h = bw, bh2
            sdl.set_draw_color(ren, theme.card[1], theme.card[2], theme.card[3], 255)
            sdl.render_fill_rect(ren, br)
            sdl.set_draw_color(ren, bd[1], bd[2], bd[3], 255)
            sdl.render_draw_rect(ren, br)
            local tr = ffi.new("SDL_Rect")
            tr.x = br.x + math.floor((br.w - b.badge.w) / 2)
            tr.y = br.y + math.floor((br.h - b.badge.h) / 2)
            tr.w, tr.h = b.badge.w, b.badge.h
            sdl.render_copy(ren, b.badge.tex, nil, tr)
        end
    end
end

-- 主题 / 字号变了：纹理与按钮区都要重做（卡片图按主题无关，保留缓存）
function M:refresh()
    if not self.open then return end
    self:destroy()
    self:drop_cards()
    self:build()
    if self.ctx.v then self.ctx.v.dirty = true end
end

return M
