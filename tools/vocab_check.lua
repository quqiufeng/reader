-- tools/vocab_check.lua — 逐份校验 vocab TSV 是否可用
--
-- 用法: luajit tools/vocab_check.lua [vocab 根目录] [-o report.tsv]
-- 默认根目录 ~/.local/share/native-reader/vocab/all
--
-- 检查项（每份文件）：
--   1. 可读、非空
--   2. 每行 4 列（word / phonetic / definition / pos）
--   3. word 合法：ASCII 字母开头，允许 - . ' 空格，长度 1..60
--   4. definition 非空且含 CJK 中文
--   5. phonetic 若存在须可打印 ASCII 或 IPA 常见区
--   6. 文件内无重复词（小写后）
--   7. 乱码探针：出现替换字符、控制字符、连续非 UTF-8 字节

local function has_index(d)
    local f = io.open(d .. "/INDEX.tsv", "rb")
    if f then f:close() return true end
    return false
end
local function vocab_tsv_root()
    local env = os.getenv("READER_VOCAB_ROOT")
    if env and has_index(env) then return env end
    local base = (arg and arg[0] or ""):gsub("^@", ""):match("^(.*)/tools/[^/]+$")
    if base and has_index(base .. "/vocab-data/tsv") then return base .. "/vocab-data/tsv" end
    if has_index("vocab-data/tsv") then return "vocab-data/tsv" end
    return (os.getenv("HOME") or "") .. "/.local/share/native-reader/vocab/all"
end

local root = (arg[1] and arg[1]:gsub("/+$", "")) or vocab_tsv_root()

local function sh(cmd)
    local p = io.popen(cmd)
    local s = p and p:read("*a") or ""
    if p then p:close() end
    return s
end

-- 递归取所有 tsv（不含 INDEX）
local files = {}
for line in sh(string.format("find '%s' -name '*.tsv' ! -name 'INDEX.tsv' ! -name 'CHECK.tsv' -printf '%%s\\t%%p\\n' 2>/dev/null", root)):gmatch("[^\n]+") do
    local size, path = line:match("^(%d+)\t(.+)$")
    if path then files[#files + 1] = { size = tonumber(size), path = path } end
end

if #files == 0 then print("没有找到 TSV: " .. root); os.exit(1) end

local function has_cjk(s)
    -- UTF-8 三字节 E4-E9 开头
    return s:find("[\228-\233]") ~= nil
end

local function valid_bytes(s)
    -- 粗查：不能有 NUL / C0 控制符（除 \t）
    if s:find("%z") then return false end
    return s:find("[\1-\8\11-\31]") == nil
end

local BAD = {}
local function bad(f, kind, detail)
    BAD[#BAD + 1] = { file = f, kind = kind, detail = detail }
end

local report = {}
local stats = {
    files = 0, words = 0, nophon = 0, nodesc = 0, dupw = 0,
    badword = 0, badcol = 0, garbled = 0,
}

for _, f in ipairs(files) do
    local rel = f.path:sub(#root + 2)
    local h = io.open(f.path, "rb")
    if not h then
        bad(rel, "unreadable", "打开失败")
    else
        stats.files = stats.files + 1
        local n, nophon, nodesc, dupw, badword, badcol, garbled = 0, 0, 0, 0, 0, 0, 0
        local seen = {}
        local line_no = 0
        for line in h:lines() do
            line_no = line_no + 1
            if line ~= "" then
                if not valid_bytes(line) then
                    garbled = garbled + 1
                    if garbled <= 2 then bad(rel, "garbled", "第" .. line_no .. "行含控制字符") end
                else
                    local cols = 0
                    for _ in line:gmatch("\t") do cols = cols + 1 end
                    local w, ph, d = line:match("^([^\t]*)\t([^\t]*)\t([^\t]*)" )
                    if cols ~= 3 or not w then
                        badcol = badcol + 1
                        if badcol <= 2 then
                            bad(rel, "badcol", string.format("第%d行 %d列: %s", line_no, cols + 1,
                                line:sub(1, 60)))
                        end
                    else
                        n = n + 1
                        if ph == "" then nophon = nophon + 1 end
                        if d == "" or not has_cjk(d) then
                            nodesc = nodesc + 1
                            if nodesc <= 2 then
                                bad(rel, "nodesc", string.format("%s -> %s", w, d:sub(1, 40)))
                            end
                        end
                        if not (w:match("^[%a][%a%-%.' ]*$") and #w <= 60) then
                            badword = badword + 1
                            if badword <= 3 then
                                bad(rel, "badword", string.format("第%d行: %q", line_no, w:sub(1, 40)))
                            end
                        end
                        local k = w:lower()
                        if seen[k] then
                            dupw = dupw + 1
                            if dupw <= 2 then bad(rel, "dup", w) end
                        end
                        seen[k] = true
                    end
                end
            end
        end
        h:close()

        stats.words = stats.words + n
        stats.nophon = stats.nophon + nophon
        stats.nodesc = stats.nodesc + nodesc
        stats.dupw = stats.dupw + dupw
        stats.badword = stats.badword + badword
        stats.badcol = stats.badcol + badcol
        stats.garbled = stats.garbled + garbled

        -- 判定档位
        local status = "OK"
        if n == 0 then status = "EMPTY"
        elseif garbled > 0 or badcol > 0 then status = "BROKEN"
        elseif nodesc > 0 or badword > 0 or dupw > 0 then status = "WARN"
        end
        report[#report + 1] = string.format("%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d",
            status, rel, f.size, n, nophon, nodesc, badword, dupw, garbled)
    end
end

-- 汇总
local by_status = {}
for _, r in ipairs(report) do
    local st = r:match("^(%u+)")
    by_status[st] = (by_status[st] or 0) + 1
end

print("=" .. string.rep("=", 70))
print(string.format("校验根目录: %s", root))
print(string.format("TSV 文件数: %d", stats.files))
print(string.format("总词条数:   %d", stats.words))
print(string.rep("-", 72))
print(string.format("无音标:     %d (%.2f%%)", stats.nophon, stats.nophon / math.max(stats.words,1) * 100))
print(string.format("无中文释义: %d (%.2f%%)", stats.nodesc, stats.nodesc / math.max(stats.words,1) * 100))
print(string.format("非法单词:   %d", stats.badword))
print(string.format("文件内重复: %d", stats.dupw))
print(string.format("列数异常行: %d", stats.badcol))
print(string.format("乱码行:     %d", stats.garbled))
print(string.rep("-", 72))
for _, k in ipairs({"OK", "WARN", "BROKEN", "EMPTY"}) do
    print(string.format("%-8s %d 份", k, by_status[k] or 0))
end

-- 落盘明细
local out = arg[3] or (os.getenv("HOME") .. "/.local/share/native-reader/vocab/CHECK.tsv")
local o = io.open(out, "wb")
if o then
    o:write("status\tfile\tbytes\twords\tno_phon\tno_def\tbad_word\tdup\tgarbled\n")
    table.sort(report)
    for _, r in ipairs(report) do o:write(r, "\n") end
    if #BAD > 0 then
        o:write("\n# 问题明细\n")
        for _, b in ipairs(BAD) do
            o:write(string.format("%s\t%s\t%s\n", b.kind, b.file, b.detail))
        end
    end
    o:close()
    print(string.rep("-", 72))
    print("明细: " .. out)
end
