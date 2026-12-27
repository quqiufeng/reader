-- lua/core/vocab.lua — 词库：载入 TSV / 查词 / 覆盖率统计（纯内存，无 sqlite）
--
-- 合并策略为什么是「多数票」而不是人工科目优先级：
--   实测全库 212 万行 → 81,723 词，其中 72,359 词（88.5%）在所有词表里释义
--   完全一致，没有可选的余地；另有 9,364 词（11.5%）有分歧，但分歧以排版差异
--   为主（"adj. 高架的" vs "adj.高架的"），且多数版压倒性领先
--   （process 被 387 份表采用，其余版本只有 2–9 份）。
--   → 取「被最多份词表采用的释义」就已足够，不需要按科目排优先级。
--
-- 用法：
--   local V = require("vocab")
--   local v = V.load({ "~/.local/share/native-reader/vocab/all/5.考研" })
--   print(v:lookup("abandon").def)
--   local c = v:coverage(text)
--   print(("%d 词 / 覆盖 %.1f%%"):format(c.total, c.ratio * 100))

local bit = require("bit")
local ffi = require("ffi")

local M = {}

local HOME = os.getenv("HOME") or ""
-- 模块自身位置：仓库 <repo>/lua/core/vocab.lua 或安装目录 <app>/lua/core/vocab.lua
local SELF_BASE = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
    :match("^(.*)/lua/core/[^/]+$")
local DEFAULT_RVD  = HOME .. "/.local/share/native-reader/vocab/vocab.rvd"
-- 安装目录自带词库（install.sh / package.sh 把 vocab.rvd 放进 <app>/vocab/）
local SELF_RVD = SELF_BASE and (SELF_BASE .. "/vocab/vocab.rvd") or nil

-- TSV 词表根目录：$READER_VOCAB_ROOT > 仓库内 vocab-data/tsv > 数据目录旧位。
-- 仓库布局把 175 MB 中间产物放在 vocab-data/tsv/（见 tools/vocab_covers.lua），
-- 安装布局仍在 ~/.local/share/native-reader/vocab/all，两者都认。
local function has_index(d)
    local f = io.open(d .. "/INDEX.tsv", "rb")
    if f then f:close() return true end
    return false
end

local DEFAULT_ROOT = (function()
    local env = os.getenv("READER_VOCAB_ROOT")
    if env and has_index(env) then return env end
    local src = (debug.getinfo(1, "S").source or ""):gsub("^@", "")
    local base = src:match("^(.*)/lua/core/[^/]+$")
    if base and has_index(base .. "/vocab-data/tsv") then return base .. "/vocab-data/tsv" end
    if has_index("vocab-data/tsv") then return "vocab-data/tsv" end
    return HOME .. "/.local/share/native-reader/vocab/all"
end)()

-- ---------------------------------------------------------------- 工具

local function expand(p)
    if p:sub(1, 1) == "~" then return HOME .. p:sub(2) end
    return p
end

local function is_dir(p)
    local ok = os.execute(("test -d '%s'"):format(p))
    return ok == true or ok == 0
end

local function exists(p)
    local h = io.open(p, "rb")
    if h then h:close() return true end
    return false
end

-- 有 .rvd 就走 mmap（0.03 ms 打开），没有才回落到 TSV 解析（全库 3.7 s）
local function find_rvd(paths)
    for _, p in ipairs(paths or {}) do
        p = expand(p)
        if p:sub(-4) == ".rvd" then
            if exists(p) then return p end
        elseif is_dir(p) and exists(p .. "/vocab.rvd") then
            return p .. "/vocab.rvd"
        end
    end
    if paths == nil then
        if SELF_RVD and exists(SELF_RVD) then return SELF_RVD end
        if exists(DEFAULT_RVD) then return DEFAULT_RVD end
    end
    return nil
end

-- 科目名 = 词表目录的第一级（"5.考研" → "考研"）。
-- 这就是 namespace：19 个科目目录天然是 19 个分区，不需要额外元数据。
local function clean_ns(s)
    s = (s or ""):gsub("^%d+%.", ""):gsub("%s+$", "")
    if s == "" then return "default" end
    return s
end

local function ns_of(root, file)
    local r = expand(root):gsub("/+$", "")
    if not is_dir(r) then r = r:match("^(.*)/[^/]+$") or r end
    local rel = file
    local pref = r .. "/"
    if file:sub(1, #pref) == pref then rel = file:sub(#pref + 1) end
    local seg = rel:match("^([^/]+)/")
    if seg then return clean_ns(seg) end
    return clean_ns(r:match("([^/]+)$"))
end

M.clean_ns, M.ns_of = clean_ns, ns_of

-- 收 .tsv（目录递归；排除校验/索引文件），每条带 ns
local function collect(path, out)
    out = out or {}
    path = expand(path)
    local function add(f)
        local base = f:match("([^/]+)$") or ""
        if base ~= "INDEX.tsv" and base ~= "CHECK.tsv" and exists(f) then
            out[#out + 1] = { file = f, ns = ns_of(path, f) }
        end
    end
    if is_dir(path) then
        local p = io.popen(("find '%s' -name '*.tsv' -type f 2>/dev/null"):format(path))
        if p then
            for f in p:lines() do add(f) end
            p:close()
        end
    else
        add(path)
    end
    return out
end


-- 归一 / 词形折叠 / 分词 / 哈希统一放 vocab_norm，二进制版必须与之逐字节一致
local norm = require("vocab_norm")
local norm_word       = norm.norm_word
local lemma_candidates = norm.lemma_candidates
local tokens          = norm.tokens


-- ---------------------------------------------------------------- 合并器

-- 两条来源（TSV 文本 / 原始词表 xlsx-xls-txt）共用同一套语义，
-- 保证「TSV 后端」与「.rvd 后端」逐位一致（auto_vocab 会比对）：
--   去重键 = norm_word；释义按「被多少份词表采用」投票取最高；
--   科目掩码按位累加；每份源词表（deck）记自己的唯一词 id 列表。
--
--   local m = M.merger()
--   local d = m:deck_for("5.考研/考研词汇.xlsx", "考研")
--   m:add(d, "abandon", "ə'bændən", "v. 放弃", "v.")
--   local res = m:finish{ decks = true }
function M.merger()
    local ns_list, ns_bit = {}, {}
    local raw = {}                 -- word -> { [def] = {votes,phon,pos}, _ns }
    local pid_of, npids = {}, 0    -- word -> 临时 id（deck 归属用）
    local nrows, nfiles = 0, 0
    local nphrase, ndrop = 0, 0
    local decks, deck_bit = {}, {}

    local function ns_index(name)
        local i = ns_bit[name]
        if i then return i end
        i = #ns_list + 1
        ns_bit[name] = i
        ns_list[i] = { name = name, bit = i - 1, rows = 0, words = 0 }
        return i
    end

    local m = {}

    -- 一份源词表：名字 = 文件名去扩展名；重名按出现顺序加 #2、#3。
    -- 两条来源的收集顺序一致（ns + 文件名），所以名字也一致。
    function m:deck_for(file, nsname)
        local base = (file:match("([^/]+)$") or "deck"):gsub("%.[^.]+$", "")
        local name = base
        if deck_bit[name] then
            local k = 2
            repeat name = base .. "#" .. k; k = k + 1 until not deck_bit[name]
        end
        local d = {
            name = name, ns = nsname, nsi = ns_index(nsname),
            rows = 0, n = 0, cap = 256,
            ids  = ffi.new("uint32_t[?]", 256), seen = {},
        }
        decks[#decks + 1] = d
        deck_bit[name] = #decks
        return d
    end

    -- 撤掉一份读坏的词表（它的词条若已记入 raw 会留在库里，但不会再出现在
    -- deck 列表里；正常全量导入用不到，只给 --from 的坏文件兜底）
    function m:drop_deck(d)
        if not d or not deck_bit[d.name] then return false end
        for k, v in ipairs(decks) do
            if v == d then table.remove(decks, k); break end
        end
        deck_bit[d.name] = nil
        return true
    end

    -- 加一行。坏行（空词/空释义）返回 false，调用方不必自己判。
    -- 含空白的条目（短语/句子，如「a bit of」「account for」）不收：词库按
    -- 「一个词」取（rd_word_at 取词、正文下划线、记忆队列都是单 token），
    -- 短语条目永远命不中，只会在词数和票数里灌水。967 份里有 38 份整本是
    -- 词组/句型表，全被这条挡掉。
    function m:add(d, w, phon, def, pos)
        w = norm_word(w)
        if not (w and def and def ~= "") then return false end
        if w:find("%s") then
            nphrase = nphrase + 1
            return false
        end
        local e = raw[w]
        if not e then e = { _ns = 0 }; raw[w] = e end
        nrows = nrows + 1
        d.rows = d.rows + 1
        local nsid = ns_list[d.nsi]
        nsid.rows = nsid.rows + 1

        local dd = e[def]
        if dd then
            dd.votes = dd.votes + 1          -- 同一释义被多份词表采用
        else
            e[def] = { votes = 1, phon = phon or "", pos = pos or "" }
        end

        -- 一个词在同一科目里只算一次（掩码 + 计数）
        local nmask = 2 ^ (d.nsi - 1)
        if bit.band(e._ns, nmask) == 0 then
            e._ns = bit.bor(e._ns, nmask)
            nsid.words = nsid.words + 1
        end

        -- 该表收录的唯一词（记临时 id，settle 时换成字母序下标）
        if not d.seen[w] then
            d.seen[w] = true
            local p = pid_of[w]
            if not p then
                npids = npids + 1
                p = npids
                pid_of[w] = p
            end
            if d.n == d.cap then
                local cap = d.cap * 2
                local buf = ffi.new("uint32_t[?]", cap)
                ffi.copy(buf, d.ids, d.n * 4)
                d.ids, d.cap = buf, cap
            end
            d.ids[d.n] = p
            d.n = d.n + 1
        end
        return true
    end

    -- 结算：每个词取被最多份词表采用的释义；词按字母序编号
    function m:finish(opts)
        opts = opts or {}
        local list, words, n = {}, {}, 0
        for w, e in pairs(raw) do
            local best, best_def, best_votes, nforms = nil, nil, 0, 0
            local mask = e._ns or 0
            for def, dv in pairs(e) do       -- e 是字符串键的 hash 表，不能用 #e
                if def ~= "_ns" then
                    nforms = nforms + 1
                    if dv.votes > best_votes then
                        best, best_def, best_votes = dv, def, dv.votes
                    end
                end
            end
            if best then
                n = n + 1
                local rec = {
                    word  = w,
                    def   = best_def,
                    phon  = best.phon,
                    pos   = best.pos,
                    votes = best_votes,      -- 有多少份词表收录这个词
                    forms = nforms,          -- 这个词有几种不同释义写法
                    ns_mask = mask,          -- 收录这个词的科目位掩码
                    _pid  = pid_of[w],
                }
                list[n] = rec
                words[w] = rec
            end
        end
        table.sort(list, function(a, b) return a.word < b.word end)

        local idx_of = ffi.new("uint32_t[?]", npids + 1)
        for k = 1, n do
            idx_of[list[k]._pid] = k
            list[k]._pid = nil
        end

        -- deck 归属：临时 id → 正式 id（字母序下标 + 1），再排序（临时 id 的
        -- 出现顺序由文件决定，不是字母序）
        for _, d in ipairs(decks) do
            if opts.decks then
                local ids, k = d.ids, d.n
                local tmp = {}
                for j = 0, k - 1 do tmp[j + 1] = idx_of[ids[j]] end
                table.sort(tmp)
                for j = 1, k do ids[j - 1] = tmp[j] end
                d.words, d.seen = k, nil
            else
                d.ids, d.seen, d.n = nil, nil, nil
            end
        end
        nfiles = #decks
        -- 整本都是短语的词表（过滤后 0 词）：从词表清单里去掉，别留一堆空壳。
        -- 只在带 deck 段（opts.decks）时做——否则上面已经把 d.n 清成 nil 了。
        if opts.decks then
            for k = #decks, 1, -1 do
                local d = decks[k]
                if (d.n or 0) == 0 then
                    table.remove(decks, k)
                    deck_bit[d.name] = nil
                    ndrop = ndrop + 1
                end
            end
        end
        for _, ns in ipairs(ns_list) do ns.mask = 2 ^ ns.bit end
        raw = nil

        return {
            list = list, words = words, size = n, rows = nrows, files = nfiles,
            ns = ns_list, _nsbit = ns_bit, decks = decks,
            phrases = nphrase, dropped = ndrop,
        }
    end

    return m
end

-- clean_ns / ns_of 定义在上方（collect 与 dir_sources 共用）

-- 收原始词表（xlsx/xls/txt），排序规则与 TSV 收集一致
-- exts: "xlsx|xls|txt"（Lua 模式没有分支语法，这里拆成集合判断）
function M.dir_sources(root, exts)
    local want = {}
    for x in (exts or "xlsx|xls|txt"):gmatch("[^|]+") do want[x:lower()] = true end
    root = expand(root)
    local out = {}
    local p = io.popen(("find '%s' -type f 2>/dev/null"):format(root))
    if p then
        for f in p:lines() do
            local e = f:match("%.([^.]+)$")
            local base = (f:match("([^/]+)$") or ""):lower()
            if e and want[e:lower()]
                and base ~= "index.tsv" and base ~= "check.tsv"
                and base:sub(1, 1) ~= "." then
                out[#out + 1] = { file = f, ns = M.ns_of(root, f) }
            end
        end
        p:close()
    end
    table.sort(out, function(a, b)
        if a.ns ~= b.ns then return a.ns < b.ns end
        return a.file < b.file
    end)
    return out
end

-- ---------------------------------------------------------------- 载入

-- load(paths [, opts])
--   paths : 目录或文件（字符串或数组）
--   opts  : { quiet = true }
-- 返回 deck
function M.load(paths, opts)
    opts = opts or {}
    if type(paths) == "string" then paths = { paths } end
    local explicit = paths ~= nil            -- 调用方没给路径才允许用默认 .rvd
    paths = paths or { DEFAULT_ROOT }

    -- 二进制优先；opts.tsv = true 可强制走 TSV（校验/对比用）
    if not opts.tsv then
        local rvd = find_rvd(explicit and paths or nil)
        if rvd then
            local ok, deck = pcall(function() return require("vocab_bin").open(rvd) end)
            if ok and deck then
                deck.source = rvd
                return deck
            end
        end
    end

    local files = {}
    for _, p in ipairs(paths) do collect(p, files) end
    if #files == 0 then
        return nil, "no vocab data under " .. table.concat(paths, ":")
    end
    -- 按 ns 名排序：bit 归属确定，两次构建出的 .rvd 逐字节可比
    table.sort(files, function(a, b)
        if a.ns ~= b.ns then return a.ns < b.ns end
        return a.file < b.file
    end)

    local m = M.merger()
    for _, ent in ipairs(files) do
        local d = m:deck_for(ent.file, ent.ns)
        local h = io.open(ent.file, "rb")
        if h then
            for line in h:lines() do
                if line ~= "" then
                    local w, phon, def, pos =
                        line:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
                    if w then m:add(d, w, phon, def, pos) end
                end
            end
            h:close()
        end
    end
    local res = m:finish({ decks = opts.decks == true })

    local deck = {
        words   = res.words,
        list    = res.list,
        size    = res.size,
        files   = res.files,
        rows    = res.rows,
        ns      = res.ns,         -- [{name, bit, mask, words, rows}]
        decks   = res.decks,      -- 仅在 opts.decks 时给出：[{name, ns, words, rows, ids}]
        _nsbit  = res._nsbit,
    }

    if not opts.quiet then
        print(("[vocab] %d 份词表 / %d 行 → %d 词"):format(res.files, res.rows, res.size))
    end

    -- ---------------------------------------------------- 查词

    -- ---------------------------------------------------- namespace

    -- ns 即科目（考研/托福/四级…）。opt.ns 可给名字或名字数组，
    -- 语义与 lite 的 ns_filter 一致：一条都不给 = 全库，给了就只认并集里的位。
    function deck:ns_mask(spec)
        if spec == nil then return nil end
        if type(spec) == "string" then spec = { spec } end
        local m = 0
        for _, name in ipairs(spec) do
            local i = self._nsbit[name]
            if i then m = bit.bor(m, self.ns[i].mask) end
        end
        return m                     -- 0 = 名字全不认识 → 结果必然为空
    end

    -- 一条词条被哪些科目收录（给 UI 显示「考研/六级/托福」）
    function deck:ns_names(mask)
        local out = {}
        if not mask or mask == 0 then return out end
        for _, n in ipairs(self.ns) do
            if bit.band(mask, n.mask) ~= 0 then out[#out + 1] = n.name end
        end
        return out
    end

    function deck:ns_list()
        local out = {}
        for _, n in ipairs(self.ns) do
            out[#out + 1] = { name = n.name, words = n.words, rows = n.rows }
        end
        return out
    end

    -- ---------------------------------------------------- 查词

    local function in_ns(hit, mask)
        return mask == nil or (hit and bit.band(hit.ns_mask or 0, mask) ~= 0)
    end

    -- 带掩码的查词内核（lookup / coverage 共用）
    function deck:_lookup_masked(word, mask)
        local w = norm_word(word)
        if not w then return nil end
        local hit = self.words[w]
        if hit and in_ns(hit, mask) then return hit, w end
        for _, cand in ipairs(lemma_candidates(w)) do
            local h2 = self.words[cand]
            if h2 and in_ns(h2, mask) then return h2, cand end
        end
        return nil
    end

    -- 查词：原词优先，未命中再试词形折叠
    function deck:lookup(word, o)
        return self:_lookup_masked(word, self:ns_mask(o and o.ns))
    end

    -- 直查（不做词形折叠），用来区分「精确命中」和「变形命中」
    function deck:get(word, o)
        local w = norm_word(word)
        if not w then return nil end
        local hit = self.words[w]
        if not in_ns(hit, self:ns_mask(o and o.ns)) then return nil end
        return hit
    end

    function deck:has(word, o) return self:get(word, o) ~= nil end

    -- 搜索：与二进制后端同一套 opts（mode / scope / ns / max_results）
    --   mode = "prefix"（默认）| "exact" | "substring" | "regex" | "fuzzy"
    --   scope = "word"（默认）| "def" | "any"；中文查询自动切 scope=def
    function deck:search(q, o)
        o = o or {}
        local list = self._list
        if not list then
            list = {}
            for _, e in pairs(self.words) do list[#list + 1] = e end
            self._list = list
        end
        local oo = {}
        for k, v in pairs(o) do oo[k] = v end
        oo.ns_mask = self:ns_mask(o.ns)
        return norm.search(#list, function(i) return list[i] end, q, oo)
    end

    -- ---------------------------------------------------- 覆盖率

    -- coverage(text [, opts])
    --   opts.skip_short  : 忽略长度 <= n 的词（默认 1，即只跳过 1 个字母的）
    --   opts.unique_only : 按去重后的词计算覆盖率
    -- 返回 {
    --   total, known, ratio,       -- 词次
    --   unique, unique_known, unique_ratio,
    --   unknown = { {word=, count=}, ... }   -- 按出现次数降序
    -- }
    function deck:coverage(text, copt)
        copt = copt or {}
        local skip = copt.skip_short or 1

        local mask = self:ns_mask(copt.ns)
        local total, known, lemma_hits = 0, 0, 0
        local seen = {}                    -- word -> 出现次数
        local unknown_map = {}             -- 真未收录
        local lemma_map = {}               -- 变形命中（通过 lemma 折叠才收录）

        for tok in tokens(text) do
            local w = norm_word(tok)
            if w and #w > skip then
                total = total + 1
                seen[w] = (seen[w] or 0) + 1
                local hit, via = self:_lookup_masked(w, mask)
                if hit then
                    known = known + 1
                    if via ~= w then
                        lemma_hits = lemma_hits + 1
                        lemma_map[w] = (lemma_map[w] or 0) + 1
                    end
                else
                    unknown_map[w] = (unknown_map[w] or 0) + 1
                end
            end
        end

        local unique, unique_known = 0, 0
        for w, cnt in pairs(seen) do
            unique = unique + 1
            if self:_lookup_masked(w, mask) then unique_known = unique_known + 1 end
        end

        local function to_list(m)
            local list = {}
            for w, cnt in pairs(m) do
                list[#list + 1] = { word = w, count = cnt }
            end
            table.sort(list, function(a, b)
                if a.count ~= b.count then return a.count > b.count end
                return a.word < b.word
            end)
            return list
        end
        local list = to_list(unknown_map)

        return {
            total        = total,
            known        = known,
            lemma_hits   = lemma_hits,
            lemma        = to_list(lemma_map),
            ratio        = total > 0 and known / total or 0,
            unique       = unique,
            unique_known = unique_known,
            unique_ratio = unique > 0 and unique_known / unique or 0,
            unknown      = list,
        }
    end

    -- 统计摘要
    function deck:stats()
        return { files = self.files, rows = self.rows, words = self.size,
                 ns = self:ns_list() }
    end

    return deck
end

-- ---------------------------------------------------------------- 默认单例

-- 载入默认全库（进程内缓存，重复调用不重复解析）
local default_deck
function M.default(opts)
    if not default_deck then
        default_deck = M.load(nil, opts)
    end
    return default_deck
end

return M
