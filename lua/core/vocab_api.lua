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

-- 统一入口：dispatch("vocab.stats"|"stats", args) → 结果表
-- App 内走 API[op] 直取；非 App 调用方（脚本/测试）用这个，op 带不带前缀都认。
local OPS = { attach = true, stats = true, ns_list = true, lookup = true,
              search = true, coverage = true, state = true }

function M.dispatch(op, args)
    local name = tostring(op or ""):gsub("^vocab%.", "")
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
