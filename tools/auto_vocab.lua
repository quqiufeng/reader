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

-- ---------------------------------------------------------------- 待记忆
-- 生词本与词库解耦：写独立 TSV，重复加入幂等，移除走 D 行追加。
local MB = require("vocab_memo")
local MEMO = TMP .. "/memo.tsv"
MB.set_path(MEMO)
check(MB.count() == 0, "memo: 初始为空")
local a1 = MB.add({ word = "algorithm", book = "/books/a.pdf", page = 20 })
check(a1.ok and a1.added == true and a1.count == 1, "memo: 首次加入")
check(MB.add({ word = "algorithm" }).added == false, "memo: 重复加入幂等")
check(MB.has("algorithm") == true, "memo: has 命中")
MB.add({ word = "cipher" })
local lst = MB.list()
check(#lst == 2 and lst[1].word == "cipher", "memo: list 最近优先", lst[1] and lst[1].word)
check(lst[2].book == "/books/a.pdf" and lst[2].page == 20, "memo: 保留书名页号")
check(MB.remove({ word = "cipher" }).removed == true, "memo: 移除")
check(MB.has("cipher") == false and MB.count() == 1, "memo: 移除后计数")
check(MB.toggle({ word = "zebra" }).has == true, "memo: toggle 加入")
check(MB.toggle({ word = "zebra" }).has == false, "memo: toggle 移除")

-- 重新读盘要能回放同一状态（append-only 语义）
MB.set_path(MEMO)
check(MB.count() == 1 and MB.has("algorithm") and not MB.has("zebra"),
      "memo: 重载回放 A/D 行")

-- Agent 语义层：dispatch 点号命名归一
package.path = ROOT .. "/lua/?.lua;" .. package.path
local AP = require("core.vocab_api")
-- 同一个实例：vocab_api 优先复用已加载的 vocab_memo，路径就还是测试用的临时文件
local MB_API = require("vocab_memo")
check(MB_API == MB and MB_API.path() == MEMO, "memo: api 与 UI 共用一份状态")
check(type(AP.memo_has) == "function", "api: 载入 vocab_memo")
check(AP.dispatch("vocab.memo.has", { word = "algorithm" }).has == true,
      "api: memo.has 走 dispatch")
check(AP.dispatch("vocab.memo.add", { word = "quixotic" }).added == true,
      "api: memo.add 走 dispatch")
check(AP.dispatch("vocab.memo.list", {}).count == 2, "api: memo.list 计数")
check(AP.dispatch("vocab.memo.remove", { word = "quixotic" }).removed == true,
      "api: memo.remove 走 dispatch")

-- 待记列表：复习队列要「先来先背」(order=asc) + 释义，导出要能带走
local st = AP.dispatch("vocab.memo.stats", {})
check(st.ok and st.count == 1 and st.path == MEMO, "memo: stats 概况")
MB.add({ word = "zebra", book = "/books/b.pdf", page = 3 })
local asc = MB.list({ order = "asc" })
check(#asc == 2 and asc[1].word == "algorithm" and asc[2].word == "zebra",
      "memo: order=asc 先来先背", asc[1] and asc[1].word)
local desc = MB.list({ order = "desc", limit = 1 })
check(#desc == 1 and desc[1].word == "zebra", "memo: limit 生效")

-- full=true 逐词 join 词库补释义（deck 已挂载）
local full = AP.dispatch("vocab.memo.list", { full = true })
check(full.ok and full.enriched == true and full.count == 2, "api: memo.list full 走词库")
local withdef
for _, w in ipairs(full.words) do if w.word == "algorithm" then withdef = w end end
check(withdef and withdef.found == true and (withdef.def or "") ~= ""
      and (withdef.phon or "") ~= "", "api: memo.list full 带 音标/释义",
      withdef and withdef.def)
check(withdef.book == "/books/a.pdf" and withdef.page == 20, "api: full 仍保留出处")

-- 导出：md / tsv / json 三种都要能落盘且带释义
local MD = TMP .. "/memo_out.md"
local ex = AP.dispatch("vocab.memo.export", { path = MD })
check(ex.ok and ex.count == 2 and ex.path == MD, "api: memo.export md")
local mf = io.open(MD, "rb"); local body = mf and mf:read("*a") or ""; if mf then mf:close() end
check(body:find("待记单词", 1, true) ~= nil and body:find("algorithm", 1, true) ~= nil
      and body:find("算法", 1, true) ~= nil, "api: memo.export md 内容")
local TS = TMP .. "/memo_out.tsv"
check(AP.dispatch("vocab.memo.export", { path = TS, format = "tsv" }).ok, "api: memo.export tsv")
local tf = io.open(TS, "rb"); local tbody = tf and tf:read("*a") or ""; if tf then tf:close() end
check(tbody:find("^word\tphon\tpos\tdef") ~= nil, "api: memo.export tsv 表头")
local JS = TMP .. "/memo_out.json"
check(AP.dispatch("vocab.memo.export", { path = JS, format = "json" }).ok, "api: memo.export json")
local jf = io.open(JS, "rb"); local jbody = jf and jf:read("*a") or ""; if jf then jf:close() end
check(jbody:find('"words"', 1, true) ~= nil and jbody:find('"def"', 1, true) ~= nil,
      "api: memo.export json 内容")
check(AP.dispatch("vocab.memo.export", { path = "/nope/x.md" }).ok == false,
      "api: memo.export 坏路径报错")

-- ---------------------------------------------------------------- 待记快照（binary + mmap）
-- 生词本的读取路径走 memo.bin：header + entries(16B) + 哈希桶 + 池，
-- 打开 = mmap 一次、has() 零分配；TSV 是 append-only 真相，快照过期就重建。
-- 独立一份 journal，避免污染上面那条「先来先背」的断言。
local MBN = require("core.memo_bin")
local MEMO2 = TMP .. "/memo2.tsv"
local SNAP = TMP .. "/memo2.bin"
MB.set_path(MEMO2)
check(MB.snapshot_path() == SNAP, "memo_bin: 快照路径随 journal 走", MB.snapshot_path())
check(MB.count() == 0, "memo_bin: 新 journal 为空")
check(MB.add({ word = "algorithm", book = "/books/a.pdf", page = 20 }).ok, "memo_bin: A 行")
check(MB.add({ word = "cipher" }).ok, "memo_bin: 无出处也收")
check(MB.add({ word = "zebra", book = "/books/b.pdf", page = 3 }).ok, "memo_bin: 第二本书")
check(MB.add({ word = "zebra" }).added == false, "memo_bin: 重复加入幂等")

local sf = io.open(SNAP, "rb")
check(sf ~= nil, "memo_bin: 快照已落盘")
local magic = sf and sf:read(8) or ""
if sf then sf:close() end
check(magic == "RDRMEMO\0", "memo_bin: magic", (magic:gsub("%z", "?")))
check(MBN.ENTRY_SIZE == 16 and MBN.HEADER_SIZE == 96, "memo_bin: 定长结构",
      MBN.ENTRY_SIZE .. "/" .. MBN.HEADER_SIZE)

-- 走快照的读取视图：mmap + 零分配哈希
local v0 = MBN.open(SNAP)
check(v0 ~= nil and v0._mapped == true, "memo_bin: mmap 打开（零拷贝）", v0 and tostring(v0 and v0._mapped))
check(v0 and v0.nwords == 3, "memo_bin: 词数一致", v0 and v0.nwords)
check(MBN.has(v0, "algorithm") and not MBN.has(v0, "quixotic"), "memo_bin: 哈希查找")
check(MBN.find(v0, "algorithm") == 0, "memo_bin: find 给 0 基下标")
check(MBN.at(v0, 0).word == "algorithm", "memo_bin: 加入顺序即文件顺序", MBN.at(v0, 0).word)
check(v0 and v0.nbooks == 2, "memo_bin: 书名 intern（2 本而不是 3 条）", v0 and v0.nbooks)
check(v0 and MBN.at(v0, 2).book == "/books/b.pdf", "memo_bin: 出处还原")
if v0 then MBN.close(v0) end

-- journal 被外部追加（快照过期）→ 以 journal 为真相重建
local jf2 = io.open(MEMO2, "ab")
jf2:write(("A\tlexicon\t%d\t/books/c.pdf\t7\n"):format(os.time()))
jf2:close()
MB.set_path(MEMO2)
check(MB.has("lexicon") and MB.count() == 4, "memo_bin: 快照过期按 TSV 重建", MB.count())

-- 快照损坏（写坏 magic）→ 不能崩，仍然从 journal 自愈
local cf = io.open(SNAP, "r+b")
if cf then cf:write("XXXX"); cf:close() end
check(MBN.open(SNAP) == nil, "memo_bin: 坏 magic 打不开")
MB.set_path(MEMO2)
check(MB.count() == 4 and MB.has("algorithm"), "memo_bin: 脏快照自愈", MB.count())
local v2 = MBN.open(SNAP)
check(v2 ~= nil, "memo_bin: 重建后快照可用")

-- 记录顺序（先来先背）在重载后不变
local ord = MBN.records(v2)
check(#ord == 4 and ord[1].word == "algorithm" and ord[4].word == "lexicon",
      "memo_bin: 重载后顺序稳定", ord[1] and ord[1].word .. "/" .. ord[#ord].word)
if v2 then MBN.close(v2) end

-- D 行删除后重建：条目消失、其余顺序不动
check(MB.remove({ word = "cipher" }).removed == true, "memo_bin: D 行")
MB.set_path(MEMO2)
local v3 = MBN.open(SNAP)
check(v3 and v3.nwords == 3 and not MBN.has(v3, "cipher"), "memo_bin: 删除后快照同步", v3 and v3.nwords)
if v3 then MBN.close(v3) end

-- compact()：显式以 journal 重建，条数不变
local cok = MB.compact()
check(cok.ok and cok.count == 3, "memo_bin: compact 幂等", cok.count)
check(MB.dump()[1].word == "algorithm", "memo_bin: dump 全量按顺序")

-- build 出来的内存视图不必落盘也能用（写不了盘时的兜底路径）
local memv = MBN.build({ { word = "solo", ts = 1, book = "", page = 0 } }, { tsv_size = 0 })
check(memv ~= nil and memv.nwords == 1 and MBN.has(memv, "solo")
      and MBN.at(memv, 0).book == "", "memo_bin: 纯内存视图")

MB.set_path(MEMO)   -- 回到上层那本，后面的 due 断言依赖它
-- ---------------------------------------------------------------- 记忆调度
-- memo 管「背哪些词」，review 管「今天背哪几个」：SM-2 变体 + append-only 日志。
-- 时钟注入，断言全是确定的；日志一行一个结果状态，重载要能还原同一队列。
local RV = require("core.vocab_review")
local RLOG = TMP .. "/review.tsv"
RV.set_path(RLOG)
local T0 = 1800000000
RV.set_now(function() return T0 end)
check(RV.count() == 0, "review: 初始为空")
check(RV.resolve_grade("good") == 2 and RV.resolve_grade("认识") == 2
      and RV.resolve_grade(0) == 0 and RV.resolve_grade("x") == nil,
      "review: 评分解析 again/hard/good/easy + 中文 + 非法值")

-- 纯计算：SM-2 骨架 1 → 6 → interval×ease
local s1 = RV.next_state({ word = "algorithm" }, 2, T0)
check(s1.reps == 1 and math.abs(s1.interval - 1) < 0.01, "review: 首答 1 天间", s1.interval)
local s2 = RV.next_state({ word = "algorithm", reps = 1, interval = 1, ease = 2.5 }, 2, T0)
check(math.abs(s2.interval - 6) < 0.01, "review: 二次答 6 天", s2.interval)
local s3 = RV.next_state({ word = "algorithm", reps = 2, interval = 6, ease = 2.5 }, 2, T0)
check(s3.interval > 14 and s3.interval < 17, "review: 三次答 interval×ease", s3.interval)
local se = RV.next_state({ word = "algorithm", reps = 2, interval = 6, ease = 2.5 }, 3, T0)
check(se.ease > 2.5 and se.interval > s3.interval, "review: easy 拉长间隔 + 涨 ease")
local sh = RV.next_state({ word = "algorithm", reps = 2, interval = 6, ease = 2.5 }, 1, T0)
check(sh.ease < 2.5 and sh.interval < 8, "review: hard 缩间隔 + 降 ease", sh.interval)
-- 三档反馈（没记住 / 还模糊 / 已经记住）：新词三档必须落在三个不同时间点
check(RV.resolve_grade("没记住") == 0 and RV.resolve_grade("还模糊") == 1
      and RV.resolve_grade("已经记住") == 2 and RV.resolve_grade("记住") == 2,
      "review: 三档中文反馈解析")
local nf = RV.next_state({ word = "newword" }, 0, T0)
local nh = RV.next_state({ word = "newword" }, 1, T0)
local ng = RV.next_state({ word = "newword" }, 2, T0)
check(nf.due == T0 + 600, "review: 新词「没记住」10 分钟后再来", nf.due - T0)
check(nh.due == T0 + 4 * 3600, "review: 新词「还模糊」当天 4 小时后再考", nh.due - T0)
check(ng.due == T0 + 86400, "review: 新词「已经记住」明天", ng.due - T0)
check(nf.due < nh.due and nh.due < ng.due, "review: 三档严格递增（模糊≠记住）")
-- 「还模糊」→ 当天晚些「已经记住」：先上 1 天台阶，不许 4 小时内跳到 6 天
local h2g = RV.next_state({ word = "newword", reps = nh.reps, interval = nh.interval, ease = nh.ease }, 2, nh.due)
check(math.abs(h2g.interval - 1) < 0.01, "review: 学习期「记住」只上 1 天台阶", h2g.interval)
local sa = RV.next_state({ word = "algorithm", reps = 5, interval = 20, ease = 1.4, lapses = 2 }, 0, T0)
check(sa.reps == 0 and sa.lapses == 3 and sa.ease >= 1.3
      and sa.due == T0 + 600, "review: again 归零 + 10 分钟重来", sa.due and (sa.due - T0))
-- ease 下限夹紧，连错 30 次也不会变负、间隔不会归零
local low = { word = "w", reps = 3, interval = 10, ease = 1.3, lapses = 0 }
for _ = 1, 30 do low = RV.next_state(low, 0, T0) end
check(low.ease >= 1.3 and low.ease <= 2.8 and low.lapses == 30, "review: ease 有下限")
check(low.leech == true, "review: 反复没记住 → leech")
-- 间隔封顶 + 抖动可复现
local big = { word = "algorithm", reps = 9, interval = 700, ease = 2.8 }
local b1 = RV.next_state(big, 3, T0)
local b2 = RV.next_state(big, 3, T0)
check(b1.interval <= 730 and b1.interval == b2.interval, "review: 封顶 + 抖动确定")

-- 落盘 / 重载：后行覆盖前行
local g = RV.grade("algorithm", "good")
check(g and g.reps == 1, "review: 评分落盘")
RV.grade("algorithm", "again")
check(RV.state("algorithm").lapses == 1 and RV.state("algorithm").reps == 0,
      "review: 同一词后行覆盖")
RV.set_path(RLOG)
check(RV.count() == 1 and RV.state("algorithm").lapses == 1,
      "review: 重载回放同一状态")
check(#RV.log({ word = "algorithm" }) == 2, "review: 日志按词过滤")
RV.set_path(TMP .. "/nope/dir/review.tsv")
check(RV.grade("zebra", "good") ~= nil, "review: 自动建目录写盘")
RV.set_path(RLOG)

-- API 层：到期队列 / 评分 / 统计 三件套
MB.add({ word = "heuristic", book = "/books/a.pdf", page = 33 })
local due = AP.dispatch("vocab.due", { now = T0 })
check(due.ok and due.total == 3 and due.count == 2, "api: due 只放到期的", due.count)
check(due.counts.new == 2 and due.counts.learning == 1,
      "api: due 区分新词/学习中", due.counts.new .. "/" .. due.counts.learning)
-- include_future 才把「10 分钟后要复习」的 again 词也捞出来
local words = {}
for _, w in ipairs(AP.dispatch("vocab.due", { now = T0, include_future = true }).words) do
    words[w.word] = w
end
check(words.algorithm and words.algorithm.stage == "learning",
      "api: due 带调度阶段", words.algorithm and words.algorithm.stage)
check(words.algorithm.def ~= nil, "api: due 默认补释义")
check(AP.dispatch("vocab.due", { now = T0, full = false }).words[1].def == nil,
      "api: due full=false 不查词库")

local r = AP.dispatch("vocab.review", { word = "algorithm", grade = "good", ts = T0 })
check(r.ok and r.grade == 2 and math.abs(r.interval - 1) < 0.01
      and r.due_in_days == 1, "api: review good → 1 天后", r.due_in_days)
check(AP.dispatch("vocab.review", { word = "nothere", grade = "good", ts = T0 }).added == true,
      "api: review 未在待记里自动加入")
check(AP.dispatch("vocab.review", { word = "algorithm", grade = "zzz" }).ok == false,
      "api: review 非法评分报错")
check(AP.dispatch("vocab.review", {}).ok == false, "api: review 缺词报错")

-- 队列语义：刚背过的词当天不再出现，到期的才出现
local d0 = AP.dispatch("vocab.due", { now = T0 + 60 })
check(d0.counts.due < d0.total, "api: 当天背过的不再进队列")
local dLater = AP.dispatch("vocab.due", { now = T0 + 2 * 86400 })
local inLater = false
for _, w in ipairs(dLater.words) do if w.word == "algorithm" then inLater = true end end
check(inLater == true, "api: 到期日重新进队列")

local rs = AP.dispatch("vocab.review.stats", { now = T0 })
check(rs.ok and rs.total >= 3 and rs.reviewed >= 2 and rs.today >= 2,
      "api: review.stats 概况", rs.ok and rs.total and rs.reviewed)
check(rs.path == RLOG, "api: review.stats 带日志路径")
local rl = AP.dispatch("vocab.review.log", { word = "algorithm" })
check(rl.ok and rl.count >= 2 and rl.records[1].grade_name ~= nil, "api: review.log 流水")

-- ---------------------------------------------------------------- 索引 / 会话
-- 日桶索引：due 升序靠 buckets，召回只扫「今天及之前」的前缀；判活靠 rec.due，
-- 所以改期是 O(1)（旧桶里的记录惰性失效）。会话是「直到全部通过」的循环。
local RI = require("core.review_index")
local ix = RI.new()
local D = 86400
ix:add_new("w1", T0 - 3 * D)                        -- 3 天前加入，未被检查过
ix:add_new("w2", T0 - 2 * D)
ix:add_new("w3", T0 - 1 * D)
check(ix:count() == 3, "index: add_new 计数", ix:count())
check(#ix:recall({ now = T0 }) == 3, "index: 新词当天全部到期")
check(#ix:recall({ now = T0 - 10 * D }) == 0, "index: 加入之前不算到期")

-- 排过一次：1 天后到期 → 今天召回，明天也召回（due<=now）
ix:put("w1", { word = "w1", reps = 1, interval = 1, ease = 2.5,
               due = T0 + D, lapses = 1, flags = 1 })
check(#ix:recall({ now = T0 }) == 2, "index: 未到期的词不召回", #ix:recall({ now = T0 }))
check(#ix:recall({ now = T0 + D }) == 3, "index: 到期日召回")
-- 改期（往后挪）：旧桶立刻失效，不用重建结构
ix:put("w1", { word = "w1", reps = 2, interval = 30, ease = 2.5,
               due = T0 + 30 * D, lapses = 1, flags = 1 })
check(#ix:recall({ now = T0 + D }) == 2, "index: 改期后旧桶不再命中",
      #ix:recall({ now = T0 + D }))
check(#ix:recall({ now = T0 + 30 * D }) == 3, "index: 新到期日命中")

-- 两段式 worth：先「背过且到期」，新词排后面（新词不该占队列头部）
local order = ix:recall({ now = T0 + 40 * D, limit = 3 })
check(order[1] and order[1].word == "w1",
      "index: 逾期最久排第一", order[1] and order[1].word)
-- worth 是纯函数（不走 self），参数顺序 rec, now
check(RI.worth({ due = T0 - 7 * D, lapses = 0, ease = RI.EASE0, flags = 1 }, T0)
      > 0, "index: 背过且逾期的 worth > 0", RI.worth({ due = T0 - 7 * D, flags = 1 }, T0))
check(RI.worth({ due = T0 - 7 * D, lapses = 2, ease = 2.0, flags = 1 }, T0)
      > RI.worth({ due = T0 - 7 * D, lapses = 0, ease = 2.5, flags = 1 }, T0),
      "index: 忘得多的 worth 更高")

-- forecast：按天分段，供「未来几天有多少要背」
local fc = ix:forecast({ now = T0 + 40 * D })
check(type(fc) == "table" and type(fc.future) == "table" and fc.overdue >= 1,
      "index: forecast 逾期数 + 未来分段", type(fc) .. "/" .. tostring(fc.overdue))

-- 日桶按本地日历日切：同一自然日的早上 / 深夜同桶，跨日才换桶
local function local_at(day_off, h, m)
    local t = os.date("*t", T0 + day_off * D)
    t.hour, t.min, t.sec = h, m or 0, 0
    return os.time(t)
end
local ix2 = RI.new()
ix2:add_new("early", local_at(0, 0, 30))
ix2:add_new("night", local_at(0, 23, 30))
check(#ix2.days == 1, "index: 同一本地日的词落在一个桶（不再被 08:00 劈开）",
      table.concat(ix2.days, ","))
check(ix2.days[1] ~= math.floor(local_at(0, 0, 30) / D),
      "index: 桶键不是 UTC 日（东八区应 +8h 偏移）", ix2.days[1])

-- 逾期只数「已经到点的」：今天晚上才到期的不算负罪感
local ix3 = RI.new()
ix3:add_new("tonight", local_at(0, 21, 0))
ix3:add_new("morning", local_at(0, 7, 0))
local fc3 = ix3:forecast({ now = local_at(0, 8, 30) })
check(fc3.overdue == 1, "index: forecast 逾期只数已到点的词", fc3.overdue)
check(#ix3:recall({ now = local_at(0, 8, 30) }) == 1,
      "index: forecast 与 recall 口径一致", #ix3:recall({ now = local_at(0, 8, 30) }))
check(ix3:forecast({ now = local_at(0, 22, 0) }).overdue == 2,
      "index: 当天晚些时候到期的也会算逾期")

-- 跨本地日界的改期：早上评 again（10 分钟后再来）当天要能召回
local ix4 = RI.new()
ix4:add_new("again", local_at(0, 7, 50))
ix4:put("again", { word = "again", due = local_at(0, 8, 0), ts = local_at(0, 7, 50),
                   reps = 0, lapses = 1, interval = 0, ease = 2.3, flags = 1 })
check(#ix4:recall({ now = local_at(0, 8, 5) }) == 1,
      "index: 跨越本地早间的 again 词当日仍召回")

-- 未来分段只放真·未来的日子，日期标注跟着本地日历走
local ix5 = RI.new()
ix5:add_new("tomorrow", local_at(1, 9, 0))
local fc5 = ix5:forecast({ now = local_at(0, 8, 30) })
check(#fc5.future == 1 and fc5.future[1].count == 1, "index: 明天单独一段", #fc5.future)
check(fc5.future[1].date == os.date("%m-%d", local_at(1, 9, 0)),
      "index: 未来段日期 = 本地日期", fc5.future[1].date)

-- leech（lapses≥8）可跳过
ix:put("w2", { word = "w2", reps = 3, interval = 5, ease = 1.3,
               due = T0 + 40 * D, lapses = 9, leech = true })
local noLeech = ix:recall({ now = T0 + 40 * D, skip_leech = true })
local hasW2 = false
for _, it in ipairs(noLeech) do if it.word == "w2" then hasW2 = true end end
check(hasW2 == false, "index: skip_leech 跳过顽固词")

-- 会话：again 回队尾、本轮结束再来一遍；全过 → done
local sess = ix:session({ now = T0 + 40 * D })
check(sess.total >= 1 and sess.done == false, "session: 开一轮", sess.total)
local first = ix.session_next(sess)
check(first ~= nil, "session: 取到第一个词", first)
ix.session_grade(sess, first, 0)                    -- 忘记
local sawAgain = false
while true do
    local w = ix.session_next(sess)
    if not w then break end
    if w == first then sawAgain = true end
    ix.session_grade(sess, w, 2)
end
check(sawAgain == true, "session: again 的词本轮末尾再问一次")
local rep = ix.session_report(sess)
check(rep.done == true and rep.round >= 2, "session: 全过即完成",
      tostring(rep.done) .. "/" .. tostring(rep.round))
check(rep.pass == sess.total, "session: 通过的词数等于本轮总数",
      rep.pass .. "/" .. sess.total)

-- 走 API 层：session 视图给出当前词 + 释义 + 出处，评分后自动取下一个
local sv = AP.dispatch("vocab.session", { restart = true, now = T0 })
check(sv.ok and sv.progress and sv.progress.total > 0, "api: session 开一轮")
check(sv.word and sv.word.word ~= nil, "api: session 有当前词")
check(sv.word.phon ~= nil and sv.word.def ~= nil, "api: session 当前词带音标释义")
local gv = AP.dispatch("vocab.session_grade", { grade = "good", now = T0 })
check(gv.ok and gv.graded and gv.graded.grade == 2, "api: session_grade good")
check(gv.graded.due_in_days == 1, "api: 评分给出下次间隔", gv.graded.due_in_days)
local sk = AP.dispatch("vocab.session_next", { now = T0 })
check(sk.ok == true, "api: session_next 跳过不评分")
local rp = AP.dispatch("vocab.session_report", {})
check(rp.ok and rp.active == true and rp.total ~= nil, "api: session_report 进度")

os.execute("rm -rf '" .. TMP .. "'")
print(string.format("[vocab] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)
