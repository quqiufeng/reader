-- lua/core/review_index.lua — 记忆曲线的召回索引（日桶 + 优先级 + 会话）
--
-- 为什么要单独一层：vocab_review 管「下一次什么时候背」（SM-2 算间隔），
-- 本模块管「今天先背哪几个、什么时候算背完」。
-- 生词本会长到几千词，每次全扫 + 排序出队列等于每翻一页把整个生词本过一遍，
-- 而且「背完了」没有终点（只能靠人肉记）。
--
-- 结构（O(1) 改期，O(D) 召回，D = 用到的日期数，通常几十）：
--
--   recs[word]     一条记忆：due/ease/lapses/reps/interval/ts/grade/day
--   buckets[day]   日桶：day = 到期时刻所属的**本地日历日** → { word, ... }
--   days[]         活跃日期，升序小数组（二分维护）
--
-- 三条关键性质：
--   1. due <= now  ⟹  bucket(due) <= bucket(now)（反之不成立：同一天里
--      「今晚才到期」的词也落在今天桶）。所以「今天该背的」= days[] 从头
--      扫到 bucket(now) 的连续前缀，桶内再用 r.due <= now 精确过滤，
--      既不用碰未来的词，也不用全表排序。
--   2. 评分只改一个词的 due：旧桶里那条自然作废（惰性删除，靠
--      recs[word].day 是否等于桶日期判活），改期 O(1)。
--   3. 桶内按 worth() 排序：逾期最久 → 忘得最多 → 越生疏（ease 低）越靠前。
--      这就是「最值得二次检查」的定义，见 worth()。
--
-- 持久化：save()/load() 写二进制快照（记录按 (day, due) 有序，日索引给出
-- 每桶的连续切片），加载是 O(n) 顺序扫描、零排序。快照只加速，真相仍在
-- append-only 的 review.tsv；快照记 wal_off/wal_size，日志变了就重放尾巴。

local ffi = require("ffi")
local bit = require("bit")

local M = {}

local DAY         = 86400
local MAGIC       = "RDRREVID"
local VERSION     = 2   -- v2: 日桶按本地日历日切（v1 是 UTC 日，东八区 08:00 翻页）
local REC_SIZE    = 32
local DAY_SIZE    = 8
local HEADER_SIZE = 96
local EASE0       = 2.5

pcall(ffi.cdef, [[
typedef struct {
    uint8_t  magic[8];
    uint32_t version;
    uint32_t nwords;
    uint32_t ndays;
    uint32_t rec_size;
    uint64_t off_recs;
    uint64_t off_days;
    uint64_t off_strings;
    uint64_t str_size;
    uint64_t wal_off;      /* 快照覆盖到 review.tsv 的第几个字节 */
    uint64_t wal_size;     /* 生成快照时日志多大（变短=快照作废） */
    uint64_t reserved[2];
} rvi_header_t;

/* 一条记忆：单词字节在池里，这里只有偏移长度 + 调度数字 */
typedef struct {
    uint32_t day;          /* 到期日所属本地日历日（墙上时间 / 86400），桶键 */
    uint32_t str_off;      /* 池内偏移 */
    uint16_t str_len;
    uint16_t reps;
    uint16_t lapses;
    uint16_t flags;        /* bit0 有过评分  bit1 leech */
    float    interval;     /* 天（10 分钟 = 0.0069） */
    float    ease;
    uint32_t ts;           /* 最后一次评分时间 */
    uint32_t due;          /* 到期时间戳 */
} rvi_rec_t;

typedef struct {
    uint32_t day;
    uint32_t first;        /* 该桶在记录数组里的起点 */
} rvi_day_t;
]])

function M.new()
    -- 函数都写成「显式 self」的静态形式，再挂 __index 让 ix:recall() 也能用
    return setmetatable({ recs = {}, buckets = {}, days = {}, ndays = 0,
                          nwords = 0, wal_off = 0, wal_size = 0 },
                        { __index = M })
end

local floor = math.floor

-- 本地时区偏移（秒）：now 这一刻的 localtime − UTC。
-- 日桶必须按**本地日历日**切，否则东八区的桶在本地 08:00 就翻页，
-- 一个自然日被劈成两个桶（早上背的和上午评的分居两桶），
-- 「今天已复习」与「今天到期」两种口径也对不上。
local tz_cache_day, tz_cache_off
local function tz_offset(now)
    local d = floor(now / DAY)
    if tz_cache_day == d then return tz_cache_off end
    -- 把 now 的 UTC 字段交给 os.time（按本地时区解释）→ 得到 now − 偏移，
    -- 反过来减就是本地时区偏移（东八区 +28800）；两头都用 "*t" 会恒得 0（踩过）
    local off = now - os.time(os.date("!*t", now))
    tz_cache_day, tz_cache_off = d, off
    return off
end

-- now 所属的本地日历日（值为「本地墙上时间的 UTC 纪元日」，便于直接 os.date 格式化）
local function today(now)
    return floor((now + tz_offset(now)) / DAY)
end

-- 升序小数组的二分插入/删除，days 通常只有几十到几百个元素
local function day_insert(days, d)
    local lo, hi = 1, #days
    if hi > 0 and days[hi] < d then days[hi + 1] = d; return hi + 1, true end
    while lo <= hi do
        local mid = floor((lo + hi) / 2)
        local v = days[mid]
        if v == d then return mid, false
        elseif v < d then lo = mid + 1
        else hi = mid - 1 end
    end
    table.insert(days, lo, d)
    return lo, true
end

local function day_remove(days, d)
    local lo, hi = 1, #days
    while lo <= hi do
        local mid = floor((lo + hi) / 2)
        local v = days[mid]
        if v == d then table.remove(days, mid); return true
        elseif v < d then lo = mid + 1
        else hi = mid - 1 end
    end
    return false
end

-- 第一个 > d 的下标（前缀扫描的上界）
local function day_upper(days, d)
    local lo, hi = 1, #days
    local ans = #days + 1
    while lo <= hi do
        local mid = floor((lo + hi) / 2)
        if days[mid] > d then ans = mid; hi = mid - 1
        else lo = mid + 1 end
    end
    return ans
end

local function bucket_get(self, d)
    local b = self.buckets[d]
    if not b then b = {}; self.buckets[d] = b end
    return b
end

--------------------------------------------------------------------------
-- 增删改
--------------------------------------------------------------------------

-- 把一个词放进它应该待的桶；旧桶里那条由 recs[word].day 判活，惰性回收
local function place(self, word, rec)
    local d = today(rec.due)
    rec.day = d
    day_insert(self.days, d)
    local b = bucket_get(self, d)
    b[#b + 1] = word
    return rec
end

-- 新词：还没任何调度历史，due = 加入时间（今天就该背），flags=0 标记「没见过」
function M.add_new(self, word, ts)
    ts = ts or os.time()
    if self.recs[word] then return self.recs[word] end
    local rec = { word = word, due = ts, ts = ts, ease = EASE0,
                  reps = 0, lapses = 0, interval = 0, grade = nil, flags = 0 }
    self.recs[word] = rec
    self.nwords = self.nwords + 1
    return place(self, word, rec)
end

-- 落一条调度结果（vocab_review.grade 算完调这里）
function M.put(self, word, st)
    local rec = self.recs[word]
    if not rec then
        rec = { word = word }
        self.recs[word] = rec
        self.nwords = self.nwords + 1
    end
    rec.due      = st.due or st.ts or os.time()
    rec.ts       = st.ts or rec.due
    rec.ease     = st.ease or EASE0
    rec.reps     = st.reps or 0
    rec.lapses   = st.lapses or 0
    rec.interval = st.interval or 0
    rec.grade    = st.grade
    rec.flags    = 1 + (st.leech and 2 or 0)
    if rec.day == today(rec.due) and rec.placed then
        return rec          -- 同一天内改期：原桶那条仍然有效，不用重复投放
    end
    rec.placed = true
    return place(self, word, rec)
end

function M.get(self, word) return self.recs[word] end
function M.count(self) return self.nwords end

--------------------------------------------------------------------------
-- 优先级：「最值得二次检查」
--------------------------------------------------------------------------

-- 两段式：
--   ① 先「复习」——背过（flags bit0 = 1）又到期的词，这才是「二次检查」；
--   ② 再「新词」——还没见过的，越早加入越先给。
-- 新词带着「加入时间」当 due，若不分段，一批新词会靠逾期天数把真正快忘的
-- 老词全挤到后面；而这两类根本不是一个东西（新词该按每天上限发，老词该按
-- 遗忘程度排）。段内再按下面的 worth 排。
local function seen_before(rec)
    return bit.band(rec.flags or 0, 1) == 1
end

-- 段内的「最值得二次检查」：逾期越久（主因）> 忘得越多（lapses）> 越生疏
-- （ease 低）。三项权重写死在一处，好解释、好调。
function M.worth(rec, now)
    now = now or os.time()
    local overdue = now - (rec.due or 0)
    local days = overdue > 0 and (overdue / DAY) or 0
    return days * 10 + (rec.lapses or 0) * 6 + (EASE0 - (rec.ease or EASE0)) * 8
end

-- a 是否该排在 b 前面（recall 的 sort 与 pop 的 argmax 共用这一条，保证一致）
local function before(a, b, now)
    local ra, rb = a.rec, b.rec
    local sa, sb = seen_before(ra), seen_before(rb)
    if sa ~= sb then return sa end                     -- 复习 > 新词
    local wa, wb = M.worth(ra, now), M.worth(rb, now)
    if wa ~= wb then return wa > wb end
    if ra.due ~= rb.due then return ra.due < rb.due end
    return a.word < b.word
end
M.before = before

local function sorter(now)
    return function(a, b) return before(a, b, now) end
end

-- 清掉某个桶里的惰性作废条目；空桶顺手从 days 摘掉
local function compact_bucket(self, d)
    local b = self.buckets[d]
    if not b then return nil end
    local keep, n, seen = {}, 0, {}
    for i = 1, #b do
        local w = b[i]
        local r = self.recs[w]
        if r and r.day == d and not seen[w] then
            seen[w] = true
            n = n + 1; keep[n] = w
        end
    end
    if n == 0 then
        self.buckets[d] = nil
        day_remove(self.days, d)
        return nil
    end
    self.buckets[d] = keep
    return keep
end

function M.live(self, d)          -- 某天还有几个有效条目（不修改结构）
    local b = self.buckets[d]
    if not b then return 0 end
    local n = 0
    for i = 1, #b do
        local r = self.recs[b[i]]
        if r and r.day == d then n = n + 1 end
    end
    return n
end


--------------------------------------------------------------------------
-- 召回
--------------------------------------------------------------------------

-- 到期列表，按「最值得二次检查」排序。
--   opts.now            注入时钟（测试用）
--   opts.limit          最多几个（0/省略 = 全给）
--   opts.include_future 连没到期的也带上（预览/整本速览）
--   opts.skip_leech     跳过反复忘的顽固词
function M.recall(self, opts)
    opts = opts or {}
    local now = opts.now or os.time()
    local t = today(now)
    local out = {}

    -- 快照：compact_bucket 可能从 days 摘掉空桶，按下标直接遍历会跳词
    local days = {}
    for i = 1, #self.days do days[i] = self.days[i] end
    local upto = opts.include_future and #days or (day_upper(days, t) - 1)
    for i = 1, upto do
        local d = days[i]
        local b = compact_bucket(self, d)
        if b then
            for j = 1, #b do
                local w = b[j]
                local r = self.recs[w]
                if r and (opts.include_future or r.due <= now)
                   and not (opts.skip_leech and bit.band(r.flags or 0, 2) == 2) then
                    out[#out + 1] = { word = w, rec = r }
                end
            end
        end
    end

    table.sort(out, sorter(now))
    local limit = tonumber(opts.limit) or 0
    if limit > 0 and #out > limit then
        for i = #out, limit + 1, -1 do out[i] = nil end
    end
    return out
end

-- 只取下一个（不排序、不建表）：前缀里挑 worth 最高的
function M.pop(self, opts)
    opts = opts or {}
    local now = opts.now or os.time()
    local t = today(now)
    local days = {}
    for i = 1, #self.days do days[i] = self.days[i] end
    local upto = opts.include_future and #days or (day_upper(days, t) - 1)
    local best
    for i = 1, upto do
        local b = compact_bucket(self, days[i])
        if b then
            for j = 1, #b do
                local w = b[j]
                local r = self.recs[w]
                if r and (opts.include_future or r.due <= now)
                   and not (opts.skip_leech and bit.band(r.flags or 0, 2) == 2) then
                    local cand = { word = w, rec = r }
                    if not best or before(cand, best, now) then
                        best = cand
                    end
                end
            end
        end
    end
    return best
end

-- 各日桶概况（面板上的「未来几天压力」条）
function M.forecast(self, opts)
    opts = opts or {}
    local now = opts.now or os.time()
    local t = today(now)
    local rows, overdue = {}, 0
    local days = {}
    for i = 1, #self.days do days[i] = self.days[i] end
    for i = 1, #days do
        local d = days[i]
        local n = M.live(self, d)
        if d <= t then
            -- 今天这一桶里既可能有已到期的，也可能有今晚才到期的：
            -- 逾期必须逐条比 due，整桶计入会在上午把「下午才背」的词算成逾期
            if d < t then overdue = overdue + n
            else
                local b = self.buckets[d]
                for j = 1, #(b or {}) do
                    local r = self.recs[b[j]]
                    if r and r.day == d and r.due <= now then overdue = overdue + 1 end
                end
            end
        else
            rows[#rows + 1] = { day = d, date = os.date("%m-%d", (d + 0.5) * DAY), count = n }
        end
    end
    return { overdue = overdue, today_day = t, future = rows }
end

--------------------------------------------------------------------------
-- 会话：巩固到「全部通过」
--------------------------------------------------------------------------
-- 一轮把到期的词过一遍；again（0 档）当场回到队尾，直到没有 again 为止。
-- hard/good/easy 都算通过（hard 只是吃力，不当场重现，这是 Anki 默认行为）。

function M.session(self, opts)
    opts = opts or {}
    local now = opts.now or os.time()
    local list = M.recall(self, { now = now, limit = opts.limit,
                                  skip_leech = opts.skip_leech })
    local words = {}
    for i = 1, #list do words[i] = list[i].word end
    return {
        words   = words,
        rows    = list,
        i       = 0,
        total   = #words,
        round   = 1,
        pass    = 0,
        again   = {},
        failed  = {},
        done    = (#words == 0),
        started = now,
    }
end

-- 取下一个该问的词；全通过返回 nil
function M.session_next(sess)
    if sess.done then return nil end
    while true do
        sess.i = sess.i + 1
        local w = sess.words[sess.i]
        if w then return w end
        -- 本轮过完：还有 again 就下一轮，否则收工
        if #sess.again == 0 then
            sess.done = true
            return nil
        end
        sess.words = sess.again
        sess.again = {}
        sess.i = 0
        sess.round = sess.round + 1
        if sess.round > 20 then     -- 护栏：一直按「忘记」也不会死循环
            sess.done = true
            return nil
        end
    end
end

-- 记录一次评分，决定它是否要回到队尾
function M.session_grade(sess, word, grade)
    local g = tonumber(grade) or 0
    if g <= 0 then                    -- again：没通过，稍后本轮再来一次
        sess.again[#sess.again + 1] = word
        sess.failed[#sess.failed + 1] = word
    else
        sess.pass = sess.pass + 1
    end
    return sess
end

function M.session_report(sess)
    local left = 0
    for i = sess.i + 1, #sess.words do left = left + 1 end
    return {
        total   = sess.total,
        pass    = sess.pass,
        left    = left + #sess.again,
        again   = #sess.again,
        round   = sess.round,
        done    = sess.done and (#sess.again == 0),
    }
end

--------------------------------------------------------------------------
-- 二进制快照
--------------------------------------------------------------------------
-- 布局：[header rvi_header_t][recs n×32B][days n×8B][strings pool]
-- recs 按 (day, due) 有序写，days 给出每桶起点 → 加载是纯顺序扫描。

local function build_buffer(self)
    -- 先按 (day, due) 排记录，顺带攒字符串池
    local items = {}
    for word, rec in pairs(self.recs) do
        if rec and rec.due then items[#items + 1] = rec end
    end
    table.sort(items, function(a, b)
        local da, db = a.day or 0, b.day or 0
        if da ~= db then return da < db end
        if (a.due or 0) ~= (b.due or 0) then return (a.due or 0) < (b.due or 0) end
        return a.word < b.word
    end)

    local pool, poff = {}, 0
    local nrec = #items
    for i = 1, nrec do
        local r = items[i]
        local w = r.word
        pool[#pool + 1] = w
        r._off, r._len = poff, #w
        poff = poff + #w
    end
    -- days 需要「每个出现过的 day」的起点 + 结束，用有序去重
    local dlist, dfirst = {}, {}
    for i = 1, nrec do
        local d = items[i].day or 0
        if dlist[#dlist] ~= d then dlist[#dlist + 1] = d; dfirst[#dfirst + 1] = i - 1 end
    end
    dfirst[#dfirst + 1] = nrec                          -- 哨兵：末桶终点

    local str_data = table.concat(pool)
    local total = HEADER_SIZE + nrec * REC_SIZE + #dlist * DAY_SIZE + #str_data
    local buf = ffi.new("uint8_t[?]", total)
    local h = ffi.cast("rvi_header_t*", buf)
    ffi.copy(h.magic, MAGIC, #MAGIC)
    h.version, h.nwords, h.ndays, h.rec_size = VERSION, nrec, #dlist, REC_SIZE
    h.off_recs = HEADER_SIZE
    h.off_days = HEADER_SIZE + nrec * REC_SIZE
    h.off_strings = h.off_days + #dlist * DAY_SIZE
    h.str_size = #str_data
    h.wal_off = self.wal_off or 0
    h.wal_size = self.wal_size or 0

    local recs = ffi.cast("rvi_rec_t*", buf + h.off_recs)
    for i = 1, nrec do
        local r, x = items[i], recs[i - 1]
        x.day, x.str_off, x.str_len = r.day or 0, r._off, r._len
        x.reps, x.lapses, x.flags = r.reps or 0, r.lapses or 0, r.flags or 0
        x.interval, x.ease = r.interval or 0, r.ease or EASE0
        x.ts, x.due = r.ts or 0, r.due or 0
        r._off, r._len = nil, nil
    end
    local days = ffi.cast("rvi_day_t*", buf + h.off_days)
    for i = 1, #dlist do
        days[i - 1].day = dlist[i]
        days[i - 1].first = dfirst[i]
    end
    if #str_data > 0 then
        ffi.copy(buf + h.off_strings, str_data, #str_data)
    end
    return buf, total
end

function M.save(self, path)
    local buf, total = build_buffer(self)
    local f, err = io.open(path, "wb")
    if not f then return nil, err end
    f:write(ffi.string(buf, total))
    f:close()
    return true, total
end

-- 载入快照：返回 index 或 nil, err。不校验日志一致性（由调用方决定是否重放）
function M.load(path)
    local f = io.open(path, "rb")
    if not f then return nil, "no snapshot" end
    local data = f:read("*a")
    f:close()
    if not data or #data < HEADER_SIZE then return nil, "truncated" end
    local buf = ffi.cast("const uint8_t*", data)
    local h = ffi.cast("const rvi_header_t*", buf)
    if ffi.string(h.magic, 8) ~= MAGIC then return nil, "bad magic" end
    if h.version ~= VERSION then return nil, "version " .. h.version end
    if h.rec_size ~= REC_SIZE then return nil, "rec_size " .. h.rec_size end
    local need = tonumber(h.off_strings) + tonumber(h.str_size)
    if #data < need then return nil, "truncated body" end

    local self = M.new()
    self.wal_off = tonumber(h.wal_off)
    self.wal_size = tonumber(h.wal_size)

    local recs = ffi.cast("const rvi_rec_t*", buf + h.off_recs)
    local days = ffi.cast("const rvi_day_t*", buf + h.off_days)
    local pool = buf + h.off_strings
    local nd, nr = tonumber(h.ndays), tonumber(h.nwords)
    for i = 0, nd - 1 do
        local d = days[i].day
        local first = days[i].first
        local stop = (i + 1 < nd) and days[i + 1].first or nr
        self.days[#self.days + 1] = d
        local b, n = {}, 0
        for j = first, stop - 1 do
            local x = recs[j]
            local word = ffi.string(pool + x.str_off, x.str_len)
            local rec = {
                word = word, day = d, due = x.due, ts = x.ts,
                ease = x.ease, reps = x.reps, lapses = x.lapses,
                interval = x.interval, flags = x.flags, placed = true,
            }
            self.recs[word] = rec
            n = n + 1; b[n] = word
        end
        self.buckets[d] = b
    end
    self.nwords = nr
    self.ndays = #self.days
    return self
end

-- 快照是否还追得上这份日志（日志变短/换过 = 快照作废）
function M.fresh(self, wal_size)
    return (self.wal_size or 0) == (wal_size or -1)
end

M.DAY = DAY
M.EASE0 = EASE0
M.MAGIC = MAGIC

return M
