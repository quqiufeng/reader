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

-- 默认单栏（双击正文才开双语），所以 dual 默认 false
check((a:state() or {}).state.dual == false, "dual.default")
a:dual()
check((a:state() or {}).state.dual == true, "dual.on")
a:dual()
check((a:state() or {}).state.dual == false, "dual.off")
a:zoom(1.25)
check((a:state() or {}).state.zoom == 1.25, "zoom")
a:pan(80)
a:zoom(1)

local cap = a:capture("/tmp/opencode/agent_ci.png")
local f = io.open("/tmp/opencode/agent_ci.png", "rb")
check(cap and cap.ok and f ~= nil, "capture")
if f then f:close() end

local snap = a:snapshot("/tmp/opencode/agent_snapshot.png")
local sf = io.open("/tmp/opencode/agent_snapshot.png", "rb")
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
else
    print("SKIP vocab.*（无词库文件，attach: " .. tostring(vt and vt.error) .. "）")
end

a:closeBook()
a:close()
print(string.format("[agent] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)
