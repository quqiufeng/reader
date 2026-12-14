-- 英文词标注：给当前页的英文单词打红色下划线。
--
-- 用途：英文电子书里一眼看出「哪些词在词库里（认识/可查）」或者「哪些是生词」。
-- 只做判定与缓存，不碰 SDL；真正的画线在 ui/content.lua 里做。
--
-- 四种模式（settings.underline）：
--   off   关闭
--   core  高质量词：足够多份词表都收录（votes ≥ ratio × 最强收录度）
--   hit   词库命中（只要任意一份词表收录就标）
--   new   生词（词库查不到 → 标）
--
-- 「高质量」口径：votes = 有多少份词表收录该词（本库 967 份，实测上限 422）。
-- 没有词能到「80% 的词表」= 774，所以把 80% 落到**相对最强收录度**：
-- 阈值 = ceil(0.8 × max_votes) = 338，全库约 800 词（top 1%），
-- 一页 134 个不同词里命中 15 个 —— 这才是「高质量词才标」。
--
-- 待记忆（memo.tsv）里的词**永远标**，但画法不同：不铺整词下划线，改画一个
-- 红色**短长方形**（词首 35%，最短 8px，厚 3px）——那是你正在背、还没记住的词，
-- 翻到原文要一眼认出来，又不希望像普通命中那样把整行都画上。
-- 不管当前是 core / hit / new 模式都标；只有 off（用户明确关掉标注）才一条不画。
--
-- 成本：rd_page_words 一页 3.8 ms（首页 58 ms 含 stext 首建），词库命中
-- 0.003 ms/词，attest 全库扫描一次 56 ms（懒加载后缓存）；
-- 结果按 (页, 布局签名, 模式) 缓存，一页只算一次。
local M = {}
M.__index = M

local ORDER = { "off", "core", "hit", "new" }
local NAMES = {
    off = "关闭", core = "高质量词", hit = "词库命中", new = "生词",
}
M.ORDER, M.NAMES = ORDER, NAMES

-- 高质量词阈值比例（相对本库最强收录度 max_votes）
M.CORE_RATIO = 0.8

-- 难度下限（settings.min_level）：低于它就算「太简单」，不标。
-- 四档口径（词难度 = 收录它的最易词表得分，见 lua/core/dict.lua）：
--   小学 1.0  —— 小学/初中课本词（the / water / argue）都算太简单
--   高中 4.5  —— 高考（5.01）以下不标；默认档
--   大学 6.0  —— 四级 5.49 以上，含四六级 6.57 / 考研 6.20
--   专业 7.8  —— 托福 7.84 / 雅思 7.77 / 专八 8.79 才标
-- 0 = 不过滤（只有 Agent / 命令行会用到，面板里没有这一档）。
M.LEVEL_ORDER = { 1.0, 4.5, 6.0, 7.8 }
M.LEVEL_NAMES = { [0] = "不限", [1.0] = "小学", [4.5] = "高中", [6.0] = "大学", [7.8] = "专业" }
M.LEVEL_DEFAULT = 4.5

-- 难度档名（面板显示用「高中以上」这种说法）
function M.level_name(v)
    return M.LEVEL_NAMES[v] or string.format("%.1f", tonumber(v) or 0)
end

-- 太短的词（a / is / of）标出来没信息量，反而糊住正文
local MIN_LEN = 4
local CACHE_MAX = 48

-- 待记忆短长方形：词宽比例 / 最小宽度 / 厚度（与 ui/content.lua 同参）
local MEMO_BAR, MEMO_MIN_W, MEMO_THICK = 0.35, 8, 3
M.MEMO_BAR, M.MEMO_MIN_W, M.MEMO_THICK = MEMO_BAR, MEMO_MIN_W, MEMO_THICK

local function api()
    local ok, m = pcall(require, "core.vocab_api")
    if ok then return m end
    ok, m = pcall(require, "vocab_api")
    return ok and m or nil
end

function M.new(ctx)
    -- ctx.api 可注入（单测替身）；正常留空，用真词库
    return setmetatable({
        ctx = ctx, api = ctx.api,
        map = {}, count = 0, mode = nil, sig = nil,
    }, M)
end

-- 纯英文词：允许连字符/撇号（well-known / don't），其余一律不要
function M.is_plain(w)
    if #w < MIN_LEN or #w > 32 then return false end
    if not w:match("^[%a][%a%-']*$") then return false end
    -- 只有连字符没有字母的跳过（"---"），末尾连字符是断词残留
    return w:match("%a") ~= nil
end

-- 词形折叠用原形之外的写法先规范化：全大写 / 首字母大写最常见
local function candidates(w)
    local out = { w }
    local lower = w:lower()
    if lower ~= w then out[#out + 1] = lower end
    return out
end

local function hit_vocab(A, w, min_votes, min_level)
    for _, c in ipairs(candidates(w)) do
        if A.has_word(c, min_votes, min_level) then return true end
    end
    return false
end

-- 高质量词阈值：每个实例算一次（attest 要扫全库 56 ms，别每页都跑）
function M:core_votes(A)
    local ratio = M.CORE_RATIO
    if self.th_ratio == ratio then return self.th or nil end
    self.th_ratio, self.th = ratio, false
    if A.core_votes then
        local ok, t = pcall(A.core_votes, ratio)
        if ok and t and t > 0 then self.th = t end
    end
    return self.th or nil
end

-- 当前难度下限（设置里可调；非法值退回默认）
function M:min_level()
    local s = self.ctx.get_settings and self.ctx.get_settings() or {}
    local v = tonumber(s.min_level)
    if v == nil then return M.LEVEL_DEFAULT end
    if v < 0 then v = 0 elseif v > 10 then v = 10 end
    return v
end

-- 待记忆（memo.tsv）模块：没有就返回 nil，标注退化成普通模式
function M:memo()
    if self.memo_ok ~= nil then return self.memo_mod or nil end
    self.memo_ok = true
    -- ctx.memo 可注入（单测替身），避免测试读到真实 memo.tsv
    if self.ctx.memo ~= nil then self.memo_mod = self.ctx.memo or nil; return self.memo_mod end
    local m = package.loaded["core.vocab_memo"] or package.loaded["vocab_memo"]
    if not m then
        local ok, mod = pcall(require, "core.vocab_memo")
        if not ok then ok, mod = pcall(require, "vocab_memo") end
        if ok then m = mod end
    end
    self.memo_mod = m
    return m
end

-- memo 变过（加词/移出）就让标注缓存失效：按条数变没变判断，一次 table 长度
function M:memo_sig()
    local m = self:memo()
    if not m or not m.count then return 0 end
    local ok, n = pcall(m.count)
    return (ok and tonumber(n)) or 0
end

local function in_memo(m, w)
    if not m then return false end
    for _, c in ipairs(candidates(w)) do
        local ok, has = pcall(m.has, c)
        if ok and has then return true end
    end
    return false
end

function M:reset()
    self.map, self.count = {}, 0
end

-- 页标记：返回 { {x0,y0,x1,y1}, ... }（归一化到页面），nil = 本页不标
-- sig：布局签名（字号/宽度/主题变化后页面内容会变，缓存必须失效）
function M:marks(page, sig)
    local ctx = self.ctx
    local s = ctx.get_settings and ctx.get_settings() or {}
    local mode = s.underline or "off"
    if mode ~= "core" and mode ~= "hit" and mode ~= "new" then return nil end
    -- 难度下限只作用于「命中」判定（core / hit）；new 模式标的是不在词库里的词，
    -- 拿难度过滤等于把简单生词藏起来，语义相反，故不参与。
    local lvfloor = (mode == "new") and 0 or self:min_level()
    if self.mode ~= mode or self.sig ~= sig or self.lvfloor ~= lvfloor then
        self:reset()
        self.mode, self.sig, self.lvfloor = mode, sig, lvfloor
    end
    -- 待记忆清单变了（点了「加入待记忆」/ 移除）→ 整页重算
    local msig = self:memo_sig()
    if self.msig ~= msig then
        self:reset()
        self.msig = msig
    end
    local key = tostring(page)
    local cached = self.map[key]
    if cached ~= nil then return cached or nil end

    local R = ctx.get_reader and ctx.get_reader()
    local doc = R and R.doc
    if not doc or (R and R.is_txt) then self.map[key] = false; return nil end

    local A = self.api or api()
    if not A then self.map[key] = false; return nil end

    -- core：先拿阈值（词库没挂上就整页不标）
    local min_votes = 0
    if mode == "core" then
        min_votes = self:core_votes(A)
        if not min_votes then self.map[key] = false; return nil end
    end

    local words = {}
    local ok, list = pcall(ctx.rd.page_words, doc, page)
    if not ok or type(list) ~= "table" then self.map[key] = false; return nil end

    local memo = self:memo()
    for _, w in ipairs(list) do
        if M.is_plain(w.word) then
            local hit = hit_vocab(A, w.word, min_votes, lvfloor)
            -- 待记忆里的词永远标（与你正在背的清单对齐），并且加粗
            local memo_hit = in_memo(memo, w.word)
            if memo_hit or (mode == "core" and hit) or (mode == "hit" and hit)
                or (mode == "new" and not hit) then
                words[#words + 1] = {
                    x0 = w.x0, y0 = w.y0, x1 = w.x1, y1 = w.y1,
                    memo = memo_hit or nil,
                }
            end
        end
    end

    if self.count > CACHE_MAX then self:reset() end
    self.map[key] = (#words > 0) and words or false
    self.count = self.count + 1
    return self.map[key] or nil
end

-- 把标注直接写进 RGBA 像素缓冲：截图（app.snapshot）是重新渲染页面再拼图的，
-- 不经过 SDL 绘制层，所以这里给一条「画在像素里」的路，保证截图与屏幕一致。
function M:paint_rgba(pixels, w, h, stride, page, sig)
    local marks = self:marks(page, sig)
    if not marks then return end
    local ffi = require("ffi")
    local buf = ffi.cast("uint8_t *", pixels)
    stride = stride or (w * 4)
    local lh = math.max(1, math.floor(h / 900))
    local r, g, b = 226, 58, 58
    for i = 1, #marks do
        local m = marks[i]
        local x0 = math.floor(m.x0 * w)
        local x1 = math.floor(m.x1 * w)
        if x1 - x0 < 2 then x1 = x0 + 2 end
        local thick = lh
        if m.memo then
            -- 待记忆：红色短长方形（词首一小段，更厚），不是整词下划线
            local full = x1 - x0
            x1 = x0 + math.max(MEMO_MIN_W, math.floor(full * MEMO_BAR))
            thick = math.max(MEMO_THICK, lh * MEMO_THICK)
        end
        if x0 < 0 then x0 = 0 end
        if x1 > w then x1 = w end
        local y0 = math.floor(m.y1 * h)
        for y = y0, math.min(h - 1, y0 + thick - 1) do
            local row = buf + y * stride
            for x = x0, x1 - 1 do
                local o = x * 4
                row[o] = r; row[o + 1] = g; row[o + 2] = b; row[o + 3] = 255
            end
        end
    end
end

return M
