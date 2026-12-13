-- lua/core/vocab_import.lua — 词表导入器：xlsx / txt → TSV
--
-- 词表来源（个人自用，无 LICENSE，禁止打进 dist 发布包）：
--   https://github.com/lilinji/English
--
-- 用法：
--   luajit tools/vocab_import.lua <input.xlsx|input.txt> [-o out.tsv] [--limit N]
--
-- 输出（TSV，4 列，UTF-8）：
--   word \t phonetic \t definition \t pos
--
-- 要点（依据 218 份真实样本统计）：
--   * 97% 的 xlsx 没有 sharedStrings.xml，单元格是 t="inlineStr"
--     少数用 t="s" 索引字符串池 —— 两条路都要走
--   * 中文与音标以数字实体出现（&#21333;&#35789;），必须先解码
--   * 列序不固定：常见「单词/英音/美音/释义」四列（英音+美音两列音标），
--     也有「单词/音标/释义/例句」—— 一律按表头文字定位，不按列号
--   * 表头认不出时退回启发式：英文词列 + [..]/..// 音标列 + 最长中文列

local ffi = require("ffi")

ffi.cdef[[
typedef struct zip zip_t;
typedef struct zip_file zip_file_t;
zip_t      *zip_open(const char *path, int flags, int *errp);
int         zip_close(zip_t *);
long        zip_get_num_entries(zip_t *, unsigned long flags);
const char *zip_get_name(zip_t *, unsigned long idx, unsigned long flags);
zip_file_t *zip_fopen(zip_t *, const char *fname, int flags);
long long   zip_fread(zip_file_t *, void *buf, unsigned long long n);
int         zip_fclose(zip_file_t *);
]]
local lib = ffi.load("zip")

-- ---------------------------------------------------------------- 基础工具

local function u8char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000),
                           0x80 + math.floor(cp / 0x40) % 0x40,
                           0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000),
                       0x80 + math.floor(cp / 0x1000) % 0x40,
                       0x80 + math.floor(cp / 0x40) % 0x40,
                       0x80 + cp % 0x40)
end

local NAMED = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " " }

-- XML/HTML 实体解码：&#21333; / &#x5355; / &amp;
local function decode(s)
    if not s:find("&", 1, true) then return s end
    s = s:gsub("&#[xX](%x+);", function(h) return u8char(tonumber(h, 16)) end)
    s = s:gsub("&#(%d+);", function(d) return u8char(tonumber(d)) end)
    s = s:gsub("&(%a+);", function(n) return NAMED[n] or ("&" .. n .. ";") end)
    return s
end

-- 去掉零宽字符、全角空格、连续空白
local function tidy(s)
    s = s:gsub("\226\128\139", ""):gsub("\226\128\140", ""):gsub("\194\160", " ")
    s = s:gsub("[\r\n\t]+", " ")
    s = s:gsub("%s+", " ")
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

local function err(msg, ...)
    io.stderr:write("vocab_import: " .. string.format(msg, ...) .. "\n")
end

-- ---------------------------------------------------------------- zip 读取

local function open_zip(path)
    local e = ffi.new("int[1]")
    local z = lib.zip_open(path, 0, e)
    if z == nil then error(string.format("zip_open 失败 (%d): %s", e[0], path)) end
    return z
end

local function entry_names(z)
    local names, n = {}, tonumber(lib.zip_get_num_entries(z, 0))
    for i = 0, n - 1 do
        local p = lib.zip_get_name(z, i, 0)
        if p ~= nil then names[#names + 1] = ffi.string(p) end
    end
    return names
end

local function read_entry(z, name)
    local f = lib.zip_fopen(z, name, 0)
    if f == nil then return nil end
    local buf, out = ffi.new("char[1<<16]"), {}
    while true do
        local r = tonumber(lib.zip_fread(f, buf, 65536))
        if r <= 0 then break end
        out[#out + 1] = ffi.string(buf, r)
    end
    lib.zip_fclose(f)
    return table.concat(out)
end

-- ---------------------------------------------------------------- xlsx 解析

-- 单元格文本：inlineStr（主流）/ sharedStrings 索引 / 直写值
local function cell_text(inner, kind, shared)
    if kind == "inlineStr" then
        local parts = {}
        for t in inner:gmatch("<t[^>]*>(.-)</t>") do parts[#parts + 1] = t end
        return decode(table.concat(parts))
    end
    local v = inner:match("<v[^>]*>(.-)</v>")
    if v == nil then
        -- 富文本 / 公式结果
        local parts = {}
        for t in inner:gmatch("<t[^>]*>(.-)</t>") do parts[#parts + 1] = t end
        return decode(table.concat(parts))
    end
    if kind == "s" then
        local idx = tonumber(v)
        if idx == nil then return "" end
        return shared[idx + 1] or ""
    end
    return decode(v)
end

local function col_index(letters)
    local n = 0
    for i = 1, #letters do
        n = n * 26 + (letters:byte(i) - 64)
    end
    return n
end

-- 解析首个工作表 → rows（每行是 {列号=文本}），最多 max_rows 行
local function parse_sheet(xml, shared, max_rows)
    local rows = {}
    for body in xml:gmatch("<row[^>]*>(.-)</row>") do
        local row, nonempty = {}, false
        for attrs, inner in body:gmatch("<c%s+([^>]-)/?>(.-)</c>") do
            local ref = attrs:match('r="([A-Z]+)%d+"')
            if ref then
                local kind = attrs:match('t="([^"]+)"')
                local txt = tidy(cell_text(inner, kind, shared))
                if txt ~= "" then
                    row[col_index(ref)] = txt
                    nonempty = true
                end
            end
        end
        -- 自闭合空单元格不影响内容，忽略
        if nonempty then
            rows[#rows + 1] = row
            if max_rows and #rows >= max_rows then break end
        end
    end
    return rows
end

local function load_shared(z, names)
    if not names["xl/sharedStrings.xml"] then return {} end
    local xml = read_entry(z, "xl/sharedStrings.xml") or ""
    local out = {}
    for si in xml:gmatch("<si>(.-)</si>") do
        local parts = {}
        for t in si:gmatch("<t[^>]*>(.-)</t>") do parts[#parts + 1] = t end
        out[#out + 1] = decode(table.concat(parts))
    end
    return out
end

-- 第一个工作表（按 workbook.xml 的 sheet 顺序；失败则 sheet1.xml）
local function pick_sheet(xml, names)
    local rel = xml:match('<sheet[^>]-r:id="rId(%d+)"')
    if rel then
        local target = names["xl/worksheets/sheet" .. rel .. ".xml"]
        if target then return "xl/worksheets/sheet" .. rel .. ".xml" end
    end
    if names["xl/worksheets/sheet1.xml"] then return "xl/worksheets/sheet1.xml" end
    local sheets = {}
    for n in pairs(names) do
        if n:match("^xl/worksheets/sheet%d+%.xml$") then sheets[#sheets + 1] = n end
    end
    table.sort(sheets)
    return sheets[1]
end

-- ---------------------------------------------------------------- 表头识别

local HEAD_WORD = { "单词", "词", "词汇", "英文", "英语单词", "单词/词组", "word", "words" }
local HEAD_PHON = { "音标", "英音", "英式音标", "英式发音", "pron", "phonetic", "phonetics",
                    "ipa", "发音" }
local HEAD_US   = { "美音", "美式音标", "美式发音" }
local HEAD_DEF  = { "释义", "词义", "含义", "中文", "中文释义", "解释", "意思",
                    "definition", "meaning", "meaning/释义" }
local HEAD_SENT = { "例句", "example", "sentence" }

local function norm_header(s)
    s = tidy(s or ""):lower()
    s = s:gsub("[%s:：%(%)]", "")
    return s
end

local function match_header(row)
    local map = {}
    for col, txt in pairs(row) do
        local h = norm_header(txt)
        local function hit(list)
            for _, k in ipairs(list) do
                k = norm_header(k)
                if h == k then return true end
            end
            return false
        end
        if hit(HEAD_WORD) and not map.word then map.word = col
        elseif hit(HEAD_US) and not map.phon_us then map.phon_us = col
        elseif hit(HEAD_PHON) and not map.phon then map.phon = col
        elseif hit(HEAD_DEF) and not map.def then map.def = col
        elseif hit(HEAD_SENT) and not map.sent then map.sent = col
        end
    end
    if map.word and map.def then return map end
    return nil
end

-- 表头认不出时的启发式：英文词 / [..] 音标 / 长中文
local function guess_columns(rows)
    local score = {}
    local sample = math.min(#rows, 30)
    for i = 1, sample do
        for col, txt in pairs(rows[i]) do
            score[col] = score[col] or { word = 0, phon = 0, han = 0, len = 0 }
            local s = score[col]
            if txt:match("^[%a][%a%s%-'%.]*$") and #txt <= 24 then s.word = s.word + 1 end
            if txt:match("^[%[/]") then s.phon = s.phon + 1 end
            if txt:find("[\228-\233][\128-\191][\128-\191]") then s.han = s.han + 1 end
            s.len = s.len + #txt
        end
    end
    local best_w, best_p, best_d
    for col, s in pairs(score) do
        if s.word >= sample * 0.7 then
            if not best_w or col < best_w then best_w = col end
        end
        if s.phon >= sample * 0.5 then
            if not best_p or col < best_p then best_p = col end
        end
        if s.han >= sample * 0.5 then
            if not best_d or (score[best_d] and s.len > score[best_d].len) or col < best_d then
                best_d = col
            end
        end
    end
    if best_w and best_d then
        return { word = best_w, phon = best_p, def = best_d, guessed = true }
    end
    return nil
end

-- ---------------------------------------------------------------- 归一化

local POS_SET = {
    n = 1, v = 1, vt = 1, vi = 1, adj = 1, adv = 1, prep = 1, conj = 1, pron = 1,
    art = 1, num = 1, int = 1, aux = 1, abbr = 1, pl = 1, a = 1,
}

local function pick_pos(def)
    local p = def:match("^(%a+)%.%s")
    if p and POS_SET[p:lower()] then return p:lower() end
    return ""
end

local function clean_word(w)
    w = tidy(w)
    w = w:gsub("^%d+[%.、%)]%s*", "")        -- 行首序号
    w = w:gsub("%s*%(%d+%)$", "")             -- 词尾 (1)
    w = w:gsub("^[%*%-%s]+", ""):gsub("[%*%s]+$", "")
    return w
end

local function clean_phon(p)
    if not p or p == "" then return "" end
    p = tidy(p):gsub("^%s*[%[/]?", ""):gsub("[%]/]?%s*$", "")
    if p == "" then return "" end
    return "/" .. p .. "/"
end

local function is_word(w)
    if #w < 1 or #w > 48 then return false end
    if not w:match("^[%a]") then return false end
    return w:match("^[%a%s%-'%.]+$") ~= nil
end

-- ---------------------------------------------------------------- 主流程

-- 行 → 条目：先认表头，认不出按内容推断（xlsx 与 xls 共用）
local function rows_to_items(rows, opts)
    local map = match_header(rows[1])
    local start = 2
    if not map then
        map = guess_columns(rows)
        if not map then
            return nil, { err = "无法定位列：表头既非「单词/释义」也无法按内容推断，请人工确认" }
        end
        start = 1
        err("警告：表头未识别，按内容推断列 word=%d def=%d phon=%s",
            map.word, map.def, tostring(map.phon))
    end

    local out, seen, dup, skipped = {}, {}, 0, 0
    for i = start, #rows do
        local r = rows[i]
        local w = clean_word(r[map.word] or "")
        local d = tidy(r[map.def] or "")
        if is_word(w) and d ~= "" then
            local key = w:lower()
            if seen[key] then
                local prev = seen[key]
                if not prev.def:find(d, 1, true) then
                    prev.def = prev.def .. "；" .. d
                end
                if prev.phon == "" and map.phon then
                    prev.phon = clean_phon(r[map.phon])
                end
                dup = dup + 1
            else
                local item = {
                    word = w,
                    key = key,
                    phon = map.phon and clean_phon(r[map.phon]) or "",
                    def = d,
                    pos = pick_pos(d),
                }
                seen[key] = item
                out[#out + 1] = item
            end
            if opts.limit and #out >= opts.limit then break end
        else
            skipped = skipped + 1
        end
    end
    return out, { rows = #rows, mapped = map, dup = dup, skipped = skipped }
end

local function import_xlsx(path, opts)
    local z = open_zip(path)
    local list = entry_names(z)
    local names = {}
    for _, n in ipairs(list) do names[n] = true end

    local shared = load_shared(z, names)
    local sheet = pick_sheet(read_entry(z, "xl/workbook.xml") or "", names)
    if not sheet then
        lib.zip_close(z)
        error("xlsx 里找不到工作表（可能不是有效 xlsx）")
    end
    local xml = read_entry(z, sheet)
    lib.zip_close(z)
    if not xml then error("读取工作表失败: " .. sheet) end

    local rows = parse_sheet(xml, shared, opts.limit and opts.limit * 3 or nil)
    if #rows == 0 then error("工作表为空") end

    local items, meta = rows_to_items(rows, opts)
    if not items then error(meta.err) end
    meta.sheet, meta.shared = sheet, #shared
    return items, meta
end

-- 旧版 .xls（BIFF8）：每张非空工作表都过一遍，按词去重合并
local function import_xls(path, opts)
    -- 两种 package.path（./lua/?.lua 或 ./lua/core/?.lua）都能找到
    local ok, xls = pcall(require, "xls")
    if not ok then ok, xls = pcall(require, "core.xls") end
    if not ok then error("缺少 lua/core/xls.lua：无法读 .xls") end
    local sheets, info = xls.open(path)
    if not sheets then error("读取 .xls 失败：" .. tostring(info)) end

    local out, seen = {}, {}
    local meta = { rows = 0, dup = 0, skipped = 0, sheets = {} }
    for _, sh in ipairs(sheets) do
        if #sh.rows > 0 then
            local items, m = rows_to_items(sh.rows, opts)
            if items and #items > 0 then
                meta.sheets[#meta.sheets + 1] = sh.name
                meta.rows = meta.rows + m.rows
                meta.dup = meta.dup + m.dup
                meta.skipped = meta.skipped + m.skipped
                meta.mapped = meta.mapped or m.mapped
                for _, it in ipairs(items) do
                    local prev = seen[it.key]
                    if prev then
                        if not prev.def:find(it.def, 1, true) then
                            prev.def = prev.def .. "；" .. it.def
                        end
                        if prev.phon == "" then prev.phon = it.phon end
                        meta.dup = meta.dup + 1
                    else
                        seen[it.key] = it
                        out[#out + 1] = it
                    end
                end
            end
        end
    end
    if #out == 0 then error("没有解析出词条（工作表为空或列无法定位）") end
    meta.sheet = table.concat(meta.sheets, ",")
    meta.strings = (info and info.strings) or 0
    return out, meta
end

-- ---------------------------------------------------------------- 文本编码

-- 校验是否为合法 UTF-8（遇到非法续字节/超长编码立即判负）
local function u8_valid(s)
    local i, n = 1, #s
    while i <= n do
        local c = s:byte(i)
        if c < 0x80 then
            i = i + 1
        elseif c >= 0xC2 and c <= 0xDF then
            if i + 1 > n or s:byte(i+1) < 0x80 or s:byte(i+1) > 0xBF then return false end
            i = i + 2
        elseif c >= 0xE0 and c <= 0xEF then
            if i + 2 > n then return false end
            local c2, c3 = s:byte(i+1), s:byte(i+2)
            if c2 < 0x80 or c2 > 0xBF or c3 < 0x80 or c3 > 0xBF then return false end
            if c == 0xE0 and c2 < 0xA0 then return false end
            if c == 0xED and c2 > 0x9F then return false end
            i = i + 3
        elseif c >= 0xF0 and c <= 0xF4 then
            if i + 3 > n then return false end
            local c2, c3, c4 = s:byte(i+1), s:byte(i+2), s:byte(i+3)
            if c2 < 0x80 or c2 > 0xBF or c3 < 0x80 or c3 > 0xBF
               or c4 < 0x80 or c4 > 0xBF then return false end
            i = i + 4
        else
            return false
        end
    end
    return true
end

ffi.cdef[[
typedef void *iconv_t;
iconv_t iconv_open(const char *tocode, const char *fromcode);
size_t  iconv(iconv_t cd, char **inbuf, size_t *inbytesleft,
              char **outbuf, size_t *outbytesleft);
int     iconv_close(iconv_t cd);
]]
local libc = ffi.load("c")
local ICONV_FAIL = ffi.cast("size_t", -1)

-- 用 iconv 把 bytes 从 from 编码转到 UTF-8；失败返回 nil
local function iconv_to_utf8(bytes, from)
    local cd = libc.iconv_open("UTF-8", from)
    if cd == nil or cd == ffi.cast("iconv_t", -1) then return nil end
    local n = #bytes
    local inbuf = ffi.new("char[?]", n + 1)
    ffi.copy(inbuf, bytes, n)
    local cap = n * 2 + 64
    local outbuf = ffi.new("char[?]", cap)
    local pin, pout = ffi.new("char*[1]", inbuf), ffi.new("char*[1]", outbuf)
    local il, ol = ffi.new("size_t[1]", n), ffi.new("size_t[1]", cap)
    local rc = libc.iconv(cd, pin, il, pout, ol)
    libc.iconv_close(cd)
    if rc == ICONV_FAIL then return nil, il[0] end
    return ffi.string(outbuf, cap - ol[0])
end

-- 读文本文件并统一成 UTF-8：UTF-8 直通，BOM/UTF-16 剥壳，其余按 GBK/GB18030
local function read_text_utf8(path)
    local h = io.open(path, "rb")
    if not h then error("无法打开: " .. path) end
    local raw = h:read("*a") or ""
    h:close()
    if raw == "" then return "", "empty" end

    -- UTF-8 BOM
    if raw:sub(1, 3) == "\239\187\191" then
        local body = raw:sub(4)
        return u8_valid(body) and body or raw, "utf8-bom"
    end
    -- UTF-16 BOM
    if raw:sub(1, 2) == "\255\254" or raw:sub(1, 2) == "\254\255" then
        local from = raw:sub(1, 2) == "\255\254" and "UTF-16LE" or "UTF-16BE"
        local c = iconv_to_utf8(raw:sub(3), from)
        if c then return c, from end
    end
    if u8_valid(raw) then return raw, "utf8" end

    -- 非 UTF-8：优先 GB18030（GBK 超集），失败退回 GBK
    for _, enc in ipairs({ "GB18030", "GBK", "BIG5" }) do
        local c = iconv_to_utf8(raw, enc)
        if c and u8_valid(c) then return c, enc end
    end
    error("无法识别编码（非 UTF-8/GBK/UTF-16）: " .. path)
end

local function import_txt(path, opts)
    local text, enc = read_text_utf8(path)
    local out, seen, dup, skipped = {}, {}, 0, 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        line = tidy(decode(line))
        if line ~= "" then
            local w, rest = line:match("^([^\t]+)\t(.+)$")
            if not w then w, rest = line:match("^(%S+)%s+(.+)$") end
            w = clean_word(w or "")
            if is_word(w) and rest then
                local key = w:lower()
                if seen[key] then dup = dup + 1
                else
                    local item = {
                        word = w, key = key,
                        phon = clean_phon(rest:match("^([%[/][^%]]*[%]/])")),
                        def = tidy(rest), pos = pick_pos(rest),
                    }
                    seen[key] = item
                    out[#out + 1] = item
                end
            else skipped = skipped + 1 end
        end
        if opts.limit and #out >= opts.limit then break end
    end
    return out, { rows = #out + skipped, sheet = "(text)", shared = 0,
                  dup = dup, skipped = skipped, encoding = enc }
end

local function deck_name(path)
    local base = path:match("([^/]+)$") or "deck"
    base = base:gsub("%.[^.]+$", "")
    base = base:gsub("[%s/\\'\"%(%)]", "")
    return base
end

local function default_out_dir()
    local home = os.getenv("HOME") or "."
    local dir = home .. "/.local/share/native-reader/vocab"
    os.execute(string.format("mkdir -p '%s'", dir))
    return dir
end

local function write_tsv(path, items)
    local tmp = path .. ".tmp"
    local f = assert(io.open(tmp, "wb"))
    for _, it in ipairs(items) do
        f:write(it.word, "\t", it.phon, "\t", it.def, "\t", it.pos, "\n")
    end
    f:close()
    assert(os.rename(tmp, path))
end


-- ---------------------------------------------------------------- 模块导出

return {
    import_file = function(path, opts)
        opts = opts or {}
        if path:lower():match("%.xls$") then
            return import_xls(path, opts)
        elseif path:lower():match("%.xlsx$") then
            return import_xlsx(path, opts)
        end
        return import_txt(path, opts)
    end,
    import_xlsx = import_xlsx,
    import_xls = import_xls,
    rows_to_items = rows_to_items,
    import_txt = import_txt,
    write_tsv = write_tsv,
    deck_name = deck_name,
    default_out_dir = default_out_dir,
    out_dir = default_out_dir,
    err = err,
    tidy = tidy,
    decode = decode,
    is_word = is_word,
    u8_valid = u8_valid,
    read_text_utf8 = read_text_utf8,
}
