-- tools/vocab_import.lua — 词表导入器 CLI：xlsx / txt → TSV
--
-- 词表来源（个人自用，无 LICENSE，禁止打进 dist 发布包）：
--   https://github.com/lilinji/English
--
-- 用法：
--   luajit tools/vocab_import.lua <input.xlsx|input.txt> [-o out.tsv] [--limit N]
--   luajit tools/vocab_import.lua --all <词表根目录> [-o <输出根目录>] [--force]
--
-- 输出（TSV，4 列，UTF-8）：word \t phonetic \t definition \t pos
-- 核心实现在 lua/core/vocab_import.lua（可 require 复用）。

package.path = "./lua/?.lua;./lua/?/init.lua;./?.lua;" .. package.path

local V = require("core.vocab_import")

local import_xlsx, import_txt = V.import_xlsx, V.import_txt
local deck_name, default_out_dir = V.deck_name, V.default_out_dir
local write_tsv, err = V.write_tsv, V.err

-- ---------------------------------------------------------------- 单文件

local function one(input, out, limit)
    if input:lower():match("%.xls$") then
        err("%s 是旧版 .xls（BIFF 二进制），本机无 soffice 无法解析。", input)
        err("请在 Excel/WPS 里另存为 .xlsx 后重试。")
        return 1
    end

    local items, info
    local ok, e1 = pcall(function()
        if input:lower():match("%.xlsx$") then
            items, info = import_xlsx(input, { limit = limit })
        else
            items, info = import_txt(input, { limit = limit })
        end
    end)
    if not ok then err("导入失败: %s", tostring(e1)); return 1 end

    if #items == 0 then
        err("没有解析出任何词条（共 %d 行）", info.rows); return 1
    end

    out = out or (default_out_dir() .. "/" .. deck_name(input) .. ".tsv")
    write_tsv(out, items)

    local m = info.mapped or {}
    print(string.format(
        "OK  %s\n    词条 %d  (合并重复 %d, 跳过 %d)\n    表头 word=%s phon=%s def=%s%s\n    工作表 %s  sharedStrings=%d\n    输出 %s",
        input, #items, info.dup, info.skipped,
        tostring(m.word), tostring(m.phon), tostring(m.def),
        m.guessed and " (按内容推断)" or "", info.sheet, info.shared, out))
    return 0
end

-- ---------------------------------------------------------------- 批量

-- 递归收集目录下所有 xlsx/txt（保持相对路径）
local function collect(root)
    local out, xls = {}, {}
    local walk
    walk = function(dir)
        local p = io.popen(string.format("ls -1A '%s' 2>/dev/null", dir))
        if not p then return end
        for name in p:lines() do
            local full = dir .. "/" .. name
            local t = io.popen(string.format("test -d '%s' && echo d || echo f", full))
            local kind = t and t:read("*l") or "f"
            if t then t:close() end
            if kind == "d" then
                if name:sub(1, 1) ~= "." then walk(full) end
            elseif name:lower():match("%.xlsx$") or name:lower():match("%.txt$") then
                out[#out + 1] = full
            elseif name:lower():match("%.xls$") then
                -- 旧版 BIFF，本期不支持：记下来单独报，绝不交给 txt 解析器（会出乱码）
                xls[#xls + 1] = full
            end
        end
        p:close()
    end
    walk(root)
    table.sort(out)
    table.sort(xls)
    return out, xls
end

local function mtime(path)
    local p = io.popen(string.format("stat -c %%Y '%s' 2>/dev/null", path))
    local v = p and tonumber(p:read("*l") or "") or nil
    if p then p:close() end
    return v or 0
end

local function mkdirp(path)
    os.execute(string.format("mkdir -p '%s'", path))
end

local function all(root, out_root, force)
    root = root:gsub("/+$", "")
    out_root = out_root or (default_out_dir() .. "/all")
    local files, xls = collect(root)
    if #files == 0 and #xls == 0 then err("%s 下没有 xlsx/txt", root); return 1 end

    local okn, skipn, failn = 0, 0, 0
    local total_words = 0
    local manifest = {}
    local failures = {}

    for i, input in ipairs(files) do
        -- 科目 = 相对 root 的上级目录（保留层级）
        local rel = input:sub(#root + 2)
        local sub = rel:match("^(.*)/[^/]+$") or ""
        local outdir = out_root .. (sub ~= "" and ("/" .. sub) or "")
        local out = outdir .. "/" .. deck_name(input) .. ".tsv"

        local need = force
        if not need then
            local so, do_ = mtime(input), mtime(out)
            need = (do_ == 0) or (so > do_)
        end

        if need then
            mkdirp(outdir)
            local items, info
            local ok, e1 = pcall(function()
                if input:lower():match("%.xlsx$") then
                    items, info = import_xlsx(input, {})
                else
                    items, info = import_txt(input, {})
                end
            end)
            if ok and items and #items > 0 then
                local wok, werr = pcall(write_tsv, out, items)
                if wok then
                    okn = okn + 1
                    total_words = total_words + #items
                    manifest[#manifest + 1] = string.format("%s\t%d\t%d",
                        out:sub(#out_root + 2), #items, info.rows or 0)
                else
                    failn = failn + 1
                    failures[#failures + 1] = { rel, tostring(werr) }
                end
            elseif ok then
                failn = failn + 1
                failures[#failures + 1] = { rel, "无词条" }
            else
                failn = failn + 1
                failures[#failures + 1] = { rel, tostring(e1) }
            end
        else
            skipn = skipn + 1
            local n = tonumber(io.popen(string.format("wc -l < '%s'", out)):read("*l") or 0) or 0
            total_words = total_words + n
            manifest[#manifest + 1] = string.format("%s\t%d\t-", out:sub(#out_root + 2), n)
        end

        if i % 50 == 0 then
            io.stderr:write(string.format("  ... %d/%d  转 %d 跳 %d 失败 %d\n",
                i, #files, okn, skipn, failn))
        end
    end

    -- manifest：相对路径 \t 词条数 \t 原始行数
    mkdirp(out_root)
    local mf = io.open(out_root .. "/INDEX.tsv", "wb")
    if mf then
        mf:write("file\twords\trows\n")
        for _, line in ipairs(manifest) do mf:write(line, "\n") end
        mf:close()
    end

    print(string.format("\n批量完成：共 %d 份，新转 %d，跳过 %d，失败 %d，累计词条 %d",
        #files + #xls, okn, skipn, failn, total_words))
    if #xls > 0 then
        print(string.format("\n旧版 .xls 未转换 %d 份（BIFF 二进制，需另存 .xlsx）：", #xls))
        for _, f in ipairs(xls) do print("  " .. f:sub(#root + 2)) end
    end
    print("输出根目录: " .. out_root)
    print("索引: " .. out_root .. "/INDEX.tsv")
    if failn > 0 then
        print("\n失败清单：")
        for _, f in ipairs(failures) do
            print(string.format("  %s — %s", f[1], (f[2] or ""):gsub("\n", " ")))
        end
    end
    return failn > 0 and 3 or 0
end

-- ---------------------------------------------------------------- 入口

local function main(argv)
    local input, out, limit, force, root
    local i = 1
    while i <= #argv do
        local a = argv[i]
        if a == "-o" or a == "--out" then
            i = i + 1; out = argv[i]
        elseif a == "--limit" then
            i = i + 1; limit = tonumber(argv[i])
        elseif a == "--all" then
            i = i + 1; root = argv[i]
        elseif a == "--force" then
            force = true
        elseif a == "-h" or a == "--help" then
            print("用法:\n  luajit tools/vocab_import.lua <input.xlsx|input.txt> [-o out.tsv] [--limit N]\n  luajit tools/vocab_import.lua --all <词表根目录> [-o <输出根目录>] [--force]")
            return 0
        elseif a:match("^%-") then
            err("未知参数 %s", a); return 2
        else
            input = input or a
        end
        i = i + 1
    end

    if root or input == "--all" then
        if not root then err("--all 需要目录参数"); return 2 end
        return all(root, out, force)
    end
    if not input then err("缺少输入文件"); return 2 end
    return one(input, out, limit)
end

os.exit(main({ ... }))
