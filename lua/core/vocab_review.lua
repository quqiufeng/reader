-- lua/core/vocab_review.lua — 记忆调度（SM-2 变体，纯计算 + append-only 日志）
--
-- 分工：vocab_memo 回答「要背哪些词」，本模块回答「今天该背哪几个词」。
-- 词本身不复制一份：日志只存调度状态，释义永远现查词库（词库更新立即生效）。
--
-- 存储：$READER_REVIEW_FILE 或 ~/.local/share/native-reader/vocab/review.tsv
--   R \t word \t ts \t grade \t reps \t lapses \t interval \t ease \t due
--   每行是一次评分的**结果状态**（不是增量），回放时后行覆盖前行：
--   O(1) 恢复、崩溃只丢最后一行、跟 memo.tsv 一样 append-only。
--
-- 用法：
--   local R = require("core.vocab_review")
--   R.grade("algorithm", "good")   --> { word, interval, ease, due, reps, ... }
--   R.state("algorithm")           --> 该词当前调度状态，没背过返回 nil
--   R.all()                        --> word → state（只读副本）

local RI = require("core.review_index")

local M = {}

local HOME = os.getenv("HOME") or ""
local DAY = 86400

local function default_path()
    local env = os.getenv("READER_REVIEW_FILE")
    if env and env ~= "" then return env end
    return HOME .. "/.local/share/native-reader/vocab/review.tsv"
end

-- ---------------------------------------------------------------- 参数
-- SM-2 的 ease 初始 2.5、下限 1.3；上限压到 2.8，避免「太简单」一路飙到
-- 半年后才复习（阅读场景里用户随时会点开卡片，间隔过长等于不复习）。
local EASE0      = 2.5
local EASE_MIN   = 1.3
local EASE_MAX   = 2.8
local MAX_DAY    = 730        -- 两年封顶
local RELEARN    = 600        -- 「没记住」当场 10 分钟后再来
local HARD_SOON  = 4 * 3600   -- 「还模糊」还没上日台阶时当天再考一次（4 小时）
local LEECH_N    = 8          -- 同一个词忘 8 次 → 顽固词，建议单列
local MATURE_DAY = 21         -- 间隔 ≥21 天算熟词

-- 三档反馈（SM-2 的五档对阅读场景太细，按钮也放不下）：
--   没记住 = again(0)  还模糊 = hard(1)  已经记住 = good(2)
-- easy(3) 保留给 Agent / 命令行，面板上不给按钮。
local GRADES = {
    again = 0, forgot = 0, ["忘记"] = 0, ["忘了"] = 0,
    ["没记住"] = 0, ["记不住"] = 0, ["没有记住"] = 0,
    hard  = 1, ["模糊"] = 1, ["还模糊"] = 1,
    good  = 2, ["认识"] = 2, ok = 2, ["记住"] = 2, ["已经记住"] = 2,
    easy  = 3, ["简单"] = 3,
}
local GNAME = { [0] = "again", [1] = "hard", [2] = "good", [3] = "easy" }

M.GRADES, M.GNAME = GRADES, GNAME

-- ---------------------------------------------------------------- 状态
local path
local ix                  -- core.review_index：日桶 + 优先级 + 会话
local states              -- = ix.recs：word → { word, ts, grade, reps, lapses, interval, ease, due, day, flags }
local loaded = false
local now_fn = os.time
local since_snap = 0      -- 距上次落快照又评了几次（攒够再写，别每次评分都 O(n)）
local SNAP_EVERY = 200

local function reset()
    ix = RI.new()
    states = ix.recs
end

-- 测试用：固定时钟，避免依赖真实时间
function M.set_now(fn)
    now_fn = fn or os.time
    return now_fn
end

function M.now() return now_fn() end

local function apply_line(line)
    local op, word, ts, grade, reps, lapses, iv, ease, due =
        line:match("^(%a)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
    if op ~= "R" or not word or word == "" then return end
    local st = {
        word = word, ts = tonumber(ts) or 0,
        grade = tonumber(grade) or 2,
        reps = tonumber(reps) or 0,
        lapses = tonumber(lapses) or 0,
        interval = tonumber(iv) or 0,
        ease = tonumber(ease) or EASE0,
        due = tonumber(due) or 0,
    }
    states[word] = st
    RI.put(ix, word, st)
end

-- 加载 = 快照（O(n) 顺序扫，零排序）+ 日志尾巴重放。
-- 快照记着自己覆盖到日志的第几字节（wal_off）；日志变短或换过就整份重放。
local function ensure()
    if loaded then return true end
    loaded = true
    reset()
    path = path or default_path()

    local size, from = 0, 0
    local f = io.open(path, "rb")
    if f then
        f:seek("end")
        size = f:seek("cur") or 0
    end

    local snap = RI.load((path:gsub("%.tsv$", ".rvi")))
    if snap and (snap.wal_off or 0) <= size then
        ix, states = snap, snap.recs
        from = snap.wal_off or 0
    end

    if not f then return true end
    f:seek("set", from)
    for line in f:lines() do apply_line(line) end
    f:close()
    since_snap = 0
    return true
end

function M.path() ensure() return path end

function M.set_path(p)
    path, loaded = p, false
    return M.path()
end

-- 词库里加了新词（memo.add）时，把还没调度历史的词塞进今天该背的桶
function M.track(words, ts)
    ensure()
    ts = ts or now_fn()
    local n = 0
    for _, w in ipairs(words or {}) do
        if not states[w] then
            RI.add_new(ix, w, ts)
            states[w] = ix.recs[w]
            n = n + 1
        end
    end
    return n
end

local function append(line)
    local d = path:match("^(.*)/[^/]*$")
    if d then os.execute("mkdir -p '" .. d .. "' 2>/dev/null") end
    local f = io.open(path, "ab")
    if not f then return false, "cannot write " .. tostring(path) end
    f:write(line, "\n")
    f:close()
    return true
end

-- ---------------------------------------------------------------- 算法

-- 稳定抖动：同一天到期的词不要全挤在一起。用词本身当种子，
-- 同一个词每次算出来一样（测试可复现），不同词自然散开。
local function hash(s)
    local h = 5381
    for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
    return h
end

local function fuzz(word, iv)
    -- 只抖长间隔：1 天、6 天是 SM-2 的固定台阶，抖了会让「背完第 3 次到底哪天来」
    -- 无从预期；间隔过一周之后才值得为「别全挤在一天」引入 ±5%。
    if iv < 7 then return iv end
    local pct = (hash(word .. ":" .. string.format("%.2f", iv)) % 11) - 5  -- -5%..+5%
    return iv * (1 + pct / 100)
end

local function clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

-- 纯计算：给定当前状态 + 评分 → 新状态（不写盘，方便单测）
--   grade 0 忘记：reps 归零、ease-0.2、10 分钟后再来
--   grade 1 模糊：间隔 ×1.2（新词 1 天），ease-0.15
--   grade 2 认识：1 → 6 → interval×ease（SM-2 原式）
--   grade 3 简单：新词 4 天，否则 interval×ease×1.3，ease+0.15
function M.next_state(st, grade, now)
    now = now or now_fn()
    st = st or {}
    local ease = st.ease or EASE0
    local reps = st.reps or 0
    local lapses = st.lapses or 0
    local iv = st.interval or 0
    local due

    if grade == 0 then
        lapses = lapses + 1
        reps = 0
        ease = clamp(ease - 0.20, EASE_MIN, EASE_MAX)
        iv = RELEARN / DAY
        due = now + RELEARN
    elseif grade == 1 then                       -- 还模糊
        reps = reps + 1
        ease = clamp(ease - 0.15, EASE_MIN, EASE_MAX)
        if iv < 1 then
            -- 还没上过「日」台阶（新词 / 刚忘过的词）：「还模糊」当天再考一次。
            -- 否则它会和「已经记住」一样都排到明天（新词 good 也是 1 天），
            -- 三档反馈里有两档对队列毫无区别（踩过）
            iv = HARD_SOON / DAY
            due = now + HARD_SOON
        else
            iv = clamp(iv * 1.2, 1, MAX_DAY)
            due = now + math.floor(iv * DAY + 0.5)
        end
    elseif grade == 2 then                     -- 已经记住
        reps = reps + 1
        -- iv < 1 说明这个词还在「学习期」（刚忘过 / 刚判模糊在当天循环）：
        -- 先上 1 天台阶，别一步跨到 6 天（4 小时内连跳两级太激进）
        if iv < 1 then iv = 1
        elseif reps == 2 then iv = 6
        else iv = iv * ease end
        iv = clamp(fuzz(st.word, iv), 1, MAX_DAY)
        due = now + math.floor(iv * DAY + 0.5)
    else
        reps = reps + 1
        ease = clamp(ease + 0.15, EASE_MIN, EASE_MAX)
        if iv <= 0 then iv = 4
        else iv = iv * ease * 1.3 end
        iv = clamp(fuzz(st.word, iv), 1, MAX_DAY)
        due = now + math.floor(iv * DAY + 0.5)
    end

    return {
        word = st.word, ts = now, grade = grade,
        reps = reps, lapses = lapses,
        interval = iv, ease = ease, due = due,
        leech = lapses >= LEECH_N,
    }
end

-- 解析评分：接受数字 0..3 或 again/hard/good/easy 或中文
function M.resolve_grade(g)
    if type(g) == "number" then
        if g >= 0 and g <= 3 then return math.floor(g) end
        return nil
    end
    if type(g) ~= "string" then return nil end
    local k = g:lower()
    if GRADES[k] ~= nil then return GRADES[k] end
    local n = tonumber(g)
    if n and n >= 0 and n <= 3 then return math.floor(n) end
    return nil
end

-- 评分一次并落盘
function M.grade(word, g, args)
    ensure()
    args = args or {}
    word = tostring(word or "")
    if word == "" then return nil, "missing word" end
    local grade = M.resolve_grade(g)
    if grade == nil then return nil, "bad grade: " .. tostring(g) end

    local now = args.ts or now_fn()
    local prev = states[word]
    local st = M.next_state(prev and { word = word, ease = prev.ease,
        reps = prev.reps, lapses = prev.lapses, interval = prev.interval }
        or { word = word }, grade, now)

    local ok, err = append(("R\t%s\t%d\t%d\t%d\t%d\t%.4f\t%.3f\t%d"):format(
        word, now, grade, st.reps, st.lapses, st.interval, st.ease, st.due))
    if not ok then return nil, err end

    states[word] = st
    RI.put(ix, word, st)          -- 改期只动一个日桶，O(1)
    since_snap = since_snap + 1
    if since_snap >= SNAP_EVERY then M.snapshot() end
    return st
end

-- ---------------------------------------------------------------- 召回
-- 落一份二进制快照（<词>.rvi）：下次启动不用重放整个日志。
-- 只加速不负责真相：日志仍是 append-only 的唯一事实。
function M.snapshot(target)
    ensure()
    target = target or (path:gsub("%.tsv$", ".rvi"))
    local f = io.open(path, "rb")
    local size = 0
    if f then f:seek("end"); size = f:seek("cur") or 0; f:close() end
    ix.wal_off, ix.wal_size = size, size
    local ok, err = ix:save(target)
    if ok then since_snap = 0 end
    return ok, err
end

function M.snapshot_path() ensure() return (path:gsub("%.tsv$", ".rvi")) end

-- 索引本身（面板要画压力条、要按桶取词时直接用）
function M.index() ensure() return ix end

-- 今天该背的，按「最值得二次检查」排序：背过又到期的在前，新词在后。
function M.recall(args)
    ensure()
    args = args or {}
    local now = args.now or now_fn()
    return ix:recall({ now = now, limit = args.limit,
                       include_future = args.include_future,
                       skip_leech = args.skip_leech })
end

function M.forecast(args)
    ensure()
    args = args or {}
    return ix:forecast({ now = args.now or now_fn() })
end

-- 会话：一轮把到期的过完，按 again 的当场回队尾，直到全部通过
function M.session(args)
    ensure()
    args = args or {}
    return ix:session({ now = args.now or now_fn(), limit = args.limit,
                        skip_leech = args.skip_leech })
end

function M.session_next(sess) return RI.session_next(sess) end

function M.session_grade(sess, word, g)
    local grade = M.resolve_grade(g)
    if grade == nil then return nil, "bad grade: " .. tostring(g) end
    local st, err = M.grade(word, grade)
    if not st then return nil, err end
    RI.session_grade(sess, word, grade)
    return st, grade
end

function M.session_report(sess) return RI.session_report(sess) end

function M.state(word)
    ensure()
    local st = states[tostring(word or "")]
    if not st then return nil end
    local c = {}
    for k, v in pairs(st) do c[k] = v end
    return c
end

function M.has(word)
    ensure()
    return states[tostring(word or "")] ~= nil
end

-- 只读副本，供 upper 层 join 待记列表（不暴露内部表，防止外部误改）
function M.all()
    ensure()
    local out = {}
    for w, st in pairs(states) do
        local c = {}
        for k, v in pairs(st) do c[k] = v end
        out[w] = c
    end
    return out
end

function M.count()
    ensure()
    local n = 0
    for _ in pairs(states) do n = n + 1 end
    return n
end

-- 日志：按时间倒序，可选按词过滤（「这个词我背了几次、怎么评的」）
function M.log(args)
    ensure()
    args = args or {}
    local want = args.word and tostring(args.word) or nil
    local limit = tonumber(args.limit) or 50
    local f = io.open(path, "rb")
    local out = {}
    if not f then return out end
    for line in f:lines() do
        local op, word, ts, grade = line:match("^(%a)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t")
        if op == "R" and (not want or word == want) then
            out[#out + 1] = { word = word, ts = tonumber(ts) or 0,
                              grade = tonumber(grade) or 2,
                              grade_name = GNAME[tonumber(grade) or 2] }
        end
    end
    f:close()
    for i = 1, math.floor(#out / 2) do
        local j = #out - i + 1
        out[i], out[j] = out[j], out[i]
    end
    if limit > 0 and #out > limit then
        local cut = {}
        for i = 1, limit do cut[i] = out[i] end
        out = cut
    end
    return out
end

-- 当天评过多少次（页脚/复习入口显示进度）
function M.today_count(now)
    ensure()
    now = now or now_fn()
    local d0 = os.date("*t", now)
    d0.hour, d0.min, d0.sec = 0, 0, 0
    local start = os.time(d0)
    local n = 0
    local f = io.open(path, "rb")
    if not f then return 0 end
    for line in f:lines() do
        local ts = line:match("^R\t[^\t]*\t(%d+)")
        if ts and tonumber(ts) >= start then n = n + 1 end
    end
    f:close()
    return n
end

M.DAY, M.MATURE_DAY, M.LEECH_N = DAY, MATURE_DAY, LEECH_N

return M
