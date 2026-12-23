-- lua/core/vocab_card.lua — 词库两个专用模板（HTML → PNG，走 core.card 的 md4c/litehtml/cairo）
--
--   M.cover(args)    {name=, out=, theme=, width=, height=, scale=}  辞典封面（3:4 书本封面）
--   M.wordcard(args) {word=, out=, theme=, book=, page=, ...}        单词卡片（词/音标/词性/释义/出处）
--
-- 版式只用 litehtml 认识的 CSS：绝对定位 + inline-block + linear-gradient + 圆角/阴影（prepass 改写），
-- 不用 flex / grid / transform。
local M = {}

local function load_card()
    local ok, C = pcall(require, "core.card")
    if not ok then ok, C = pcall(require, "card") end
    if not ok then return nil, "card.lua 不可用: " .. tostring(C) end
    return C
end

local function load_style()
    local ok, S = pcall(require, "core.deck_style")
    if not ok then ok, S = pcall(require, "deck_style") end
    if not ok then return nil end
    return S
end

local function esc(s)
    s = tostring(s or "")
    s = s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;")
    return s
end

local function trim(s) return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

-- 默认输出路径
local function default_out(prefix, name, ext)
    local home = os.getenv("HOME") or "/tmp"
    local safe = tostring(name or "vocab"):gsub("[\\/:*?\"<>|%s]", "_")
    return ("%s/%s_%s.%s"):format(home, prefix, safe, ext or "png")
end

local function ensure_png(out)
    out = tostring(out or "")
    if not out:match("%.png$") then out = out .. ".png" end
    return out
end

local function dir_of(path) return (path:match("^(.*)/") or ".") end

local function mkdir_p(dir)
    if not dir or dir == "" or dir == "." then return end
    pcall(function()
        local ok, lfs = pcall(require, "lfs")
        if ok and lfs then return end
    end)
    os.execute(("mkdir -p '%s'"):format(dir:gsub("'", "'\\''")))
end

local function size_of(path)
    local f = io.open(path, "rb")
    if not f then return 0 end
    local sz = f:seek("end") or 0
    f:close()
    return sz
end

-- ───────────────────────────── 辞典封面 ─────────────────────────────
local COVER_W, COVER_H = 420, 580

-- 封面两张图：小图给阅读器首页/更多页的卡片，大图给词表详情页。
--   small: 逻辑 210x290，scale=2 → 420x580 PNG（版式压缩到「大字号」，首页卡片显示
--          约 150x200 px 时缩 0.7 倍仍能读清标题/难度/词数）
--   large: 逻辑 420x580，scale=2 → 840x1168 PNG（完整版式，详情页大图）
local COVER_SIZES = {
    small = { scale = 2, w = 210, h = 290 },
    large = { scale = 2, w = 420, h = 580 },
}
-- 模板版本：改版式时 +1，缓存文件名随之变化（旧图自动失效）
local COVER_VER = 1

local function safe_name(name)
    return (tostring(name or ""):gsub("[\\/:*?\"<>|%s]", "_"))
end

-- 封面缓存目录：$READER_COVER_DIR 或 ~/.local/share/native-reader/covers
function M.cover_dir()
    local env = os.getenv("READER_COVER_DIR")
    if env and env ~= "" then return env end
    local home = os.getenv("HOME") or "/tmp"
    return home .. "/.local/share/native-reader/covers"
end

-- 某份词表某尺寸的缓存 PNG 路径（不保证文件已存在）
function M.cover_path(name, size)
    size = (size == "small") and "small" or "large"
    return ("%s/v%d_%s_%s.png"):format(M.cover_dir(), COVER_VER, size, safe_name(name))
end

-- 单词卡片缓存目录：$READER_CARD_DIR 或 ~/.local/share/native-reader/cards
function M.card_dir()
    local env = os.getenv("READER_CARD_DIR")
    if env and env ~= "" then return env end
    local home = os.getenv("HOME") or "/tmp"
    return home .. "/.local/share/native-reader/cards"
end

local CARD_VER = 1

-- 某个词的单词卡片缓存 PNG 路径（不保证文件已存在）
-- variant="study" 是学习界面左栏的竖版卡（420x580 逻辑）
function M.card_path(word, variant)
    local tag = (variant == "study") and "wcs8" or "wc"
    return ("%s/v%d_%s_%s.png"):format(M.card_dir(), CARD_VER, tag, safe_name(word))
end

local function cover_css(S, col)
    local hi   = S.mix(col, 1.35, 18)
    local mid  = col
    local lo   = S.mix(col, 0.55, 0)
    local deep = S.mix(col, 0.38, 0)
    return ([[
body{margin:0;background:%s;color:#fff;font-family:"TsangerJinKai02";}
.page{padding:0;width:%dpx;height:%dpx;}
.cv{position:relative;width:%dpx;height:%dpx;background:linear-gradient(155deg,%s 0%%,%s 46%%,%s 100%%);}
.cv-spine{position:absolute;left:0;top:0;width:18px;height:%dpx;background:%s;}
.cv-groove{position:absolute;left:18px;top:0;width:2px;height:%dpx;background:%s;}
.cv-top{position:absolute;left:44px;top:38px;width:340px;font-size:12px;color:rgba(255,255,255,0.72);letter-spacing:2px;}
.cv-ns{position:absolute;left:44px;top:70px;font-size:15px;color:rgba(255,255,255,0.88);letter-spacing:1px;}
.cv-title{position:absolute;left:44px;top:122px;width:336px;font-size:34px;line-height:1.32;color:#fff;}
.cv-rule{position:absolute;left:44px;top:332px;width:56px;height:3px;background:rgba(255,255,255,0.65);border-radius:2px;}
.cv-score{position:absolute;left:44px;top:360px;width:340px;}
.cv-score b{font-size:52px;color:#fff;line-height:1.0;}
.cv-score span{font-size:13px;color:rgba(255,255,255,0.70);letter-spacing:1px;}
.cv-meta{position:absolute;left:44px;top:436px;width:340px;font-size:15px;color:rgba(255,255,255,0.86);line-height:1.7;}
.cv-meta i{font-style:normal;color:rgba(255,255,255,0.55);}
.cv-foot{position:absolute;left:44px;top:534px;width:340px;font-size:11px;color:rgba(255,255,255,0.50);letter-spacing:2px;}
.cv-band{position:absolute;right:0;top:66px;padding:6px 14px 6px 16px;background:rgba(0,0,0,0.22);font-size:12px;color:rgba(255,255,255,0.85);border-radius:3px 0 0 3px;}
]]):format(deep, COVER_W, COVER_H, COVER_W, COVER_H, hi, mid, lo, COVER_H,
    S.mix(col, 0.32, 0), COVER_H, S.mix(col, 1.15, 10))
end

-- 小图版式：210x290 逻辑尺寸，只留「科目 / 标题 / 难度 / 词数·排名」四样，字号大
local function cover_css_small(S, col)
    local hi   = S.mix(col, 1.35, 18)
    local lo   = S.mix(col, 0.55, 0)
    local deep = S.mix(col, 0.38, 0)
    return ([[
body{margin:0;background:%s;color:#fff;font-family:"TsangerJinKai02";}
.page{padding:0;width:210px;height:290px;}
.cv{position:relative;width:210px;height:290px;background:linear-gradient(155deg,%s 0%%,%s 46%%,%s 100%%);}
.cv-spine{position:absolute;left:0;top:0;width:9px;height:290px;background:%s;}
.cv-groove{position:absolute;left:9px;top:0;width:1px;height:290px;background:%s;}
.cv-ns{position:absolute;left:22px;top:18px;width:176px;font-size:14px;color:rgba(255,255,255,0.88);letter-spacing:1px;}
.cv-title{position:absolute;left:22px;top:44px;width:174px;font-size:22px;line-height:1.28;color:#fff;}
.cv-rule{position:absolute;left:22px;top:170px;width:30px;height:2px;background:rgba(255,255,255,0.65);border-radius:1px;}
.cv-score{position:absolute;left:22px;top:178px;width:176px;}
.cv-score b{font-size:34px;color:#fff;line-height:1.0;}
.cv-score span{font-size:9px;color:rgba(255,255,255,0.70);}
.cv-meta{position:absolute;left:22px;top:224px;width:176px;font-size:15px;color:rgba(255,255,255,0.90);line-height:1.5;}
.cv-meta i{font-style:normal;color:rgba(255,255,255,0.55);}
]]):format(deep, hi, col, lo, S.mix(col, 0.32, 0), S.mix(col, 1.15, 10))
end

-- args: {name=, size="small"|"large", out=, theme=, scale=, score=, words=, ns=, kind=, rank=, rank_total=}
--   size    封面尺寸档：small=420x580、large=840x1168（out 省略时落到缓存目录对应文件名）
--   out     显式输出路径（省略则用 cover_path(name, size) 的缓存路径）
--   scale   覆盖设备倍率（默认 small=1 / large=2）
function M.cover(args)
    args = args or {}
    local name = trim(args.name)
    if name == "" then return { ok = false, error = "name required" } end
    local size = (args.size == "small") and "small" or "large"
    local size_def = COVER_SIZES[size] or COVER_SIZES.large
    local C, cerr = load_card()
    if not C then return { ok = false, error = cerr } end
    local S = load_style()
    if not S then return { ok = false, error = "deck_style unavailable" } end

    -- 目录/详情：优先 deck_detail（含 rank/score/ns），退到 dict.get
    local info = {}
    local okv, V = pcall(require, "core.vocab_api")
    if not okv then okv, V = pcall(require, "vocab_api") end
    if okv and V and V.dispatch then
        local okd, d = pcall(V.dispatch, "deck_detail", { name = name })
        if okd and type(d) == "table" and d.ok then info = d end
    end
    if not info.name then
        local okd, D = pcall(require, "core.dict")
        if not okd then okd, D = pcall(require, "dict") end
        if okd and D and D.get then
            local g = D.get(name)
            if g then
                info = { name = g.name or name, score = g.score, words = g.words,
                         ns = g.ns, kind = g.kind, rank = g.rank }
            end
        end
    end
    -- 显式参数覆盖
    for _, k in ipairs({ "score", "words", "ns", "kind", "rank", "rank_total" }) do
        if args[k] ~= nil then info[k] = args[k] end
    end
    info.name = info.name or name

    local col = S.hex(info.ns)
    local out = ensure_png(args.out or M.cover_path(info.name, size))
    mkdir_p(dir_of(out))

    local score = tonumber(info.score) or 0
    local words = S.fmt(info.words or 0)
    local ns = S.short(info.ns or "词库")
    local kind = info.kind or ""
    local rank = info.rank
    local rank_total = info.rank_total
    local rank_txt
    if rank and rank_total then
        rank_txt = ("No.%s / %s"):format(S.fmt(rank), S.fmt(rank_total))
    elseif rank then
        rank_txt = "No." .. S.fmt(rank)
    else
        rank_txt = "—"
    end

    local band = kind ~= "" and (ns .. " · " .. kind) or ns
    local body, css
    if size == "small" then
        body = table.concat({
            '<div class="cv">',
            '  <div class="cv-spine"></div><div class="cv-groove"></div>',
            '  <div class="cv-ns">', esc(ns), '</div>',
            '  <div class="cv-title">', esc(info.name), '</div>',
            '  <div class="cv-rule"></div>',
            '  <div class="cv-score"><b>', string.format("%.2f", score),
            '</b></div>',
            '  <div class="cv-meta">', words, ' 词<br/><i>No.</i>',
            rank_txt:gsub("^No%.?", ""), '</div>',
            '</div>',
        }, "\n")
        css = cover_css_small(S, col)
    else
        body = table.concat({
            '<div class="cv">',
            '  <div class="cv-spine"></div><div class="cv-groove"></div>',
            '  <div class="cv-top">NATIVE READER · 词 库</div>',
            '  <div class="cv-ns">', esc(ns), ' · ', esc(S.en(info.ns)), '</div>',
            '  <div class="cv-band">', esc(band), '</div>',
            '  <div class="cv-title">', esc(info.name), '</div>',
            '  <div class="cv-rule"></div>',
            '  <div class="cv-score"><b>', string.format("%.2f", score),
            '</b> <span>难度 / 10</span></div>',
            '  <div class="cv-meta">', words, ' 词<br/><i>排名</i> ', rank_txt, '</div>',
            '  <div class="cv-foot">NATIVE READER</div>',
            '</div>',
        }, "\n")
        css = cover_css(S, col)
    end

    local okr, res = pcall(C.html, body, {
        out = out, width = size_def.w, height = size_def.h + 4,
        scale = tonumber(args.scale) or size_def.scale, theme = args.theme or "moon",
        css = css,
    })
    if not okr then return { ok = false, error = tostring(res) } end
    if size_of(out) < 3000 then
        return { ok = false, error = "出图过小，可能空白: " .. out }
    end
    res.name = info.name
    res.kind = "cover"
    res.size = size
    res.bytes = size_of(out)
    return res
end

-- 缓存版：缓存 PNG 已存在就直接复用（不再排版/光栅化），否则现画一张。
-- args 同 M.cover（force=true 强制重画）
function M.ensure_cover(name, size, args)
    name = trim(name)
    if name == "" then return { ok = false, error = "name required" } end
    size = (size == "small") and "small" or "large"
    local path = M.cover_path(name, size)
    if size_of(path) > 3000 and not (args and args.force) then
        return { ok = true, path = path, cached = true, name = name,
                 kind = "cover", size = size, bytes = size_of(path) }
    end
    local a = {}
    if args then for k, v in pairs(args) do a[k] = v end end
    a.name, a.size, a.out = name, size, path
    return M.cover(a)
end

-- 两张图一起出（辞典详情用大图、首页/更多页小图）：
--   { ok, path=大图, path_large, path_small, large={..}, small={..}, width, height, bytes }
function M.cover_pair(args)
    args = args or {}
    local large = M.ensure_cover(args.name, "large", args)
    if not large.ok then return large end
    local small = M.ensure_cover(args.name, "small", args)
    if not small.ok then return small end
    return { ok = true, name = large.name or args.name, kind = "cover",
             path = large.path, path_large = large.path, path_small = small.path,
             large = large, small = small,
             width = large.width, height = large.height, bytes = large.bytes }
end

-- ───────────────────────────── 单词卡片 ─────────────────────────────
local CARD_W = 760
-- 学习界面左栏用的竖版卡（3:4 书本比例，同辞典封面 420x580）
local CARD_STUDY_W = 420

-- 学习卡版式：照 lite 的 poem_card（宣纸底 + 双线框 + 四角回纹 + 明月 + 朱印）。
-- 只用 absolute / inline-block / linear-gradient / radial-gradient；不用 flex/grid。
local SEAL_RED = "#c3272b"
local function card_css_study(ns)
    local S = load_style()
    local col = S and S.hex(ns) or "#4a5568"
    local r, g, b = S and S.rgb(col) or 74, 85, 104
    local function rgba(a) return ("rgba(%d,%d,%d,%s)"):format(r, g, b, a) end
    return ([[
body{margin:0;background:var(--parchment);color:var(--ink);font-family:"TsangerJinKai02";}
.page{width:auto;margin:0;padding:16px;
  background:linear-gradient(155deg,var(--parchment) 0%%,var(--tint) 52%%,var(--parchment) 100%%);}
.sheet{background:var(--ivory);border:1px solid var(--hairline);
  box-shadow:0 3px 18px rgba(0,0,0,0.10);padding:7px;}
.frame{border:1px solid var(--hairline);padding:2px;}
.frame-in{border:1px solid var(--hairline);padding:24px 26px 16px;position:relative;
  background:linear-gradient(180deg,var(--ivory) 0%%,var(--tint) 100%%);}
.corner{position:absolute;width:18px;height:18px}
.c-tl{left:8px;top:8px;border-left:2px solid %s;border-top:2px solid %s}
.c-tr{right:8px;top:8px;border-right:2px solid %s;border-top:2px solid %s}
.c-bl{left:8px;bottom:8px;border-left:2px solid %s;border-bottom:2px solid %s}
.c-br{right:8px;bottom:8px;border-right:2px solid %s;border-bottom:2px solid %s}
.moon{position:absolute;right:34px;top:14px;width:64px;height:64px;border-radius:32px;
  background:radial-gradient(circle at 50%% 50%%,%s 0%%,%s 70%%,rgba(255,255,255,0) 80%%)}
.moon-rim{position:absolute;right:34px;top:14px;width:64px;height:64px;border-radius:32px;
  border:1px solid %s}
.eyebrow{font-family:"DejaVu Sans Mono";font-size:10px;letter-spacing:2.5px;
  color:var(--stone);text-transform:uppercase}
.wc-word{font-size:40px;line-height:1.16;font-weight:500;margin:12px 0 6px;
  color:var(--brand);letter-spacing:3px}
.wc-phon{font-family:"DejaVu Sans Mono";font-size:13.5px;color:var(--muted);letter-spacing:.5px}
.hr-double{margin:15px 0 0;height:5px;border-top:1px solid var(--hairline);
  border-bottom:1px solid var(--hairline)}
.wc-def{margin-top:16px;padding-left:16px;border-left:2px solid var(--brand)}
.wc-def div{margin:10px 0;font-size:19px;line-height:1.74;color:var(--ink);letter-spacing:.8px}
.wc-def .pos{font-family:"DejaVu Sans Mono";font-size:11px;color:#fff;background:%s;
  border-radius:3px;padding:2px 7px;margin-right:8px;letter-spacing:1px}
.eg{margin-top:14px;padding-top:10px;border-top:1px solid var(--hairline);height:104px}
.eg-h{font-family:"DejaVu Sans Mono";font-size:10px;letter-spacing:2.5px;color:var(--stone)}
.eg-en{margin-top:8px;font-family:"DejaVu Sans";font-size:13px;line-height:1.55;color:var(--ink)}
.eg-zh{margin-top:4px;font-size:12px;line-height:1.5;color:var(--muted)}
.eg-ph{margin-top:11px;height:1px;background:var(--hairline)}
.sign{position:relative;height:50px;margin-top:10px}
.seal{position:absolute;right:0;bottom:0;background:%s;color:#fff;
  border-radius:4px;padding:6px 9px;text-align:center;box-shadow:0 1px 5px rgba(0,0,0,0.18)}
.sr{font-size:15px;line-height:1.32;letter-spacing:3px;font-weight:500}
.foot{margin-top:4px;padding-top:10px;border-top:1px solid var(--hairline);
  font-size:10.5px;color:var(--stone);letter-spacing:.4px;line-height:1.7}
.foot b{color:var(--muted);font-weight:normal}
]]):format(col, col, col, col, col, col, col, col,
           rgba("0.20"), rgba("0.10"), rgba("0.26"), col, SEAL_RED)
end

local function card_css(ns)
    local S = load_style()
    local col = S and S.hex(ns) or "#4a5568"
    local soft = S and S.mix(col, 1.0, 200) or "#eef0f2"
    return ([[
body{margin:0;background:var(--parchment);color:var(--ink);font-family:"TsangerJinKai02";}
.page{padding:0;width:%dpx;}
.wc{position:relative;background:var(--ivory);border:1px solid var(--hairline);border-radius:14px;padding:38px 42px 30px 42px;}
.wc-bar{position:absolute;left:0;top:0;width:8px;height:100%%;background:%s;border-radius:14px 0 0 14px;}
.wc-tag{font-size:12px;color:var(--muted);letter-spacing:2px;}
.wc-word{font-size:46px;line-height:1.15;color:var(--brand);margin-top:10px;}
.wc-phon{font-family:"DejaVu Sans Mono";font-size:17px;color:var(--muted);margin-top:8px;}
.wc-def{font-size:18px;line-height:1.85;color:var(--ink);margin-top:22px;}
.wc-def .pos{display:inline-block;min-width:44px;font-size:14px;color:%s;background:%s;border-radius:4px;padding:1px 8px;margin-right:10px;text-align:center;}
.wc-def div{margin:8px 0;}
.wc-rule{border-top:1px solid var(--hairline);margin-top:24px;}
.wc-foot{font-size:13px;color:var(--muted);margin-top:14px;line-height:1.7;}
.wc-foot b{color:var(--brand);font-weight:normal;}
]]):format(CARD_W, col, col, soft)
end

-- 拆分 def 里的词性：`n. 放任；狂热 vt. 遗弃；放弃` → { {pos="n.", text="放任；狂热"}, ... }
local POS_RE = { "n.", "v.", "vt.", "vi.", "adj.", "adv.", "prep.", "conj.", "num.",
                 "pron.", "art.", "interj.", "aux.", "abbr.", "pl." }
local POS_SET = {}
for _, p in ipairs(POS_RE) do POS_SET[p] = true end

local function split_def(def)
    local out, cur_pos, cur_txt = {}, nil, {}
    for tok in tostring(def or ""):gmatch("%S+") do
        local low = tok:lower()
        if POS_SET[low] and not (low == "v." and cur_pos == nil and false) then
            -- 只有词性 token 是独立词（不含中文）且后面还有内容才切
            if cur_pos then
                out[#out + 1] = { pos = cur_pos, text = table.concat(cur_txt, " ") }
            end
            cur_pos, cur_txt = low, {}
        else
            cur_txt[#cur_txt + 1] = tok
        end
    end
    if cur_pos then
        out[#out + 1] = { pos = cur_pos, text = table.concat(cur_txt, " ") }
    elseif #cur_txt > 0 then
        out[#out + 1] = { pos = "", text = table.concat(cur_txt, " ") }
    end
    return out
end

-- args: {word= | text=, out=, theme=, book=, page=, ns=(覆盖/单科), lookup=已查好的表}
function M.wordcard(args)
    args = args or {}
    local word = trim(args.word or args.text)
    if word == "" then return { ok = false, error = "word required" } end

    local C, cerr = load_card()
    if not C then return { ok = false, error = cerr } end
    local S = load_style()
    if not S then return { ok = false, error = "deck_style unavailable" } end

    local info = args.lookup
    if not info then
        local okv, V = pcall(require, "core.vocab_api")
        if not okv then okv, V = pcall(require, "vocab_api") end
        if not okv or not V then return { ok = false, error = "vocab_api unavailable" } end
        local r = V.dispatch("lookup", { word = word, ns = args.ns })
        if not r or not r.ok then return { ok = false, error = (r and r.error) or "lookup failed" } end
        if not r.found then return { ok = false, error = "not found: " .. word, found = false } end
        info = r
    end

    local ns = args.ns
    if not ns then
        if type(info.ns) == "table" then ns = info.ns[1] else ns = info.ns end
    end

    local out = ensure_png(args.out or default_out("单词卡", info.word or word))
    mkdir_p(dir_of(out))

    local study = (args.variant == "study")
    local parts = split_def(info.def)
    -- 学习卡版面固定：释义最多 4 行，每行截到 22 字，超出省略（否则卡片会撑到屏外）
    local max_rows, row_chars = 4, 22
    if #parts > max_rows then
        local t = {}
        for i = 1, max_rows do t[i] = parts[i] end
        parts = t
    end
    local def_html = {}
    for i, p in ipairs(parts) do
        local txt = p.text
        -- 按 UTF-8 码点截断（不能按字节切，否则会切出半个汉字显示成方块）
        local cps, i = 0, 1
        while i <= #txt do
            local byte = txt:byte(i)
            local len = 1
            if byte >= 0xF0 then len = 4
            elseif byte >= 0xE0 then len = 3
            elseif byte >= 0xC0 then len = 2 end
            i = i + len
            cps = cps + 1
            if cps > row_chars then break end
        end
        if i <= #txt then txt = txt:sub(1, i - 1) .. "..." end
        local pos = p.pos ~= "" and ('<span class="pos">' .. esc(p.pos) .. '</span>') or ""
        def_html[#def_html + 1] = "  <div>" .. pos .. esc(txt) .. "</div>"
    end
    if #def_html == 0 then def_html[1] = '  <div>（暂无释义）</div>' end

    local foot_bits = {}
    if type(info.ns) == "table" and #info.ns > 0 then
        local tags = {}
        for i = 1, math.min(#info.ns, 4) do tags[#tags + 1] = info.ns[i] end
        foot_bits[#foot_bits + 1] = "科目 · " .. esc(table.concat(tags, " / "))
    elseif ns then
        foot_bits[#foot_bits + 1] = "科目 · " .. esc(ns)
    end
    if info.votes then foot_bits[#foot_bits + 1] = "票数 " .. esc(info.votes) end
    if info.forms then foot_bits[#foot_bits + 1] = "词形 " .. esc(info.forms) end
    if args.book or args.page then
        foot_bits[#foot_bits + 1] = "出处 · " .. esc(args.book or "") ..
            (args.page and (" · P" .. tostring(args.page)) or "")
    end

    -- 例句区（版式固定高度，先留位；有 examples 就填，没有就画空行）
    local eg_lines = {}
    local function add_eg(e)
        if type(e) == "table" then
            local en = trim(e.en or e.text or "")
            local zh = trim(e.zh or e.cn or "")
            if en ~= "" then eg_lines[#eg_lines + 1] = { en = en, zh = zh } end
        elseif type(e) == "string" and trim(e) ~= "" then
            eg_lines[#eg_lines + 1] = { en = trim(e) }
        end
    end
    local exs = args.examples or info.examples
    if type(exs) == "table" then
        for _, e in ipairs(exs) do
            if #eg_lines >= 2 then break end
            add_eg(e)
        end
    elseif type(exs) == "string" then
        add_eg(exs)
    end
    local eg_html
    if #eg_lines > 0 then
        local rows = {}
        for i, e in ipairs(eg_lines) do
            local txt = e.en
            if #txt > 96 then txt = txt:sub(1, 93) .. "..." end
            rows[#rows + 1] = '  <div class="eg-en">' .. esc(txt) .. '</div>'
            if e.zh and e.zh ~= "" then
                local zt = e.zh
                if #zt > 60 then zt = zt:sub(1, 57) .. "..." end
                rows[#rows + 1] = '  <div class="eg-zh">' .. esc(zt) .. '</div>'
            end
        end
        eg_html = table.concat({
            '  <div class="eg">',
            '    <div class="eg-h">例 句 · EXAMPLE</div>',
            table.concat(rows, "\n"),
            '  </div>',
        }, "\n")
    else
        -- 占位：固定高度的例句区 + 两条书写线，保证版式稳定
        eg_html = table.concat({
            '  <div class="eg">',
            '    <div class="eg-h">例 句 · EXAMPLE</div>',
            '    <div class="eg-ph"></div>',
            '    <div class="eg-ph"></div>',
            '  </div>',
        }, "\n")
    end

    local body
    if study then
        -- 学习卡：照 lite poem_card 的骨架（宣纸底 + 双线框 + 四角回纹 + 明月 + 朱印）
        local eyebrow = "单 词 卡 · WORD"
        body = table.concat({
            '<div class="page"><div class="sheet"><div class="frame"><div class="frame-in">',
            '  <div class="corner c-tl"></div><div class="corner c-tr"></div>',
            '  <div class="corner c-bl"></div><div class="corner c-br"></div>',
            '  <div class="moon"></div><div class="moon-rim"></div>',
            '  <div class="eyebrow">', eyebrow, '</div>',
            '  <div class="wc-word">', esc(info.word or word), '</div>',
            info.phon and info.phon ~= "" and
                ('  <div class="wc-phon">' .. esc(info.phon) .. '</div>') or "",
            '  <div class="hr-double"></div>',
            '  <div class="wc-def">', table.concat(def_html, "\n"), '</div>',
            eg_html,
            '  <div class="sign"><div class="seal"><div class="sr">詞</div></div></div>',
            '  <div class="foot">', table.concat(foot_bits, " &nbsp;·&nbsp; "), '</div>',
            '</div></div></div></div>',
        }, "\n")
    else
        body = table.concat({
            '<div class="wc">',
            '  <div class="wc-bar"></div>',
            '  <div class="wc-tag">单 词 卡</div>',
            '  <div class="wc-word">', esc(info.word or word), '</div>',
            info.phon and info.phon ~= "" and
                ('  <div class="wc-phon">' .. esc(info.phon) .. '</div>') or "",
            '  <div class="wc-def">', table.concat(def_html, "\n"), '</div>',
            '  <div class="wc-rule"></div>',
            '  <div class="wc-foot">', table.concat(foot_bits, " &nbsp;·&nbsp; "), '</div>',
            '</div>',
        }, "\n")
    end

    local okr, res = pcall(C.html, body, {
        out = out, width = study and CARD_STUDY_W or CARD_W, height = 0,
        scale = tonumber(args.scale) or 2, theme = args.theme or "ink" ,
        css = study and card_css_study(ns) or card_css(ns),
    })
    if not okr then return { ok = false, error = tostring(res) } end
    if size_of(out) < 3000 then
        return { ok = false, error = "出图过小，可能空白: " .. out }
    end
    res.word = info.word or word
    res.kind = "wordcard"
    res.bytes = size_of(out)
    return res
end

M.COVER_W, M.COVER_H, M.CARD_W = COVER_W, COVER_H, CARD_W
M.COVER_SIZES = COVER_SIZES
M.split_def = split_def

return M
