-- tools/vocab_covers.lua — 词库封面生成
--
-- 两种粒度：
--   luajit tools/vocab_covers.lua --overview   # 19 科总览（1 张，每科 1 卡）
--   luajit tools/vocab_covers.lua --books      # 每份词表 1 张封面（19 张按科目分组）
--   luajit tools/vocab_covers.lua --all        # 两种都出（默认）
--
-- 数据源: ~/.local/share/native-reader/vocab/all/INDEX.tsv (file/words/rows)

local HOME = os.getenv("HOME")
local function has_index(d)
    local f = io.open(d .. "/INDEX.tsv", "rb")
    if f then f:close() return true end
    return false
end
-- 仓库根：支持 ./tools/x.lua、tools/x.lua、绝对路径、符号链接调用
local function repo_base()
    local a = (arg and arg[0] or ""):gsub("^@", "")
    local b = a:match("^(.*)/[Tt]ools/[^/]+$")
    if b and b ~= "" then return b end
    if a:match("^[Tt]ools/[^/]+$") then return "." end
    return nil
end

local function vocab_tsv_root()
    local env = os.getenv("READER_VOCAB_ROOT")
    if env and has_index(env) then return env end
    local base = repo_base()
    if base and has_index(base .. "/vocab-data/tsv") then return base .. "/vocab-data/tsv" end
    if has_index("vocab-data/tsv") then return "vocab-data/tsv" end
    return HOME .. "/.local/share/native-reader/vocab/all"
end

local ROOT = vocab_tsv_root()
-- 默认落到仓库 vocab-data/covers/（与备份同目录）；仓库外仍回 $HOME/vocab-covers
local OUTDIR = (function()
    local base = repo_base()
    if base and (base == "." or has_index(base .. "/vocab-data/tsv")) then
        return base .. "/vocab-data/covers"
    end
    return HOME .. "/vocab-covers"
end)()

local mode = "all"
for i = 1, #arg do
    local a = arg[i]
    if a == "--overview" then mode = "overview"
    elseif a == "--books" then mode = "books"
    elseif a == "--all" then mode = "all" end
end

local function sh(cmd)
    local p = io.popen(cmd); local s = p and p:read("*a") or ""; if p then p:close() end; return s
end
local function esc(s)
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end
-- 按 UTF-8 字符计数（Lua # 是字节数，中文会算成 3 倍）
local function utf8_len(s)
    local n = 0
    for _ in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do n = n + 1 end
    return n
end
local function fmt(n)
    local s = tostring(n)
    return (s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

-- ------------------------------------------------------- 每科主题色
local THEME = {
    ["1.全国各大教材版本中小学同步"] = "#3f7a5e",
    ["2.中考"]                        = "#6a8f3d",
    ["2.高考"]                        = "#a9702b",
    ["3.大学英语"]                    = "#2f6f8f",
    ["3.四级"]                        = "#357ab8",
    ["3.专四"]                        = "#2c6a9c",
    ["4.六级"]                        = "#2a5f95",
    ["4.专八"]                        = "#1f4f80",
    ["5.考研"]                        = "#8c3b3b",
    ["6.研究生"]                      = "#7a3f5e",
    ["6.考博"]                        = "#5f3560",
    ["7.托福"]                        = "#1f6f6a",
    ["7.雅思"]                        = "#2b7a78",
    ["8.商务英语"]                    = "#7d6a2b",
    ["8.国际英语"]                    = "#3d6a8f",
    ["8.新世纪英专"]                  = "#4a5f88",
    ["8.新概念英语"]                  = "#6b4f2a",
    ["9.其他（更多）"]                = "#5a5a5a",
    ["9.扇贝英语（IT）"]              = "#2f5f4a",
}
local FALLBACK = "#4a5568"

local SUB_CN = {                     -- 科目短名 + 英文代号（总览/图纸页眉共用）
    ["1.全国各大教材版本中小学同步"] = { "中小学同步", "K-12 同步教材" },
    ["2.中考"]                        = { "中考",       "初中升高中" },
    ["2.高考"]                        = { "高考",       "GAOKAO" },
    ["3.大学英语"]                    = { "大学英语",   "大学英语教材" },
    ["3.四级"]                        = { "四级",       "CET-4" },
    ["3.专四"]                        = { "专四",       "TEM-4" },
    ["4.六级"]                        = { "六级",       "CET-6" },
    ["4.专八"]                        = { "专八",       "TEM-8" },
    ["5.考研"]                        = { "考研",       "KAOYAN" },
    ["6.研究生"]                      = { "研究生",     "硕博研究生" },
    ["6.考博"]                        = { "考博",       "PhD Entrance" },
    ["7.托福"]                        = { "托福",       "TOEFL" },
    ["7.雅思"]                        = { "雅思",       "IELTS" },
    ["8.商务英语"]                    = { "商务英语",   "BEC 商务" },
    ["8.国际英语"]                    = { "国际英语",   "国际英语教程" },
    ["8.新世纪英专"]                  = { "新世纪英专", "New Century" },
    ["8.新概念英语"]                  = { "新概念英语", "新概念" },
    ["9.其他（更多）"]                = { "其他专项",   "医学 / GRE / GMAT / SAT" },
    ["9.扇贝英语（IT）"]              = { "扇贝 · IT",  "SHANBAY IT" },
}
local function sub_cn(d) local t = SUB_CN[d]; return t and t[1] or d:gsub("^%d+%.", "") end
local function sub_en(d) local t = SUB_CN[d]; return t and t[2] or "" end

-- ------------------------------------------------------- 采集：每份词表
local books, order, total_words = {}, {}, 0
for line in sh(string.format("cat '%s/INDEX.tsv'", ROOT)):gmatch("[^\n]+") do
    local rel, w = line:match("^(.-)\t(%d+)\t")
    if rel then
        local dir = rel:match("^([^/]+)/")
        local title = rel:match("([^/]+)%.tsv$")
        if dir and title then
            if not books[dir] then
                books[dir] = {}
                order[#order + 1] = dir
            end
            books[dir][#books[dir] + 1] = { title = title, words = tonumber(w), rel = rel }
            total_words = total_words + tonumber(w)
        end
    end
end
table.sort(order)

-- 每份词表取 1 个样词：从文件 1/3 处起扫，避免所有册都取到开头的 abandon
local function sample_word(rel)
    local path = ROOT .. "/" .. rel
    local h = io.open(path, "rb")
    if not h then return "" end
    local size = h:seek("end") or 0
    h:seek("set", math.floor(size / 3))
    h:read("*l")                                -- 丢掉半行
    local n, pick = 0, ""
    for line in h:lines() do
        n = n + 1
        if n > 200 then break end               -- 行太长/无合适词就放弃，别拖慢
        local w, d = line:match("^([^\t]*)\t[^\t]*\t([^\t]*)")
        if w and #w >= 5 and #w <= 14 and w:match("^[%a%-]+$") and d and d:find("[\228-\233]") then
            pick = w
            break
        end
    end
    h:close()
    return pick
end

-- ------------------------------------------------------- 通用渲染
local function render(svg_path, png_path, parts)
    local f = assert(io.open(svg_path, "wb"))
    f:write(table.concat(parts, "\n"))
    f:close()
    local err = sh(string.format("convert -background none '%s' '%s' 2>&1", svg_path, png_path))
    if err ~= "" then print("  convert: " .. err:sub(1, 200)) end
    return png_path
end

-- ------------------------------------------------------- A. 总览：每科 1 卡
local function build_overview()
    local COLS, CW, CH, GAP, PAD = 5, 300, 190, 18, 56
    local rows = math.ceil(#order / COLS)
    local W = PAD * 2 + COLS * CW + (COLS - 1) * GAP
    local HEAD = 150
    local H = HEAD + rows * CH + (rows - 1) * GAP + PAD + 54
    local g = {}
    local function add(s, ...) g[#g + 1] = select("#", ...) > 0 and string.format(s, ...) or s end

    add('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">', W, H, W, H)
    add('<defs>')
    for i, dir in ipairs(order) do
        local c = THEME[dir] or FALLBACK
        add('<linearGradient id="g%d" x1="0" y1="0" x2="0" y2="1">', i)
        add('<stop offset="0" stop-color="%s" stop-opacity="0.30"/>', c)
        add('<stop offset="1" stop-color="%s" stop-opacity="0.10"/>', c)
        add('</linearGradient>')
        add('<linearGradient id="b%d" x1="0" y1="0" x2="1" y2="0">', i)
        add('<stop offset="0" stop-color="%s"/>', c)
        add('<stop offset="1" stop-color="%s" stop-opacity="0.25"/>', c)
        add('</linearGradient>')
    end
    add('</defs>')
    add('<rect width="%d" height="%d" fill="#14181d"/>', W, H)
    add('<rect x="0" y="0" width="%d" height="%d" fill="#1b2027"/>', W, HEAD)
    add('<text x="%d" y="72" font-family="仓耳今楷02" font-size="40" fill="#e8b44a">英语词库 · %d 科 %d 册</text>',
        PAD, #order, 964)
    add('<text x="%d" y="110" font-family="Noto Sans CJK SC" font-size="17" fill="#8b96a5">%s 词条 · 按原科目分目录保留</text>',
        PAD, fmt(total_words))
    add('<text x="%d" y="110" font-family="Noto Sans CJK SC" font-size="15" fill="#5c6672" text-anchor="end">source: lilinji/English (CC BY-NC-SA 4.0)</text>', W - PAD)

    for i, dir in ipairs(order) do
        local col, row = (i - 1) % COLS, math.floor((i - 1) / COLS)
        local x, y = PAD + col * (CW + GAP), HEAD + row * (CH + GAP)
        local c = THEME[dir] or FALLBACK
        local bs, words = books[dir], 0
        local biggest, biggest_title = 0, ""
        local samples = {}
        for _, b in ipairs(bs) do
            words = words + b.words
            if b.words > biggest then biggest, biggest_title = b.words, b.title end
            if #samples < 3 then
                local sw = sample_word(b.rel)
                local dup = false
                for _, v in ipairs(samples) do if v == sw then dup = true end end
                if sw ~= "" and not dup then samples[#samples + 1] = sw end
            end
        end
        add('<g>')
        add('<rect x="%d" y="%d" width="%d" height="%d" rx="10" fill="url(#g%d)" stroke="%s" stroke-opacity="0.45"/>',
            x, y, CW, CH, i, c)
        add('<rect x="%d" y="%d" width="4" height="%d" fill="%s" rx="2"/>', x, y + 14, CH - 28, c)
        add('<text x="%d" y="%d" font-family="仓耳今楷02" font-size="25" fill="#eef2f6">%s</text>', x + 18, y + 42, esc(sub_cn(dir)))
        add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="13" fill="#b9c4d0">%s</text>', x + 18, y + 64, esc(sub_en(dir)))
        add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="30" font-weight="bold" fill="#ffffff">%s</text>', x + 18, y + 106, fmt(words))
        add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="13" fill="#93a0ae">词条</text>', x + 18 + #fmt(words) * 17, y + 106)
        add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="14" fill="#a9b4c0">共 %d 册</text>', x + 18, y + 128, #bs)
        add('<rect x="%d" y="%d" width="%d" height="5" rx="2.5" fill="#2a3038"/>', x + 18, y + 140, CW - 36)
        add('<rect x="%d" y="%d" width="%d" height="5" rx="2.5" fill="url(#b%d)"/>',
            x + 18, y + 140, math.floor((CW - 36) * math.min(#bs / 190, 1.0)), i)
        add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="12" fill="#6f7c8a">%s</text>',
            x + 18, y + 166, esc(table.concat(samples, " · ")))
        add('</g>')
    end
    local fy = H - 30
    add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="13" fill="#4e5866">数字 = 该科词条总数（含跨表重复；全库去重后 80,146 词）</text>', PAD, fy)
    add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="13" fill="#4e5866" text-anchor="end">native-reader · vocab/all</text>', W - PAD, fy)
    add('</svg>')
    return render(OUTDIR .. "/00-overview.svg", OUTDIR .. "/00-overview.png", g)
end

-- ------------------------------------------------------- B. 每册 1 张封面，按科目分图
local function wrap_title(t, per_line, max_lines)
    max_lines = max_lines or 3
    local lines, cur, n = {}, "", 0
    for ch in t:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
        cur = cur .. ch
        n = n + 1
        if n >= per_line then lines[#lines + 1] = cur; cur = ""; n = 0 end
        if #lines == max_lines then return lines end
    end
    if cur ~= "" and #lines < max_lines then lines[#lines + 1] = cur end
    return lines
end

local function build_books()
    local COLS, CW, CH, GAP, PAD, HEAD = 4, 268, 116, 16, 52, 118
    local MAXR = 12                              -- 每张图最多 12 行（48 册），避免 6000px 长条
    local PER = COLS * MAXR
    local paths = {}
    for si, dir in ipairs(order) do
        local bs = books[dir]
        local c = THEME[dir] or FALLBACK
        local words = 0
        for _, b in ipairs(bs) do words = words + b.words end
        local nsheets = math.ceil(#bs / PER)

        for sh_idx = 1, nsheets do
            local first = (sh_idx - 1) * PER + 1
            local last = math.min(sh_idx * PER, #bs)
            local cnt = last - first + 1
            local rows = math.ceil(cnt / COLS)
            local W = PAD * 2 + COLS * CW + (COLS - 1) * GAP
            local H = HEAD + rows * CH + (rows - 1) * GAP + PAD

            local g = {}
            local function add(s2, ...) g[#g + 1] = select("#", ...) > 0 and string.format(s2, ...) or s2 end
            add('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %d %d">', W, H, W, H)
            add('<rect width="%d" height="%d" fill="#14181d"/>', W, H)
            add('<rect x="0" y="0" width="%d" height="%d" fill="#1b2027"/>', W, HEAD)
            add('<rect x="0" y="0" width="%d" height="3" fill="%s"/>', W, c)
            add('<text x="%d" y="58" font-family="仓耳今楷02" font-size="30" fill="#eef2f6">%s</text>',
                PAD, esc(sub_cn(dir)))
            add('<text x="%d" y="58" font-family="Noto Sans CJK SC" font-size="15" fill="%s" opacity="0.85">%s</text>',
                PAD + utf8_len(sub_cn(dir)) * 31 + 14, c, esc(sub_en(dir)))
            local hdr = string.format("%d 册 · %s 词条 · 一册一张封面", #bs, fmt(words))
            if nsheets > 1 then
                hdr = hdr .. string.format("　（第 %d/%d 张，第 %d–%d 册）", sh_idx, nsheets, first, last)
            end
            add('<text x="%d" y="92" font-family="Noto Sans CJK SC" font-size="15" fill="#93a0ae">%s</text>',
                PAD, esc(hdr))
            add('<text x="%d" y="92" font-family="Noto Sans CJK SC" font-size="13" fill="#4e5866" text-anchor="end">%02d / %02d · vocab/all</text>',
                W - PAD, si, #order)

            for i = first, last do
                local b = bs[i]
                local k = i - first
                local col, row = k % COLS, math.floor(k / COLS)
                local x, y = PAD + col * (CW + GAP), HEAD + row * (CH + GAP)
                local lines = wrap_title(b.title, 15)
                add('<g>')
                add('<rect x="%d" y="%d" width="%d" height="%d" rx="8" fill="#1d232b" stroke="%s" stroke-opacity="0.5"/>',
                    x, y, CW, CH, c)
                add('<rect x="%d" y="%d" width="3" height="%d" fill="%s" rx="1.5"/>', x, y + 10, CH - 20, c)
                for li = 1, #lines do
                    add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="13" fill="#e3e9f0">%s</text>',
                        x + 14, y + 22 + (li - 1) * 17, esc(lines[li]))
                end
                local sw = sample_word(b.rel)
                if sw ~= "" then
                    add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="12" fill="#6f7c8a" font-style="italic">%s</text>',
                        x + 14, y + 22 + #lines * 17 + 14, esc(sw))
                end
                add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="19" font-weight="bold" fill="#ffffff">%s</text>',
                    x + 14, y + CH - 16, fmt(b.words))
                add('<text x="%d" y="%d" font-family="Noto Sans CJK SC" font-size="11" fill="#7a8694">词</text>',
                    x + 14 + #fmt(b.words) * 11, y + CH - 16)
                add('</g>')
            end
            add('</svg>')

            local base = string.format("%s/%02d-%s", OUTDIR, si, (sub_cn(dir):gsub("[/%s·]", "")))
            if nsheets > 1 then base = base .. string.format("-%d", sh_idx) end
            paths[#paths + 1] = render(base .. ".svg", base .. ".png", g)
            print(string.format("  [%02d/%02d] %-12s %3d 册 %s  %s", si, #order, sub_cn(dir), #bs,
                nsheets > 1 and string.format("(%d/%d)", sh_idx, nsheets) or "      ", base .. ".png"))
        end
    end
    return paths
end

-- ------------------------------------------------------- main
assert(io.popen("mkdir -p '" .. OUTDIR .. "'"):close())
print(("词表 %d 册 / %d 科 / %s 词条"):format(964, #order, fmt(total_words)))
if mode == "overview" or mode == "all" then
    print("总览:"); print("  " .. build_overview())
end
if mode == "books" or mode == "all" then
    print("单册封面（按科目分图）:"); build_books()
end
print("输出目录: " .. OUTDIR)
