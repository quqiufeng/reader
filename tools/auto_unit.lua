-- tools/auto_unit.lua — 纯 Lua 模块单测（不依赖窗口/真实文档）。
local dir = arg[0]:match("^(.*)/[^/]+$") or "."
package.path = dir .. "/../lua/?.lua;" .. dir .. "/../lua/?/init.lua;" .. package.path

local ok, fail = 0, 0
local function check(cond, name)
    if cond then
        ok = ok + 1
    else
        fail = fail + 1
        print("FAIL " .. name)
    end
end

-- list: 可见窗口与行纹理
do
    local list = require("ui.list")
    local s, f, l = list.range(3, 2, 2)
    check(s == 2 and f == 1 and l == 2, "list.range middle")
    local s2, f2 = list.range(0, 1, 5)
    check(s2 == 1 and f2 == 1, "list.range empty")

    local made = 0
    local ttf = {
        size = function(_, text) return #text, 10 end,
        render_texture = function()
            made = made + 1
            return { id = made }
        end,
    }
    local theme = { ink = { 0, 0, 0, 255 }, text = { 1, 1, 1, 255 } }
    local texs, sel, first = list.rebuild({
        ttf = ttf, ren = nil, font = nil, theme = theme,
        items = { "a", "bb", "ccc" }, selected = 2, visible = 2,
        text = function(it) return it end,
    })
    check(#texs == 2 and sel == 2 and first == 1, "list.rebuild window")
    check(texs[1].index == 1 and texs[2].index == 2, "list.rebuild index")
end

-- text: UTF-8 遍历/截断
do
    local text = require("ui.text")
    local n = 0
    for _ in text.utf8_chars("中文abc") do n = n + 1 end
    check(n == 5, "text.utf8_chars")
    check(text.truncate_utf8("abcdef", 3) == "abc…", "text.truncate_utf8")
end

-- epub: 纯函数
do
    local epub = require("ui.epub")
    check(epub.hash("abc") == epub.hash("abc"), "epub.hash stable")
    check(epub.hash("abc") ~= epub.hash("abd"), "epub.hash differs")
    check(epub.join("/root/OEBPS", "../Text/a.xhtml") == "/root/Text/a.xhtml", "epub.join")
    check(epub.strip(" <b>hi</b>  there ") == "hi there", "epub.strip")

    local path = os.tmpname() .. ".html"
    local f = assert(io.open(path, "wb"))
    f:write('<p><a href="#x">x</a></p><a id="x"></a><p class="c">target</p>'
        .. '<span style="font-style: italic;">en</span>'
        .. "<span style='font-style: oblique;'>fr</span>"
        .. '<p style="font-style: italic;">block</p>')
    f:close()
    check(epub.fix_anchors(path), "epub.fix_anchors rewrites")
    local s = assert(io.open(path, "rb")):read("*a")
    check(s == '<p><a href="#x">x</a></p><a></a><p id="x" class="c">target</p>'
        .. '<span style="">en</span><span style=\'\'>fr</span><p style="">block</p>',
        "epub.fix_anchors moves id and strips italic")
    check(not epub.fix_anchors(path), "epub.fix_anchors idempotent")
    os.remove(path)
    os.remove(path .. ".normalize-v2")
end

-- store: 保存/读取（保留 chapter，百分比已移除）
do
    local store = require("ui.store")
    local path = os.tmpname()
    store.save_state(path, {
        ["/x.epub"] = {
            page = 4, chapter = 7, updated = 123,
            bookmarks = {
                { page = 2, chapter = 7, note = "n", created = 9 },
                { page = 5, note = "m", created = 10 },
            },
        },
    })
    local t = store.load(path)
    os.remove(path)
    local rec = t["/x.epub"]
    check(rec and rec.page == 4 and rec.chapter == 7, "store.record")
    check(rec and rec.bookmarks and rec.bookmarks[1].chapter == 7, "store.bookmark chapter")
    check(rec and rec.bookmarks and rec.bookmarks[2].chapter == nil, "store.bookmark nil chapter")
    check(not rec.percent and not rec.bookmarks[1].percent, "store.percent removed")
end

-- nav: 翻页与章末切换
do
    local navmod = require("ui.nav")
    local calls = {}
    local v = {
        spread_mode = function() return true end,
        load_page = function(n) calls[#calls + 1] = "page:" .. n end,
        save_progress = function() end,
        open_chapter = function(c, p) calls[#calls + 1] = "ch:" .. c .. ":" .. p end,
    }
    local R = { page = 2, total = 10, chapter_mode = false }
    local nav = navmod.new({ v = v, get_reader = function() return R end })
    nav:turn(1)
    check(calls[1] == "page:4", "nav.turn spread")
    calls = {}
    R = { page = 2, total = 4, chapter_mode = true, chapter_idx = 1,
          chapters = { {}, {} } }
    local nav2 = navmod.new({ v = v, get_reader = function() return R end })
    nav2:turn(1)
    check(calls[1] == "ch:2:0", "nav.turn next chapter")
end

-- reader: 路径归一化
do
    local ffi = require("ffi")
    local reader = require("ui.reader")
    local r = reader.new({ ffi = ffi })
    check(r:normalize("/tmp/a.epub") == "/tmp/a.epub", "reader.normalize abs")
    local path = os.tmpname()
    local f = assert(io.open(path, "w")); f:write("x"); f:close()
    check(r:normalize("file://" .. path) == path, "reader.normalize file://")

    local max_bytes = reader.max_book_mb() * 1024 * 1024
    check(reader.book_size(path) == 1, "reader.book_size")
    check(not reader.exceeds_limit(max_bytes), "reader.size at limit")
    check(reader.exceeds_limit(max_bytes + 1), "reader.size over limit")
    os.remove(path)
end

-- input: 内容区点击优先级（链接 > 图片 > 翻页）
do
    local input = require("ui.input")

    local function make_ctx(links, images)
        local calls = { loaded = nil, image = false, turn = nil }
        local v = {
            rects = { { x = 0, y = 0, w = 100, h = 100, page = 0 } },
            links = { [0] = links or {} },
            images = { [0] = images or {} },
        }
        local ctx = {
            v = v,
            get_doc = function() return {} end,
            get_page = function() return 0 end,
            get_w = function() return 100 end,
            get_tex_h = function() return 100 end,
            rd = { link_at = function() return 7, nil, 0 end },
            show_image = function() calls.image = true end,
            turn = function(n) calls.turn = n end,
        }
        v.load_page = function(n) calls.loaded = n end
        v.save_progress = function() end
        return setmetatable({ ctx = ctx }, { __index = input }), calls
    end

    local inp, calls = make_ctx(
        { { x0 = 0.1, y0 = 0.1, x1 = 0.9, y1 = 0.9, page = 7 } },
        { { x0 = 0, y0 = 0, x1 = 1, y1 = 1 } })
    inp:content_click(50, 50)
    check(calls.loaded == 7 and not calls.image, "input.link wins over image")

    inp, calls = make_ctx(nil, { { x0 = 0, y0 = 0, x1 = 1, y1 = 1 } })
    inp:content_click(50, 50)
    check(calls.image and not calls.loaded, "input.image when no link")

    inp, calls = make_ctx(nil, nil)
    inp:content_click(10, 50)
    check(calls.turn == -1, "input.click left turns prev")
end

-- 顶部工具栏：input 用到的每个 ctx 字段都必须在 app.lua 的 input.new 里提供。
-- 少一个字段 → 点击对应按钮时 Lua 报错 → 主循环无 pcall → 应用直接退出。
do
    local base = dir .. "/../lua/ui/"
    local function read(p)
        local f = io.open(p, "rb")
        if not f then return nil end
        local s = f:read("*a")
        f:close()
        return s
    end
    local src_input, src_app = read(base .. "input.lua"), read(base .. "app.lua")
    check(src_input and src_app, "ui input/app readable")
    if src_input and src_app then
        local block = src_app:match('require%("ui%.input"%)%.new%((%b{})%)')
        check(block ~= nil, "app.lua builds input ctx")
        if block then
            local have = {}
            for k in block:gmatch("([%w_]+)%s*=") do have[k] = true end
            local missing, seen = {}, {}
            for k in src_input:gmatch("ctx%.([%w_]+)") do
                if not seen[k] then
                    seen[k] = true
                    if not have[k] then missing[#missing + 1] = k end
                end
            end
            table.sort(missing)
            check(#missing == 0, "input ctx fields complete (missing: " .. table.concat(missing, ",") .. ")")
        end
    end
end

-- ui.word_mark: 词形过滤 + hit/new 两种模式 + 缓存
do
    local WM = require("ui.word_mark")
    check(WM.is_plain("algorithm") == true, "word_mark plain ascii")
    check(WM.is_plain("well-known") == true, "word_mark allows hyphen")
    check(WM.is_plain("don't") == true, "word_mark allows apostrophe")
    check(WM.is_plain("算法") == false, "word_mark rejects cjk")
    check(WM.is_plain("2010") == false, "word_mark rejects digits")
    check(WM.is_plain("-") == false, "word_mark rejects bare hyphen")
    check(WM.is_plain("is") == false, "word_mark skips short words")

    local calls = 0
    -- 票数门槛：known=400（够 core）、plain=50（只算 hit）
    local votes = { known = 400, plain = 50 }
    local fake_api = {
        has_word = function(w, min_votes)
            calls = calls + 1
            local v = votes[w]
            if not v then return false end
            return v >= (min_votes or 0)
        end,
        core_votes = function(ratio)
            -- 本库最强收录度 422，0.8 → 338
            return math.ceil(422 * (ratio or 0.8))
        end,
    }
    local fake_rd = {
        page_words = function(_, page)
            if page ~= 3 then return {} end
            return {
                { x0 = 1, y0 = 2, x1 = 30, y1 = 4, word = "known" },
                { x0 = 5, y0 = 6, x1 = 40, y1 = 8, word = "plain" },
                { x0 = 9, y0 = 6, x1 = 40, y1 = 8, word = "unknown" },
                { x0 = 5, y0 = 9, x1 = 20, y1 = 11, word = "算法" },
                { x0 = 5, y0 = 12, x1 = 20, y1 = 14, word = "is" },
            }
        end,
    }
    local mode = "hit"
    local wm = WM.new({
        api = fake_api,
        rd = fake_rd,
        get_reader = function() return { doc = {}, is_txt = false } end,
        get_settings = function() return { underline = mode } end,
    })
    local m = wm:marks(3, "sig")
    -- known + plain 两个都在词库里，cjk/is 被过滤
    check(#m == 2 and m[1].x0 == 1 and m[2].x0 == 5, "word_mark hit keeps known+plain")
    check(calls == 3, "word_mark skips non-plain token (" .. calls .. ")")
    local again = wm:marks(3, "sig")
    check(again == m and calls == 3, "word_mark caches by page:sig")

    mode = "new"
    local m2 = wm:marks(3, "sig:new")
    check(#m2 == 1 and m2[1].x0 == 9 and m2[1].x1 == 40, "word_mark new keeps unknown")

    -- core：只要票数 ≥ ceil(0.8×422)=338 的词 → known(400) 命中，plain(50) 不够
    mode = "core"
    local m3 = wm:marks(3, "sig:core")
    check(#m3 == 1 and m3[1].x0 == 1 and m3[1].x1 == 30, "word_mark core keeps high-vote only")

    -- 待记忆（没记住）的词：任何模式下都标，并带 memo=true → 绘制层画红色短长方形
    local memo_words, memo_n = {}, 0
    local fake_memo = {
        count = function() return memo_n end,
        has = function(w) return memo_words[w] == true end,
    }
    local function mk(mode, api_mod)
        return WM.new({
            api = api_mod or fake_api, rd = fake_rd, memo = fake_memo,
            get_reader = function() return { doc = {}, is_txt = false } end,
            get_settings = function() return { underline = mode } end,
        })
    end
    memo_words.unknown, memo_n = true, 1
    local wm2 = mk("core")
    local m4 = wm2:marks(3, "sig:memo")
    -- unknown 票数不够 core，但在待记忆里 → 仍然标，并且 memo=true
    local found
    for _, x in ipairs(m4 or {}) do if x.memo then found = x end end
    check(found ~= nil, "word_mark memo word always marked")
    check(#m4 == 2, "word_mark memo adds to core marks (" .. tostring(#m4) .. ")")

    -- memo 清单变化 → 缓存失效（不用换 sig 也能重算）
    memo_words.unknown, memo_n = false, 0
    local m5 = wm2:marks(3, "sig:memo")
    check(#m5 == 1 and m5[1].memo == nil, "word_mark memo removal invalidates cache")

    -- 生词模式下已在待记忆的词仍然加粗（不是普通线）
    memo_words.plain, memo_n = true, 1
    local m6 = mk("new"):marks(3, "sig:newmemo")
    local bold = 0
    for _, x in ipairs(m6 or {}) do if x.memo then bold = bold + 1 end end
    check(bold == 1, "word_mark new mode keeps memo bar (" .. bold .. ")")

    -- 短长方形：memo 词只画词首一小段（35%），普通词仍铺满整词
    do
        local ffi = require("ffi")
        -- 归一化坐标的假页：known 0.05–0.30（宽 100px），plain 0.40–0.70（宽 120px）
        local rd2 = {
            page_words = function(_, page)
                if page ~= 3 then return {} end
                return {
                    { x0 = 0.05, y0 = 0.02, x1 = 0.30, y1 = 0.10, word = "known" },
                    { x0 = 0.40, y0 = 0.02, x1 = 0.70, y1 = 0.20, word = "plain" },
                }
            end,
        }
        memo_words.plain, memo_n = true, 1
        local w, h = 400, 100
        local buf = ffi.new("uint8_t[?]", w * h * 4)
        local wm3 = WM.new({
            api = fake_api, rd = rd2, memo = fake_memo,
            get_reader = function() return { doc = {}, is_txt = false } end,
            get_settings = function() return { underline = "hit" } end,
        })
        wm3:paint_rgba(buf, w, h, w * 4, 3, "sig:bar")
        local px = ffi.cast("uint8_t *", buf)
        local function span(y)
            local first, last = nil, nil
            for x = 0, w - 1 do
                local o = y * w * 4 + x * 4
                if px[o] == 226 and px[o + 1] == 58 then
                    first = first or x
                    last = x
                end
            end
            if not first then return 0, nil, nil end
            return last - first + 1, first, last
        end
        local kw = span(10)          -- known: y1=0.10 → 第 10 行
        local pw = span(20)          -- plain(memo): y1=0.20 → 第 20 行
        check(kw == 100, "paint_rgba normal mark spans whole word (" .. kw .. ")")
        check(pw == 42, "paint_rgba memo mark is short bar (" .. pw .. ")")
        -- 短块更厚（3px）：正下方第 21、22 行还有红
        check(span(21) > 0 and span(22) > 0, "paint_rgba memo mark is thicker")
        check(span(11) == 0, "paint_rgba normal mark stays 1px")
        memo_words.plain, memo_n = false, 0
    end

    -- 词库没挂（core_votes 缺失）→ 整页不标，不崩
    local nocore = WM.new({
        api = { has_word = function() return true end },
        rd = fake_rd,
        get_reader = function() return { doc = {}, is_txt = false } end,
        get_settings = function() return { underline = "core" } end,
    })
    check(nocore:marks(3, "sig") == nil, "word_mark core without vocab draws nothing")

    mode = "off"
    check(wm:marks(3, "sig:off") == nil, "word_mark off draws nothing")

    mode = "hit"
    check(wm:marks(9, "sig:9") == nil, "word_mark empty page is nil")

    local txt = WM.new({
        api = fake_api, rd = fake_rd,
        get_reader = function() return { doc = {}, is_txt = true } end,
        get_settings = function() return { underline = "hit" } end,
    })
    check(txt:marks(3, "sig") == nil, "word_mark skips txt docs")

    -- 难度下限（settings.min_level）：太简单的词不标。
    -- 假词库：known 难度 5.4（算法）、plain 难度 3.0（初中课本词）
    check(WM.level_name(4.5) == "高中", "word_mark level name high school")
    check(WM.level_name(0) == "不限", "word_mark level name unlimited")
    check(#WM.LEVEL_ORDER == 4 and WM.LEVEL_DEFAULT == 4.5, "word_mark level defaults")
    -- 四档口径：小学 / 高中 / 大学 / 专业
    check(WM.level_name(1.0) == "小学" and WM.level_name(4.5) == "高中"
        and WM.level_name(6.0) == "大学" and WM.level_name(7.8) == "专业",
        "word_mark level names are the four bands")
    do
        local lv = { known = 5.4, plain = 3.0, easy = 2.0 }
        local fapi = {
            has_word = function(w, min_votes, min_level)
                local v = votes[w]
                if not v then return false end
                if min_votes and min_votes > 0 and v < min_votes then return false end
                local l = lv[w]
                if min_level and min_level > 0 and l and l < min_level then return false end
                return true
            end,
            core_votes = function() return 1 end,
        }
        local st = { underline = "hit", min_level = 4.5 }
        local lvwm = WM.new({
            api = fapi, rd = fake_rd,
            get_reader = function() return { doc = {}, is_txt = false } end,
            get_settings = function() return st end,
            memo = false,
        })
        check(math.abs(lvwm:min_level() - 4.5) < 1e-9, "word_mark min_level from settings")
        local ml = lvwm:marks(3, "sig:lv") or {}
        local x0 = {}
        for _, x in ipairs(ml) do x0[#x0 + 1] = x.x0 end
        -- plain(3.0) 低于 4.5 被挡掉，只剩 known(5.4)
        check(#ml == 1 and x0[1] == 1, "word_mark drops words below min_level (" .. #ml .. ")")
        -- 下限放宽到 0 → 两个都标
        st.min_level = 0
        local ml0 = lvwm:marks(3, "sig:lv0") or {}
        check(#ml0 == 2, "word_mark min_level=0 keeps all (" .. #ml0 .. ")")
        -- 非法值夹回默认（高中）
        st.min_level = 99
        check(math.abs(lvwm:min_level() - 10) < 1e-9, "word_mark min_level clamps high")
        st.min_level = -3
        check(lvwm:min_level() == 0, "word_mark min_level clamps low")
        st.min_level = "abc"
        check(math.abs(lvwm:min_level() - WM.LEVEL_DEFAULT) < 1e-9,
            "word_mark min_level falls back to default")
        -- 生词模式不受难度下限影响（标的是词库外的词）
        st.min_level, st.underline = 9.0, "new"
        local mn = lvwm:marks(3, "sig:lvnew") or {}
        local unk = 0
        for _, x in ipairs(mn) do if x.x0 == 9 then unk = unk + 1 end end
        check(unk == 1, "word_mark new mode ignores min_level (" .. unk .. ")")
    end
end

print(string.format("[unit] %d ok, %d fail", ok, fail))
os.exit(fail == 0 and 0 or 1)
