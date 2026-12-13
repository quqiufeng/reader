#!/usr/bin/env luajit
-- tools/vocab_build.lua — 把词表编译成扁平二进制词库（.rvd），v3
--
--   luajit tools/vocab_build.lua [TSV 目录或 tsv...] [-o 输出.rvd]
--   luajit tools/vocab_build.lua --from <原始词表根目录> [-o 输出.rvd]
--   luajit tools/vocab_build.lua --from <根> --export-tsv <目录>   # 反导出 TSV
--
-- 为什么要 v3：967 份 TSV 共 175 MB，但唯一词只有 8 万；tar.xz 压到 10.4 MB
-- 说明 96% 是重复。v3 把「每份词表收录了哪些词」也编进 .rvd（deck 段 +
-- delta-varint 的 id 列表，全库约 1.3 MB），于是 .rvd 同时是权威源和运行索引，
-- 磁盘上不再保留 175 MB 的中间 TSV；需要文本时 --export-tsv 反导出即可。
--
-- 文件布局：
--   [header 144B][entries n×40B][buckets nb×4B][ns nns×16B]
--   [decks nd×24B][deck word ids delta-varint][string pool]
-- 类型定义由 vocab_bin 提供，保证写入侧与读取侧布局逐字节一致。

package.path = "./lua/core/?.lua;" .. package.path

local ffi    = require("ffi")
local bit    = require("bit")
local V      = require("vocab")
local norm   = require("vocab_norm")
local VB     = require("vocab_bin")   -- 只为拿到同一份 cdef，不打开文件

local HOME = os.getenv("HOME") or ""
local function has_index(d)
    local f = io.open(d .. "/INDEX.tsv", "rb")
    if f then f:close() return true end
    return false
end
local function vocab_tsv_root()
    local env = os.getenv("READER_VOCAB_ROOT")
    if env and has_index(env) then return env end
    local base = (arg and arg[0] or ""):gsub("^@", ""):match("^(.*)/tools/[^/]+$")
    if base and has_index(base .. "/vocab-data/tsv") then return base .. "/vocab-data/tsv" end
    if has_index("vocab-data/tsv") then return "vocab-data/tsv" end
    return HOME .. "/.local/share/native-reader/vocab/all"
end

local DEFAULT_SRC = vocab_tsv_root()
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

-- delta-varint（LEB128）：8 万词的 id 列表平均每词 2 字节多
local function varint(v, buf)
    repeat
        local b = bit.band(v, 0x7F)
        v = bit.rshift(v, 7)
        if v ~= 0 then b = bit.bor(b, 0x80) end
        buf[#buf + 1] = string.char(b)
    until v == 0
end

-- ---------------------------------------------------------------- 参数

local srcs, out, from, export_dir = {}, DEFAULT_OUT, nil, nil
local with_decks = true
local i = 1
local argv = arg or {}
while i <= #argv do
    local a = argv[i]
    if a == "-o" or a == "--out" then
        i = i + 1
        out = expand(argv[i])
    elseif a == "--from" then
        i = i + 1
        from = expand(argv[i])
    elseif a == "--export-tsv" then
        i = i + 1
        export_dir = expand(argv[i])
    elseif a == "--no-decks" then
        with_decks = false
    elseif a == "-h" or a == "--help" then
        print("用法: vocab_build.lua [源目录或tsv...] [-o 输出.rvd]")
        print("      vocab_build.lua --from <原始词表根> [-o 输出.rvd]")
        print("      vocab_build.lua --from <根> --export-tsv <目录>")
        os.exit(0)
    else
        srcs[#srcs + 1] = a
    end
    i = i + 1
end
if not from and #srcs == 0 then srcs = { DEFAULT_SRC } end

-- ---------------------------------------------------------------- 合并

local t0 = os.clock()
local res

if from then
    -- 直接吃原始词表：xlsx / xls / txt，不经中间 TSV
    local I = require("vocab_import")
    local list = V.dir_sources(from, "xlsx|xls|txt")
    if #list == 0 then
        io.stderr:write("没有原始词表: " .. from .. "\n")
        os.exit(1)
    end
    local m = V.merger()
    local bad = 0
    for k, src in ipairs(list) do
        local d = m:deck_for(src.file, src.ns)
        local items, err = I.import_file(src.file)
        if items then
            for _, it in ipairs(items) do m:add(d, it.word, it.phon, it.def, it.pos) end
        else
            bad = bad + 1
            io.stderr:write(("导入失败 %s: %s\n"):format(src.file, tostring(err)))
            m:drop_deck(d)
        end
        if k % 100 == 0 then io.stderr:write(("  %d/%d\n"):format(k, #list)) end
    end
    res = m:finish({ decks = with_decks })
    res.src_count = #list
    res.bad = bad
else
    -- TSV 源：V.load 也走同一个 M.merger，语义与 --from 逐位一致
    res = V.load(srcs, { quiet = true, tsv = true, decks = with_decks })
    res.src_count = res.files
end

local n = res.size
if n == 0 then
    io.stderr:write("没有词条，检查源路径\n")
    os.exit(1)
end
local t_merge = os.clock() - t0

-- ---------------------------------------------------------------- 组织布局

local nb = 16
while nb < n * 2 do nb = nb * 2 end       -- 2 倍扩容，装载因子 ~0.5

local nns    = #res.ns
local decks  = (with_decks and res.decks) or {}
local ndeck  = #decks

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

-- ns 名先入池（deck.ns 已在合并器里按出现顺序排好）
local nsarr = ffi.new("rv_ns_t[?]", nns > 0 and nns or 1)
for k = 1, nns do
    local ns = res.ns[k]
    local a = nsarr + k - 1
    a.name_off = add(ns.name)
    a.name_len = #ns.name
    a.bit      = ns.bit
    a.words    = ns.words
    a.rows     = ns.rows
end

-- 坏行只丢这一行（lite 记忆底座 memdb 的取舍：一行写坏不该整批失败）
local kept, remap = {}, {}
local skipped = 0
for k = 1, n do
    local w = res.list[k]
    if #w.word == 0 or #w.word > 65535 or #w.def > 0xFFFFFFFF
        or #w.phon > 65535 or #w.pos > 65535 then
        skipped = skipped + 1
        io.stderr:write(("跳过异常词条: %q\n"):format(w.word or "?"))
    else
        kept[#kept + 1] = w
        remap[k] = #kept
    end
end
n = #kept
entries = ffi.new("rv_entry_t[?]", n)

-- 科目掩码去重（v4）：8 万词只有几千种组合，59% 的词只属 1 个科目。
-- 每个词存 8 字节 u64 位掩码 → 改成「唯一组合表 + u16 下标」。
local combo, combos = { [0] = 1 }, { 0 }    -- combos[1] = 0：空掩码占位
local ncombo = 1
for k = 1, n do
    local m = kept[k].ns_mask or 0
    local i = combo[m]
    if not i then
        ncombo = ncombo + 1
        combos[ncombo] = m
        combo[m] = ncombo
        i = ncombo
    end
    kept[k].nsidx = i - 1                   -- entry 里存 0 基下标
end

local off_entries    = VB.HEADER_SIZE
local off_buckets    = off_entries + n * VB.ENTRY_SIZE
local off_ns         = off_buckets + nb * 4
local off_nscombo    = off_ns + nns * VB.NS_SIZE
local off_decks      = off_nscombo + ncombo * 8
local off_deck_words = off_decks + ndeck * VB.DECK_SIZE


-- deck 段：名字先入池，id 列表按 remap 换下标后排序编码
local darr   = ffi.new("rv_deck_t[?]", ndeck > 0 and ndeck or 1)
local dbuf   = {}
local dwoff  = 0
local deck_words = 0
for k = 1, ndeck do
    local d = decks[k]
    local a = darr + k - 1
    a.name_off = add(d.name)
    a.name_len = #d.name
    a.nsbit    = (d.nsi or 1) - 1
    a.rows     = d.rows or 0

    local ids, cnt = d.ids, d.n or 0
    local mapped = {}
    for j = 0, cnt - 1 do
        local t = remap[ids[j]]
        if t then mapped[#mapped + 1] = t end
    end
    table.sort(mapped)

    local buf, prev = {}, 0
    for j = 1, #mapped do
        varint(mapped[j] - prev, buf)
        prev = mapped[j]
    end
    local s = table.concat(buf)
    a.words = #mapped
    a.off   = dwoff
    a.size  = #s
    dwoff   = dwoff + #s
    deck_words = deck_words + #mapped
    dbuf[k] = s
end

-- 词条：只保留非空的 pool 串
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
    e.nsidx    = w.nsidx or 0
end

-- 开放寻址填桶：值 = 词条下标 + 1
for k = 1, n do
    local idx = bit.band(norm.hash(kept[k].word), nb - 1)
    while buckets[idx] ~= 0 do idx = bit.band(idx + 1, nb - 1) end
    buckets[idx] = k
end

local pool = table.concat(pieces)
local dws  = table.concat(dbuf)
pieces, dbuf = nil, nil

local off_strings = off_deck_words + #dws
local size = off_strings + #pool

-- ---------------------------------------------------------------- 写盘

local h = ffi.new("rv_header_t")
ffi.copy(h.magic, VB.MAGIC, 8)
h.version    = VB.VERSION
h.nwords     = n
h.nbuckets   = nb
h.entry_size = VB.ENTRY_SIZE
h.off_entries     = off_entries
h.off_buckets     = off_buckets
h.off_strings     = off_strings
h.str_size        = #pool
h.file_size       = size
h.off_ns          = off_ns
h.nns             = nns
h.off_nscombo     = off_nscombo
h.ncombo          = ncombo
h.off_decks       = off_decks
h.off_deck_words  = off_deck_words
h.deck_words_size = #dws
h.ndeck           = ndeck

local nscombo = ffi.new("uint64_t[?]", ncombo)
for i = 1, ncombo do nscombo[i - 1] = combos[i] end

local tmp = out .. ".tmp"
local f, err = io.open(tmp, "wb")
if not f then
    io.stderr:write("写不了 " .. tmp .. ": " .. tostring(err) .. "\n")
    os.exit(1)
end
local function wr(ptr, sz)
    if ptr and sz > 0 then f:write(ffi.string(ptr, sz)) end
end
wr(h, VB.HEADER_SIZE)
wr(entries, n * VB.ENTRY_SIZE)
wr(buckets, nb * 4)
wr(nsarr, nns * VB.NS_SIZE)
wr(nscombo, ncombo * 8)
wr(darr, ndeck * VB.DECK_SIZE)
f:write(dws)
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
    local want = res.words[w]
    -- 子集没有这个词时两边都应为 nil（只比对真正存在的词）
    if (got == nil and want == nil)
        or (got and want and got.def == want.def and got.votes == want.votes) then
        sample_ok = sample_ok + 1
    else
        io.stderr:write(("自检不一致: %s\n"):format(w))
    end
end
-- ns 自检：科目名/词数/行数必须与合并结果一致
local ns_ok = 0
for k = 1, nns do
    local ns = vb.ns[k]
    local src_ns = res.ns[k]
    if ns.name == src_ns.name and ns.words == src_ns.words and ns.rows == src_ns.rows then
        ns_ok = ns_ok + 1
    else
        io.stderr:write(("ns 不一致: %s (%d/%d vs %d/%d)\n"):format(
            ns.name, ns.words, ns.rows, src_ns.words, src_ns.rows))
    end
end
-- deck 自检：名字/词数一致，抽查两份词表的词确实在词库里
local deck_ok = 0
for k = 1, ndeck do
    local d = vb.decks[k]
    local src_d = decks[k]
    if d and d.name == src_d.name and d.words == src_d.words then
        deck_ok = deck_ok + 1
    else
        io.stderr:write(("deck 不一致: %s\n"):format(tostring(src_d.name)))
    end
end
if ndeck > 0 then
    local words = vb:deck_words(1, 5)
    for _, w in ipairs(words or {}) do
        if not vb:has(w) then io.stderr:write("deck 词查不到: " .. w .. "\n") end
    end
end
vb:close()

print(("源      : %s"):format(from and ("raw " .. from) or table.concat(srcs, " ")))
print(("输出    : %s"):format(out))
print(("词条    : %d 词 / 桶 %d（装载 %.2f）"):format(n, nb, n / nb))
print(("词表    : %d 份 / %d 条收录（去重后）"):format(ndeck, deck_words))
print(("池      : %s；deck 段 %s；文件 %s"):format(human(#pool), human(#dws), human(size)))
local nsnames = {}
for k = 1, nns do nsnames[k] = res.ns[k].name end
print(("科目    : %d 个 %s"):format(nns, table.concat(nsnames, " ")))
print(("合并耗时: %.2f s"):format(t_merge))
print(("自检    : %d/4 一致，ns %d/%d，deck %d/%d%s"):format(
    sample_ok, ns_ok, nns, deck_ok, ndeck,
    skipped > 0 and ("，跳过 %d 条"):format(skipped) or ""))

-- 结构校验（对应 lite 的 cache_check）：坏文件宁可报错也别带错位偏移去查词
local vdeck = assert(VB.open(out))
local ok2, problems = vdeck:verify()
vdeck:close()
if not ok2 then
    io.stderr:write("结构校验失败:\n  " .. table.concat(problems, "\n  ") .. "\n")
    os.exit(1)
end
print("结构校验: 通过")

-- ---------------------------------------------------------------- 反导出

-- 把 .rvd 还原成 TSV 目录（<dir>/<科目>/<词表名>.tsv）。行 = 唯一词的去重结果，
-- 行数必然小于原始 TSV（同一词表里的重复行被合并），足够重建词库与人工核对。
if export_dir then
    local ok3, eerr = pcall(function()
        local d = assert(VB.open(out))
        local made, rows = 0, 0
        local dirs = {}
        for k = 1, #d.decks do
            local rec = d.decks[k]
            local ns = d.ns[rec.nsbit + 1]
            local sub = ns and ns.name or "misc"
            local dir = export_dir .. "/" .. sub
            if not dirs[dir] then
                os.execute(("mkdir -p '%s'"):format(dir))
                dirs[dir] = true
            end
            local words = d:deck_words(k)
            local path = ("%s/%s.tsv"):format(dir, (rec.name:gsub("[/%z]", "_")))
            local h2 = assert(io.open(path, "wb"))
            for _, w in ipairs(words or {}) do
                local e = d:lookup(w)
                h2:write(("%s\t%s\t%s\t%s\n"):format(
                    w, e and e.phon or "", e and e.def or "", e and e.pos or ""))
                rows = rows + 1
            end
            h2:close()
            made = made + 1
        end
        d:close()
        print(("反导出: %d 份 / %d 行 → %s"):format(made, rows, export_dir))
    end)
    if not ok3 then io.stderr:write("反导出失败: " .. tostring(eerr) .. "\n") end
end
