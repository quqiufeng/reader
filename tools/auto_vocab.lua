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

-- 所有格 's + HTML 实体：两处都是《乔布斯传》/《Django 6》真实书验收踩出来的
local norm = require("vocab_norm")

local function cands(w)
    local t = {}
    for _, x in ipairs(norm.lemma_candidates(norm.norm_word(w))) do t[#t + 1] = x end
    return t
end
local function has_cand(list, w)
    for _, x in ipairs(list) do if x == w then return true end end
    return false
end

check(has_cand(cands("algorithm's"), "algorithm"), "lemma: 所有格 's 剥成原形")
check(has_cand(cands("Jobs's"), "jobs") and has_cand(cands("Jobs's"), "job"),
      "lemma: 所有格再折一层（jobs's → jobs → job）")
check(not has_cand(cands("Jobs's"), "jobs'"), "lemma: 不产尾撇号候选")
check(has_cand(cands("algorithms'"), "algorithm"), "lemma: 复数所有格 s' 走复数规则")

local function toks(s)
    local t = {}
    for w in norm.tokens(s) do t[#t + 1] = w end
    return t
end
local e = toks("a &gt; b &lt; c &nbsp; d")
check(#e == 4 and e[1] == "a" and e[4] == "d", "tokens: 命名实体不成词", table.concat(e, ","))
check(#toks("one&#8212;two") == 2, "tokens: 数字实体不粘连")
check(toks("one\226\128\148two")[1] == "one" and #toks("one\226\128\148two") == 2,
      "tokens: 真破折号是分隔符")
check(toks("here\226\128\153s")[1] == "here's", "tokens: 弯撇号归一成 ASCII")

local c_poss = tsv:coverage("algorithm's ability")
check(c_poss.total == 2 and c_poss.ratio == 1, "coverage: 所有格计入命中",
      ("%d/%d"):format(c_poss.known, c_poss.total))
local c_ent = tsv:coverage("zebra &gt; quixotic")
check(c_ent.total == 2, "coverage: 实体不污染分母", tostring(c_ent.total))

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

    -- -------------------------------------------------------- deck 段（v3）
    -- 每份源词表一行 + 自己的唯一词 id 列表；.rvd 因此可以取代 175 MB 的 TSV
    check(#bin.decks == tsv.files, "deck: 份数与源词表数一致",
          ("%d vs %d"):format(#bin.decks, tsv.files))
    local rowsum, wordsum, bad = 0, 0, nil
    for i, d in ipairs(bin.decks) do
        rowsum  = rowsum + (d.rows or 0)
        wordsum = wordsum + (d.words or 0)
        if not d.name or d.name == "" or (d.words or 0) < 1 or d.words > bin.size then
            bad = bad or ("#%d %s %s"):format(i, tostring(d.name), tostring(d.words))
        end
    end
    check(bad == nil, "deck: 每份都有名字且词数合法", bad)
    check(rowsum == tsv.rows, "deck: 行数合计 == TSV 总行数", ("%d vs %d"):format(rowsum, tsv.rows))
    check(wordsum >= bin.size, "deck: 收录合计 >= 唯一词数", ("%d vs %d"):format(wordsum, bin.size))

    -- 某份词表的词表能读出来，且与 decks_of 互逆
    local d1, n1 = bin:deck_words(1)
    check(d1 ~= nil and n1 == bin.decks[1].words and #d1 == n1, "deck: 首份词表可解码")
    if d1 and d1[1] then
        local back = bin:decks_of(d1[1]) or {}
        local hit = false
        for _, name in ipairs(back) do
            if name == bin.decks[1].name then hit = true end
        end
        check(hit, "deck: decks_of 与 deck_words 互逆", d1[1])
        check(bin:has(d1[1]), "deck: 词表里的词都能在库里查到", d1[1])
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

-- ------------------------------------------------------------------ .xls（BIFF8）
-- 本机没有 soffice/xlrd，解析器是自写的（lua/core/xls.lua）：造一个最小
-- CFB 复合文档 + BIFF8 记录流，端到端验证 SST（压缩串/16 位串）、BOUNDSHEET 定位、
-- LABELSST 取值，以及 import_xls 走通 rows_to_items。
do
    local make_xls = assert(loadfile(ROOT .. "/tools/xls_fixture.lua"))()
    local xlspath = make_xls(TMP .. "/fixture.xls")

    local sheets, info = require("xls").open(xlspath)
    check(sheets ~= nil, "xls: CFB+BIFF8 能打开", info)
    if sheets then
        check(info.stream == "Workbook", "xls: 找到 Workbook 流", info.stream)
        check(info.strings == 4, "xls: SST 4 条", info.strings)
        check(#sheets == 1 and sheets[1].name == "Sheet1", "xls: 表名 Sheet1")
        local rows = sheets[1].rows
        check(#rows == 2, "xls: 2 行", #rows)
        check(rows[1] and rows[1][1] == "abandon", "xls: 压缩串", rows[1] and rows[1][1])
        check(rows[1] and rows[1][2] == "放弃；抛弃", "xls: 16 位中文串", rows[1] and rows[1][2])
        check(rows[2] and rows[2][1] == "ability", "xls: 第二行", rows[2] and rows[2][1])
        check(rows[1] and rows[1][3] == nil, "xls: 列号 1 基且不串列")
    end
    check(require("xls").kind(xlspath) == "xls", "xls: 嗅探为 xls")

    -- import_xls 必须与 xlsx 同口径（列 1 基、按词去重、info 字段齐全）
    local imp = require("vocab_import")
    local items, meta = imp.import_xls(xlspath, {})
    check(items and #items == 2, "import_xls 词条数", items and #items)
    if items then
        local byword = {}
        for _, it in ipairs(items) do byword[it.word] = it end
        check(byword.abandon ~= nil and byword.abandon.def == "放弃；抛弃",
              "import_xls 释义", byword.abandon and byword.abandon.def)
        check(byword.ability ~= nil, "import_xls 第二词")
    end
    check(meta and meta.rows == 2 and meta.dup == 0, "import_xls meta.rows/dup")
    check(type(imp.import_file) == "function", "import_file 可用（分发点）")
    -- 不存在的文件必须报错而不是静默返回空
    check(not pcall(imp.import_xls, TMP .. "/nope.xls", {}), "import_xls: 坏文件报错")
end

-- ------------------------------------------------- vocab_api（P0-4 Agent 语义层）
-- 纯函数层，不碰 UI；App 内由 automation.call 转发到同一份实现
local AP = require("vocab_api")
local at = AP.attach({ path = rvd })
check(at.ok and at.stats.words == 5, "api: attach(.rvd) 5 词", at.stats and at.stats.words)
check((AP.stats({}).words or 0) == 5, "api: stats 复用已挂载 deck")
check(type(at.stats.bytes) == "number" and at.stats.bytes > 0, "api: stats.bytes")

local lk = AP.lookup({ word = "Ability' " })
check(lk.ok and lk.found and lk.word == "ability" and lk.direct == true,
      "api: lookup 归一化（大小写/尾标点）", lk.word)
check(lk.def and lk.def:find("能力") ~= nil, "api: lookup 返回释义", lk.def)
check(lk.votes == 2, "api: lookup votes=2（两份词表）", lk.votes)
check(#lk.ns == 2, "api: lookup 科目位掩码解出 2 科", #lk.ns)
check(AP.lookup({ word = "ability", ns = "孤立" }).found == false,
      "api: lookup ns 收窄不回落全库")
check(AP.lookup({ word = "abilities" }).word == "ability",
      "api: lookup 词形折叠 abilities→ability")
check(AP.lookup({ word = "quixotic" }).found and AP.lookup({ word = "zzzz" }).found == false,
      "api: lookup 命中/未命中")

local sp = AP.search({ q = "abil", limit = 5 })
check(sp.ok and #sp.hits >= 1 and sp.hits[1].word == "ability", "api: search prefix",
      sp.hits[1] and sp.hits[1].word)
check(sp.total >= 1 and #sp.hits <= 5, "api: search limit 生效", sp.total)
check(AP.search({ q = "斑马", scope = "def" }).hits[1].word == "zebra", "api: search 中文释义")
check(AP.search({ q = "abandon", mode = "exact" }).hits[1].word == "abandon", "api: search exact")
check(AP.search({ q = "quixotc", mode = "fuzzy" }).hits[1].word == "quixotic", "api: search fuzzy")
check(#AP.search({ q = "zebra", ns = "孤立" }).hits == 0, "api: search ns 收窄")

-- 9 个词：5 个在库里（含 zebras 折叠 zebra），the/is/an/and 不在 5 词小样本里
local cv = AP.coverage({ text = "The algorithm is an ability; zebras and quixotic abandon." })
check(cv.ok and cv.total == 9, "api: coverage total=9", cv.total)
check(cv.known == 5, "api: coverage 命中 5（含词形折叠）", cv.known)
check(cv.percent == 55.6, "api: coverage percent", tostring(cv.percent))
check(cv.unique == 9 and cv.unique_known == 5, "api: coverage unique",
      tostring(cv.unique) .. "/" .. tostring(cv.unique_known))
local cv2 = AP.coverage({ text = "zzzqx algorithm" })
check(cv2.known == 1 and cv2.unknown_total == 1, "api: coverage 未收录词计数", cv2.unknown_total)
check(cv2.unknown[1] and cv2.unknown[1].word == "zzzqx", "api: coverage unknown 明细")

check(type(AP.dispatch("vocab.stats", {})) == "table", "api: dispatch 分发")
check(AP.dispatch("vocab.nope", {}).ok == false, "api: dispatch 未知 op 报错")
check(#AP.ns_list({}).ns == 3, "api: ns_list 3 科")
-- 坏路径必须报错而不是静默成功
check(AP.attach({ path = TMP .. "/nope.rvd" }).ok == false, "api: attach 坏路径报错")

os.execute("rm -rf '" .. TMP .. "'")
print(string.format("[vocab] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)
