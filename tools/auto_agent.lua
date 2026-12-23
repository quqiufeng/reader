-- tools/auto_agent.lua — Agent API 全链路回归。
local dir = arg[0]:match("^(.*)/[^/]+$") or "."
package.path = dir .. "/../automation/?.lua;" .. dir .. "/../lua/?.lua;" .. package.path

local Agent = require("agent")
local manifest = dofile(dir .. "/../testdata/samples.lua")
local a, err = Agent.new()
if not a then
    io.stderr:write("[agent] connect failed: " .. tostring(err) .. "\n")
    os.exit(1)
end

local ok, fail = 0, 0
local function check(cond, name)
    if cond then
        ok = ok + 1
        print("OK   " .. name)
    else
        fail = fail + 1
        print("FAIL " .. name)
    end
end

local sample = manifest.samples[1]
local path = sample.path or (manifest.root .. "/" .. sample.file)
local r = a:openBook(path, 1)
check(r and r.ok, "open")
local st = a:state()
check(st and st.state and st.state.page >= 1, "state")
local tx = a:text()
check(tx and tx.text and #tx.text > 0, "text")

local toc = a:toc()
check(toc and toc.toc and #toc.toc > 0, "toc")
a:tocOpen()
a:tocSelect(1)
a:tocActivate(1)
check((a:state() or {}).state ~= nil, "toc.activate")

local before = (a:state() or {}).state
local bm = a:bookmarkAdd("agent-ci")
check(bm and bm.ok, "bookmark.add")
local bms = a:bookmarks()
check(bms and bms.bookmarks and #bms.bookmarks > 0, "bookmark.list")
a:bookmarkRemove(1)

-- 标注模式：四值经 socket 白名单往返（漏字段会静默变 nil）
for _, mode in ipairs({ "off", "core", "hit", "new" }) do
    local r = a:setSettings({ underline = mode })
    local got = (a:settings() or {}).settings or {}
    check(r and r.ok and got.underline == mode, "settings.set underline=" .. mode)
end
-- 非法值不生效（保留 core 默认）
a:setSettings({ underline = "bogus" })
check(((a:settings() or {}).settings or {}).underline == "new", "settings.set underline rejects bogus")
a:setSettings({ underline = "core" })

-- 标注难度下限：数值经 socket 白名单往返（浮点必须走 jgetfloat，jgetnum 会把 4.5 读成 4）
for _, lv in ipairs({ 0, 4.5, 6, 7.8 }) do
    local r = a:setSettings({ min_level = lv })
    local got = ((a:settings() or {}).settings or {}).min_level
    check(r and r.ok and math.abs((got or -1) - lv) < 1e-6,
        string.format("settings.set min_level=%.1f (got %s)", lv, tostring(got)))
end
a:setSettings({ min_level = 11 })
check(((a:settings() or {}).settings or {}).min_level == 7.8, "settings.set min_level rejects >10")
a:setSettings({ min_level = -1 })
check(((a:settings() or {}).settings or {}).min_level == 7.8, "settings.set min_level rejects <0")
a:setSettings({ min_level = 4.5 })

local set = a:setSettings({ theme = "moon" })
check(set and set.ok, "settings.set")
set = a:setSettings({ theme = "indigo" })
check(set and set.ok, "settings.restore")

local target = math.min((before and before.pages or 10), (before and before.page or 1) + 3)
if before and target == before.page then target = math.max(1, target - 2) end
local g = a:goto(target)
check(g and g.ok, "goto")
local after = (a:state() or {}).state
check(after and before and after.page ~= before.page, "page.changed")

-- 默认双栏（TXT 无版面仍单栏，PDF/EPUB 打开即双页）
local expect_dual = ((a:state() or {}).state.format ~= "txt")
check((a:state() or {}).state.dual == expect_dual, "dual.default")
a:dual()
check((a:state() or {}).state.dual == not expect_dual, "dual.toggle")
a:dual()
check((a:state() or {}).state.dual == expect_dual, "dual.restore")
a:zoom(1.25)
check((a:state() or {}).state.zoom == 1.25, "zoom")
a:pan(80)
a:zoom(1)

local TMPD = (os.getenv("TMPDIR") or "/tmp"):gsub("/+$", "")
local cap = a:capture(TMPD .. "/agent_ci.png")
local f = io.open(TMPD .. "/agent_ci.png", "rb")
check(cap and cap.ok and f ~= nil, "capture")
if f then f:close() end

local snap = a:snapshot(TMPD .. "/agent_snapshot.png")
local sf = io.open(TMPD .. "/agent_snapshot.png", "rb")
check(snap and snap.ok and sf ~= nil, "snapshot")
if sf then sf:close() end

local lib = a:library()
check(lib and lib.items and #lib.items > 0, "library.list")

-- ---------------------------------------------------------------- 词库（P0-4）
-- App 内 automation.call 把 vocab.* 转发到 lua/core/vocab_api.lua，不碰 UI
local rvd_repo = dir .. "/../vocab-data/vocab.rvd"
local fr = io.open(rvd_repo, "rb")
local has_rvd = fr ~= nil
if fr then fr:close() end
local vt = a:vocabAttach(has_rvd and rvd_repo or nil)
if vt and vt.ok then
    check(vt.stats and vt.stats.words > 1000, "vocab.attach", vt.stats and vt.stats.words)
    local vs = a:vocabStats()
    check(vs and vs.ok and vs.words > 1000, "vocab.stats", vs and vs.words)
    local vl = a:vocabLookup("algorithm")
    check(vl and vl.ok and vl.found and vl.word == "algorithm", "vocab.lookup")
    check(a:vocabLookup("algorithms").word == "algorithm", "vocab.lookup 词形折叠")
    check(a:vocabLookup("zzzzqqq").found == false, "vocab.lookup 未收录")
    local vsr = a:vocabSearch("algor", { limit = 5 })
    check(vsr and vsr.ok and #vsr.hits > 0 and #vsr.hits <= 5, "vocab.search")
    local vc = a:vocabCoverage({ text = "The algorithm is an ability to abandon." })
    check(vc and vc.ok and vc.total > 0 and vc.known > 0, "vocab.coverage", vc and vc.percent)
    local vns = a:vocabNs()
    check(vns and vns.ok and #vns.ns > 0, "vocab.ns_list", vns and vns.ns and #vns.ns)
    -- 待记列表带释义：布尔/字符串参数要能穿过 socket 白名单（jgetbool）
    local mm = a:vocabMemoAdd("algorithm", { book = "x.pdf", page = 7 })
    check(mm and mm.ok, "vocab.memo.add 经 socket")
    local mf = a:vocabMemoList(5, { full = true })
    check(mf and mf.ok and mf.enriched == true, "vocab.memo.list full 经 socket",
          mf and tostring(mf.note))
    -- 别认死 words[1]：生词本按加入时间倒序，同一次运行里后面还会加词
    local w1
    for _, it in ipairs(mf and mf.words or {}) do
        if it.word == "algorithm" then w1 = it break end
    end
    check(w1 and (w1.def or "") ~= "" and w1.page == 7,
          "vocab.memo.list full 带释义与出处", w1 and w1.def)
    local ma = a:call("vocab.memo.list", { order = "asc", limit = 1 })
    check(ma and ma.ok and #ma.words == 1, "vocab.memo.list order/limit 经 socket")
    local MP = dir .. "/../artifacts/memo_socket.md"
    local ex = a:vocabMemoExport(MP, { format = "md" })
    check(ex and ex.ok and ex.path == MP, "vocab.memo.export 经 socket", ex and ex.error)
    -- 记忆调度经 socket：socket 层是逐字段白名单，grade/now 漏了就会静默变 nil
    local dd = a:call("vocab.due", { limit = 5, full = false })
    check(dd and dd.ok and type(dd.words) == "table", "vocab.due 经 socket", dd and dd.error)
    local rv = a:call("vocab.review", { word = "algorithm", grade = "good" })
    check(rv and rv.ok and rv.grade == 2 and rv.interval > 0,
          "vocab.review 经 socket（grade 字符串到得了应用内）", rv and (rv.error or rv.grade))
    local rs = a:call("vocab.review.stats", {})
    check(rs and rs.ok and rs.reviewed >= 1, "vocab.review.stats 经 socket",
          rs and rs.error)
    local rl = a:call("vocab.review.log", { word = "algorithm" })
    check(rl and rl.ok and rl.count >= 1, "vocab.review.log 经 socket", rl and rl.error)
    -- 复习面板：socket 打开 → 拿当前词 → 评分 → 进度前进（R 键/按钮的同一条路）
    -- 用一个每次运行都新的词：评过 good 的词要明天才到期，复用旧词会让会话是空的
    local fresh = "heap" .. tostring(os.time()) .. tostring(math.random(1000))
    a:vocabMemoAdd(fresh)
    local rvp = a:call("app.review", { restart = true })
    check(rvp and rvp.ok and rvp.open == true and rvp.progress
          and rvp.progress.total >= 1, "app.review 开会话经 socket",
          rvp and (rvp.error or tostring(rvp.open)))
    local rg = a:call("app.review_grade", { grade = "good" })
    check(rg and rg.ok and rg.progress and rg.progress.pass >= 1,
          "app.review_grade 评分经 socket", rg and (rg.error or tostring(rg.progress and rg.progress.pass)))
    check(a:call("app.review", { open = false }).open == false,
          "app.review open=false 关面板经 socket")
    a:vocabMemoRemove(fresh)
    a:vocabMemoRemove("algorithm")
else
    print("SKIP vocab.*（无词库文件，attach: " .. tostring(vt and vt.error) .. "）")
end

a:closeBook()
a:close()
print(string.format("[agent] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)
