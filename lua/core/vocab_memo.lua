-- lua/core/vocab_memo.lua — 「待记忆」生词本（append-only TSV）
--
-- 只解决一件事：把查词卡片上点过的词记下来，供以后做复习队列。
-- 不做掌握度、不做 SM-2，也不碰词库（vocab.rvd 只读，用户数据独立成文件）。
--
-- 存储：$READER_MEMO_FILE 或 ~/.local/share/native-reader/vocab/memo.tsv
-- 每行一条追加记录，加载时回放，天然幂等、崩溃不丢已写入行：
--   A \t word \t ts \t book \t page      加入
--   D \t word \t ts \t -    \t -         移除
--
-- 用法：
--   local memo = require("core.vocab_memo")
--   memo.add{ word = "algorithm", book = "/books/a.pdf", page = 20 }
--   memo.has("algorithm")      --> true
--   memo.list()                --> { {word=, ts=, book=, page=}, ... }（按加入时间倒序）
--   memo.list{ order = "asc" } --> 最早加的在前（复习队列按先来先背）
--   memo.stats()               --> { count=, path=, oldest=, newest= }
--   memo.remove{ word = "algorithm" }

local M = {}

local HOME = os.getenv("HOME") or ""

local function default_path()
    local env = os.getenv("READER_MEMO_FILE")
    if env and env ~= "" then return env end
    return HOME .. "/.local/share/native-reader/vocab/memo.tsv"
end

local path              -- 当前文件路径
local entries, order    -- word → { word, ts, book, page } / 加入顺序（旧→新）
local loaded = false

local function reset()
    entries, order = {}, {}
end

local function dir_of(p)
    return p:match("^(.*)/[^/]*$")
end

-- 首次访问才读盘；文件不存在等于空本
local function ensure()
    if loaded then return true end
    loaded = true
    reset()
    path = path or default_path()
    local f = io.open(path, "rb")
    if not f then return true end
    for line in f:lines() do
        local op, word, ts, book, page = line:match("^(%a)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
        if not op then
            op, word, ts = line:match("^(%a)\t([^\t]*)\t([^\t]*)$")
        end
        if op == "A" and word and word ~= "" then
            if not entries[word] then
                entries[word] = { word = word, ts = tonumber(ts) or 0,
                                  book = book or "", page = tonumber(page) or 0 }
                order[#order + 1] = word
            end
        elseif op == "D" and word then
            if entries[word] then
                entries[word] = nil
                for i = #order, 1, -1 do
                    if order[i] == word then table.remove(order, i) end
                end
            end
        end
    end
    f:close()
    return true
end

local function sanitize(s)
    s = tostring(s or "")
    return (s:gsub("[\t\r\n]", " "))
end

-- 追加一行；目录不存在就建（首次加入时才有 mkdir 开销）
local function append(line)
    local d = dir_of(path)
    if d then os.execute("mkdir -p '" .. d .. "' 2>/dev/null") end
    local f = io.open(path, "ab")
    if not f then return false, "cannot write " .. tostring(path) end
    f:write(line, "\n")
    f:close()
    return true
end

function M.path() ensure() return path end

function M.set_path(p)
    path, loaded = p, false
    return M.path()
end

function M.count() ensure() return #order end

function M.has(word)
    ensure()
    return entries[tostring(word or "")] ~= nil
end

-- 加词：重复加入是空操作（返回 added = false），不写盘
function M.add(args)
    ensure()
    args = args or {}
    local word = tostring(args.word or "")
    if word == "" then return { ok = false, error = "missing word" } end
    if entries[word] then
        return { ok = true, added = false, has = true, word = word,
                 count = #order, ts = entries[word].ts }
    end
    local ts = os.time()
    local rec = { word = word, ts = ts,
                  book = sanitize(args.book), page = tonumber(args.page) or 0 }
    local ok, err = append(("A\t%s\t%d\t%s\t%d"):format(
        word, ts, rec.book, rec.page))
    if not ok then return { ok = false, error = err } end
    entries[word] = rec
    order[#order + 1] = word
    -- has = 操作后的状态，调用方（卡片 / Agent）不用再查一次
    return { ok = true, added = true, has = true, word = word,
             count = #order, ts = ts }
end

function M.remove(args)
    ensure()
    args = args or {}
    local word = tostring(args.word or "")
    if word == "" then return { ok = false, error = "missing word" } end
    if not entries[word] then
        return { ok = true, removed = false, has = false, word = word, count = #order }
    end
    local ok, err = append(("D\t%s\t%d\t-\t-"):format(word, os.time()))
    if not ok then return { ok = false, error = err } end
    entries[word] = nil
    for i = #order, 1, -1 do
        if order[i] == word then table.remove(order, i) end
    end
    return { ok = true, removed = true, has = false, word = word, count = #order }
end

-- 列表：默认按加入时间倒序（最近加的在前）；order = "asc" 拿最早加的
function M.list(args)
    ensure()
    args = args or {}
    local limit = tonumber(args.limit) or 0
    local asc = args.order == "asc"
    local out = {}
    local n = #order
    for k = 1, n do
        local i = asc and k or (n - k + 1)
        local e = entries[order[i]]
        if e then
            out[#out + 1] = { word = e.word, ts = e.ts, book = e.book, page = e.page }
            if limit > 0 and #out >= limit then break end
        end
    end
    return out
end

-- 概况：给复习队列 / 页脚显示用，不返回词表本体
function M.stats()
    ensure()
    local oldest, newest
    for i = 1, #order do
        local e = entries[order[i]]
        if e then
            if not oldest or e.ts < oldest then oldest = e.ts end
            if not newest or e.ts > newest then newest = e.ts end
        end
    end
    return { count = #order, path = path, oldest = oldest, newest = newest }
end

function M.toggle(args)
    ensure()
    args = args or {}
    local word = tostring(args.word or "")
    if M.has(word) then return M.remove(args) end
    return M.add(args)
end

return M
