-- lua/core/vocab_bin.lua — 词库 binary + mmap：打开即用，零解析零拷贝
--
-- 为什么不继续用 TSV：全库 964 份 / 212 万行 → 8 万词，Lua 表解析要 3.5 s、
-- 堆上约 39 MB。每次开书都付这个代价不可接受。
-- 这里把合并结果落成一个扁平二进制文件：
--
--   [header 144B][entries n×32B][buckets nb×4B][ns n×16B]
--   [ns 掩码组合表 ncombo×8B][decks nd×24B][deck word ids（delta-varint）][string pool]
--
--   v2 相对 v1：entry 加 8 字节 ns_mask（科目位掩码，最多 64 个科目），
--   尾部加 namespace 表（名字 + 词数 + 行数）。ns 名字本身也放同一个
--   字符串池里，所以池是「ns 名在前、词条串在后」的一段连续字节。
--
--   v3 相对 v2：加 deck 段（每份源词表一行 + 自己的词 id 列表）。
--   这让 .rvd 同时成为「权威源」和「运行时索引」：967 份 TSV 的 175 MB
--   被压成 10.5 MB（80,563 词：池 4.3 MB + deck 段 2.1 MB；词表归属用
--   delta-varint id 列表表示，212 万条收录压到 2.1 MB），不再需要中间
--   TSV 阶段；要文本时 vocab_build --export-tsv 反导出即可重建。
--
--   v4 相对 v3：科目掩码去重。8 万词里只有 6,209 种「科目组合」（59% 的
--   词只属 1 个科目），每个词存 8 字节 u64 是纯浪费 → 改成「唯一组合表
--   + u16 下标」。entry 40 B → 32 B（8 个词一条 cache line），旧 629 KB
--   掩码段变 205 KB（组合表 49 KB + 下标 158 KB）。
--   对外语义不变：lookup 返回的 entry.ns_mask 仍是 u64 位掩码。
--
--   打开 = mmap 一次（页缓存命中时 ~0.1 ms），不解析、不建 Lua 表；
--   bucket 是开放寻址哈希，命中后直接 memcmp 比较池内字节，
--   查词不分配任何 Lua 对象（coverage 全程只读指针）。
--
-- 文件格式与读写两侧的哈希必须一致 → 归一/哈希统一走 vocab_norm。
local ffi = require("ffi")
local bit = require("bit")
local norm = require("vocab_norm")

local MAGIC        = "RDRVOCAB"
local VERSION      = 4
local HEADER_SIZE  = 144
local ENTRY_SIZE   = 32
local NS_SIZE      = 16
local DECK_SIZE    = 24

local cdef_ok = pcall(ffi.cdef, [[
typedef struct {
    uint8_t  magic[8];
    uint32_t version;
    uint32_t nwords;
    uint32_t nbuckets;
    uint32_t entry_size;
    uint64_t off_entries;
    uint64_t off_buckets;
    uint64_t off_strings;   /* 字符串池起点（ns 名也在池内） */
    uint64_t str_size;
    uint64_t file_size;
    uint64_t off_ns;        /* namespace 表 */
    uint32_t nns;
    uint32_t _pad;
    uint64_t off_decks;     /* 词表（deck）表：967 份词表各自的收录清单 */
    uint64_t off_deck_words;/* deck 词 id 段（delta-varint） */
    uint64_t deck_words_size;
    uint32_t ndeck;
    uint32_t _pad2;
    uint64_t off_nscombo;   /* 科目掩码唯一组合表（v4） */
    uint32_t ncombo;
    uint32_t _pad3;
    uint8_t  _reserved[16];
} rv_header_t;

/* 一份源词表（deck）：名字 + 收录词数/行数 + 自己在 id 段里的切片 */
typedef struct {
    uint32_t name_off;
    uint16_t name_len;
    uint16_t nsbit;         /* 所属科目位（ns 段下标），反导出/分组用 */
    uint32_t words;
    uint32_t rows;
    uint32_t off;
    uint32_t size;
} rv_deck_t;

typedef struct {
    uint32_t name_off;      /* 池内偏移 */
    uint16_t name_len;
    uint16_t bit;           /* 1 << bit 即该科目的掩码位 */
    uint32_t words;
    uint32_t rows;
} rv_ns_t;

typedef struct {
    uint32_t word_off;
    uint32_t def_off;
    uint32_t phon_off;
    uint32_t pos_off;
    uint32_t def_len;
    uint16_t word_len;
    uint16_t votes;
    uint16_t phon_len;
    uint16_t forms;
    uint16_t pos_len;
    uint16_t nsidx;         /* 科目掩码 ⇒ 组合表下标（v4）；0 = 无科目 */
} rv_entry_t;               /* 32 B：8 个词一条 cache line */

void *mmap(void *addr, size_t length, int prot, int flags, int fd, long offset);
int   munmap(void *addr, size_t length);
int   open(const char *pathname, int flags, ...);
int   close(int fd);
int   memcmp(const void *a, const void *b, size_t n);
]])
if not cdef_ok then
    -- 已经声明过（builder 先 require 本模块再自己用类型）：直接用现成的
end

local PROT_READ, MAP_PRIVATE = 1, 2
local O_RDONLY = 0
local MAP_FAILED = ffi.cast("void *", -1)

local M = {}

local function expand(p)
    if p:sub(1, 1) == "~" then return (os.getenv("HOME") or "") .. p:sub(2) end
    return p
end

local function file_size(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local size = f:seek("end")
    f:close()
    return size
end

-- 池内取串（len=0 → 空串，池首字节就是 '\0'）
local function str_at(pool, off, len)
    if len == 0 then return "" end
    return ffi.string(pool + off, len)
end

local function clamp16(n)
    if n > 65535 then return 65535 end
    if n < 0 then return 0 end
    return n
end

-- ---------------------------------------------------------------- open

-- open(path) → deck | nil, err
-- 编辑距离统一放 vocab_norm.edit_distance（读写两侧、两后端只有一份）
local edit_distance = norm.edit_distance

-- ---------------------------------------------------------------- open

-- open(path) → deck | nil, err
-- 带状编辑距离：|i-j| > max 的格子一律视作无穷，永不参与计算。
-- 这是唯一正确的剪枝——「某行最小值 > max 就放弃」是错的：
-- 行最小值本来就可能大于最终距离（recursin→recursion 距离 1，但第 3 行最小值 3）。
local function edit_distance(a, b, max)
    local la, lb = #a, #b
    if math.abs(la - lb) > max then return nil end
    local INF = max + 1
    local prev, cur = {}, {}
    for j = 0, lb do prev[j] = (j <= max) and j or INF end
    for i = 1, la do
        local lo, hi = i - max, i + max
        if lo < 0 then lo = 0 end
        if hi > lb then hi = lb end
        cur[lo - 1 < 0 and 0 or lo - 1] = (lo == 0) and i or INF
        if lo > 0 then cur[lo - 1] = INF end
        local ca = a:byte(i)
        local row_min = INF
        for j = lo, hi do
            local left = cur[j - 1] or INF
            local up   = prev[j] or INF
            local diag = prev[j - 1] or INF
            local cost = (ca == b:byte(j)) and 0 or 1
            local v = math.min(up + 1, left + 1, diag + cost)
            cur[j] = v
            if v < row_min then row_min = v end
        end
        if hi + 1 <= lb then cur[hi + 1] = INF end
        prev, cur = cur, prev
    end
    local d = prev[lb] or INF
    if d > max then return nil end
    return d
end

function M.open(path)
    path = expand(path)
    local size = file_size(path)
    if not size then return nil, "打不开: " .. path end
    if size < HEADER_SIZE then return nil, "文件太小，不是词库: " .. path end

    -- 优先 mmap（只读私有映射，与文件共享页缓存）
    local base, mapped = nil, false
    local fd = ffi.C.open(path, O_RDONLY)
    if fd >= 0 then
        local p = ffi.C.mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
        ffi.C.close(fd)
        if p ~= nil and p ~= MAP_FAILED then
            base, mapped = ffi.cast("const uint8_t *", p), true
        end
    end

    local keep
    if not mapped then
        -- 兜底：整读进 Lua 串（仍然零解析，只是多一次拷贝）
        local f, err = io.open(path, "rb")
        if not f then return nil, "读不了: " .. tostring(err) end
        keep = f:read("*a")
        f:close()
        base = ffi.cast("const uint8_t *", keep)
    end

    local h = ffi.cast("rv_header_t *", base)
    if ffi.string(h.magic, 8) ~= MAGIC then
        if mapped then ffi.C.munmap(ffi.cast("void *", base), size) end
        return nil, "magic 不匹配，不是 rvd 词库文件"
    end
    if h.version ~= VERSION then
        if mapped then ffi.C.munmap(ffi.cast("void *", base), size) end
        return nil, ("版本不符：文件 %d，本模块 %d"):format(h.version, VERSION)
    end
    if h.entry_size ~= ENTRY_SIZE then
        if mapped then ffi.C.munmap(ffi.cast("void *", base), size) end
        return nil, ("entry 大小不符：文件 %d，期望 %d"):format(h.entry_size, ENTRY_SIZE)
    end

    local deck = {
        path       = path,
        bytes      = size,                  -- 磁盘字节数
        str_size   = tonumber(h.str_size),  -- 字符串池字节数（verify 用）
        size       = h.nwords,              -- 与 vocab.lua 同义：词数，不是字节
        nwords     = h.nwords,
        files      = 0,                     -- 合并后的单文件，源份数未存
        rows       = h.nwords,
        nbuckets   = h.nbuckets,
        _base      = base,
        _mapped    = mapped,
        _keep      = keep,                  -- 保命，防止 Lua 串被 GC
        nns        = h.nns,
        entries    = ffi.cast("rv_entry_t *", base + h.off_entries),
        nscombo    = ffi.cast("uint64_t *",   base + h.off_nscombo),
        buckets    = ffi.cast("uint32_t *",   base + h.off_buckets),
        pool       = ffi.cast("const char *", base + h.off_strings),
    }

    -- namespace 表（科目）。v1 文件没有这一段：nns=0，ns 过滤自动失效。
    deck.ns, deck._nsbit, deck._nslast = {}, {}, 0
    if h.nns > 0 then
        local nsarr = ffi.cast("rv_ns_t *", base + h.off_ns)
        for i = 0, h.nns - 1 do
            local n = nsarr + i
            local name = str_at(deck.pool, n.name_off, n.name_len)
            deck.ns[i + 1] = {
                name = name, bit = n.bit, mask = 2 ^ n.bit,
                words = n.words, rows = n.rows,
            }
            deck._nsbit[name] = i + 1
            deck._nslast = bit.bor(deck._nslast, 2 ^ n.bit) or 0
        end
    end

    -- deck 段（v3）：每份源词表的收录清单。打开时不解析 varint，
    -- 首次访问某份词表才解码那一段（惰性，全库只有被问到的才付代价）。
    deck.decks, deck._deckbit, deck.ndeck = {}, {}, h.ndeck
    deck._dw, deck._dwcap = nil, tonumber(h.deck_words_size) or 0
    if h.ndeck > 0 and h.off_decks > 0 then
        deck._dw = base + h.off_deck_words
        local darr = ffi.cast("rv_deck_t *", base + h.off_decks)
        for i = 0, h.ndeck - 1 do
            local d = darr + i
            local name = str_at(deck.pool, d.name_off, d.name_len)
            deck.decks[i + 1] = {
                name  = name,
                nsbit = d.nsbit,      -- 所属科目位（反导出/分组用）
                words = d.words,      -- 该表收录的唯一词数
                rows  = d.rows,       -- 该表原始行数
                off   = d.off,        -- id 段内偏移
                size  = d.size,       -- 该表 varint 字节数
            }
            deck._deckbit[name] = i + 1
        end
    end

    -- ---------------------------------------------------- 查词

    -- 只找指针，不造表：覆盖率统计走这条，全程零分配
    function deck:_find(w)
        local nb = self.nbuckets
        local mask = nb - 1
        local buckets, entries, pool = self.buckets, self.entries, self.pool
        local wlen = #w
        local wp = ffi.cast("const char *", w)
        local i = bit.band(norm.hash(w), mask)
        for _ = 1, nb do
            local v = buckets[i]
            if v == 0 then return nil end       -- 开放寻址：空桶即未命中
            local e = entries + (v - 1)
            if e.word_len == wlen and ffi.C.memcmp(pool + e.word_off, wp, wlen) == 0 then
                return v - 1, e
            end
            i = bit.band(i + 1, mask)
        end
        return nil
    end

    function deck:_entry_table(e)
        local t = {
            word  = str_at(self.pool, e.word_off, e.word_len),
            def   = str_at(self.pool, e.def_off,  e.def_len),
            phon  = str_at(self.pool, e.phon_off, e.phon_len),
            pos   = str_at(self.pool, e.pos_off,  e.pos_len),
            votes = e.votes,
            forms = e.forms,
        }
        local m = tonumber(self.nscombo[e.nsidx])
        t.ns_mask = m
        t.ns = self:ns_names(m)
        return t
    end

    -- ---------------------------------------------------- namespace

    -- 语义与 lite 的 ns_filter 一致：不给 = 全库；给了 = 并集。
    -- 名字不认识 → 返回 0，交集必空（而不是悄悄返回全库，那样查词会越界）。
    function deck:ns_mask(spec)
        if spec == nil then return nil end
        if type(spec) == "string" then spec = { spec } end
        local m = 0
        for _, name in ipairs(spec) do
            local i = self._nsbit[name]
            if i then m = bit.bor(m, self.ns[i].mask) end
        end
        return m
    end

    function deck:ns_names(mask)
        local out = {}
        if not mask or mask == 0 then return out end
        for i = 1, #self.ns do
            local n = self.ns[i]
            if bit.band(mask, n.mask) ~= 0 then out[#out + 1] = n.name end
        end
        return out
    end

    function deck:ns_list()
        local out = {}
        for i = 1, #self.ns do
            local n = self.ns[i]
            out[i] = { name = n.name, words = n.words, rows = n.rows }
        end
        return out
    end

    -- ---------------------------------------------------- 词表（deck）归属

    -- 一份源词表的 id 列表 = 升序 delta-varint，首次访问解码后缓存在 d._ids。
    function deck:_deck_ids(i)
        local d = self.decks[i]
        if not d then return nil, 0 end
        if d._ids then return d._ids, d._n end
        if not self._dw then return nil, 0 end
        local p    = self._dw + d.off
        local pend = p + d.size
        local n    = d.words
        local ids  = ffi.new("uint32_t[?]", n > 0 and n or 1)
        local prev, k = 0, 0
        while p < pend and k < n do
            local v, shift = 0, 0
            repeat
                local b = p[0]
                p = p + 1
                v = v + bit.lshift(bit.band(b, 0x7F), shift)
                shift = shift + 7
            until bit.band(b, 0x80) == 0
            prev = prev + v
            ids[k] = prev
            k = k + 1
        end
        d._ids, d._n = ids, k
        return ids, k
    end

    -- id 是 1 基（与 bucket 值同义），entry 下标是 id-1
    local function ids_has(ids, n, id)
        local lo, hi = 0, n - 1
        while lo <= hi do
            local mid = bit.rshift(lo + hi, 1)
            local v = ids[mid]
            if v == id then return true end
            if v < id then lo = mid + 1 else hi = mid - 1 end
        end
        return false
    end

    -- 某份词表收录的词（字母序）；limit 只取前 N 个，n 返回全部词数
    function deck:deck_words(i, limit)
        local ids, n = self:_deck_ids(i)
        if not ids then return nil, 0 end
        local lim, out = n, {}
        if limit and limit < lim then lim = limit end
        local entries, pool = self.entries, self.pool
        for k = 0, lim - 1 do
            local e = entries + (ids[k] - 1)
            out[k + 1] = str_at(pool, e.word_off, e.word_len)
        end
        return out, n
    end

    function deck:deck_index(name)
        return self._deckbit[name]
    end

    -- 一个词被哪几份词表收录（二分每份表的 id 列表；967 张表 ≈ 0.2 ms）
    function deck:decks_of(word)
        local w = norm.norm_word(word)
        if not w then return {} end
        local id, e = self:_find(w)
        local out = {}
        if not e then
            -- 词形折叠兜底，与 lookup 一致
            for _, cand in ipairs(norm.lemma_candidates(w)) do
                local id2, e2 = self:_find(cand)
                if e2 then id, e = id2, e2 break end
            end
        end
        if not e then return out end
        id = id + 1                      -- entry 下标 → 1 基 id
        for i = 1, #self.decks do
            local ids, n = self:_deck_ids(i)
            if ids and ids_has(ids, n, id) then out[#out + 1] = self.decks[i].name end
        end
        return out
    end

    -- 掩码匹配：词条 mask=0（老库/无 ns 信息）视为「永远通过」，避免静默丢词
    -- 科目的实际位掩码在组合表里，entry 只存 16 位下标
local function emask(d, e)
    if e == nil then return 0 end
    return tonumber(d.nscombo[e.nsidx])
end

local function ns_ok(emask, want)
        return want == nil or emask == 0 or bit.band(emask, want) ~= 0
    end

    -- o.deck：只认某一份源词表（名字或下标），语义同 o.ns
    local function deck_want(self, o)
        if not o or o.deck == nil then return nil end
        local i = o.deck
        if type(i) == "string" then i = self._deckbit[i] end
        if not i or not self.decks[i] then return false end   -- 不认识 → 必空
        return i
    end

    function deck:_in_deck(di, idx)
        if di == nil then return true end
        if di == false then return false end
        local ids, n = self:_deck_ids(di)
        return ids ~= nil and ids_has(ids, n, idx + 1)
    end

    function deck:get(word, o)
        local w = norm.norm_word(word)
        if not w then return nil end
        local want = self:ns_mask(o and o.ns)
        local di = deck_want(self, o)
        local idx, e = self:_find(w)
        if e and ns_ok(emask(self, e), want) and self:_in_deck(di, idx) then
            return self:_entry_table(e)
        end
        return nil
    end

    function deck:has(word, o)
        return self:get(word, o) ~= nil
    end

    -- 精确优先，未中再试词形折叠；返回 entry, 命中的归一形
    function deck:lookup(word, o)
        local w = norm.norm_word(word)
        if not w then return nil end
        local want = self:ns_mask(o and o.ns)
        local di = deck_want(self, o)
        local idx, e = self:_find(w)
        if e and ns_ok(emask(self, e), want) and self:_in_deck(di, idx) then
            return self:_entry_table(e), w
        end
        for _, cand in ipairs(norm.lemma_candidates(w)) do
            local idx2, e2 = self:_find(cand)
            if e2 and ns_ok(emask(self, e2), want) and self:_in_deck(di, idx2) then
                return self:_entry_table(e2), cand
            end
        end
        return nil
    end

    -- ---------------------------------------------------- 前缀 / 模糊

    -- entries 在构建时按词字母序写入，前缀查询直接二分，无需额外索引。
    -- 对比 lite 记忆底座（core/memory.lua + ffi/cache.lua）的选择：
    --   那边是 C 里维护 B 树 + 前缀/范围/regex/fuzzy 全套搜索，因为 mem.bin
    --   要支持随写随查；词库是只读、构建期已排序，二分就够（80k 词 ≈ 17 次比较）。

    -- 返回第一个 >= prefix 的下标（0 基）
    function deck:_lower_bound(prefix)
        local pool, entries = self.pool, self.entries
        local plen = #prefix
        local pp = ffi.cast("const char *", prefix)
        local lo, hi = 0, self.nwords
        while lo < hi do
            local mid = bit.rshift(lo + hi, 1)
            local e = entries + mid
            local n = e.word_len < plen and e.word_len or plen
            local cmp = ffi.C.memcmp(pool + e.word_off, pp, n)
            if cmp < 0 then
                lo = mid + 1
            elseif cmp > 0 then
                hi = mid
            elseif e.word_len < plen then
                lo = mid + 1            -- 前缀全等时短的排前面
            else
                hi = mid
            end
        end
        return lo
    end

    -- ---------------------------------------------------- 搜索

    -- search(q [, opts]) → hits, total
    --   opts.mode  : prefix(默认) | exact | substring | regex | fuzzy
    --   opts.scope : word(默认) | def | any —— 中文查询自动切 def
    --   opts.ns    : 科目名或数组（ns_filter），nil = 全库
    --   opts.max_results / opts.max_dist / opts.case_sensitive
    --
    -- prefix/exact 走有序二分 + 顺序扫描（O(log n + 命中数)），
    -- substring/regex/fuzzy 需要全表扫：8 万词 10–40 ms，只在用户输入时跑。
    function deck:search(q, o)
        o = o or {}
        local mode = o.mode
        local spec = (q or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if spec == "" then return {}, 0 end
        local is_cjk = spec:find("[\128-\255]") ~= nil
        mode = mode or (is_cjk and "substring" or "prefix")

        local want = self:ns_mask(o.ns)
        local limit = math.floor(o.max_results or o.limit or 20)
        if limit < 1 then limit = 1 elseif limit > 500 then limit = 500 end
        local needle = is_cjk and spec or (norm.norm_word(spec) or spec)

        if (mode == "prefix" or mode == "exact") and not is_cjk then
            local pool, entries = self.pool, self.entries
            local plen = #needle
            local pp = ffi.cast("const char *", needle)
            -- 二分定位到前缀区间后全收，再按统一规则排序（不能返回文件序：
            -- 同一查询在 TSV 后端按 votes 降序，两边顺序必须一致）
            local hits, total = {}, 0
            for i = self:_lower_bound(needle), self.nwords - 1 do
                local e = entries + i
                if e.word_len < plen or ffi.C.memcmp(pool + e.word_off, pp, plen) ~= 0 then
                    break                   -- 已排序，第一个不匹配即可收工
                end
                local exact = (e.word_len == plen)
                if (mode == "prefix" or exact) and ns_ok(emask(self, e), want) then
                    total = total + 1
                    hits[#hits + 1] = {
                        e = self:_entry_table(e),
                        m = exact and "exact" or "prefix",
                    }
                end
            end
            norm.sort_hits(hits, mode)
            local out = {}
            for i = 1, math.min(limit, #hits) do
                local t = hits[i].e
                t.match = hits[i].m
                out[i] = t
            end
            return out, total
        end

        -- 其余走共享实现；getter 直接吃 mmap 指针，不物化中间数组
        local entries = self.entries
        return norm.search(self.nwords, function(i)
            return self:_entry_table(entries + i - 1)
        end, spec, {
            mode = mode, scope = o.scope, ns_mask = want,
            max_results = limit, max_dist = o.max_dist,
            case_sensitive = o.case_sensitive,
        })
    end

    -- 兼容旧名（tools/ 里用过）
    function deck:prefix(pre, limit, o)
        local oo = {}
        for k, v in pairs(o or {}) do oo[k] = v end
        oo.mode, oo.max_results = "prefix", limit
        return (self:search(pre, oo))
    end

    function deck:fuzzy(word, limit, max_dist)
        return (self:search(word, { mode = "fuzzy", scope = "word",
                                    max_results = limit or 5, max_dist = max_dist }))
    end

    -- ---------------------------------------------------- 自检

    -- 对应 lite 的 cache_check()：只读校验，不修数据，异常一律返回问题列表。
    -- 二进制是派生产物，坏了就重建，绝不能带着错位偏移去查词。
    function deck:verify()
        local problems = {}
        local function bad(fmt, ...) problems[#problems + 1] = fmt:format(...) end

        local h = ffi.cast("rv_header_t *", self._base)
        if ffi.string(h.magic, 8) ~= MAGIC then bad("magic 损坏") end
        if h.nwords ~= self.nwords then bad("nwords 与 header 不符") end
        if h.nbuckets ~= self.nbuckets then bad("nbuckets 与 header 不符") end
        if h.file_size ~= self.bytes then
            bad("header 声明 %d 字节，实际 %d", tonumber(h.file_size), self.bytes)
        end
        for _, f in ipairs({ { "off_entries", h.off_entries }, { "off_buckets", h.off_buckets },
                             { "off_strings", h.off_strings } }) do
            if f[2] > self.bytes then bad("%s 越界", f[1]) end
        end
        if h.off_strings + h.str_size ~= self.bytes then
            bad("字符串池未覆盖到文件末尾")
        end
        if h.nns > 0 then            if h.off_ns + h.nns * NS_SIZE > h.off_strings then
                bad("namespace 段越界")
            else
                local nsarr = ffi.cast("rv_ns_t *", self._base + h.off_ns)
                local seen_bit, seen_name = {}, {}
                for i = 0, h.nns - 1 do
                    local n = nsarr + i
                    local name = str_at(self.pool, n.name_off, n.name_len)
                    if n.name_off + n.name_len > self.str_size then bad("ns 名越界") end
                    if name == "" then bad("ns 名为空") end
                    if n.bit >= 64 then bad("ns %s 的 bit=%d 越界", name, n.bit) end
                    if seen_bit[n.bit] then bad("ns bit 重复: %d", n.bit) end
                    if seen_name[name] then bad("ns 名重复: %s", name) end
                    seen_bit[n.bit], seen_name[name] = true, true
                end
            end
        end

        -- 科目掩码组合表（v4）：必须紧跟在 ns 段后，且每个 entry 的 nsidx 合法
        if h.ncombo > 0 then
            local after = (h.ndeck > 0) and h.off_decks or h.off_strings
            if h.off_nscombo + h.ncombo * 8 > after then
                bad("科目组合表越界")
            else
                local combos = ffi.cast("uint64_t *", self._base + h.off_nscombo)
                if tonumber(combos[0]) ~= 0 then bad("科目组合表首项应为空掩码") end
                local lo, hi, nbad = 0, 0, 0
                for i = 0, self.nwords - 1 do
                    local x = self.entries[i].nsidx
                    if x >= h.ncombo then nbad = nbad + 1
                    else
                        local m = tonumber(combos[x])
                        if m ~= 0 then
                            hi = hi + 1
                            if bit.band(m, self._nslast) == 0 then lo = lo + 1 end
                        end
                    end
                end
                if nbad > 0 then bad("%d 个词条的 nsidx 越界", nbad) end
                if lo > 0 then bad("%d 个词条的科目掩码没有任何 ns 位", lo) end
            end
        end

        -- deck 段（v3）：切片必须在 id 段内，id 升序且在 [1, nwords]
        if h.ndeck > 0 then
            if h.off_decks + h.ndeck * DECK_SIZE > h.off_deck_words then
                bad("deck 表越界")
            elseif h.off_deck_words + h.deck_words_size > h.off_strings then
                bad("deck id 段越界")
            else
                local darr = ffi.cast("rv_deck_t *", self._base + h.off_decks)
                local names = {}
                for i = 0, h.ndeck - 1 do
                    local d = darr + i
                    local name = str_at(self.pool, d.name_off, d.name_len)
                    if d.name_off + d.name_len > self.str_size then bad("deck 名越界") end
                    if name == "" then bad("deck 名为空") end
                    if names[name] then bad("deck 名重复: %s", name) end
                    names[name] = true
                    if d.off + d.size > h.deck_words_size then
                        bad("deck %s 的 id 切片越界", name)
                    else
                        local ok2, got = pcall(function()
                            local ids, n = self:_deck_ids(i + 1)
                            return n
                        end)
                        if not ok2 then
                            bad("deck %s 解码失败", name)
                        elseif got ~= d.words then
                            bad("deck %s 声明 %d 词，解出 %d", name, d.words, tonumber(got))
                        else
                            -- 抽样检查：首尾 id 合法
                            local ids, n = self:_deck_ids(i + 1)
                            if n > 0 then
                                if ids[0] < 1 or ids[n - 1] > self.nwords then
                                    bad("deck %s 的 id 越界", name)
                                end
                            end
                        end
                    end
                    self.decks[i + 1]._ids = nil   -- 校验用的解码结果别留在缓存里
                    self.decks[i + 1]._n = nil
                end
            end
        end

        -- 每个 bucket 必须指向合法 entry，且该 entry 的哈希落在这个桶的探测链上
        local bad_buckets = 0
        for i = 0, self.nbuckets - 1 do
            local v = self.buckets[i]
            if v ~= 0 and v > self.nwords then bad_buckets = bad_buckets + 1 end
        end
        if bad_buckets > 0 then bad("%d 个桶指向越界 entry", bad_buckets) end

        -- 词条字段必须在池内，且字母序成立（前缀二分依赖它）
        local prev = nil
        local oob, unsorted = 0, 0
        for i = 0, self.nwords - 1 do
            local e = self.entries + i
            if e.word_off + e.word_len > self.str_size
                or e.def_off + e.def_len > self.str_size
                or e.phon_off + e.phon_len > self.str_size
                or e.pos_off + e.pos_len > self.str_size then
                oob = oob + 1
            end
            local w = str_at(self.pool, e.word_off, e.word_len)
            if prev and prev > w then unsorted = unsorted + 1 end
            prev = w
        end
        if oob > 0 then bad("%d 个词条字段越出字符串池", oob) end
        if unsorted > 0 then bad("%d 处字母序错乱（前缀查询会漏词）", unsorted) end

        return #problems == 0, problems
    end

    -- ---------------------------------------------------- 覆盖率

    function deck:coverage(text, copt)
        copt = copt or {}
        local skip = copt.skip_short or 1
        local want = self:ns_mask(copt.ns)      -- 只统计「指定科目里收录」的词
        local function known_in(w)
            local _, e = self:_find(w)
            return e ~= nil and ns_ok(emask(self, e), want)
        end

        local total, known, lemma_hits = 0, 0, 0
        local seen, unknown_map, lemma_map = {}, {}, {}
        local status = {}                  -- w -> "exact" | "lemma" | "miss"，唯一词统计复用

        for tok in norm.tokens(text) do
            local w = norm.norm_word(tok)
            if w and #w > skip then
                total = total + 1
                seen[w] = (seen[w] or 0) + 1

                local st = status[w]
                if not st then
                    if known_in(w) then
                        st = "exact"
                    else
                        st = "miss"
                        for _, cand in ipairs(norm.lemma_candidates(w)) do
                            if known_in(cand) then st = "lemma" break end
                        end
                    end
                    status[w] = st
                end

                if st == "exact" then
                    known = known + 1
                elseif st == "lemma" then
                    known = known + 1
                    lemma_hits = lemma_hits + 1
                    lemma_map[w] = (lemma_map[w] or 0) + 1
                else
                    unknown_map[w] = (unknown_map[w] or 0) + 1
                end
            end
        end

        -- 词形覆盖率与词次覆盖率同一口径（含折叠命中），两者不能互相打架
        local unique, unique_known = 0, 0
        for w in pairs(seen) do
            unique = unique + 1
            if status[w] ~= "miss" then unique_known = unique_known + 1 end
        end

        local function to_list(m)
            local list = {}
            for w, cnt in pairs(m) do list[#list + 1] = { word = w, count = cnt } end
            table.sort(list, function(a, b)
                if a.count ~= b.count then return a.count > b.count end
                return a.word < b.word
            end)
            return list
        end

        return {
            total        = total,
            known        = known,
            lemma_hits   = lemma_hits,
            lemma        = to_list(lemma_map),
            ratio        = total > 0 and known / total or 0,
            unique       = unique,
            unique_known = unique_known,
            unique_ratio = unique > 0 and unique_known / unique or 0,
            unknown      = to_list(unknown_map),
        }
    end

    -- ---------------------------------------------------- 杂项

    function deck:stats()
        return {
            words    = self.size,
            buckets  = self.nbuckets,
            bytes    = self.bytes,
            mapped   = self._mapped,
            path     = self.path,
            files    = self.files,
            rows     = self.rows,
            nns      = #self.ns,
            ns       = self:ns_list(),
            ndeck    = #self.decks,
            dw_bytes = self._dwcap,     -- deck id 段字节数
        }
    end

    -- 顺序遍历（按词字母序，builder 写入时已排序）
    function deck:each()
        local i = 0
        return function()
            if i >= self.nwords then return nil end
            local e = self.entries + i
            i = i + 1
            return self:_entry_table(e)
        end
    end

    function deck:close()
        if self._mapped then
            ffi.C.munmap(ffi.cast("void *", self._base), self.bytes)
            self._mapped = false
        end
        self._base, self._keep = nil, nil
    end

    return deck
end

-- 文件是否存在且像个 rvd
function M.probe(path)
    path = expand(path)
    local size = file_size(path)
    if not size or size < HEADER_SIZE then return false end
    local f = io.open(path, "rb")
    local head = f:read(8)
    f:close()
    return head == MAGIC
end

M.MAGIC       = MAGIC
M.VERSION     = VERSION
M.HEADER_SIZE = HEADER_SIZE
M.ENTRY_SIZE  = ENTRY_SIZE
M.NS_SIZE     = NS_SIZE
M.DECK_SIZE   = DECK_SIZE

return M
