-- lua/core/vocab_memo.lua — 「待记忆」生词本（binary 快照 + mmap，journal 兜底）
--
-- 只解决一件事：把查词卡片 / 复习面板上点过的词记下来，供复习队列取用。
--
-- 两层存储，跟词库(.rvd) 一个套路：
--   1. journal（真相，append-only TSV，人可读、崩溃只丢最后一行）
--        $READER_MEMO_FILE 或 ~/.local/share/native-reader/vocab/memo.tsv
--        A \t word \t ts \t book \t page        加入
--        D \t word \t ts \t -    \t -           移除
--   2. 快照（读取路径，零拷贝）
--        同目录 memo.bin（memo_bin.lua）：header + entries + 哈希桶 + 池
--        打开 = mmap 一次，has() 只读指针；快照记 tsv_size，与 journal 对不上
--        就以 journal 重建（人改过 TSV、快照损坏、跨版本都能自愈）。
--
-- 写入顺序：先 append journal（不丢），再原子重写快照（tmp + rename），
-- 最后 mmap 回来当读取视图 —— 所以内存里始终是「磁盘上那份」的映射。
--
-- 用法（对外 API 与旧 TSV 版完全一致，调用方不用改）：
--   local memo = require("core.vocab_memo")
--   memo.add{ word = "algorithm", book = "/books/a.pdf", page = 20 }
--   memo.has("algorithm")      --> true    （零分配哈希查找）
--   memo.list()                --> { {word=, ts=, book=, page=}, ... }（最近在前）
--   memo.list{ order = "asc" } --> 最早加的在前（复习队列先来先背）
--   memo.stats()               --> { count=, path=, bytes=, mapped=, oldest=, newest= }
--   memo.remove{ word = "algorithm" }

local function req(name)
    local ok, m = pcall(require, "core." .. name)
    if ok then return m end
    return require(name)
end

local bin = req("memo_bin")

local M = {}

local HOME = os.getenv("HOME") or ""

local function default_path()
    local env = os.getenv("READER_MEMO_FILE")
    if env and env ~= "" then return env end
    return HOME .. "/.local/share/native-reader/vocab/memo.tsv"
end

local path      -- journal（TSV）路径；快照路径 = bin.snapshot_path(path)
local view      -- 当前读取视图（memo_bin view，mmap 或进程内缓冲）
local loaded = false

local function file_size(p)
    if not p or p == "" then return 0 end
    local f = io.open(p, "rb")
    if not f then return 0 end
    local n = f:seek("end") or 0
    f:close()
    return n
end

local function snap() return bin.snapshot_path(path) end

-- 快照 → 读取视图。成功返回 true；失败（写不进去等）也保持可用状态。
local function adopt(v)
    local old = view
    view = v
    if old and old ~= v then bin.close(old) end
end

-- 从 journal 重建快照并 mmap 回来。tsv_size 不传就现取。
local function rebuild(records, tsv_size)
    local sp = snap()
    local nv, err = bin.build(records or {}, {
        tsv_size = tsv_size or file_size(path),
        path     = sp,
    })
    if not nv then return false, err end
    bin.store(nv, sp)                  -- 落盘失败不影响内存态：journal 已是真相
    local mapped = bin.open(sp)        -- 优先拿 mmap 视图（真正的零拷贝读取）
    adopt(mapped or nv)
    return true
end

-- 首次访问才读盘：快照新鲜就直接 mmap，否则以 journal 重建。
local function ensure()
    if loaded then return true end
    loaded = true
    path = path or default_path()
    local sp = snap()
    local tsize = file_size(path)
    local v, verr = bin.open(sp)
    if v and (v.tsv_size == tsize or tsize == 0) then
        adopt(v)
        return true
    end
    if v then bin.close(v) end
    local recs = bin.read_tsv(path)
    if tsize == 0 and #recs == 0 then
        -- 全新用户：不落盘，给个空内存视图（第一次 add 才建文件）
        local nv = bin.build({}, { tsv_size = 0, path = sp })
        adopt(nv)
        return true
    end
    local ok, err = rebuild(recs, tsize)
    if not ok then
        local nv = bin.build(recs, { tsv_size = tsize, path = sp })
        adopt(nv)
        return false, err or verr
    end
    return true
end

local function sanitize(s)
    s = tostring(s or "")
    return (s:gsub("[\t\r\n]", " "))
end

local function append(line)
    local ok, err = bin.append_tsv(path, line)
    if not ok then return false, err end
    return true
end

-- ---------------------------------------------------------------- 对外 API

function M.path() ensure() return path end

-- 快照路径（诊断 / 备份用）
function M.snapshot_path() ensure() return snap() end

function M.set_path(p)
    if view then bin.close(view) end
    view, path, loaded = nil, p, false
    return M.path()
end

function M.count() ensure() return view and view.nwords or 0 end

function M.has(word)
    ensure()
    return bin.has(view, tostring(word or ""))
end

-- 加词：重复加入是空操作（返回 added = false），不写盘
function M.add(args)
    ensure()
    args = args or {}
    local word = tostring(args.word or "")
    if word == "" then return { ok = false, error = "missing word" } end
    local i = bin.find(view, word)
    if i then
        return { ok = true, added = false, has = true, word = word,
                 count = view.nwords, ts = tonumber((view.entries + i).ts) }
    end
    local ts = os.time()
    local ok, err = append(("A\t%s\t%d\t%s\t%d"):format(
        word, ts, sanitize(args.book), tonumber(args.page) or 0))
    if not ok then return { ok = false, error = err } end
    local recs = bin.records(view)
    recs[#recs + 1] = { word = word, ts = ts,
                        book = sanitize(args.book), page = tonumber(args.page) or 0 }
    local rok, rerr = rebuild(recs)
    if not rok then
        -- 快照写不进去也要能用：退回进程内视图
        adopt(bin.build(recs, { tsv_size = file_size(path), path = snap() }) or view)
        return { ok = true, added = true, has = true, word = word, ts = ts,
                 count = view.nwords, warn = rerr }
    end
    -- has = 操作后的状态，调用方（卡片 / Agent）不用再查一次
    return { ok = true, added = true, has = true, word = word, ts = ts,
             count = view.nwords }
end

function M.remove(args)
    ensure()
    args = args or {}
    local word = tostring(args.word or "")
    if word == "" then return { ok = false, error = "missing word" } end
    local i = bin.find(view, word)
    if not i then
        return { ok = true, removed = false, has = false, word = word, count = view.nwords }
    end
    local ok, err = append(("D\t%s\t%d\t-\t-"):format(word, os.time()))
    if not ok then return { ok = false, error = err } end
    local recs = {}
    for k = 0, view.nwords - 1 do
        if k ~= i then recs[#recs + 1] = bin.at(view, k) end
    end
    local rok, rerr = rebuild(recs)
    if not rok then
        adopt(bin.build(recs, { tsv_size = file_size(path), path = snap() }) or view)
        return { ok = true, removed = true, has = false, word = word,
                 count = view.nwords, warn = rerr }
    end
    return { ok = true, removed = true, has = false, word = word, count = view.nwords }
end

-- 列表：默认按加入时间倒序（最近加的在前）；order = "asc" 拿最早加的
function M.list(args)
    ensure()
    args = args or {}
    local limit = tonumber(args.limit) or 0
    local asc = args.order == "asc"
    local n = view and view.nwords or 0
    local out = {}
    for k = 0, n - 1 do
        local i = asc and k or (n - 1 - k)
        out[#out + 1] = bin.at(view, i)
        if limit > 0 and #out >= limit then break end
    end
    return out
end

-- 概况：给复习队列 / 页脚显示用，不返回词表本体
function M.stats()
    ensure()
    local oldest, newest = bin.span(view)
    return {
        count  = view and view.nwords or 0,
        path   = path,
        bytes  = view and view.bytes or 0,
        snap   = snap(),
        mapped = view and view._mapped or false,
        oldest = oldest,
        newest = newest,
    }
end

function M.toggle(args)
    ensure()
    args = args or {}
    local word = tostring(args.word or "")
    if M.has(word) then return M.remove(args) end
    return M.add(args)
end

-- 全量导出（备份 / 迁移用）：按加入顺序的记录数组
function M.dump()
    ensure()
    return bin.records(view)
end

-- 强制以 journal 为真相重建快照（人改过 TSV / 怀疑快照脏时用）
function M.compact()
    ensure()
    local tsize = file_size(path)
    local ok, err = rebuild(bin.read_tsv(path), tsize)
    return { ok = ok, error = not ok and err or nil, count = M.count() }
end

return M
