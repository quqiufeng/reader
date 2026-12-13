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

local M = {}

local HOME = os.getenv("HOME") or ""
local DEFAULT_ROOT = HOME .. "/.local/share/native-reader/vocab/all"

-- ---------------------------------------------------------------- 工具

local function expand(p)
    if p:sub(1, 1) == "~" then return HOME .. p:sub(2) end
    return p
end

local function is_dir(p)
    local ok = os.execute(("test -d '%s'"):format(p))
    return ok == true or ok == 0
end

-- 收 .tsv（目录递归；排除校验/索引文件）
local function collect(path, out)
    out = out or {}
    path = expand(path)
    if is_dir(path) then
        local p = io.popen(("find '%s' -name '*.tsv' -type f 2>/dev/null"):format(path))
        if p then
            for f in p:lines() do
                local base = f:match("([^/]+)$") or ""
                if base ~= "INDEX.tsv" and base ~= "CHECK.tsv" then
                    out[#out + 1] = f
                end
            end
            p:close()
        end
    else
        out[#out + 1] = path
    end
    return out
end

-- 词归一：小写、剥首尾标点（保留词内连字符和撇号）
local function norm_word(w)
    if not w then return nil end
    w = w:lower():gsub("^%s+", ""):gsub("%s+$", "")
    w = w:gsub("\226\128\153", "'")          -- ’ → ' （弯撇号）
    w = w:gsub("^[%p]+", ""):gsub("[%p]+$", "")
    if w == "" then return nil end
    return w
end

-- 词形折叠候选（不追语言学正确，只为提高阅读命中率）
local VOWEL = { a = true, e = true, i = true, o = true, u = true }
local function lemma_candidates(w)
    local c = {}
    local n = #w
    if n > 3 then
        -- 复数 / 三单
        if w:sub(-3) == "ies" then c[#c + 1] = w:sub(1, n - 3) .. "y" end
        if w:sub(-2) == "es" then c[#c + 1] = w:sub(1, n - 2) end
        if w:sub(-1) == "s" and w:sub(-2) ~= "ss" then c[#c + 1] = w:sub(1, n - 1) end
        -- 过去式 / 过去分词
        if w:sub(-3) == "ied" then c[#c + 1] = w:sub(1, n - 3) .. "y" end
        if w:sub(-2) == "ed" then
            local stem = w:sub(1, n - 2)
            c[#c + 1] = stem
            c[#c + 1] = stem .. "e"
            if #stem > 2 and stem:sub(-1) == stem:sub(-2) then
                c[#c + 1] = stem:sub(1, -2)          -- stopped → stop
            end
        end
        -- 现在分词
        if w:sub(-3) == "ing" then
            local stem = w:sub(1, n - 3)
            c[#c + 1] = stem
            c[#c + 1] = stem .. "e"
            if #stem > 2 and stem:sub(-1) == stem:sub(-2) then
                c[#c + 1] = stem:sub(1, -2)          -- running → run
            end
        end
        -- 比较级 / 最高级
        if w:sub(-3) == "est" then c[#c + 1] = w:sub(1, n - 3) end
        if w:sub(-2) == "er" then c[#c + 1] = w:sub(1, n - 2) end
    end
    -- 去重
    local seen, out = {}, {}
    for _, x in ipairs(c) do
        if x ~= w and #x >= 2 and not seen[x] then
            seen[x] = true
            out[#out + 1] = x
        end
    end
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
    paths = paths or { DEFAULT_ROOT }

    local files = {}
    for _, p in ipairs(paths) do collect(p, files) end

    -- word -> { [def] = { votes = n, phon = "...", pos = "..." } }
    local raw = {}
    local nrows, nfiles = 0, 0

    for _, f in ipairs(files) do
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
                            local e = raw[w]
                            if not e then e = {}; raw[w] = e end
                            local d = e[def]
                            if d then
                                d.votes = d.votes + 1
                            else
                                e[def] = { votes = 1, phon = phon or "", pos = pos or "" }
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
        for def, d in pairs(e) do          -- 注意：e 是字符串键的 hash 表，不能用 #e
            nforms = nforms + 1
            if d.votes > best_votes then
                best, best_def, best_votes = d, def, d.votes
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
            }
            nwords = nwords + 1
        end
    end
    raw = nil

    local deck = {
        words   = words,
        size    = nwords,
        files   = nfiles,
        rows    = nrows,
        sources = files,
    }

    if not opts.quiet then
        print(("[vocab] %d 份词表 / %d 行 → %d 词"):format(nfiles, nrows, nwords))
    end

    -- ---------------------------------------------------- 查词

    -- 查词：原词优先，未命中再试词形折叠
    function deck:lookup(word)
        local w = norm_word(word)
        if not w then return nil end
        local hit = self.words[w]
        if hit then return hit, w end
        for _, cand in ipairs(lemma_candidates(w)) do
            local h2 = self.words[cand]
            if h2 then return h2, cand end
        end
        return nil
    end

    -- 直查（不做词形折叠），用来区分「精确命中」和「变形命中」
    function deck:get(word)
        local w = norm_word(word)
        return w and self.words[w] or nil
    end

    function deck:has(word) return self:get(word) ~= nil end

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

        local total, known, lemma_hits = 0, 0, 0
        local seen = {}                    -- word -> 出现次数
        local unknown_map = {}             -- 真未收录
        local lemma_map = {}               -- 变形命中（通过 lemma 折叠才收录）

        for tok in (text or ""):gmatch("[%a][%a%-'’]*") do
            local w = norm_word(tok)
            if w and #w > skip then
                total = total + 1
                seen[w] = (seen[w] or 0) + 1
                local hit, via = self:lookup(w)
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
            if self:lookup(w) then unique_known = unique_known + 1 end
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
        return { files = self.files, rows = self.rows, words = self.size }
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
