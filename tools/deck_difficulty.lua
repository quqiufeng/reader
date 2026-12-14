-- tools/deck_difficulty.lua — 给 vocab.rvd 里的每份词表打难度分（1 最易 / 10 最难）
--
-- 为什么不用 votes：全库最高 votes=422（43.6%），"80% 辞典收录"这条线没有任何词能过，
-- 收录度只反映"这份词表有多常用"，不反映"这个词多难"。
--
-- 标尺：967 份词表里名字带年级的教材/升学表（一年级上、必修1、选择性必修、高考…）
-- 天然构成难度刻度——一个词"最早在几年级被教"，就是它的难度坐标。用这批准标尺
-- 给全库词定级，再拿每份词表的词去对照，得到它自己的难度。
--
-- 用法：
--   ./tools/reader-lua tools/deck_difficulty.lua                 # 落到 artifacts/difficulty/decks_grade.tsv
--   ./tools/reader-lua tools/deck_difficulty.lua /tmp/d.tsv      # 指定输出
--   ./tools/reader-lua tools/deck_difficulty.lua --pure          # 只统计纯词表（跳过词组/写作/阅读类）
--
-- 列：difficulty 校准后 1..10 / raw 校准前 / basis declared|measured /
--     p80 avg 标尺年级、overratio 超纲率、len 平均词长、words 词条数、ns 科目、kind 类型、name

local M = {}

-- 自己找仓库模块（tools/reader-lua 不预设 lua/core），从 <repo>/tools/x.lua 反推根目录
do
    local here = (arg and arg[0] or ""):match("^(.*)/[^/]*$") or "."
    local root = here:gsub("/tools$", "")
    if root == "" or root == here then root = "." end
    package.path = table.concat({
        root .. "/lua/core/?.lua", root .. "/lua/?.lua", root .. "/lua/?/init.lua",
    }, ";") .. ";" .. package.path
end

local OVER = 15            -- 超出所有教材 = 15 级（GRE 档）
local W_AVG, W_P80, W_OVER = 0.5, 0.5, 1.2
local DIFF_LO, DIFF_HI = 1.0, 10.0

-- 考试名先验：只用来把 raw 的 1..10 拉回到人能读的刻度
local ANCHORS = {
    { "中考", 3.5 }, { "高考", 5.0 }, { "四级", 5.5 }, { "六级", 6.3 },
    { "考研", 7.0 }, { "托福", 7.8 }, { "雅思", 7.8 }, { "专八", 8.6 },
    { "GRE", 9.5 },
}

local DIGIT = {
    { "一", 1 }, { "二", 2 }, { "三", 3 }, { "四", 4 }, { "五", 5 }, { "六", 6 },
    { "七", 7 }, { "八", 8 }, { "九", 9 }, { "十", 10 },
}

local function has(s, sub) return s:find(sub, 1, true) ~= nil end

-- 名字 → 年级刻度 1..OVER；读不出年级返回 nil（不参与标尺）
-- 「一年级起点四年级上」取最后一个「N年级」，初/高中按必修选修映射
local function grade_of(name)
    if has(name, "高考") then return 11.5 end
    if has(name, "中考") then return 9 end
    if has(name, "高中") or has(name, "必修") or has(name, "选修") then
        if has(name, "选择性必修") then return 11 end
        if has(name, "选修") then return 12 end
        return 10
    end
    local last
    for _, p in ipairs(DIGIT) do
        local i = 1
        while true do
            local at = name:find(p[1] .. "年级", i, true)
            if not at then break end
            if not last or at > last.at then last = { at = at, g = p[2] } end
            i = at + 1
        end
    end
    if last then return last.g end
    return nil
end

local function kind_of(name)
    if name:find("写作") or name:find("作文") or name:find("预测") or name:find("词组")
        or name:find("短语") or name:find("搭配") or name:find("句型") or name:find("翻译")
        or name:find("阅读") or name:find("完形") or name:find("听力") or name:find("口语")
        or name:find("语法") or name:find("音标") or name:find("疫情") or name:find("攻略")
        or name:find("宝典") or name:find("笔记") or name:find("专用") then
        return "phrase/语料"
    end
    if name:find("词汇") or name:find("单词") or name:find("核心词") or name:find("词表")
        or name:find("词典") or name:find("必备") or name:find("速记") or name:find("背单词")
        or name:find("分级") or name:find("3000") or name:find("3500") or name:find("1800") then
        return "纯词表"
    end
    return "教材/词表"
end

-- 一份词表的原始分：平均年级 + p80 年级 + 超纲率
-- 只用平均会被 the/of/a 拉平（四级 avg 5.30 < 高考 7.75 的假象），p80 看尾部难度
local function raw_score(st)
    local g = W_AVG * st.avg + W_P80 * st.p80 + W_OVER * st.over
    local t = (g - 1) / (OVER - 1)
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    return 1 + 9 * t
end

-- 最小二乘 y = a + b*x，把 raw 拉到考试名先验的刻度上
local function calibrate(rows)
    local xs, ys = {}, {}
    for _, an in ipairs(ANCHORS) do
        local sum, n = 0, 0
        for _, r in ipairs(rows) do
            if has(r.name, an[1]) then sum = sum + r.raw; n = n + 1 end
        end
        if n > 0 then xs[#xs + 1] = sum / n; ys[#ys + 1] = an[2] end
    end
    if #xs < 2 then return 0, 1 end
    local mx, my = 0, 0
    for i = 1, #xs do mx = mx + xs[i]; my = my + ys[i] end
    mx, my = mx / #xs, my / #ys
    local num, den = 0, 0
    for i = 1, #xs do
        num = num + (xs[i] - mx) * (ys[i] - my)
        den = den + (xs[i] - mx) ^ 2
    end
    if den == 0 then return 0, 1 end
    local b = num / den
    return my - b * mx, b
end

-- 主流程：标尺 → 逐表打分 → 校准
function M.rows(d)
    local ffi = require("ffi")
    local pool, entries = d.pool, d.entries
    local ns = {}
    for i = 1, #d.ns do ns[i] = d.ns[i].name end

    -- 1) 标尺：教材/升学表里每个词"最早在几年级被教"
    local first, rulers = {}, 0
    for di = 1, #d.decks do
        local dk = d.decks[di]
        local nsn = ns[dk.nsbit + 1] or ""
        local g = grade_of(dk.name)
        if g and (nsn:find("中小学") or nsn == "中考" or nsn == "高考") then
            rulers = rulers + 1
            local ids, cnt = d:_deck_ids(di)
            if ids then
                for k = 0, cnt - 1 do
                    local e = entries + (ids[k] - 1)
                    local w = ffi.string(pool + e.word_off, e.word_len)
                    local old = first[w]
                    if old == nil or g < old then first[w] = g end
                end
            end
        end
    end

    local covered = 0
    for _ in pairs(first) do covered = covered + 1 end

    -- 2) 逐表统计
    local rows = {}
    for di = 1, #d.decks do
        local dk = d.decks[di]
        local ids, cnt = d:_deck_ids(di)
        local gs, over, len = {}, 0, 0
        if ids then
            for k = 0, cnt - 1 do
                local e = entries + (ids[k] - 1)
                local w = ffi.string(pool + e.word_off, e.word_len)
                local g = first[w] or OVER
                if g == OVER then over = over + 1 end
                gs[#gs + 1] = g
                len = len + e.word_len
            end
        end
        if #gs > 0 then
            table.sort(gs)
            local sum = 0
            for i = 1, #gs do sum = sum + gs[i] end
            local declared = grade_of(dk.name)
            rows[#rows + 1] = {
                name = dk.name, ns = ns[dk.nsbit + 1] or "?", kind = kind_of(dk.name),
                words = #gs, len = len / #gs,
                avg = sum / #gs,
                p80 = gs[math.max(1, math.floor(#gs * 0.8 + 0.5))],
                over = over / #gs,
                basis = declared and "declared" or "measured",
            }
        end
    end

    for _, r in ipairs(rows) do r.raw = raw_score(r) end
    local a, b = calibrate(rows)
    for _, r in ipairs(rows) do
        local v = a + b * r.raw
        if v < DIFF_LO then v = DIFF_LO elseif v > DIFF_HI then v = DIFF_HI end
        r.difficulty = v
    end
    table.sort(rows, function(x, y)
        if x.difficulty ~= y.difficulty then return x.difficulty > y.difficulty end
        return x.name < y.name
    end)
    return rows, { rulers = rulers, covered = covered, total = d.nwords or 0 }
end

function M.write(rows, path)
    local f = assert(io.open(path, "w"))
    f:write("difficulty\traw\tbasis\tp80\tavg\toverratio\tlen\twords\tns\tkind\tname\n")
    for _, r in ipairs(rows) do
        f:write(("%.2f\t%.2f\t%s\t%.1f\t%.2f\t%.3f\t%.1f\t%d\t%s\t%s\t%s\n"):format(
            r.difficulty, r.raw, r.basis, r.p80, r.avg, r.over, r.len, r.words, r.ns, r.kind, r.name))
    end
    f:close()
end

-- 把打分结果写进 lua/core/dict.lua 的生成段（--@data-begin … --@data-end），
-- 只换数据，不动手写的 API。
local KIND_CODE = { ["纯词表"] = "p", ["phrase/语料"] = "h", ["教材/词表"] = "t" }

function M.emit(rows, path)
    local order, nsidx = {}, {}
    for _, r in ipairs(rows) do
        if not nsidx[r.ns] then
            order[#order + 1] = r.ns
            nsidx[r.ns] = #order
        end
    end
    local out = {}
    out[#out + 1] = "local NS = {"
    for i, name in ipairs(order) do
        out[#out + 1] = ("    [%d] = %q,"):format(i, name)
    end
    out[#out + 1] = "}"
    out[#out + 1] = ""
    out[#out + 1] = 'local RAW = [['
    out[#out + 1] = "# name\tscore\twords\tkind\tns"
    for _, r in ipairs(rows) do
        out[#out + 1] = ("%s\t%.2f\t%d\t%s\t%d"):format(
            r.name, r.difficulty, r.words, KIND_CODE[r.kind] or "t", nsidx[r.ns])
    end
    out[#out + 1] = "]]"
    local block = table.concat(out, "\n")

    local f = assert(io.open(path, "r"))
    local src = f:read("*a")
    f:close()
    local a = src:find("--@data%-begin")
    local b = src:find("--@data%-end")
    if not (a and b and a < b) then
        return nil, "缺少 --@data-begin / --@data-end 标记：" .. path
    end
    b = src:find("\n", b) or #src
    local res = src:sub(1, a - 1) .. "--@data-begin\n" .. block .. "\n" .. src:sub(b + 1)
    local w = assert(io.open(path, "w"))
    w:write(res)
    w:close()
    return path, #order
end

local BANDS = {
    { DIFF_LO, 3.0, "小学 / 启蒙" }, { 3.0, 4.5, "初中 / 中考" }, { 4.5, 6.0, "高中 / 高考" },
    { 6.0, 6.8, "四级 / 六级" }, { 6.8, 7.8, "考研" }, { 7.8, 8.6, "托福雅思 / 专四" },
    { 8.6, DIFF_HI + 0.01, "专八 / GRE / SAT" },
}

function M.report(rows, stat)
    print(("标尺：%d 份教材/升学表，覆盖 %d 词（全库 %d）"):format(stat.rulers, stat.covered, stat.total))
    local acc, tw = {}, 0
    for _, r in ipairs(rows) do
        local s = acc[r.ns] or { w = 0, sw = 0, n = 0 }
        s.w = s.w + r.words; s.sw = s.sw + r.difficulty * r.words; s.n = s.n + 1
        acc[r.ns] = s; tw = tw + r.words
    end
    local list = {}
    for k, s in pairs(acc) do list[#list + 1] = { ns = k, d = s.sw / s.w, n = s.n, w = s.w } end
    table.sort(list, function(x, y) return x.d > y.d end)
    print(("\n%-26s %5s %6s %8s"):format("科目", "难度", "表数", "词条"))
    for _, r in ipairs(list) do
        print(("%-26s %5.2f %6d %8d"):format(r.ns, r.d, r.n, r.w))
    end
    print("")
    for _, bd in ipairs(BANDS) do
        local n, w = 0, 0
        for _, r in ipairs(rows) do
            if r.difficulty > bd[1] and r.difficulty <= bd[2] then n = n + 1; w = w + r.words end
        end
        print(("%-18s %4d 份 %6dk 词"):format(bd[3], n, math.floor(w / 1000)))
    end
    print("\n最难：" .. rows[1].name .. (" %.2f"):format(rows[1].difficulty))
    print("最易：" .. rows[#rows].name .. (" %.2f"):format(rows[#rows].difficulty))
end

local MAIN = arg and arg[0] and arg[0]:find("deck_difficulty", 1, true)
if MAIN then                                                 -- 直接跑；被 require 时不动
    local out, pure, emit = nil, false, false
    for _, a in ipairs(arg or {}) do
        if a == "--pure" then pure = true
        elseif a == "--emit" then emit = true
        elseif a:sub(1, 2) ~= "--" then out = a end
    end
    out = out or (emit and "lua/core/dict.lua" or "artifacts/difficulty/decks_grade.tsv")
    local dir = out:match("^(.*)/[^/]*$")
    if dir then os.execute("mkdir -p '" .. dir .. "'") end
    local V = require("vocab")
    local d = assert(V.load(nil, {}))
    local rows, stat = M.rows(d)
    if pure then
        local keep = {}
        for _, r in ipairs(rows) do if r.kind == "纯词表" then keep[#keep + 1] = r end end
        rows = keep
    end
    if emit then
        local path, ns = M.emit(rows, out)
        print(("\n→ %s（%d 份词表 / %d 个科目）"):format(path, #rows, ns))
    else
        M.write(rows, out)
        M.report(rows, stat)
        print("\n→ " .. out .. ("（%d 份）"):format(#rows))
    end
end

return M
