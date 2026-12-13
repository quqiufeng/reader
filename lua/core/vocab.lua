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

local M = {}

local HOME = os.getenv("HOME") or ""
local DEFAULT_ROOT = HOME .. "/.local/share/native-reader/vocab/all"
local DEFAULT_RVD  = HOME .. "/.local/share/native-reader/vocab/vocab.rvd"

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
    if paths == nil and exists(DEFAULT_RVD) then return DEFAULT_RVD end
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

-- 收 .tsv（目录递归；排除校验/索引文件），每条带 ns
local function collect(path, out)
    out = out or {}
    path = expand(path)
    local function add(f)
        local base = f:match("([^/]+)$") or ""
        if base ~= "INDEX.tsv" and base ~= "CHECK.tsv" then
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
    -- 按 ns 名排序：bit 归属确定，两次构建出的 .rvd 逐字节可比
    table.sort(files, function(a, b)
        if a.ns ~= b.ns then return a.ns < b.ns end
        return a.file < b.file
    end)

    -- word -> { [def] = { votes = n, phon = "...", pos = "..." } }
    local raw = {}
    local nrows, nfiles = 0, 0

    local ns_list, ns_bit, ns_rows, ns_words = {}, {}, {}, {}
    local function ns_index(name)
        local i = ns_bit[name]
        if i then return i end
        i = #ns_list + 1
        ns_bit[name] = i
        ns_list[i] = { name = name, bit = i - 1, rows = 0, words = 0 }
        ns_rows[name], ns_words[name] = 0, 0
        return i
    end

    for _, ent in ipairs(files) do
        local f, nsname = ent.file, ent.ns
        local nsi = ns_index(nsname)
        local nsid = ns_list[nsi]
        local nmask = 2 ^ (nsi - 1)
        local h = io.open(f, "rb")
        if h then
            nfiles = nfiles + 1
            for line in h:lines() do
                if line ~= "" then
                    local w, phon, def, pos =
                        line:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
                    if w then
                        w = norm_word(w)
                        if w and def and def ~= "" then
                            nrows = nrows + 1
                            nsid.rows = nsid.rows + 1
                            local e = raw[w]
                            if not e then
                                e = { _ns = 0 }
                                raw[w] = e
                            elseif not e._ns then
                                e._ns = 0
                            end
                            if not e[def] then
                                e[def] = { votes = 1, phon = phon or "", pos = pos or "" }
                            else
                                e[def].votes = e[def].votes + 1
                            end
                            -- 一个词在同一科目里只算一次（掩码 + 计数）
                            if bit.band(e._ns, nmask) == 0 then
                                e._ns = bit.bor(e._ns, nmask)
                                nsid.words = nsid.words + 1
                            end
                        end
                    end
                end
            end
            h:close()
        end
    end

    -- 结算：每个词取被最多份词表采用的释义
    local words = {}
    local nwords = 0
    for w, e in pairs(raw) do
        local best, best_def, best_votes, nforms = nil, nil, 0, 0
        local mask = e._ns or 0
        for def, d in pairs(e) do          -- 注意：e 是字符串键的 hash 表，不能用 #e
            if def ~= "_ns" then
                nforms = nforms + 1
                if d.votes > best_votes then
                    best, best_def, best_votes = d, def, d.votes
                end
            end
        end
        if best then
            words[w] = {
                word  = w,
                def   = best_def,
                phon  = best.phon,
                pos   = best.pos,
                votes = best_votes,       -- 有多少份词表收录这个词
                forms = nforms,           -- 这个词有几种不同释义写法
                ns_mask = mask,           -- 收录这个词的科目位掩码
            }
            nwords = nwords + 1
        end
    end
    raw = nil

    for _, n in ipairs(ns_list) do n.mask = 2 ^ n.bit end

    local deck = {
        words   = words,
        size    = nwords,
        files   = nfiles,
        rows    = nrows,
        sources = files,
        ns      = ns_list,        -- [{name, bit, mask, words, rows}]
        _nsbit  = ns_bit,         -- name -> 1 基下标
    }

    if not opts.quiet then
        print(("[vocab] %d 份词表 / %d 行 → %d 词"):format(nfiles, nrows, nwords))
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
