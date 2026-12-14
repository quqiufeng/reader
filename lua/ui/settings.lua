-- 设置面板：主题 / 字号 / 行距 / 边距。
local themes = require("ui.themes")

local M = {}

local list = require("ui.list")
M.__index = M

local BACKENDS = { "auto", "local", "api", "off" }
local BACKEND_NAMES = { ["auto"] = "本机优先", ["local"] = "只本机",
    ["api"] = "只在线", ["off"] = "关闭" }

-- 文本行（API Key / 模型）可现场编辑：Enter 或 → 进入，Esc 取消。
-- API 地址写死在 lua/ffi/api.lua 的 ENDPOINT，面板里不给改，免得手误。
local TEXT_ROWS = { [6] = "trans_api_key", [7] = "trans_api_model" }
local ROW_COUNT = 9
-- 行数上限对外暴露：remote 的 row 钳位要用它，别再写死 4
M.ROW_COUNT = ROW_COUNT

-- 英文词标注：off / core(高质量词) / hit(词库命中) / new(生词)
-- 单一真源在 ui.word_mark，这里只做显示与循环
local WM = require("ui.word_mark")
local UNDERLINE_ORDER = WM.ORDER
local UNDERLINE_NAMES = WM.NAMES
-- 难度下限：0(不限) → 小学 → 初中 → 高中 → 四级六级 → 考研 → 托福雅思 → 专八
local LEVEL_ORDER = WM.LEVEL_ORDER

local function mask(key)
    key = key or ""
    if #key <= 8 then return string.rep("*", #key) end
    return key:sub(1, 4) .. string.rep("*", math.min(16, #key - 8)) .. key:sub(-4)
end

local function cycle(list, value, delta)
    local idx, best = 1, math.huge
    for i, x in ipairs(list) do
        if x == value then idx = i; best = 0; break end
        local d = math.abs(x - (tonumber(value) or x))
        if d < best then idx, best = i, d end
    end
    idx = ((idx - 1 + delta) % #list) + 1
    return list[idx]
end

function M.new(ctx)
    return setmetatable({
        ctx = ctx,
        open = false,
        selected = 1,
        texs = {},
        edit = nil,
    }, M)
end

function M:destroy()
    local sdl = self.ctx.sdl
    for _, t in ipairs(self.texs) do sdl.destroy_texture(t.tex) end
    self.texs = {}
    for _, k in ipairs({ "title", "hint" }) do
        local tex = self[k .. "_tex"]
        if tex then sdl.destroy_texture(tex); self[k .. "_tex"] = nil end
    end
end

function M:close()
    self:destroy()
    self.open = false
end

function M:rows()
    local s = self.ctx.get_settings()
    local bk = s.trans_backend or "auto"
    local be = BACKEND_NAMES[bk] or "本机优先"
    if bk == "auto" then
        -- 本机优先：Key 只是兜底，没有也不拦着用本机
        if (s.trans_api_key or "") == "" then
            be = be .. "（无在线兜底）"
        else
            be = be .. "（→ api.deepseek.com）"
        end
    elseif bk == "api" then
        if (s.trans_api_key or "") == "" then
            be = be .. "（缺 Key，api.deepseek.com）"
        else
            be = be .. "（api.deepseek.com）"
        end
    end
    local function textval(row, v, placeholder)
        if self.edit and self.edit.row == row then return v .. "▏" end
        if (v or "") == "" then return placeholder end
        return v
    end
    return {
        "主题      " .. (themes.NAMES[s.theme] or s.theme),
        string.format("字号      %d", s.font_size),
        string.format("行距      %.1f", s.line_factor),
        string.format("边距      %d", s.margin),
        "翻译后端  " .. be,
        "API Key   " .. textval(6, mask(s.trans_api_key), "(未填)"),
        "模型      " .. textval(7, s.trans_api_model, "deepseek-chat"),
        "英文标注  " .. (UNDERLINE_NAMES[s.underline or "core"] or "高质量词"),
        "标注难度  " .. WM.level_name(tonumber(s.min_level) or WM.LEVEL_DEFAULT) .. "以上",
    }
end

function M:rebuild()
    local ctx = self.ctx
    for _, t in ipairs(self.texs) do ctx.sdl.destroy_texture(t.tex) end
    local rows = self:rows()
    self.texs, self.selected = list.rebuild({
        ttf = ctx.ttf, ren = ctx.ren, font = ctx.get_fonts(),
        theme = ctx.get_theme(), items = rows,
        selected = self.selected, visible = math.max(1, #rows),
        text = function(row) return row end,
    })
end

function M:build_texts()
    local ctx = self.ctx
    local v = ctx.v
    local _, f_title, f_page = ctx.get_fonts()
    local theme = ctx.get_theme()
    if self.title_tex then ctx.sdl.destroy_texture(self.title_tex); self.title_tex = nil end
    if self.hint_tex then ctx.sdl.destroy_texture(self.hint_tex); self.hint_tex = nil end
    self.title_tex, self.title_w, self.title_h = v.make_text("设置", f_title, theme.ink)
    self.hint_tex, self.hint_w, self.hint_h = v.make_text(
        self.edit and "Enter 确认 · Esc 取消 · 直接输入"
            or "↑/↓ 选择 · ←/→ 调整 · Enter 编辑 · S/Esc 关闭", f_page, theme.muted)
end

function M:show()
    local ctx = self.ctx
    ctx.close_others()
    self.open = true
    self.selected = 1
    self:build_texts()
    self:rebuild()
end

function M:toggle()
    if self.open then self:close() else self:show() end
end

function M:refresh()
    if not self.open then return end
    self:build_texts()
    self:rebuild()
end

function M:move(delta)
    if self.edit then return end
    self.selected = math.max(1, math.min(ROW_COUNT, self.selected + delta))
    self:rebuild()
end

function M:adjust(delta)
    local ctx = self.ctx
    local s = ctx.get_settings()
    if self.selected == 1 then
        s.theme = cycle(themes.ORDER, s.theme, delta)
    elseif self.selected == 2 then
        s.font_size = cycle(themes.FONT_ORDER, s.font_size, delta)
    elseif self.selected == 3 then
        s.line_factor = cycle(themes.LINE_ORDER, s.line_factor, delta)
    elseif self.selected == 4 then
        s.margin = cycle(themes.MARGIN_ORDER, s.margin, delta)
    elseif self.selected == 5 then
        s.trans_backend = cycle(BACKENDS, s.trans_backend or "auto", delta)
    elseif self.selected == 8 then
        s.underline = cycle(UNDERLINE_ORDER, s.underline or "core", delta)
    elseif self.selected == 9 then
        s.min_level = cycle(LEVEL_ORDER, tonumber(s.min_level) or WM.LEVEL_DEFAULT, delta)
    elseif TEXT_ROWS[self.selected] then
        self:begin_edit(self.selected)
        return
    end
    -- 标注只影响绘制，不需要重排
    if self.selected >= 2 and self.selected ~= 8 and self.selected ~= 9 then
        ctx.v.pending_layout = ctx.v.reflow
    end
    ctx.apply()
end

------------------------------------------------------------------ editing --
function M:begin_edit(row)
    local ctx = self.ctx
    local s = ctx.get_settings()
    local field = TEXT_ROWS[row]
    if not field then return end
    self.edit = { row = row, field = field, buf = s[field] or "" }
    if ctx.sdl.start_text_input then ctx.sdl.start_text_input() end
    self:rebuild()
    ctx.v.dirty = true
end

function M:end_edit(commit)
    local ctx = self.ctx
    local e = self.edit
    self.edit = nil
    if ctx.sdl.stop_text_input then ctx.sdl.stop_text_input() end
    if e and commit then
        ctx.get_settings()[e.field] = e.buf
        ctx.save_settings()
        self:sync_backend()
    end
    self:rebuild()
    ctx.v.dirty = true
end

function M:commit_edit() self:end_edit(true) end
function M:cancel_edit() self:end_edit(false) end

function M:text(txt)
    if not self.edit or not txt or txt == "" then return end
    self.edit.buf = self.edit.buf .. txt
    self:rebuild()
    self.ctx.v.dirty = true
end

function M:backspace()
    if not self.edit then return end
    local b = self.edit.buf
    -- 按 UTF-8 字符删，别把多字节字符切一半
    local n = 0
    for i = #b, 1, -1 do
        if b:byte(i) < 0x80 or b:byte(i) >= 0xC0 then n = i break end
    end
    self.edit.buf = (n and n > 1) and b:sub(1, n - 1) or ""
    self:rebuild()
    self.ctx.v.dirty = true
end

-- 改了后端/地址/key/模型就立刻接线，不用重启
function M:sync_backend()
    local ok, T = pcall(require, "ffi/trans")
    if not ok or not T or not T.setup then return end
    local s = self.ctx.get_settings()
    T.setup({
        backend = s.trans_backend,
        key = s.trans_api_key,
        model = s.trans_api_model,
    })
end

function M:draw()
    local ctx = self.ctx
    local W, H = ctx.get_wh()
    local theme = ctx.get_theme()
    local top, line_h = ctx.get_list_layout()
    ctx.panel.frame(ctx.ren, W, H, theme, ctx.v.ui_scale,
        self.title_tex, self.title_w, self.title_h, nil, 0, 0)
    ctx.panel.items(ctx.ren, W, theme, ctx.v.ui_scale, top, line_h,
        self.texs, self.selected, nil, 0, 0)
    ctx.panel.hint(ctx.ren, H, ctx.v.ui_scale, self.hint_tex, self.hint_w, self.hint_h)
end

return M
