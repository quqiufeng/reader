#!/usr/bin/env luajit
-- tools/auto_vocab.lua — 词库 namespace / 搜索语义回归（TSV × mmap 双后端）
--
-- 不碰用户真实词库：临时目录造小样本（两个科目目录 + 一份重复），
-- 再调 tools/vocab_build.lua 生成 .rvd，要求两条后端逐条一致。
-- TSV 格式固定 4 列：word \t phon \t def \t pos

local ROOT = os.getenv("READER_ROOT") or "."
package.path = ROOT .. "/lua/core/?.lua;" .. package.path

local V  = require("vocab")
local VB = require("vocab_bin")

local ok, fail = 0, 0
local function check(cond, name, extra)
    if cond then
        ok = ok + 1
    else
        fail = fail + 1
        print(("  FAIL %s%s"):format(name, extra and (" — " .. tostring(extra)) or ""))
    end
end

local TMP = os.tmpname()
os.remove(TMP)
os.execute("mkdir -p '" .. TMP .. "'")
local DATA = TMP .. "/all"

local function put(path, lines)
    os.execute("mkdir -p '" .. path:match("^(.*)/[^/]+$") .. "'")
    local f = assert(io.open(path, "wb"))
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
end

-- 三个科目；ability 跨两个科目（位掩码两位），abandon 用不同释义才能测 votes
put(DATA .. "/1.考研/考研词汇.tsv", {
    "abandon\t/əˈbændən/\t放弃；抛弃 v.\tv",
    "ability\t/əˈbɪləti/\t能力 n.\tn",
    "algorithm\t/ˈælɡərɪðəm/\t算法 n.\tn",
})
put(DATA .. "/2.小学/高中词.tsv", {
    "ability\t/əˈbɪləti/\t能力 n.\tn",
    "zebra\t/ˈziːbrə/\t斑马 n.\tn",
})
put(DATA .. "/2.小学/初中词.tsv", {
    "zebra\t/ˈziːbrə/\t斑马（复数 zebras） n.\tn",
})
put(DATA .. "/3.孤立/难词.tsv", {
    "quixotic\t/kwɪkˈsɒtɪk/\t不切实际的 adj\tadj",
})

-- ---------------------------------------------------------------- TSV 后端
local tsv = V.load(DATA, { quiet = true, tsv = true })
check(tsv ~= nil, "TSV: 载入样本")
check(tsv.size == 5, "TSV: 5 个词", tsv.size)

local ns = tsv:ns_list()
check(#ns == 3, "TSV: 3 个科目", #ns)
-- 科目按名字字节序排（"孤立" < "小学" < "考研"），bit 由此固定
check(ns[1].name == "孤立" and ns[2].name == "小学" and ns[3].name == "考研",
      "TSV: 科目名去 'N.' 前缀且字节序稳定",
      ns[1].name .. "/" .. ns[2].name .. "/" .. ns[3].name)
check(ns[3].words == 3, "TSV: 考研 3 词", ns[3].words)
check(ns[2].words == 2, "TSV: 小学 2 词（zebra 两文件只算一次）", ns[2].words)
check(ns[2].rows == 3, "TSV: 小学 3 行（含一份重复）", ns[2].rows)
check(tsv:ns_mask(ns[1].name) == 1, "TSV: 首位科目掩码 = 1", tostring(tsv:ns_mask(ns[1].name)))

-- ns 过滤
check(tsv:lookup("zebra") ~= nil, "TSV: zebra 全库可见")
check(tsv:lookup("zebra", { ns = "考研" }) == nil, "TSV: zebra 不在考研")
check(tsv:lookup("zebra", { ns = "小学" }) ~= nil, "TSV: zebra 在小学")
check(tsv:lookup("ability", { ns = { "考研", "小学" } }) ~= nil, "TSV: ns 并集")
check(tsv:lookup("ability", { ns = "孤立" }) == nil, "TSV: ns 单值收窄")
check(tsv:lookup("ability", { ns = "不存在的科目" }) == nil, "TSV: 未知 ns 不回落全库")
check(tsv:ns_mask("考研") == tsv.ns[3].mask, "TSV: ns_mask 与表一致")

local e = tsv:get("ability")
check(e ~= nil and #tsv:ns_names(e.ns_mask) == 2, "TSV: ability 属两个科目",
      e and #tsv:ns_names(e.ns_mask))
check(e and tsv:ns_names(e.ns_mask)[1] == "小学", "TSV: ns_names 按 bit 序")

-- 搜索五模式（word 层）
local function words_of(hits) local t = {} for i, h in ipairs(hits) do t[i] = h.word end return t end
local function cmp(name, q, o)
    local a, b = tsv:search(q, o), bin and bin:search(q, o)
    local same = b and table.concat(words_of(a)) == table.concat(words_of(b)) or false
    check(#a > 0, "search " .. name .. " 有命中", q)
    if b then check(same, "search " .. name .. " 两后端一致",
        table.concat(words_of(a), ",") .. " vs " .. table.concat(words_of(b), ",")) end
    return a
end

local hit = cmp("exact", "abandon", { mode = "exact" })
check(#hit == 1, "exact 唯一", #hit)
hit = cmp("prefix", "abi", { mode = "prefix" })
check(hit[1] and hit[1].word == "ability", "prefix 命中 ability")
hit = cmp("substring", "ebr", { mode = "substring" })
check(hit[1] and hit[1].word == "zebra", "substring 命中 zebra")
cmp("regex", "^z.*a$", { mode = "regex" })
cmp("fuzzy", "algorthm", { mode = "fuzzy" })
cmp("中文 scope=def", "斑马", { mode = "substring", scope = "def" })
cmp("ns=考研 prefix", "a", { mode = "prefix", ns = "考研" })
check(#tsv:search("a", { mode = "prefix", ns = "孤立" }) == 0, "ns=孤立 下 prefix 'a' 为空")

-- max_results 与 total
local all, total = tsv:search("a", { mode = "substring" })
check(type(total) == "number" and total >= #all, "total >= 返回条数", tostring(total))
check(#tsv:search("a", { mode = "substring", max_results = 1 }) == 1, "max_results 生效")

-- 覆盖率带 ns
local text = "The algorithm is an ability, a zebra and quixotic."
local c_all = tsv:coverage(text)
local c_ky  = tsv:coverage(text, { ns = "考研" })
check(c_all.ratio > c_ky.ratio, "coverage: 全库 > 考研", c_all.ratio .. " / " .. c_ky.ratio)

-- ---------------------------------------------------------------- 二进制后端
-- 走真实构建器，避免测试里手搓格式漂移
local rvd = TMP .. "/vocab.rvd"
local LUAJIT = os.getenv("LUAJIT") or "luajit"
local log = TMP .. "/build.log"
local rc = os.execute(("%s '%s/tools/vocab_build.lua' '%s' -o '%s' > '%s' 2>&1")
    :format(LUAJIT, ROOT, DATA, rvd, log))
check(rc == 0 or rc == true, "build: vocab_build 退出 0")
check(io.open(rvd, "rb") ~= nil, "build: .rvd 生成")

local bin = VB.open(rvd)
check(bin ~= nil, "bin: 打开 .rvd")

if bin then
    local vok, problems = bin:verify()
    check(vok, "bin: 结构自检", not vok and table.concat(problems or {}, "; ") or nil)
    check(bin.size == tsv.size, "bin: 词数与 TSV 一致", bin.size .. " vs " .. tsv.size)

    local bns = bin:ns_list()
    check(#bns == #ns, "bin: 科目数一致", #bns)
    local parity = true
    for i = 1, math.min(#bns, #ns) do
        if bns[i].name ~= ns[i].name or bns[i].words ~= ns[i].words or bns[i].rows ~= ns[i].rows then
            parity = false
            print(("    科目不一致 #%d: %s %d/%d vs %s %d/%d"):format(
                i, bns[i].name, bns[i].words, bns[i].rows, ns[i].name, ns[i].words, ns[i].rows))
        end
    end
    check(parity, "bin: 每个科目 words/rows 与 TSV 逐条一致")
    check(bin:ns_mask("考研") == tsv:ns_mask("考研"), "bin: ns_mask 与 TSV 一致")
    check(bin:lookup("zebra", { ns = "考研" }) == nil, "bin: zebra 不在考研")
    check(bin:lookup("zebra", { ns = "小学" }) ~= nil, "bin: zebra 在小学")
    check(bin:lookup("ability", { ns = "不存在的科目" }) == nil, "bin: 未知 ns 不回落全库")

    -- 两后端逐条比对（顺序也必须一致：同一排序规则）
    local function eq(name, q, o)
        local a, ta = tsv:search(q, o)
        local b, tb = bin:search(q, o)
        local wa, wb = {}, {}
        for i, h in ipairs(a) do wa[i] = h.word end
        for i, h in ipairs(b) do wb[i] = h.word end
        check(table.concat(wa) == table.concat(wb), "两后端一致 " .. name,
              table.concat(wa, ",") .. " vs " .. table.concat(wb, ","))
        check(ta == tb, "两后端 total 一致 " .. name, tostring(ta) .. " vs " .. tostring(tb))
        return a
    end

    eq("exact", "abandon", { mode = "exact" })
    eq("prefix", "abi", { mode = "prefix" })
    eq("substring", "ebr", { mode = "substring" })
    eq("regex", "^z.*a$", { mode = "regex" })
    eq("fuzzy", "algorthm", { mode = "fuzzy" })
    eq("中文/def", "斑马", { mode = "substring", scope = "def" })
    eq("ns=考研", "a", { mode = "prefix", ns = "考研" })
    eq("ns=孤立", "a", { mode = "prefix", ns = "孤立" })

    -- 覆盖率也必须同口径（含变形还原）
    local text = "The algorithm is an ability, a zebra and quixotic."
    for _, o in ipairs({ {}, { ns = "考研" }, { ns = { "考研", "小学" } } }) do
        local ca, cb = tsv:coverage(text, o), bin:coverage(text, o)
        check(ca.total == cb.total and ca.known == cb.known,
              "两后端 coverage 一致 ns=" .. tostring(o.ns or "全库"),
              ("%d/%d vs %d/%d"):format(ca.known, ca.total, cb.known, cb.total))
    end
    bin:close()
end

-- 版本不符必须拒载（派生缓存坏掉时不能读出垃圾）
do
    local f = io.open(rvd, "rb")
    local head = f:read(16)
    f:close()
    local bad = TMP .. "/bad.rvd"
    local g = io.open(bad, "wb")
    g:write("RVD0", head:sub(5))
    g:write((string.rep("\0", 64)))
    g:close()
    check(VB.open(bad) == nil, "bin: magic 不符拒载")
end

os.execute("rm -rf '" .. TMP .. "'")
print(string.format("[vocab] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)
