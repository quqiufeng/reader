-- lua/core/vocab_norm.lua — 词归一 / 词形折叠 / 分词 / 哈希（vocab.lua 与 vocab_bin.lua 共用）
--
-- 抽出来是因为 TSV 版和二进制版必须用完全一样的归一与哈希，否则同一个词
-- 在两条路径上会给出不同的命中结果，覆盖率数字就对不上了。
local bit = require("bit")

local M = {}

-- 归一：小写、剥首尾标点、弯撇号 ’ → '（here’s / it’s 会踩坑）
local function norm_word(w)
    if not w then return nil end
    w = w:lower():gsub("^%s+", ""):gsub("%s+$", "")
    w = w:gsub("\226\128\153", "'")
    w = w:gsub("^[%p]+", ""):gsub("[%p]+$", "")
    if w == "" then return nil end
    return w
end

-- 词形折叠候选（不追语言学正确，只为提高阅读命中率）
local function lemma_candidates(w)
    local c = {}
    local n = #w
    if n > 3 then
        if w:sub(-3) == "ies" then c[#c + 1] = w:sub(1, n - 3) .. "y" end
        if w:sub(-2) == "es"  then c[#c + 1] = w:sub(1, n - 2) end
        if w:sub(-1) == "s" and w:sub(-2) ~= "ss" then c[#c + 1] = w:sub(1, n - 1) end
        if w:sub(-3) == "ied" then c[#c + 1] = w:sub(1, n - 3) .. "y" end
        if w:sub(-2) == "ed" then
            local stem = w:sub(1, n - 2)
            -- 裸词干至少 3 字母：used → "us" 会撞上代词 us，using 同理
            if #stem >= 3 then c[#c + 1] = stem end
            c[#c + 1] = stem .. "e"
            if #stem > 2 and stem:sub(-1) == stem:sub(-2, -2) then
                c[#c + 1] = stem:sub(1, -2)          -- stopped → stop
            end
        end
        if w:sub(-3) == "ing" then
            local stem = w:sub(1, n - 3)
            if #stem >= 3 then c[#c + 1] = stem end  -- using → "us" 是错的
            c[#c + 1] = stem .. "e"                  -- using → use
            if #stem > 2 and stem:sub(-1) == stem:sub(-2, -2) then
                c[#c + 1] = stem:sub(1, -2)          -- running → run
            end
        end
        if w:sub(-3) == "est" then c[#c + 1] = w:sub(1, n - 3) end
        if w:sub(-2) == "er"  then c[#c + 1] = w:sub(1, n - 2) end
    end
    local seen, out = {}, {}
    for _, x in ipairs(c) do
        if x ~= w and #x >= 2 and not seen[x] then
            seen[x] = true
            out[#out + 1] = x
        end
    end
    return out
end

-- 分词：字母开头，词内允许连字符与撇号
local function tokens(text)
    return (text or ""):gmatch("[%a][%a%-'’]*")
end

-- 32 位哈希（bin 文件的桶下标要用它，读侧写侧必须一致）
-- h*65599 最大 2.8e14 < 2^53，double 精确，再 band 回 32 位，不丢精度。
local function hash(s)
    local h = 2166136261
    for i = 1, #s do
        h = bit.band(h * 65599 + s:byte(i), 0xffffffff)
    end
    return h
end

-- ---------------------------------------------------------------- 编辑距离

-- 带状 DP：只算 |i-j| <= maxd 的对角带，超了直接放弃。
-- （首版用「行最小值 > maxd 就剪枝」，会漏词，已废。）
local function edit_distance(a, b, maxd)
    local la, lb = #a, #b
    if math.abs(la - lb) > maxd then return nil end
    local INF = maxd + 1
    local prev, cur = {}, {}
    for j = 0, lb do prev[j] = (j <= maxd) and j or INF end
    for i = 1, la do
        local lo, hi = i - maxd, i + maxd
        if lo < 0 then lo = 0 end
        if hi > lb then hi = lb end
        if lo > 0 then cur[lo - 1] = INF else cur[0] = i end
        local ca = a:byte(i)
        local row_min = INF
        for j = lo, hi do
            local left = cur[j - 1] or INF
            local up   = prev[j] or INF
            local diag = prev[j - 1] or INF
            local cost = (ca == b:byte(j)) and 0 or 1
            local v = up + 1
            if left + 1 < v then v = left + 1 end
            if diag + cost < v then v = diag + cost end
            if v > INF then v = INF end
            cur[j] = v
            if v < row_min then row_min = v end
        end
        if row_min > maxd then return nil end
        prev, cur = cur, prev
    end
    local d = prev[lb]
    if not d or d > maxd then return nil end
    return d
end

-- ---------------------------------------------------------------- 搜索

-- 与后端无关的搜索核心（TSV / mmap 共用一套语义），对照 lite 的
-- search_prefix / search_fuzzy / ns_filter：
--   mode  : "prefix"(默认) | "exact" | "substring" | "regex" | "fuzzy"
--   scope : "word"(默认) | "def" | "any"
--   ns    : 名字或名字数组（由后端翻译成 ns_mask）
--   max_results / max_dist / case_sensitive
--
-- 参数化取词（n + get(i)）而不是直接吃数组：mmap 后端没必要为一次前缀查询
-- 物化 8 万条 Lua 表。
--
-- 返回 hits, total（total = 命中总数，可能 > #hits）
local has_cjk = function(s)
    return s:find("[\128-\255]") ~= nil
end

-- 统一的命中排序：exact > prefix > substring/regex/def > fuzzy；
-- 同级按 votes 降、词字母升。两后端必须共用，否则同一查询顺序不同。
local RANK = { exact = 0, prefix = 1, substring = 2, regex = 3, def = 4, fuzzy = 5 }
local function sort_hits(hits, mode)
    table.sort(hits, function(a, b)
        if mode == "fuzzy" then
            local da, db = a.d or 99, b.d or 99
            if da ~= db then return da < db end
        end
        local ra, rb = RANK[a.m] or 9, RANK[b.m] or 9
        if ra ~= rb then return ra < rb end
        local va, vb = a.e.votes or 0, b.e.votes or 0
        if va ~= vb then return va > vb end
        return a.e.word < b.e.word
    end)
end

local function search(n, get, q, o)
    o = o or {}
    local raw_q = (q or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if raw_q == "" then return {}, 0 end

    local cjk = has_cjk(raw_q)
    local mode = o.mode
    if not mode then
        -- 中文问的是释义，英文问的是拼写
        mode = cjk and "substring" or "prefix"
    end
    local scope = o.scope or (cjk and "def" or "word")
    local limit = math.floor(o.max_results or o.limit or 20)
    if limit < 1 then limit = 1 elseif limit > 500 then limit = 500 end
    local ns_mask = o.ns_mask

    -- 英文查词走归一（大小写/弯撇号/首尾标点都不该影响命中）
    local needle = cjk and raw_q or (norm_word(raw_q) or raw_q)
    local max_dist = o.max_dist or (function()
        local l = #needle
        if l <= 4 then return 1 end
        if l <= 8 then return 2 end
        return 3
    end)()

    local pat
    if mode == "regex" then
        pat = needle
        local ok = pcall(function() return string.find("", pat) end)
        if not ok then return {}, 0, "正则无效: " .. needle end
    end

    local function hit_word(e)
        local w = e.word
        if scope == "def" then return nil end
        if mode == "prefix" then
            -- 整词命中算 exact：与二进制后端的快路径同口径，否则两边排序会分叉
            if w == needle then return "exact" end
            if w:sub(1, #needle) == needle then return "prefix" end
        elseif mode == "exact" then
            if w == needle then return "exact" end
        elseif mode == "substring" then
            if w:find(needle, 1, true) then return "substring" end
        elseif mode == "regex" then
            if w:find(pat) then return "regex" end
        end
        return nil
    end

    local function hit_def(e)
        if scope == "word" then return nil end
        local d = e.def
        if not d or d == "" then return nil end
        if mode == "exact" then
            if d == needle then return "def" end
        elseif mode == "regex" then
            if d:find(pat) then return "def" end
        else                                -- prefix / substring / fuzzy 释义都按包含算
            if d:find(needle, 1, true) then return "def" end
        end
        return nil
    end

    local hits, total = {}, 0
    for i = 1, n do
        local e = get(i)
        if e then
            local ok_ns = (ns_mask == nil) or (ns_mask == 0 and false)
                or (bit.band(e.ns_mask or 0, ns_mask or 0) ~= 0)
            if ok_ns then
                local m, dist
                if mode == "fuzzy" then
                    if scope == "def" then
                        if e.def and e.def:find(needle, 1, true) then m = "def" end
                    else
                        dist = edit_distance(needle, e.word, max_dist)
                        if dist then m = "fuzzy" end
                    end
                else
                    m = hit_word(e) or hit_def(e)
                end
                if m then
                    total = total + 1
                    hits[#hits + 1] = { e = e, m = m, d = dist }
                    -- 全扫：8 万词的字符串比较 ~10–40 ms，交互够用；
                    -- prefix 的快路径在后端（mmap 二分）单独走。
                end
            end
        end
    end

    sort_hits(hits, mode)

    local out = {}
    for i = 1, math.min(limit, #hits) do
        local h = hits[i]
        local t = h.e
        t.match = h.m
        if h.d then t.distance = h.d end
        out[i] = t
    end
    return out, total
end

M.edit_distance = edit_distance
M.search        = search
M.sort_hits     = sort_hits

M.norm_word       = norm_word
M.lemma_candidates = lemma_candidates
M.tokens          = tokens
M.hash            = hash

return M
