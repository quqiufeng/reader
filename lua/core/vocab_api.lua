-- lua/core/vocab_api.lua — 词库的 Agent 语义接口（automation socket 用）
--
-- 只做「请求 → 结果」的纯函数转换，不碰 UI、不碰 SDL。UI 侧在
-- lua/ui/app.lua 里把 remote.call 包一层（同 pair.* 的做法），
-- 外部 Agent 通过 JSON Lines 调用：
--
--   {"cmd":"call","fn":"vocab.stats"}
--   {"cmd":"call","fn":"vocab.lookup","word":"abandon","ns":"考研"}
--   {"cmd":"call","fn":"vocab.search","q":"aband","mode":"prefix","limit":10}
--   {"cmd":"call","fn":"vocab.coverage","page":3}          -- 不传 text 就取当前页
--   {"cmd":"call","fn":"vocab.coverage","text":"The algorithm ..."}
--   {"cmd":"call","fn":"vocab.attach"}                     -- 挂默认全库
--   {"cmd":"call","fn":"vocab.attach","path":"/path/vocab.rvd"}
--
-- 设计要点：
--   * 懒加载：进程启动不碰词库，第一次 vocab.* 调用才 mmap（0.03 ms）。
--   * 未挂载 / 载入失败一律返回 {ok=false, error=...}，绝不抛异常打断 UI。
--   * 返回一律裁剪过：不把整条 ns_mask 或无长度的表单塞给 Agent。

-- lua/core 里的模块彼此用裸名 require（vocab_norm / vocab_bin），tools 侧本来
-- 就把 lua/core 放进 package.path；但 App 进程里只有 lua/?.lua，裸名解析不到。
-- 这里从现有模板派生 core/ 变体补进去，不依赖启动方式或 cwd。
local function ensure_core_path()
    local extra = {}
    for p in package.path:gmatch("[^;]+") do
        if p:find("?", 1, true) and not p:find("/core/", 1, true) then
            extra[#extra + 1] = (p:gsub("%?", "core/%?"))
        end
    end
    if #extra > 0 then
        package.path = table.concat(extra, ";") .. ";" .. package.path
    end
end

local function req(name)
    local ok, m = pcall(require, name)
    if ok then return m end
    ok, m = pcall(require, "core." .. name)
    return ok and m or nil, m
end

ensure_core_path()
local V, verr = req("vocab")
local V_ERR = (not V) and ("vocab module unavailable: " .. tostring(verr)) or nil

local M = {}

local deck     -- 当前挂载的词库 deck
local mounted  -- { path=, error=, source= }

local MAX_LIMIT     = 200
local MAX_UNKNOWN   = 30
local MAX_TEXT      = 400000   -- 单次覆盖率统计的文本上限（约 40 万字符）

-- ---------------------------------------------------------------- 内部

local function split_ns(ns)
    -- "考研,托福" / {"考研","托福"} / nil 都接受；返回列表或 nil
    if ns == nil then return nil end
    if type(ns) == "table" then return #ns > 0 and ns or nil end
    ns = tostring(ns)
    if ns == "" then return nil end
    local out = {}
    for part in ns:gmatch("[^,;%s]+") do out[#out + 1] = part end
    return #out > 0 and out or nil
end

local function clamp_limit(n)
    n = tonumber(n) or 20
    if n < 1 then n = 1 end
    if n > MAX_LIMIT then n = MAX_LIMIT end
    return math.floor(n)
end

-- 载入并记住 deck；失败只留错误串，下次重试
local function mount(paths, source)
    if not V then
        deck, mounted = nil, { path = source, error = V_ERR, source = source }
        return nil, V_ERR
    end
    local ok, d = pcall(V.load, paths, {})
    if not ok then
        deck, mounted = nil, { path = source, error = tostring(d), source = source }
        return nil, tostring(d)
    end
    if not d then
        deck, mounted = nil, { path = source, error = "empty vocab", source = source }
        return nil, "empty vocab"
    end
    deck = d
    mounted = { path = d.path or source, source = source, error = nil }
    return d
end

-- 懒挂载：默认全库（数据目录的 vocab.rvd）
local function getd()
    if deck then return deck end
    if mounted and mounted.error and mounted.source == "default" then
        return nil, mounted.error
    end
    return mount(nil, "default")
end

local function deck_stats(d)
    local st = d:stats()
    return {
        words   = st.words,
        decks   = st.ndeck or st.decks or 0,
        ns      = st.ns or {},
        nns     = st.nns or #(st.ns or {}),
        bytes   = st.bytes,
        path    = st.path,
        mapped  = st.mapped,
    }
end

-- ---------------------------------------------------------------- handlers

-- vocab.attach { path? }
--   不带 path → 默认全库；带 path → 该 .rvd 文件或 TSV 目录
function M.attach(args)
    args = args or {}
    local d, err = mount(args.path or nil, args.path and "explicit" or "default")
    if not d then
        return { ok = false, error = err or "attach failed" }
    end
    return { ok = true, attached = true, stats = deck_stats(d) }
end

-- vocab.stats
function M.stats(args)
    local d, err = getd()
    if not d then return { ok = false, error = err or "no vocab attached" } end
    local st = deck_stats(d)
    st.ok = true
    st.attached = true
    return st
end

-- 词库里的科目名列表（供 Agent 发现可用 ns）
function M.ns_list(args)
    local d, err = getd()
    if not d then return { ok = false, error = err or "no vocab attached" } end
    return { ok = true, ns = d:ns_list() }
end

-- vocab.lookup { word, ns? }
function M.lookup(args)
    args = args or {}
    local d, err = getd()
    if not d then return { ok = false, error = err or "no vocab attached" } end
    local word = args.word
    if not word or word == "" then
        return { ok = false, error = "missing word" }
    end
    local o = { ns = split_ns(args.ns) }
    local raw = tostring(word)
    local hit = d:lookup(raw, o)
    if not hit then
        return { ok = true, found = false, word = raw }
    end
    -- 直查与折叠查对比：区分「原形收录」和「靠词形折叠收录」
    local direct = d:get(raw, o) ~= nil
    return {
        ok     = true,
        found  = true,
        word   = hit.word,
        query  = raw,
        direct = direct,          -- false = 变形命中（abandoned → abandon）
        phon   = hit.phon,
        pos    = hit.pos,
        def    = hit.def,
        votes  = hit.votes,
        forms  = hit.forms,       -- 该词在多少份词表中出现过
        ns     = hit.ns or {},    -- 所属科目名
    }
end

-- 命中测试：UI 高频调用（整页几百个词），只回布尔，不建对象、不拆 ns。
-- 走 deck 的 lookup（含词形折叠：algorithms → algorithm），单次约 3 µs。
-- min_votes：只认「至少这么多份词表都收录」的词（高质量词判定用）。
-- min_level：难度下限，低于它（太简单的词）算不命中；0 / nil = 不过滤。
function M.has_word(word, min_votes, min_level)
    if not word or word == "" then return false end
    local d = getd()
    if not d then return false end
    local ok, hit = pcall(d.lookup, d, word)
    if not ok or hit == nil then return false end
    if min_votes and min_votes > 0 and (hit.votes or 0) < min_votes then
        return false
    end
    if min_level and min_level > 0 then
        local lv = M.level_of(hit.word or word)
        if lv and lv > 0 and lv < min_level then return false end
    end
    return true
end

-- 收录广度：votes = 有多少份词表收录这个词（本库 967 份词表，实测上限 422）。
-- 扫一遍全库取最大值当基准，懒计算一次；返回
--   {ok, words, decks, max_votes, core = ceil(ratio*max_votes)}
-- 「80% 的辞典都收录」在本库无法按 decks 直接算（最大只有 43.6%），
-- 所以按相对最强收录度取比值，阈值语义仍是一句话：越接近 max_votes 越「核心」。
local ATTEST = nil
function M.attest()
    if ATTEST then return ATTEST end
    local d, err = getd()
    if not d then return { ok = false, error = err or "no vocab attached" } end
    local mx = 0
    local ok = pcall(function()
        for e in d:each() do
            local v = e.votes or 0
            if v > mx then mx = v end
        end
    end)
    if not ok then return { ok = false, error = "scan failed" } end
    ATTEST = { ok = true, words = d.size, decks = d.ndeck, max_votes = mx }
    return ATTEST
end

-- 「高质量词」票数阈值：ratio 默认 0.8（相对 max_votes）
function M.core_votes(ratio)
    ratio = ratio or 0.8
    local at = M.attest()
    if not at.ok then return nil end
    local t = math.ceil((at.max_votes or 0) * ratio)
    if t < 1 then t = 1 end
    return t, at
end

-- 词难度索引（懒构建、缓存一次）：ffi uint8_t[nwords]，值 = 该词所属最易词表的得分×10。
-- 只有「词表难度标注」用得上（正文标注的难度下限），失败就返回 nil，调用方退回不过滤。
local LEVELS, LEVELS_ERR = nil, nil
function M.levels()
    if LEVELS then return LEVELS end
    if LEVELS_ERR then return nil end
    local d = getd()
    if not d then LEVELS_ERR = "no vocab"; return nil end
    local ok, mod = pcall(require, "core.dict")
    if not ok then ok, mod = pcall(require, "dict") end
    if not ok or not mod or not mod.word_levels then
        LEVELS_ERR = "no dict module"
        return nil
    end
    local ok2, lvl = pcall(mod.word_levels, d)
    if not ok2 or not lvl then LEVELS_ERR = "word_levels failed"; return nil end
    LEVELS = lvl
    return lvl
end

-- 单词难度（0 = 不在任何词表里 / 索引不可用；否则 1.00–10.00）
-- 词形折叠命中时传 hit.word 才是词库里的原形。
function M.level_of(word)
    if not word or word == "" then return nil end
    local lvl = M.levels()
    if not lvl then return nil end
    local d = getd()
    if not d then return nil end
    local ok, i = pcall(d._find, d, word)
    if not ok or not i then return 0 end
    return (lvl[i] or 0) / 10
end

-- vocab.search { q, mode?, scope?, ns?, limit? }
function M.search(args)
    args = args or {}
    local d, err = getd()
    if not d then return { ok = false, error = err or "no vocab attached" } end
    local q = args.q or args.word
    if not q or q == "" then return { ok = false, error = "missing q" } end

    local o = {
        mode        = args.mode,
        scope       = args.scope,
        ns          = split_ns(args.ns),
        max_results = clamp_limit(args.limit),
    }
    local ok, hits, total = pcall(d.search, d, q, o)
    if not ok then
        return { ok = false, error = tostring(hits) }
    end
    hits = hits or {}
    local out = {}
    for i, e in ipairs(hits) do
        out[i] = {
            word  = e.word,
            def   = e.def,
            phon  = e.phon,
            pos   = e.pos,
            votes = e.votes,
            ns    = e.ns or {},
        }
    end
    return { ok = true, q = q, hits = out, total = total or #out }
end

-- vocab.coverage { text? | page?, ns?, skip_short?, unique_only?, unknown_limit? }
--   text 为空时：若给了 page 由外层注入该页文本；都没有则用当前页。
function M.coverage(args)
    args = args or {}
    local d, err = getd()
    if not d then return { ok = false, error = err or "no vocab attached" } end

    local text = args.text
    if type(text) == "table" then text = table.concat(text, "\n") end
    if not text then
        return { ok = false, error = "missing text (pass text, or page for current page)" }
    end
    if #text > MAX_TEXT then text = text:sub(1, MAX_TEXT) end

    local nsl = split_ns(args.ns)
    local ok, c = pcall(d.coverage, d, text, {
        ns          = nsl,
        skip_short  = tonumber(args.skip_short),
    })
    if not ok then return { ok = false, error = tostring(c) } end

    -- 未收录词裁剪：Agent 只要看热点，不需要全量
    local ulim = clamp_limit(args.unknown_limit)
    if ulim > MAX_UNKNOWN then ulim = MAX_UNKNOWN end
    local unknown = {}
    for i, x in ipairs(c.unknown or {}) do
        if i > ulim then break end
        unknown[i] = { word = x.word, count = x.count }
    end
    local lemma = {}
    for i, x in ipairs(c.lemma or {}) do
        if i > ulim then break end
        lemma[i] = { word = x.word, count = x.count }
    end

    return {
        ok            = true,
        chars         = #text,
        total         = c.total,          -- 词次
        known         = c.known,
        ratio         = c.ratio,          -- 0..1
        percent       = math.floor(c.ratio * 1000 + 0.5) / 10,
        unique        = c.unique,
        unique_known  = c.unique_known,
        unique_ratio  = c.unique_ratio,
        lemma_hits    = c.lemma_hits,
        unknown       = unknown,
        unknown_total = #(c.unknown or {}),
        lemma         = lemma,
        ns            = nsl,
    }
end

-- ---------------------------------------------------------------- 待记忆
-- 用户数据，跟词库解耦：vocab.rvd 只读，「待记忆」写独立的 memo.tsv。
-- 无参的 memo_* 才去碰文件，list 之外都不触发全量读盘。

local function memo_mod()
    -- 已加载的实例优先：否则 core.vocab_memo 与 vocab_memo 会各持一份状态
    -- （测试里 set_path 到临时文件的就不是 UI/Agent 正在用的那个了）
    return package.loaded["core.vocab_memo"] or package.loaded["vocab_memo"]
        or (pcall(require, "core.vocab_memo") and package.loaded["core.vocab_memo"])
        or (pcall(require, "vocab_memo") and package.loaded["vocab_memo"])
        or nil
end

-- vocab.memo.add { word, book?, page? }
function M.memo_add(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    local r = m.add(args)
    if r.ok then r.has = true end
    return r
end

-- vocab.memo.remove { word }
function M.memo_remove(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    local r = m.remove(args)
    if r.ok then r.has = false end
    return r
end

-- vocab.memo.toggle { word, book?, page? }
function M.memo_toggle(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    local r = m.toggle(args)
    r.has = (r.removed ~= true)
    return r
end

-- vocab.memo.list { limit?, order?, full?, ns? }
--   默认只给词 / 时间 / 出处（快，不碰词库）；
--   full=true 时逐词 join 词库补 音标 / 词性 / 释义，供复习队列直接用。
function M.memo_list(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    args = args or {}
    local words = m.list(args)
    local res = { ok = true, count = m.count(), words = words,
                  path = m.path() }
    if not args.full then return res end

    local d = getd()
    if not d then
        res.enriched = false
        res.note = "词库未挂载，只返回词表本身（vocab.attach 后可补释义）"
        return res
    end
    res.enriched = true
    local nsl = split_ns(args.ns)
    local miss, hit = 0, 0
    for _, w in ipairs(words) do
        local ok, e = pcall(d.lookup, d, w.word, { ns = nsl })
        e = ok and e or nil
        if e then
            hit = hit + 1
            w.found = true
            w.phon  = e.phon
            w.pos   = e.pos
            w.def   = e.def
            w.forms = e.forms
            w.ns    = e.ns or {}
        else
            miss = miss + 1
            w.found = false
        end
    end
    res.hit, res.miss = hit, miss
    return res
end

-- vocab.memo.export { format?="md"|"tsv"|"json", path?, order? }
--   把待记列表落成一份可带走的清单（手机 / 打印 / 导入别的背单词软件）。
--   默认 $HOME/待记单词_<日期>.md；释义一律从词库补。
function M.memo_export(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    args = args or {}
    local r = M.memo_list({ order = args.order, full = true, ns = args.ns })
    if not r.ok then return r end
    local words = r.words
    if #words == 0 then
        return { ok = true, count = 0, path = nil, note = "待记列表是空的" }
    end

    local fmt = tostring(args.format or "md"):lower()
    if fmt == "markdown" then fmt = "md" end
    local parts = {}
    if fmt == "tsv" then
        parts[1] = "word\tphon\tpos\tdef\tbook\tpage"
        for _, w in ipairs(words) do
            parts[#parts + 1] = ("%s\t%s\t%s\t%s\t%s\t%d"):format(
                w.word, w.phon or "", w.pos or "", (w.def or ""):gsub("\t", " "),
                w.book or "", w.page or 0)
        end
    elseif fmt == "json" then
        local okj, encoded = pcall(function() return require("cjson").encode({
            count = #words, exported = os.time(), words = words }) end)
        if not okj then return { ok = false, error = "cjson unavailable" } end
        parts[1] = encoded
    else
        fmt = "md"
        parts[1] = ("# 待记单词（%d 个）\n"):format(#words)
        for i, w in ipairs(words) do
            local head = ("%d. **%s**"):format(i, w.word)
            if w.phon and w.phon ~= "" then head = head .. " `" .. w.phon .. "`" end
            parts[#parts + 1] = head
            if w.def and w.def ~= "" then
                parts[#parts + 1] = "   - " .. w.def
            else
                parts[#parts + 1] = "   - （词库未收录）"
            end
            if w.book and w.book ~= "" then
                parts[#parts + 1] = ("   - 出处：%s 第 %d 页"):format(w.book, w.page or 0)
            end
        end
    end

    local path = args.path
    if not path or path == "" then
        local home = os.getenv("HOME") or "."
        local stamp = os.date("%Y%m%d")
        local ext = fmt == "md" and "md" or fmt
        path = ("%s/待记单词_%s.%s"):format(home, stamp, ext)
    end
    local f, ferr = io.open(path, "wb")
    if not f then return { ok = false, error = "cannot write " .. tostring(path) .. ": " .. tostring(ferr) } end
    f:write(table.concat(parts, "\n"), "\n")
    f:close()
    return { ok = true, count = #words, path = path, format = fmt,
             hit = r.hit, miss = r.miss }
end

-- vocab.memo.stats → { ok, count, path, oldest, newest }
function M.memo_stats(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    local st = m.stats()
    st.ok = true
    return st
end

-- vocab.memo.has { word }
function M.memo_has(args)
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    return { ok = true, word = tostring((args or {}).word or ""),
             has = m.has((args or {}).word) }
end

-- ---------------------------------------------------------------- 记忆调度
-- memo 回答「背哪些词」，review 回答「今天背哪几个」。两层都 append-only，
-- 调度状态单独成文件（review.tsv），改算法不需要重写生词本。

local function review_mod()
    return package.loaded["core.vocab_review"] or package.loaded["vocab_review"]
        or (pcall(require, "core.vocab_review") and package.loaded["core.vocab_review"])
        or (pcall(require, "vocab_review") and package.loaded["vocab_review"])
        or nil
end

local DAY = 86400

-- 依赖 memodate 的状态快照：新词 / 学习中 / 复习中 / 熟词，外加到期判断
local function classify(st, memots, now)
    if not st then
        return { is_new = true, due = memots, interval = 0, reps = 0, lapses = 0,
                 stage = "new" }
    end
    local stage = "learning"
    if st.interval >= 21 then stage = "mature"
    elseif st.interval >= 1 then stage = "review" end
    if st.lapses and st.lapses >= 8 then stage = "leech" end
    return {
        is_new = false, due = st.due, interval = st.interval,
        ease = st.ease, reps = st.reps, lapses = st.lapses,
        last = st.ts, stage = stage, leech = (st.lapses or 0) >= 8,
    }
end

local function days_until(due, now)
    return math.floor((due - now) / DAY * 10 + 0.5) / 10
end

-- vocab.due { limit?, now?, full?, ns?, include_future?, skip_leech? }
--   到期队列：新词（还没背过）按加入时间排，老词按到期时间排（越逾期越前）。
--   full 默认 true：队列很小（≤ limit），逐词补释义才有用。
function M.due(args)
    args = args or {}
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end

    local now = tonumber(args.now) or rv.now()
    local states = rv.all()
    local want_future = args.include_future and true or false
    local skip_leech = args.skip_leech and true or false

    local items, counts = {}, { total = 0, new = 0, due = 0, future = 0,
                                learning = 0, mature = 0, leech = 0 }
    for _, e in ipairs(m.list({ order = "asc" })) do
        local c = classify(states[e.word], e.ts, now)
        counts.total = counts.total + 1
        if c.is_new then counts.new = counts.new + 1
        elseif c.stage == "mature" then counts.mature = counts.mature + 1
        elseif c.stage == "leech" then counts.leech = counts.leech + 1
        else counts.learning = counts.learning + 1 end

        local is_due = c.due <= now
        if is_due then counts.due = counts.due + 1 else counts.future = counts.future + 1 end
        if (is_due or want_future) and not (skip_leech and c.leech) then
            items[#items + 1] = {
                word = e.word, book = e.book, page = e.page,
                added = e.ts, is_new = c.is_new, stage = c.stage,
                due = c.due, due_in_days = days_until(c.due, now),
                overdue_days = is_due and days_until(now, c.due) or 0,
                interval = c.interval, ease = c.ease, reps = c.reps,
                lapses = c.lapses, leech = c.leech,
            }
        end
    end

    -- 排序：逾期最久的在前，其次新词（按加入时间），最后未到期的
    table.sort(items, function(a, b)
        if (a.due <= now) ~= (b.due <= now) then return a.due <= now end
        if a.due ~= b.due then return a.due < b.due end
        return a.word < b.word
    end)

    local limit = clamp_limit(args.limit)
    if limit < #items then
        local cut = {}
        for i = 1, limit do cut[i] = items[i] end
        items = cut
    end

    local res = { ok = true, now = now, count = #items, total = counts.total,
                  counts = counts, today = rv.today_count(now),
                  reviewed = rv.count(), words = items }

    -- 释义：默认补（队列小，值得）；full=false 可跳过
    if args.full ~= false and #items > 0 then
        local d = getd()
        if d then
            local nsl = split_ns(args.ns)
            local hit, miss = 0, 0
            for _, w in ipairs(items) do
                local ok, e = pcall(d.lookup, d, w.word, { ns = nsl })
                e = ok and e or nil
                if e then
                    hit = hit + 1
                    w.found, w.phon, w.pos, w.def = true, e.phon, e.pos, e.def
                else
                    miss = miss + 1
                    w.found = false
                end
            end
            res.hit, res.miss = hit, miss
        else
            res.note = "词库未挂载，只有词本身（vocab.attach 后可补释义）"
        end
    end
    return res
end

-- vocab.review { word, grade, ts? }  grade: 0..3 / again|hard|good|easy
--   也认中文：没记住|还模糊|已经记住（面板只给这三档）
--   词不在待记列表里会自动加入（既然都在背了，就该出现在队列里）。
function M.review(args)
    args = args or {}
    local m = memo_mod()
    if not m then return { ok = false, error = "vocab_memo unavailable" } end
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    local word = tostring(args.word or "")
    if word == "" then return { ok = false, error = "missing word" } end
    local grade = rv.resolve_grade(args.grade or args.quality or args.g)
    if grade == nil then return { ok = false, error = "bad grade: " .. tostring(args.grade) } end

    local added = false
    if not m.has(word) then
        local a, e = m.add({ word = word, book = args.book, page = args.page })
        if not a or not a.ok then return { ok = false, error = e or a.error } end
        added = true
    end

    local ts = tonumber(args.ts)
    local st, err = rv.grade(word, grade, { ts = ts })
    if not st then return { ok = false, error = err } end
    -- 用同一次评分的时间基准算相对量，测试注入 ts 时结果才可复现
    local now = ts or rv.now()
    return {
        ok = true, word = word, added = added,
        grade = grade, grade_name = rv.GNAME[grade],
        reps = st.reps, lapses = st.lapses, leech = st.leech,
        interval = st.interval, ease = st.ease,
        due = st.due, due_in_days = days_until(st.due, now),
        next_in = st.due - now,
    }
end

-- ---------------------------------------------------------------- 召回 / 会话
-- due 回答「今天有哪些到期」，recall 回答「按什么顺序看」。顺序由
-- review_index 定：背过又到期的在前（逾期越久、忘得越多、ease 越低越靠前），
-- 全新词按加入时间排在后半段 —— 一次只发一批，不要一上来就摊开几百个。

-- 待记列表里的新词要先进调度索引，才排得进今天的队列。
-- memo 只管「背哪些词」，索引只管「哪天背」，两层交会在这一句：
-- 没有调度状态的词 = 新词（due 取加入时间），越早加入越先给。
local tracked_stamp
local function ensure_tracked()
    local m, rv = memo_mod(), review_mod()
    if not m or not rv then return end
    local list = m.list({ order = "asc" })
    local stamp = tostring(m.path()) .. "#" .. #list
    if tracked_stamp == stamp then return end
    tracked_stamp = stamp
    local words = {}
    for i = 1, #list do words[i] = list[i].word end
    rv.track(words)
end

-- 给词补上「怎么读 / 什么意思 / 出自哪本书第几页」，面板与 Agent 都靠它
local function memo_index()
    local m = memo_mod()
    if not m then return nil end
    local map = {}
    for _, e in ipairs(m.list({ order = "asc" })) do
        map[e.word] = e
    end
    return map
end

local function detail(word, nsl, mip)
    local out = { word = word }
    local src = mip and mip[word]
    if src then out.book, out.page = src.book, src.page end
    local d = getd()
    if d then
        local ok, e = pcall(d.lookup, d, word, { ns = nsl })
        e = ok and e or nil
        if e then
            out.found, out.phon, out.pos, out.def = true, e.phon, e.pos, e.def
            out.direct, out.ns = e.direct, e.ns
        else
            out.found = false
        end
    end
    return out
end

-- vocab.recall { limit?, now?, skip_leech?, full?, ns? }
--   有序召回：面板/复习会话取词都走这里。
function M.recall(args)
    args = args or {}
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    ensure_tracked()
    local now = tonumber(args.now) or rv.now()
    local limit = clamp_limit(args.limit)
    local rows = rv.recall({ now = now, limit = limit,
                             skip_leech = args.skip_leech,
                             include_future = args.include_future })
    local nsl = split_ns(args.ns)
    local mip = memo_index()
    local items = {}
    for _, e in ipairs(rows) do
        local r = e.rec
        local it = detail(e.word, nsl, mip)
        it.due = r.due
        it.due_in_days = days_until(r.due, now)
        it.overdue_days = r.due <= now and days_until(now, r.due) or 0
        it.interval, it.ease = r.interval, r.ease
        it.reps, it.lapses = r.reps, r.lapses
        it.is_new = (r.flags or 0) % 2 == 0
        it.stage = it.is_new and "new"
            or ((r.lapses or 0) >= 8 and "leech")
            or (r.interval >= 21 and "mature")
            or (r.interval >= 1 and "review") or "learning"
        items[#items + 1] = it
    end

    -- 计数：整本生词本的真实账，不受 limit 影响
    local fc = rv.forecast({ now = now })
    local st = M.review_stats({ now = now })
    return { ok = true, now = now, count = #items,
             due = fc.overdue, total = st.total or 0,
             new = st.new, learning = st.learning, review = st.review,
             mature = st.mature, leech = st.leech,
             today = st.today, reviewed = st.reviewed,
             future = fc.future, words = items }
end

-- vocab.forecast → 未来几天每天到期多少（面板上的压力条）
function M.forecast(args)
    args = args or {}
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    local fc = rv.forecast({ now = tonumber(args.now) or rv.now() })
    fc.ok = true
    return fc
end

-- 会话：一轮把到期的过完，按「忘记」的当场回到队尾，直到全部通过。
-- 会话状态挂在模块上（一个 app 只有一个复习面板）。
local sess
local sess_view_word
local sess_deck

-- ---------------------------------------------------------------- 单词库（词表目录）
-- 词表目录来自 core/dict（967 份词表，含难度分/词数/科目），
-- 进度来自 vocab_review 的调度状态（这个词表里有多少词已经背过）。

local function dict_mod()
    return req("dict")
end

-- 词表目录里「查得到名字，但词库里没有」的份：整本是词组/句型表，词库只留单词
-- （短语条目在建库时被过滤，0 词的词表也会从 deck 段剔除），所以在目录里也藏起来，
-- 不然点进去「开始学习」会报 deck not found。
local function dict_live(D, d, name)
    if not d or not d.deck_index then return true end     -- 没挂词库就不判
    return d:deck_index(name) ~= nil
end

-- vocab.decks { page?, per? } → 分页列出词表，按难度降序（最难在前）
function M.decks(args)
    args = args or {}
    local D = dict_mod()
    if not D then return { ok = false, error = "dict module unavailable" } end
    local d = getd()
    local all = D.all()
    if d then
        local live = {}
        for _, it in ipairs(all) do
            if dict_live(D, d, it.name) then live[#live + 1] = it end
        end
        all = live
    end
    local per = math.floor(tonumber(args.per) or 12)
    if per < 1 then per = 1 elseif per > 200 then per = 200 end
    local total = #all
    local pages = math.max(1, math.ceil(total / per))
    local page = math.floor(tonumber(args.page) or 1)
    if page < 1 then page = 1 elseif page > pages then page = pages end
    local items, base = {}, (page - 1) * per
    for i = base + 1, math.min(total, base + per) do
        local it = all[i]
        items[#items + 1] = { rank = i, name = it.name, score = it.score,
                              words = it.words, ns = it.ns, kind = it.kind,
                              bucket = it.bucket }
    end
    return { ok = true, total = total, page = page, per = per,
             pages = pages, items = items }
end

-- 词表里已背过的词数（与调度状态求交，只读）
local function deck_progress(name, total_words, now)
    local out = { learned = 0, due = 0, total = total_words or 0,
                  percent = 0, words = 0 }
    local d = getd()
    local rv = review_mod()
    if not d or not rv then return out end
    local idx = d:deck_index(name)
    if not idx then return out end
    local words, n = d:deck_words(idx)
    if not words then return out end
    out.words = tonumber(n) or #words
    if out.total <= 0 then out.total = out.words end
    local states = rv.all()
    for _, w in ipairs(words) do
        local st = states[w]
        if st then
            out.learned = out.learned + 1
            if (st.due or 0) <= now then out.due = out.due + 1 end
        end
    end
    if out.total > 0 then
        out.percent = math.floor(out.learned * 100 / out.total + 0.5)
    end
    return out
end

-- vocab.deck_detail { name } → 词表详情：难度 / 词数 / 学习进度
function M.deck_detail(args)
    args = args or {}
    local D = dict_mod()
    if not D then return { ok = false, error = "dict module unavailable" } end
    local name = args.name or args.deck
    if not name or name == "" then return { ok = false, error = "name required" } end
    local it = D.get(name)
    if not it then return { ok = false, error = "deck not found: " .. tostring(name) } end
    if not dict_live(D, getd(), it.name) then
        return { ok = false, error = "deck not found: " .. tostring(name) }
    end
    local rv = review_mod()
    local now = tonumber(args.now) or (rv and rv.now()) or os.time()
    local prog = deck_progress(name, it.words, now)
    return {
        ok = true, name = it.name, score = it.score, words = it.words,
        ns = it.ns, kind = it.kind, bucket = it.bucket, rank = it.rank,
        rank_total = D.count(),
        learned = prog.learned, due = prog.due, percent = prog.percent,
    }
end

-- 某份词表 + 已有调度状态 → 一份复习会话（新一轮）
local function deck_session(name, args)
    local rv = review_mod()
    if not rv then return nil, "vocab_review unavailable" end
    local d = getd()
    if not d then return nil, "vocab not mounted" end
    local idx = d:deck_index(name)
    if not idx then return nil, "deck not found: " .. tostring(name) end
    local words = d:deck_words(idx) or {}
    local now = tonumber(args.now) or rv.now()
    local states = rv.all()
    local due_l, new_l = {}, {}
    for _, w in ipairs(words) do
        local st = states[w]
        if st then
            if (st.due or 0) <= now then
                due_l[#due_l + 1] = { w = w, due = st.due or 0 }
            end
        else
            new_l[#new_l + 1] = w
        end
    end
    table.sort(due_l, function(a, b) return a.due < b.due end)
    local out = {}
    for _, e in ipairs(due_l) do out[#out + 1] = e.w end
    for _, w in ipairs(new_l) do out[#out + 1] = w end
    local limit = math.floor(tonumber(args.limit) or 20)
    if limit < 1 then limit = 1 elseif limit > MAX_LIMIT then limit = MAX_LIMIT end
    if #out > limit then
        for i = #out, limit + 1, -1 do out[i] = nil end
    end
    return { words = out, rows = {}, i = 0, total = #out, round = 1, pass = 0,
             again = {}, failed = {}, done = (#out == 0), started = now }
end


local function session_view(args)
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    local nsl = split_ns(args and args.ns)
    local w = sess_view_word
    local out = { ok = true, progress = rv.session_report(sess) }
    if w then
        local it = detail(w, nsl, memo_index())
        it.due = nil
        out.word = it
    else
        out.done = true
    end
    return out
end

-- vocab.session { limit?, now?, skip_leech?, restart? } → 开一轮
function M.session(args)
    args = args or {}
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    local deck_name = args.deck and tostring(args.deck) or nil
    if args.restart or not sess or rv.session_report(sess).done then
        if deck_name then
            local s, err = deck_session(deck_name, args)
            if not s then return { ok = false, error = err } end
            sess, sess_deck = s, deck_name
        else
            ensure_tracked()
            local now = tonumber(args.now) or rv.now()
            sess, sess_deck = rv.session({ now = now, limit = args.limit,
                                skip_leech = args.skip_leech }), nil
        end
        sess_view_word = rv.session_next(sess)
    end
    return session_view(args)
end

-- vocab.session_next → 跳过当前词（不评分，直接问下一个）
function M.session_next(args)
    args = args or {}
    local rv = review_mod()
    if not rv or not sess then return { ok = false, error = "no session" } end
    sess_view_word = rv.session_next(sess)
    return session_view(args)
end

-- vocab.session_grade { word?, grade, book?, page? } → 评分后给下一个词
--   词不在待记里会自动加入；grade 0（忘记）本轮结束时再问一遍。
function M.session_grade(args)
    args = args or {}
    local rv = review_mod()
    if not rv or not sess then return { ok = false, error = "no session" } end
    local word = tostring(args.word or sess_view_word or "")
    if word == "" then return { ok = false, error = "no current word" } end
    local g = rv.resolve_grade(args.grade)
    if g == nil then return { ok = false, error = "bad grade: " .. tostring(args.grade) } end
    local st, err = rv.session_grade(sess, word, g)
    if not st then return { ok = false, error = err } end
    sess_view_word = rv.session_next(sess)   -- 评分完才轮到下一个
    local res = session_view(args)
    res.graded = { word = word, grade = g, grade_name = rv.GNAME[g],
                   interval = st.interval, ease = st.ease,
                   due_in_days = days_until(st.due, rv.now()), leech = st.leech }
    return res
end

-- vocab.session_report → 只看进度，不动队列
function M.session_report(args)
    local rv = review_mod()
    if not rv or not sess then return { ok = true, active = false } end
    local r = rv.session_report(sess)
    r.ok, r.active = true, true
    r.deck = sess_deck
    if args and args.full then
        local mip = memo_index()
        r.words = {}
        for i = 1, math.min(#sess.words, clamp_limit(args.limit or 50)) do
            r.words[i] = detail(sess.words[i], nil, mip).word
        end
    end
    return r
end

-- 会话里「当前词」的外部读取（面板/CLI 用）
function M.session_current() return sess_view_word end

-- vocab.review.stats → 队列概况（页脚 / 复习入口用，不含词表）
function M.review_stats(args)
    args = args or {}
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    local m = memo_mod()
    local now = tonumber(args.now) or rv.now()
    local states = rv.all()

    local new, learning, review, mature, leech, due_now = 0, 0, 0, 0, 0, 0
    local memo_total = 0
    if m then
        for _, e in ipairs(m.list({ order = "asc" })) do
            memo_total = memo_total + 1
            local st = states[e.word]
            if not st then
                new = new + 1
                due_now = due_now + 1
            else
                if st.due <= now then due_now = due_now + 1 end
                if (st.lapses or 0) >= 8 then leech = leech + 1
                elseif st.interval >= 21 then mature = mature + 1
                elseif st.interval >= 1 then review = review + 1
                else learning = learning + 1 end
            end
        end
    end
    return { ok = true, now = now, total = memo_total,
             new = new, learning = learning, review = review,
             mature = mature, leech = leech,
             due = due_now, today = rv.today_count(now),
             reviewed = rv.count(), path = rv.path() }
end

-- vocab.review.log { word?, limit? } → 评分流水（倒序）
function M.review_log(args)
    local rv = review_mod()
    if not rv then return { ok = false, error = "vocab_review unavailable" } end
    args = args or {}
    local rows = rv.log({ word = args.word, limit = clamp_limit(args.limit or 50) })
    return { ok = true, count = #rows, records = rows }
end

-- vocab.cover {name, size?, out?, theme?, scale?, force?} → 辞典封面 PNG（core/vocab_card.lua）
--   不给 size/out 时出两张（封面模板的两个尺寸）：
--     path_small = 420x580（首页/更多页卡片） · path_large = 840x1168（词表详情页）
--     同时 path 指向大图，并附 small/large 两个结果表
--   给 size="small"|"large" 或 out="<路径>" 时只出一张
function M.cover(args)
    local ok, W = pcall(require, "core.vocab_card")
    if not ok then ok, W = pcall(require, "vocab_card") end
    if not ok then return { ok = false, error = "vocab_card unavailable: " .. tostring(W) } end
    args = args or {}
    if args.size or args.out then return W.cover(args) end
    return W.cover_pair(args)
end

-- vocab.wordcard {word, out?, theme?, book?, page?, ns?, scale?} → 单词卡片 PNG
function M.wordcard(args)
    local ok, W = pcall(require, "core.vocab_card")
    if not ok then ok, W = pcall(require, "vocab_card") end
    if not ok then return { ok = false, error = "vocab_card unavailable: " .. tostring(W) } end
    return W.wordcard(args or {})
end

-- 统一入口：dispatch("vocab.stats"|"stats", args) → 结果表
-- App 内走 API[op] 直取；非 App 调用方（脚本/测试）用这个，op 带不带前缀都认。
local OPS = { attach = true, stats = true, ns_list = true, lookup = true,
              search = true, coverage = true, state = true,
              memo_add = true, memo_remove = true, memo_toggle = true,
              memo_list = true, memo_has = true, memo_export = true,
              memo_stats = true,
              due = true, review = true, review_stats = true,
              review_log = true,
              recall = true, forecast = true, session = true,
              session_next = true, session_grade = true,
              session_report = true,
              decks = true, deck_detail = true,
              cover = true, wordcard = true }

function M.dispatch(op, args)
    local name = tostring(op or ""):gsub("^vocab%.", ""):gsub("[%.%-]", "_")
    local h = OPS[name] and M[name]
    if not h then return { ok = false, error = "unknown vocab op: " .. tostring(op) } end
    local a = type(args) == "table" and args or {}
    local okr, r = pcall(h, a)
    if not okr then return { ok = false, error = tostring(r) } end
    return r
end

-- 当前挂载状态（不触发载入）
function M.state()
    if not deck then
        return { ok = true, attached = false,
                 error = mounted and mounted.error or nil }
    end
    local st = deck_stats(deck)
    st.ok = true
    st.attached = true
    return st
end

return M
