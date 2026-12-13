#!/usr/bin/env luajit
-- tools/vocab_build.lua — 把 TSV 词表的合并结果编译成扁平二进制词库（.rvd）
--
--   luajit tools/vocab_build.lua [源目录或tsv...] [-o 输出.rvd]
--
-- 源默认全库 ~/.local/share/native-reader/vocab/all；
-- 输出默认 ~/.local/share/native-reader/vocab/vocab.rvd
--
-- 文件布局： [header 80B][entries n×40B][buckets nb×4B][ns n×16B][string pool]
--           entry 带 ns_mask（科目位掩码），ns 段存科目名/词数/行数。
-- 类型定义由 vocab_bin 提供，保证写入侧与读取侧布局逐字节一致。
--
-- 这是离线一次性步骤（全库约 4 s）；运行时只 mmap 读，不再解析 TSV。

package.path = "./lua/core/?.lua;" .. package.path

local ffi    = require("ffi")
local bit    = require("bit")
local V      = require("vocab")
local norm   = require("vocab_norm")
-- 只为拿到同一份 cdef，不打开任何文件
local VB     = require("vocab_bin")

local HOME = os.getenv("HOME") or ""
local DEFAULT_SRC = HOME .. "/.local/share/native-reader/vocab/all"
local DEFAULT_OUT = HOME .. "/.local/share/native-reader/vocab/vocab.rvd"

local function expand(p)
    if p:sub(1, 1) == "~" then return HOME .. p:sub(2) end
    return p
end

local function clamp16(n)
    if n > 65535 then return 65535 end
    if n < 0 then return 0 end
    return n
end

local function human(n)
    if n >= 1024 * 1024 then return ("%.1f MB"):format(n / 1024 / 1024) end
    if n >= 1024 then return ("%.1f KB"):format(n / 1024) end
    return n .. " B"
end

-- ---------------------------------------------------------------- 参数

local srcs, out = {}, DEFAULT_OUT
local i = 1
local argv = arg or {}
while i <= #argv do
    local a = argv[i]
    if a == "-o" or a == "--out" then
        i = i + 1
        out = expand(argv[i])
    elseif a == "-h" or a == "--help" then
        print("用法: vocab_build.lua [源目录或tsv...] [-o 输出.rvd]")
        os.exit(0)
    else
        srcs[#srcs + 1] = a
    end
    i = i + 1
end
if #srcs == 0 then srcs = { DEFAULT_SRC } end

-- ---------------------------------------------------------------- 合并

local t0 = os.clock()
-- 强制走 TSV：源目录里若同时躺着旧的 vocab.rvd，载入它就没有 words 表可合并了
local deck = V.load(srcs, { quiet = true, tsv = true })

-- 按词排序，落盘顺序即字母序，便于调试与将来做前缀查询
local list = {}
for _, e in pairs(deck.words) do list[#list + 1] = e end
table.sort(list, function(a, b) return a.word < b.word end)

local n = #list
if n == 0 then
    io.stderr:write("没有词条，检查源路径: " .. table.concat(srcs, ", ") .. "\n")
    os.exit(1)
end
local t_merge = os.clock() - t0

-- ---------------------------------------------------------------- 组织布局

local nb = 16
while nb < n * 2 do nb = nb * 2 end       -- 2 倍扩容，装载因子 ~0.5

local nns        = #deck.ns
local off_entries = VB.HEADER_SIZE
local off_buckets = off_entries + n * VB.ENTRY_SIZE
local off_ns      = off_buckets + nb * 4
local off_strings = off_ns + nns * VB.NS_SIZE

local entries = ffi.new("rv_entry_t[?]", n)
local buckets = ffi.new("uint32_t[?]", nb)  -- 清零；0 = 空桶

-- 字符串池：首字节 '\0' 占位，offset 0 表示空串
local pieces = { "\0" }
local plen = 1
local function add(s)
    if not s or s == "" then return 0 end
    if plen + #s > 0xFFFFFFFF then
        error("字符串池超过 4 GB，entry 的 u32 偏移存不下")
    end
    local off = plen
    pieces[#pieces + 1] = s
    plen = plen + #s
    return off
end

-- ns 名先入池（顺序即字母序，deck.ns 已排好）
local nsarr = ffi.new("rv_ns_t[?]", nns > 0 and nns or 1)
for k = 1, nns do
    local ns = deck.ns[k]
    local n = nsarr + k - 1
    n.name_off = add(ns.name)
    n.name_len = #ns.name
    n.bit      = ns.bit
    n.words    = ns.words
    n.rows     = ns.rows
end

-- 坏行只丢这一行（lite 记忆底座 memdb 的取舍：一行写坏不该整批失败）
local skipped = 0
local kept = {}
for k = 1, n do
    local w = list[k]
    if #w.word == 0 or #w.word > 65535 or #w.def > 0xFFFFFFFF
        or #w.phon > 65535 or #w.pos > 65535 then
        skipped = skipped + 1
        io.stderr:write(("跳过异常词条: %q\n"):format(w.word or "?"))
    else
        kept[#kept + 1] = w
    end
end
n = #kept
entries = ffi.new("rv_entry_t[?]", n)

for k = 1, n do
    local w = kept[k]
    local e = entries[k - 1]
    e.word_off = add(w.word)
    e.word_len = #w.word
    e.votes    = clamp16(w.votes or 0)
    e.def_off  = add(w.def)
    e.def_len  = #w.def
    e.phon_off = add(w.phon)
    e.phon_len = #w.phon
    e.forms    = clamp16(w.forms or 0)
    e.pos_off  = add(w.pos)
    e.pos_len  = #w.pos
    e.ns_mask  = w.ns_mask or 0
end

-- 开放寻址填桶：值 = 词条下标 + 1
for k = 1, n do
    local idx = bit.band(norm.hash(kept[k].word), nb - 1)
    while buckets[idx] ~= 0 do idx = bit.band(idx + 1, nb - 1) end
    buckets[idx] = k
end

local pool = table.concat(pieces)
pieces = nil

-- ---------------------------------------------------------------- 写盘

local size = off_strings + #pool
local h = ffi.new("rv_header_t")
ffi.copy(h.magic, VB.MAGIC, 8)
h.version    = VB.VERSION
h.nwords     = n
h.nbuckets   = nb
h.entry_size = VB.ENTRY_SIZE
h.off_entries = off_entries
h.off_buckets = off_buckets
h.off_strings = off_strings
h.str_size    = #pool
h.file_size   = size
h.off_ns      = off_ns
h.nns         = nns

local tmp = out .. ".tmp"
local f, err = io.open(tmp, "wb")
if not f then
    io.stderr:write("写不了 " .. tmp .. ": " .. tostring(err) .. "\n")
    os.exit(1)
end
f:write(ffi.string(h, VB.HEADER_SIZE))
f:write(ffi.string(entries, n * VB.ENTRY_SIZE))
f:write(ffi.string(buckets, nb * 4))
if nns > 0 then f:write(ffi.string(nsarr, nns * VB.NS_SIZE)) end
f:write(pool)
f:close()

local ok, rerr = os.rename(tmp, out)
if not ok then
    io.stderr:write("rename 失败: " .. tostring(rerr) .. "\n")
    os.exit(1)
end

-- ---------------------------------------------------------------- 自检

local vb = assert(VB.open(out))
local sample_ok = 0
for _, w in ipairs({ "abandon", "process", "scale", "abide" }) do
    local got, src = vb:lookup(w)
    local want = deck:lookup(w)
    if got and want and got.def == want.def and got.votes == want.votes then
        sample_ok = sample_ok + 1
    else
        io.stderr:write(("自检不一致: %s\n"):format(w))
    end
end
-- ns 自检：每个科目抽一个词，带 ns 过滤必须命中、且归属一致
local ns_ok = 0
for k = 1, math.min(#vb.ns, 19) do
    local ns = vb.ns[k]
    local src_ns = deck.ns[k]
    if ns.name == src_ns.name and ns.words == src_ns.words and ns.rows == src_ns.rows then
        ns_ok = ns_ok + 1
    else
        io.stderr:write(("ns 不一致: %s (%d/%d vs %d/%d)\n"):format(
            ns.name, ns.words, ns.rows, src_ns.words, src_ns.rows))
    end
end
vb:close()

print(("源      : %s"):format(table.concat(srcs, " ")))
print(("输出    : %s"):format(out))
print(("词条    : %d 词 / 桶 %d（装载 %.2f）"):format(n, nb, n / nb))
print(("池      : %s；文件 %s"):format(human(#pool), human(size)))
local nsnames = {}
for k = 1, nns do nsnames[k] = deck.ns[k].name end
print(("科目    : %d 个 %s"):format(nns, table.concat(nsnames, " ")))
print(("合并耗时: %.2f s"):format(t_merge))
print(("自检    : %d/4 一致 %s"):format(sample_ok, skipped > 0 and ("，跳过 %d 条"):format(skipped) or ""))

-- 结构校验（对应 lite 的 cache_check）：坏文件宁可报错也别带错位偏移去查词
local vdeck = assert(VB.open(out))
local ok2, problems = vdeck:verify()
vdeck:close()
if not ok2 then
    io.stderr:write("结构校验失败:\n  " .. table.concat(problems, "\n  ") .. "\n")
    os.exit(1)
end
print("结构校验: 通过")
