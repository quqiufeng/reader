-- lua/ui/bilingual.lua — 双语并排：左栏原文、右栏译文。
--
-- 设计铁律：**原文文档一个字节都不动**。译文是第二份独立文档（临时 TXT，
-- 交给 reader_native 自己排版），所以原文的断行、页数、页码、缓存签名都不变；
-- 右栏宽高不够时只影响右栏自己。
--
-- 粒度：当前页的段落。翻到第 N 页就把第 N 页的段落送去翻译，右栏排这些段落的
-- 中文。段级对齐靠「原文段 → 译文段」一一对应（C 侧 [id] 强约束），任何一段
-- 没译好就跳过那一段，绝不串行。
--
-- 翻译走后端 Hunyuan-MT（ffi/trans），带落盘缓存；缓存命中时右栏是瞬时的。

local M = {}

M.target = os.getenv("READER_TRANS_TARGET") or "Chinese"
M.max_para_chars = 600

local trans
local function T()
    if trans == nil then
        local ok, mod = pcall(require, "ffi/trans")
        trans = (ok and mod) or false
    end
    return trans or nil
end

-- 后端可用（llibreader_trans.so 在 + llama-server 起着 + 模型加载完）
function M.available()
    local t = T()
    return t and t.available() and true or false
end

function M.backend()
    local t = T()
    if not t then return nil end
    return { host = t.host(), available = M.available() }
end

---------------------------------------------------------------------------
-- 段落切分：直接用阅读器自己的「当前页内容文本」接口
--
-- 不自己猜分段：取 lua/ui/page_md.lua 的 M:text_of(idx)（TXT 取 pages，
-- 其余走 rd.page_text），再用它自己的 M.tidy() 把英文硬换行接回段落
-- —— 和 UI 上「文字」按钮导出的正文完全同源，不会出现两套切分。
-- tidy 之后空行才是真段落边界，长段落再按句末切成 <=max 的块。
---------------------------------------------------------------------------

local pmod
local function PM()
    if pmod == nil then
        local ok, mod = pcall(require, "ui.page_md")
        pmod = (ok and mod) or false
    end
    return pmod or nil
end

-- page_md.tidy 只接「下一行小写开头」的续行（怕把新段落接错），遇到
-- "… Ten days later, in" / "March 1946, …" 这种大写开头的折行就断了，译出来
-- 会以「……」收尾。这里只对「够长且没有句末标点」的行再补一轮合并：
-- 短行（CHAPTER ONE / 图注）不动，长度阈值天然把标题排除在外。
-- 句末判定要容忍后置的收尾引号/括号："…to my needs.”" 是段末，不能因为
-- 最后一个是 ” 就当成没说完、把下一段并进来（那正是右栏两段合一的原因）。
-- Lua 5.1 的转义不认 \” 这种，所以按字面逐个剥尾，不用字符类。
local CLOSERS = { "”", "’", '"', "'", "』", "」", "）", ")", "]", "}" }
local function ends_sentence(s)
    local changed = true
    while changed do
        changed = false
        for _, c in ipairs(CLOSERS) do
            if s:sub(-#c) == c then
                s = s:sub(1, #s - #c)
                changed = true
            end
        end
    end
    return s:find("[%.%!%?。！？…]$") ~= nil
end
M.ends_sentence = ends_sentence
local function merge_continuations(text)
    local lines = {}
    for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
        local l = line:gsub("^%s+", ""):gsub("%s+$", "")
        if l ~= "" then lines[#lines + 1] = l end
    end
    local out = {}
    for _, l in ipairs(lines) do
        local prev = out[#out]
        if prev and #prev >= 40 and not ends_sentence(prev) then
            local a, b = prev:sub(-1), l:sub(1, 1)
            if a:match("[\128-\255]") and b:match("[\128-\255]") then
                out[#out] = prev .. l
            else
                out[#out] = prev .. " " .. l
            end
        else
            out[#out + 1] = l
        end
    end
    return out
end
M.merge_continuations = merge_continuations

local SENT = "%.%!%?"

---------------------------------------------------------------------------
-- 只发正文段落：小标题（School / CHAPTER ONE）、图注、页眉页脚这类「短且不以
-- 句末标点收尾」的独立行不送翻译，也不占右栏——送进去只会翻出「学校」这种
-- 孤立的词，把右栏的段落对齐搅乱。
-- 判据：够长（>= min_para_chars）算正文；短的必须在句末标点收尾且 >= min_short
-- 才算正文（这样 "CHAPTER ONE" 被排除，"He was furious." 仍保留）。
---------------------------------------------------------------------------
M.min_para_chars = 40
M.min_short_chars = 24

function M.is_paragraph(p)
    local n = #p
    if n >= M.min_para_chars then return true end
    return n >= M.min_short_chars and ends_sentence(p)
end

-- 长段落按句末切块（不动原文，只决定送翻译的粒度）
-- 切块只是为了控制单次请求大小：块不是段落。groups[i] 记下第 i 块属于原文
-- 第几段，写译文时按 group 拼回一个自然段，右栏才不会一句一段。
function M.split_paras(text, max, groups)
    max = max or M.max_para_chars
    local out = {}
    if not text or text == "" then return out end
    local g = 0
    for para in (text .. "\n"):gmatch("([^\n]*)\n") do
        local p = para:gsub("^%s+", ""):gsub("%s+$", "")
        if p ~= "" then
            g = g + 1
            if not M.is_paragraph(p) then
                -- 小标题 / 图注：既不切块也不送翻译，段号照样占位（groups
                -- 里不会出现这个 g，写译文时自然跳过）。
                goto continue_para
            end
            while #p > max do
                local head = p:sub(1, max)
                local cut
                for i = #head, math.floor(max * 0.4), -1 do
                    local c = head:sub(i, i)
                    if c == "." or c == "!" or c == "?" or c == "。" or c == "！" or c == "？" then
                        cut = i
                        break
                    end
                end
                if not cut then break end
                out[#out + 1] = p:sub(1, cut):gsub("%s+$", "")
                if groups then groups[#out] = g end
                p = p:sub(cut + 1):gsub("^%s+", "")
            end
            if p ~= "" then
                out[#out + 1] = p
                if groups then groups[#out] = g end
            end
            ::continue_para::
        end
    end
    return out
end

-- 同一段落里的块译完要接回一段：中文之间不加空格，中英边界加一个空格。
local function join_cn(a, b)
    if a == nil or a == "" then return b end
    if b == nil or b == "" then return a end
    local l = a:sub(-1)
    local r = b:sub(1, 1)
    local function cjk(c) return c:match("[\128-\255]") ~= nil end
    if cjk(l) and cjk(r) then return a .. b end
    if l:find("%s") then return a .. b end
    return a .. " " .. b
end
M.join_cn = join_cn

-- 当前页的原文段（PDF/TXT：全书页号；EPUB/MOBI：章内页）
-- 文本来源：ctx.get_page_text，即现成的 reader.text 语义接口，不另取一份。
function M.page_paras(ctx, n)
    local R = ctx.get_reader()
    if not R.doc then return {} end
    local txt = ctx.get_page_text and ctx.get_page_text(n)
    if not txt or txt == "" then return {} end
    -- rd.page_text 每个视觉行之间都夹一个空行（MuPDF stext 的产物）。直接喂给
    -- tidy 会被当成段落边界，切出来全是半句，译文就会以「……」收尾。这里先把
    -- 这些假空行压掉，交回 tidy 自己的续行规则去接整段。
    txt = txt:gsub("\r", ""):gsub("\n[ \t]*\n", "\n")
    local pm = PM()
    local groups = {}
    if not pm then return M.split_paras(txt, nil, groups), groups end
    local lines = merge_continuations(pm.tidy(txt))
    local paras = M.split_paras(table.concat(lines, "\n"), nil, groups)
    return paras, groups
end

---------------------------------------------------------------------------
-- 翻译（缓存优先）
---------------------------------------------------------------------------
-- opts.cached_only：只要缓存里有的，不联网（画右栏用，避免卡住 UI 主循环）
-- 返回 list（与 paras 同长，nil = 缺）与 miss 计数
function M.translate(paras, opts)
    local t = T()
    if not t or #paras == 0 then return {}, 0 end
    opts = opts or {}
    if opts.cached_only then
        local c = t.cache()
        local out, miss = {}, 0
        for i, s in ipairs(paras) do
            local hit = c:get(s, M.target)
            if hit then out[i] = hit else miss = miss + 1 end
        end
        return out, miss
    end
    local st = {}
    local out = t.paras(paras, M.target,
        { stats = st, no_fallback = opts.no_fallback, wait = opts.wait }) or {}
    return out, (st.fail or 0) + (st.hit == nil and 0 or 0)
end

------------------------------------------------------------------- async --
-- HTTP 后端（DeepSeek 等）走整批异步：一次提交整页待译段，主循环每帧 poll，
-- 界面不会因为等网络而冻住。本机后端仍是逐段同步（每段 0.2s 可控）。
-- 在线后端是否可用（本机优先时的兜底目标）
function M.api_ready()
    local t = T()
    return t ~= nil and t.api_ready ~= nil and t.api_ready() or false
end

function M.api_mode()
    local t = T()
    return t ~= nil and t.backend and t.backend() == "api"
end

function M.submit_async(list)
    local t = T()
    if not t or not t.submit_async then return -2 end
    return t.submit_async(list, M.target)
end

-- 返回 arr(未就绪为 nil), err
function M.poll_async()
    local t = T()
    if not t or not t.poll_async then return nil, "no backend" end
    return t.poll_async()
end

-- 异步结果落缓存；list 必须是提交时的同一批
function M.cache_put(list, arr)
    local t = T()
    if t and t.cache_put then t.cache_put(list, M.target, arr) end
end

-- 屏幕上最多能落到几段：右栏只显示第一屏，翻整页是白translating。
M.screen_paras = 24

-- 有界翻译：一次最多 limit 段，返回 {done, total, miss}。
-- 调用方（automation / 按键）可以反复调，直到 miss == 0。
-- 注意：这是同步 HTTP，会阻塞主循环；所以每片要小。
function M.translate_page(ctx, n, limit)
    limit = limit or M.screen_paras
    local all = M.page_paras(ctx, n)
    if #all == 0 then return { done = 0, total = 0, miss = 0 } end
    local paras = {}
    for i = 1, math.min(#all, limit) do paras[i] = all[i] end
    local have, miss = M.translate(paras, { cached_only = true })
    local todo = {}
    for i, s in ipairs(paras) do
        if not have[i] then todo[#todo + 1] = s end
    end
    if #todo == 0 then return { done = #paras, total = #paras, miss = 0 } end
    -- 一片只送 min(limit, 8) 段，避免一次阻塞太久
    local slice = {}
    for i = 1, math.min(#todo, 8) do slice[i] = todo[i] end
    M.translate(slice, {})
    local _, left = M.translate(paras, { cached_only = true })
    return { done = #paras - left, total = #paras, miss = left }
end

---------------------------------------------------------------------------
-- 译文排版：写成临时 TXT，交给 reader_native 排（字号/行距/断行与左栏一致）
---------------------------------------------------------------------------
local tmp_seq = 0
local function tmp_path()
    tmp_seq = tmp_seq + 1
    return string.format("%s/native-reader-pair-%d-%d.txt",
        os.getenv("TMPDIR") or "/tmp", os.time(), tmp_seq)
end

-- 返回 doc handle（调用方负责 rd.close），失败 nil
-- groups：paras 每块所属的原文段号；同一段的多个块在这里拼回一个自然段。
function M.open_trans_doc(ctx, paras, trans_list, width, height, groups)
    local lines = {}
    local cur_g, cur
    for i = 1, #paras do
        local t = trans_list[i]
        if t and t ~= "" then
            local g = groups and groups[i] or i
            if cur_g ~= nil and g == cur_g then
                cur = join_cn(cur, t)
                lines[#lines] = cur
            else
                lines[#lines + 1] = t
                cur_g, cur = g, t
            end
        end
    end
    if #lines == 0 then return nil end
    local path = tmp_path()
    local f = io.open(path, "wb")
    if not f then return nil end
    f:write(table.concat(lines, "\n\n"))
    f:close()

    local s = ctx.settings
    local rd = ctx.rd
    local margin = math.min(s.margin, math.floor(width / 8))
    local doc = rd.open(path, s.font_size, s.line_factor, margin, nil, 0, 0)
    os.remove(path)
    if not doc then return nil end
    local n = rd.layout(doc, width, height, s.font_size, s.line_factor, margin)
    if not n or n <= 0 then rd.close(doc); return nil end
    return doc
end

return M
