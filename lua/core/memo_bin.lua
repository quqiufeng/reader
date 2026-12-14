-- lua/core/memo_bin.lua — 待记生词本的 binary + mmap（跟 vocab_bin / .rvd 同一套做法）
--
-- 为什么不用 TSV 直读：生词本会涨到几千词，每次点词、每次翻页标注都要问
-- 「这个词在不在待记里」。TSV 得整文件解析 + 建 Lua 表（每词一个 table，
-- 堆上 ~200 B/词），几千词就是几十万对象、每次开书重来一遍。
-- 这里把状态落成扁平二进制：
--
--   [header 96B][entries n×16B][buckets nb×4B][books nb×16B][string pool]
--
--   entries 按**加入顺序**排列（顺序就是语义，不排序 → 不用比较器）：
--     word_off u32 / word_len u16 / book_idx u16 / ts u32 / page u32 = 16 B
--     4 个词一条 cache line；ts 秒级（2106 年前安全），page 1 基，0 = 无出处。
--   books   把书名（同一本书会出现几千次）只存一份，entry 里存 u16 下标 →
--     字符串池的一半以上省掉了。
--   buckets 开放寻址（capacity 是 2 的幂，下标 +1，0 = 空），hash 与词库同源
--     （vocab_norm.hash），命中后 memcmp 比池内字节。
--
-- 三条性质：
--   1. 打开 = mmap 一次（页缓存命中 ~0.1 ms），不解析、不建 Lua 表；
--      has() 全程只读指针，零分配 —— 翻页标注走的就是这条路径。
--   2. 写入 = 先追加 journal（memo.tsv，append-only、崩溃只丢最后一行），
--      再把整份快照原子重写（tmp + rename）：几千词 ~150 KB，亚毫秒级，
--      比「边改边踩内存」简单得多，且磁盘上永远是自洽的一份。
--   3. 快照记 tsv_size：journal 变了（人或别的进程改过）就判定过期，
--      以 journal 为真相重建；快照缺失/损坏也一样，数据不会丢。
--
-- 本模块只管格式与读写；「哪些词该背」的策略在 vocab_memo / vocab_review。
local ffi = require("ffi")

-- 两种 package.path（lua/?.lua 与 lua/core/?.lua）都要能找到
local function req(name)
    local ok, m = pcall(require, "core." .. name)
    if ok then return m end
    return require(name)
end

local norm = req("vocab_norm")

local MAGIC        = "RDRMEMO\0"
local VERSION      = 1
local HEADER_SIZE  = 96
local ENTRY_SIZE   = 16
local BOOK_SIZE    = 16

local ok_cdef = pcall(ffi.cdef, [[
typedef struct {
    uint8_t  magic[8];
    uint32_t version;
    uint32_t nwords;
    uint32_t nbuckets;
    uint32_t entry_size;
    uint64_t off_entries;
    uint64_t off_buckets;
    uint64_t off_strings;
    uint64_t str_size;
    uint64_t file_size;
    uint64_t off_books;
    uint32_t nbooks;
    uint32_t _pad;
    uint64_t tsv_size;      /* 快照覆盖到的 journal 字节数（0 = 无 journal） */
    uint32_t crc;
    uint32_t _pad2;
} rvm_header_t;

/* 一条待记忆：16 B = 8 个词一条 cache line 的一半，够紧凑 */
typedef struct {
    uint32_t word_off;      /* 字符串池内偏移 */
    uint16_t word_len;
    uint16_t book_idx;      /* 1 基；0 = 无出处 */
    uint32_t ts;            /* 加入时刻（秒） */
    uint32_t page;          /* 1 基；0 = 无出处 */
} rvm_entry_t;

/* 一本书只存一份名字 */
typedef struct {
    uint32_t name_off;
    uint16_t name_len;
    uint16_t _pad;
    uint32_t refs;
    uint32_t _pad2;
} rvm_book_t;

void *mmap(void *addr, size_t length, int prot, int flags, int fd, long offset);
int   munmap(void *addr, size_t length);
int   open(const char *pathname, int flags, ...);
int   close(int fd);
int   memcmp(const void *a, const void *b, size_t n);
]])

local PROT_READ, MAP_PRIVATE = 1, 2
local O_RDONLY = 0
local MAP_FAILED = ffi.cast("void *", -1)

local M = {}

M.MAGIC       = (MAGIC:gsub("%z", ""))
M.VERSION     = VERSION
M.HEADER_SIZE = HEADER_SIZE
M.ENTRY_SIZE  = ENTRY_SIZE
M.BOOK_SIZE   = BOOK_SIZE

-- ---------------------------------------------------------------- 小工具

local function expand(p)
    if p == nil or p == "" then return p end
    if p:sub(1, 1) == "~" then return (os.getenv("HOME") or "") .. p:sub(2) end
    return p
end

local function file_size(p)
    if not p or p == "" then return nil end
    local f = io.open(p, "rb")
    if not f then return nil end
    local n = f:seek("end")
    f:close()
    return n
end

local function str_at(pool, off, len)
    if len == 0 then return "" end
    return ffi.string(pool + off, len)
end

-- 快照只读视图：mmap 成功 _mapped=true（零拷贝），失败退化成整读（仍零解析）
local function view_of(base, mapped, keep, size, path)
    local h = ffi.cast("rvm_header_t *", base)
    if ffi.string(h.magic, 8) ~= MAGIC then return nil, "magic 不匹配，不是 memo 快照" end
    if h.version ~= VERSION then
        return nil, ("版本不符：文件 %d，本模块 %d"):format(h.version, VERSION)
    end
    if h.entry_size ~= ENTRY_SIZE then
        return nil, ("entry 大小不符：文件 %d，期望 %d"):format(h.entry_size, ENTRY_SIZE)
    end
    if tonumber(h.file_size) > size then
        return nil, "快照被截断（header 说 " .. tonumber(h.file_size) .. " 字节）"
    end
    local v = {
        path      = path,
        bytes     = size,
        nwords    = h.nwords,
        nbuckets  = h.nbuckets,
        nbooks    = h.nbooks,
        tsv_size  = tonumber(h.tsv_size),
        _base     = base,
        _mapped   = mapped,
        _keep     = keep,
        _h        = h,
        entries   = ffi.cast("rvm_entry_t *", base + h.off_entries),
        buckets   = ffi.cast("uint32_t *",   base + h.off_buckets),
        books     = ffi.cast("rvm_book_t *", base + h.off_books),
        pool      = ffi.cast("const char *", base + h.off_strings),
    }
    return v
end

-- ---------------------------------------------------------------- 哈希查找

-- 桶下标：hash & (nbuckets-1)；命中要 memcmp 字节相等（抗碰撞）
local function bucket_of(word, mask)
    return norm.hash(word) % (mask + 1)
end

-- find(view, word) → 下标（0 基）| nil。零分配：只碰指针，不建 Lua 对象。
function M.find(view, word)
    if not view or view.nwords == 0 or word == nil then return nil end
    word = tostring(word)
    if word == "" then return nil end
    local mask = view.nbuckets - 1
    local b   = view.buckets
    local es  = view.entries
    local pool = view.pool
    local len = #word
    local i = bucket_of(word, mask)
    for _ = 1, view.nbuckets do
        local slot = b[i]
        if slot == 0 then return nil end
        local e = es + (slot - 1)
        if e.word_len == len
            and ffi.C.memcmp(pool + e.word_off, word, len) == 0 then
            return slot - 1
        end
        i = (i + 1) % (mask + 1)  -- 线性探测
    end
    return nil
end

function M.has(view, word)
    return M.find(view, word) ~= nil
end

-- entry 指针 → 词（0 基下标，越界返回 nil）
function M.word_at(view, i)
    if not view or i < 0 or i >= view.nwords then return nil end
    local e = view.entries + i
    return str_at(view.pool, e.word_off, e.word_len)
end

function M.book_at(view, idx)
    if not view or idx == 0 or idx > view.nbooks then return "" end
    local b = view.books + (idx - 1)
    return str_at(view.pool, b.name_off, b.name_len)
end

-- 第 i 条（0 基）→ Lua 记录。只在真正需要文本时才分配。
function M.at(view, i)
    if not view or i < 0 or i >= view.nwords then return nil end
    local e = view.entries + i
    return {
        word = str_at(view.pool, e.word_off, e.word_len),
        ts   = tonumber(e.ts),
        book = M.book_at(view, e.book_idx),
        page = tonumber(e.page),
    }
end

-- 整本按加入顺序物化成 Lua 记录（重建快照 / 导出时才调用，不是热路径）
function M.records(view)
    local out = {}
    if not view then return out end
    local n = view.nwords
    for i = 0, n - 1 do out[#out + 1] = M.at(view, i) end
    return out
end

-- 最早/最晚加入时刻（列表页脚用）
function M.span(view)
    local oldest, newest
    if not view then return nil, nil end
    local es = view.entries
    for i = 0, view.nwords - 1 do
        local ts = tonumber((es + i).ts)
        if not oldest or ts < oldest then oldest = ts end
        if not newest or ts > newest then newest = ts end
    end
    return oldest, newest
end

-- ---------------------------------------------------------------- 打开

-- open(path) → view | nil, err
function M.open(path)
    path = expand(path)
    if not path or path == "" then return nil, "空路径" end
    local size = file_size(path)
    if not size then return nil, "打不开: " .. tostring(path) end
    if size < HEADER_SIZE then return nil, "文件太小，不是 memo 快照: " .. path end

    local base, mapped, keep = nil, false, nil
    local fd = ffi.C.open(path, O_RDONLY)
    if fd >= 0 then
        local p = ffi.C.mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0)
        ffi.C.close(fd)
        if p ~= nil and p ~= MAP_FAILED then
            base, mapped = ffi.cast("const uint8_t *", p), true
        end
    end
    if not mapped then
        -- 兜底：整读进串（仍然零解析，只是多一次拷贝）
        local f, err = io.open(path, "rb")
        if not f then return nil, "读不了: " .. tostring(err) end
        keep = f:read("*a")
        f:close()
        if not keep or #keep < HEADER_SIZE then return nil, "文件太小: " .. path end
        base = ffi.cast("const uint8_t *", keep)
    end

    local v, err = view_of(base, mapped, keep, size, path)
    if not v then
        if mapped then ffi.C.munmap(ffi.cast("void *", base), size) end
        return nil, err
    end
    return v
end

function M.close(view)
    if not view then return end
    if view._mapped then
        ffi.C.munmap(ffi.cast("void *", view._base), view.bytes)
    end
    view._base, view._keep, view._mapped = nil, nil, false
    view.entries, view.buckets, view.books, view.pool = nil, nil, nil, nil
    view.nwords = 0
end

-- ---------------------------------------------------------------- 构建

-- 桶数：2 的幂，装载因子 ≤ 0.5（探测链短）；空本给 64 省得每次重建都抖
local function buckets_for(n)
    local need = 64
    while need < (n + 1) * 2 do need = need * 2 end
    return need
end

-- build(records, opts) → view | nil, err
--   records: { {word=, ts=, book=, page=}, ... }（数组顺序即加入顺序）
--   opts.tsv_size: 这份快照对应的 journal 字节数
-- 返回的 view 在进程内缓冲（_keep 持有），可直接用，也可以用 store() 落盘。
function M.build(records, opts)
    records = records or {}
    opts = opts or {}
    local n = #records

    -- 书名先 intern：同一本书只进池一次
    local bookidx, booklist = {}, {}
    for i = 1, n do
        local bk = tostring(records[i].book or "")
        if bk ~= "" and not bookidx[bk] then
            bookidx[bk] = #booklist + 1
            booklist[#booklist + 1] = bk
        end
    end

    local pool = { "\0" }
    local poff = 1  -- 池内已用字节（第 0 字节是哨兵 '\0'）
    local function push(s)
        local off = poff
        pool[#pool + 1] = s
        poff = poff + #s
        return off
    end

    local bookrecs = {}
    for _, name in ipairs(booklist) do
        bookrecs[#bookrecs + 1] = { off = push(name), len = #name, name = name }
    end

    local wordrecs = {}
    for i = 1, n do
        local w = tostring(records[i].word or "")
        wordrecs[i] = { off = push(w), len = #w }
    end

    local nbuckets = buckets_for(n)
    local off_entries = HEADER_SIZE
    local off_buckets = off_entries + n * ENTRY_SIZE
    local off_books   = off_buckets + nbuckets * 4
    local off_strings = off_books + #bookrecs * BOOK_SIZE
    local total       = off_strings + poff

    local buf = ffi.new("uint8_t[?]", total)
    local h = ffi.cast("rvm_header_t *", buf)
    ffi.copy(h.magic, MAGIC, 8)
    h.version    = VERSION
    h.nwords     = n
    h.nbuckets   = nbuckets
    h.entry_size = ENTRY_SIZE
    h.off_entries = off_entries
    h.off_buckets = off_buckets
    h.off_strings = off_strings
    h.str_size    = poff
    h.file_size   = total
    h.off_books   = off_books
    h.nbooks      = #bookrecs
    h.tsv_size    = tonumber(opts.tsv_size) or 0
    h.crc         = 0

    local es = ffi.cast("rvm_entry_t *", buf + off_entries)
    local bs = ffi.cast("uint32_t *",    buf + off_buckets)
    local es_books = ffi.cast("rvm_book_t *", buf + off_books)
    local pool_dst = ffi.cast("char *", buf + off_strings)
    ffi.copy(pool_dst, table.concat(pool), poff)

    for i, b in ipairs(bookrecs) do
        local r = es_books + (i - 1)
        r.name_off, r.name_len, r.refs = b.off, b.len, 0
    end

    local mask = nbuckets - 1
    for i = 1, n do
        local rec, wr = records[i], wordrecs[i]
        local e = es + (i - 1)
        e.word_off = wr.off
        e.word_len = wr.len
        e.book_idx = bookidx[tostring(rec.book or "")] or 0
        e.ts       = tonumber(rec.ts) or 0
        e.page     = tonumber(rec.page) or 0
        if e.book_idx ~= 0 then
            local r = es_books + (e.book_idx - 1)
            r.refs = r.refs + 1
        end
        -- 桶：线性探测插到第一个空位
        local w = tostring(rec.word or "")
        local k = bucket_of(w, mask)
        while bs[k] ~= 0 do k = (k + 1) % nbuckets end
        bs[k] = i
    end

    local v = view_of(ffi.cast("const uint8_t *", buf), false, buf, total, opts.path)
    if not v then return nil, "构建失败" end
    v._owned = true
    return v
end

-- store(view, path) → ok, err
--   先写 <path>.tmp 再 rename：rename 是原子的，读侧永远看到完整快照，
--   中途崩溃最多留下一个 .tmp（下次 store 覆盖它）。
function M.store(view, path)
    path = expand(path)
    if not view or not path or path == "" then return false, "空路径" end
    local tmp = path .. ".tmp"
    local f, err = io.open(tmp, "wb")
    if not f then return false, "写不了: " .. tostring(err) end
    local okw, werr = f:write(ffi.string(view._base, view.bytes))
    f:close()
    if not okw then
        os.remove(tmp)
        return false, "写失败: " .. tostring(werr)
    end
    local okr, rerr = os.rename(tmp, path)
    if not okr then
        os.remove(tmp)
        return false, "rename 失败: " .. tostring(rerr)
    end
    view.path = path
    return true
end

-- ---------------------------------------------------------------- journal（TSV）

-- read_tsv(path) → records（按加入顺序，A/D 回放，幂等）
--   兼容旧格式：5 字段 A/D；老文件 3 字段也认（缺 book/page 当空）。
function M.read_tsv(path)
    local out, seen = {}, {}
    path = expand(path)
    if not path or path == "" then return out end
    local f = io.open(path, "rb")
    if not f then return out end
    for line in f:lines() do
        local op, word, ts, book, page = line:match("^(%a)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
        if not op then
            op, word, ts = line:match("^(%a)\t([^\t]*)\t([^\t]*)$")
            book, page = nil, nil
        end
        if word and word ~= "" then
            if op == "A" then
                if not seen[word] then
                    local i = #out + 1
                    out[i] = { word = word, ts = tonumber(ts) or 0,
                               book = book or "", page = tonumber(page) or 0 }
                    seen[word] = i
                end
            elseif op == "D" then
                if seen[word] then
                    table.remove(out, seen[word])
                    seen = {}
                    for i = 1, #out do seen[out[i].word] = i end
                end
            end
        end
    end
    f:close()
    return out
end

-- append_tsv(path, line) → ok, err（目录不存在就建；append-only，崩溃只丢本行）
function M.append_tsv(path, line)
    path = expand(path)
    if not path or path == "" then return false, "空路径" end
    local dir = path:match("^(.*)/[^/]*$")
    if dir then os.execute("mkdir -p '" .. dir .. "' 2>/dev/null") end
    local f, err = io.open(path, "ab")
    if not f then return false, "写不了: " .. tostring(err) end
    local okw = f:write(line, "\n")
    f:close()
    return okw and true or false
end

-- 写法与 vocab_bin 一致：默认 ~/.local/share/native-reader/vocab/memo.tsv 旁的 .bin
function M.snapshot_path(tsv_path)
    tsv_path = expand(tsv_path) or ""
    local base = tsv_path:gsub("%.tsv$", "")
    if base == tsv_path then base = tsv_path end
    return base .. ".bin"
end

return M
