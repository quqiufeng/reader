-- lua/core/xls.lua — .xls（BIFF8）读取：CFB 复合文档 + 记录流 → 行文本
--
-- 为什么自己写：本机没有 soffice / xlrd，而 .xls 是 OLE2 复合文档包着
-- BIFF8 记录流，不是 zip+XML，libzip 完全用不上。全用 LuaJIT + FFI
-- 直接读字节，零外部进程、零 Python。
--
-- 只做词表需要的部分（不做公式求值、不还原样式）：
--   CFB：header → FAT/DIFAT → 目录项 → Workbook 流（含 mini stream）
--   BIFF8：BOF/BOUNDSHEET/SST+CONTINUE/LABELSST/LABEL/NUMBER/RK/MULRK/
--          FORMULA+STRING
--
-- 用法：
--   local xls = require("xls")
--   local wb = xls.open(path)          -- { sheets = { {name=, rows=} } }
--   rows[i][col] = "文本"              -- col 从 1 开始，与 xlsx 解析器同形

local ffi = require("ffi")
local bit = require("bit")

local M = {}

-- ---------------------------------------------------------------- 读字节

local function rd16(buf, o) return bit.bor(buf[o], bit.lshift(buf[o + 1], 8)) end
local function rd32(buf, o)
    return bit.bor(buf[o], bit.lshift(buf[o + 1], 8),
                   bit.lshift(buf[o + 2], 16), bit.lshift(buf[o + 3], 24))
end

local function u8char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    return string.char(0xE0 + math.floor(cp / 0x1000),
                       0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

-- UTF-16LE → UTF-8（BIFF8 的 Unicode 串就是这个编码，含代理对）
local function utf16_to_utf8(s)
    local out, i = {}, 1
    local n = #s
    while i + 1 <= n do
        local u = s:byte(i) + s:byte(i + 1) * 256
        i = i + 2
        if u >= 0xD800 and u <= 0xDBFF and i + 1 <= n then
            local lo = s:byte(i) + s:byte(i + 1) * 256
            if lo >= 0xDC00 and lo <= 0xDFFF then
                u = 0x10000 + (u - 0xD800) * 0x400 + (lo - 0xDC00)
                i = i + 2
            end
        end
        out[#out + 1] = u8char(u)
    end
    return table.concat(out)
end

-- “压缩串”：每字节一个码位（实际是 latin1/cp1252），按 U+00XX 转 UTF-8
local function byte_to_utf8(s)
    local out = {}
    for i = 1, #s do
        local b = s:byte(i)
        out[i] = b < 0x80 and string.char(b) or u8char(b)
    end
    return table.concat(out)
end

local function tidy(s)
    s = s:gsub("%z", ""):gsub("[\r\n\t]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
    return s
end

-- ---------------------------------------------------------------- CFB 复合文档
--
-- 布局：512 字节头 → FAT 扇区表 → 目录项（128 字节/项）→ 各流的数据扇区。
-- 小于 4096 字节的流放在 root 的 mini stream 里（64 字节小扇区）。

-- bit.* 返回有符号 int32，0xFFFFFFFE 等要写成 -2/-1/-3/-4
local ENDCHAIN, FREESECT = -2, -1

local function cfb_open(data)
    local n = #data
    if n < 512 then return nil, "文件太短" end
    local buf = ffi.cast("const uint8_t *", data)
    if rd32(buf, 0) ~= 0xE011CFD0 - 2^32 or rd32(buf, 4) ~= 0xE11AB1A1 - 2^32 then
        return nil, "不是 CFB/OLE2 复合文档"
    end

    local ssz  = bit.lshift(1, rd16(buf, 0x1E))   -- 通常是 512
    local mssz = bit.lshift(1, rd16(buf, 0x20))   -- 通常是 64
    if ssz < 128 or ssz > 65536 then return nil, "扇区大小异常: " .. ssz end
    local nsect = math.floor((n - ssz) / ssz)

    local function sec(sid) return (sid + 1) * ssz end

    -- DIFAT：头部内嵌 109 项，余下在 DIFAT 扇区链里
    local difat = {}
    for i = 0, 108 do
        local s = rd32(buf, 0x4C + i * 4)
        if s ~= FREESECT then difat[#difat + 1] = s end
    end
    local ds, nds = rd32(buf, 0x44), rd32(buf, 0x48)
    local guard = 0
    while nds > 0 and ds ~= ENDCHAIN and ds ~= FREESECT and guard < nds + 8 do
        guard = guard + 1
        local base = sec(ds)
        if base + ssz > n then break end
        local per = math.floor(ssz / 4) - 1
        for i = 0, per - 1 do
            local s = rd32(buf, base + i * 4)
            if s ~= FREESECT then difat[#difat + 1] = s end
        end
        ds = rd32(buf, base + per * 4)
    end

    -- FAT：每个 FAT 扇区装 ssz/4 个扇区链指针，顺序即扇区编号
    local fat = {}
    for _, sid in ipairs(difat) do
        local base = sec(sid)
        if base + ssz <= n then
            for i = 0, math.floor(ssz / 4) - 1 do
                fat[#fat + 1] = rd32(buf, base + i * 4)
            end
        end
    end
    if #fat == 0 then return nil, "FAT 为空" end

    local function chain(start, size)
        local parts, sid, left, g = {}, start, size or math.huge, 0
        while sid ~= ENDCHAIN and sid ~= FREESECT and left > 0 and g <= #fat + 1 do
            g = g + 1
            local base = sec(sid)
            if base + ssz > n then break end
            local take = math.min(ssz, left)
            parts[#parts + 1] = ffi.string(buf + base, take)
            left = left - take
            sid = fat[sid + 1] or ENDCHAIN
        end
        return table.concat(parts)
    end

    -- 目录项
    local dir_raw = chain(rd32(buf, 0x30), nil)
    local entries = {}
    for o = 1, #dir_raw - 127, 128 do
        local typ = dir_raw:byte(o + 66)
        if typ == 1 or typ == 2 or typ == 5 then
            local nl = dir_raw:byte(o + 64) + dir_raw:byte(o + 65) * 256
            local name = ""
            if nl > 2 then name = utf16_to_utf8(dir_raw:sub(o, o + nl - 3)) end
            local db = ffi.cast("const uint8_t *", dir_raw)
            entries[#entries + 1] = {
                name = name,
                type = typ,
                start = rd32(db, o + 115),
                size = rd32(db, o + 119),   -- 低 32 位；词表远小于 4G
            }
        end
    end

    -- root 的流 = mini stream 容器；mini FAT 也走普通 FAT 链
    local root
    for _, e in ipairs(entries) do if e.type == 5 then root = e break end end
    local mini = root and chain(root.start, root.size) or ""
    local minifat = {}
    local mfs = rd32(buf, 0x3C)
    if mfs ~= ENDCHAIN and mfs ~= FREESECT then
        local raw = chain(mfs, rd32(buf, 0x40) * ssz)
        local mb = ffi.cast("const uint8_t *", raw)
        for i = 0, math.floor(#raw / 4) - 1 do minifat[i + 1] = rd32(mb, i * 4) end
    end

    local cutoff = rd32(buf, 0x38)   -- 通常 4096
    local function read_stream(e)
        if not e then return nil end
        if e.size == 0 then return "" end
        if e.size < cutoff then
            local parts, sid, left, g = {}, e.start, e.size, 0
            while sid ~= ENDCHAIN and sid ~= FREESECT and left > 0 and g <= #minifat + 1 do
                g = g + 1
                local base = sid * mssz
                if base >= #mini then break end
                local take = math.min(mssz, left, #mini - base)
                parts[#parts + 1] = mini:sub(base + 1, base + take)
                left = left - take
                sid = minifat[sid + 1] or ENDCHAIN
            end
            return table.concat(parts)
        end
        return chain(e.start, e.size)
    end

    return {
        entries = entries,
        read = read_stream,
        find = function(self, name)
            for _, e in ipairs(self.entries) do
                if e.type == 2 and e.name == name then return e end
            end
            return nil
        end,
    }
end

M.cfb_open = cfb_open

-- ------------------------------------------------------------------- BIFF8
--
-- Workbook 流 = 记录串（类型 u16 + 长度 u16 + 负载）。需要的记录：
--   SST/CONTINUE（共享字符串池）、BOUNDSHEET（工作表位置表）、
--   每张表 BOF..EOF 区间里的 LABELSST / LABEL / RK / MULRK / NUMBER / FORMULA / STRING。

local R = {
    BOF = 0x0809, EOF = 0x000A, CONTINUE = 0x003C, FILEPASS = 0x002F,
    SST = 0x00FC, BOUNDSHEET = 0x0085,
    LABELSST = 0x00FD, LABEL = 0x0204, RSTRING = 0x00D6,
    NUMBER = 0x0203, RK = 0x027E, MULRK = 0x00BD,
    FORMULA = 0x0006, STRING = 0x0207, BOOLERR = 0x0205,
}

local function rk_value(rk)
    local num
    if bit.band(rk, 0x02) ~= 0 then
        num = bit.arshift(rk, 2)              -- 有符号 30 位整数
    else
        local hi = bit.band(rk, 0xFFFFFFFC)   -- 低 34 位为 0，拼 double 高 32 位
        local t = ffi.new("uint8_t[8]")
        t[4] = bit.band(hi, 0xFF)
        t[5] = bit.band(bit.rshift(hi, 8), 0xFF)
        t[6] = bit.band(bit.rshift(hi, 16), 0xFF)
        t[7] = bit.band(bit.rshift(hi, 24), 0xFF)
        num = ffi.cast("double *", t)[0]
    end
    if bit.band(rk, 0x01) ~= 0 then num = num / 100 end   -- fX100
    return num
end

-- 数字转文本：整数去掉 .0
local function num_text(v)
    if v ~= v or v == math.huge or v == -math.huge then return "" end
    if v == math.floor(v) and math.abs(v) < 1e15 then return string.format("%d", v) end
    return string.format("%.15g", v)
end

-- SST 跨 CONTINUE 读取：字符跨段时，段首多一个「是否 16 位」标志字节
local function sst_reader(segs)
    local si, pos, cur = 1, 1, segs[1] or ""
    local enc16 = true
    local function avail() return #cur - pos + 1 end
    local function next_seg(for_chars)
        si = si + 1
        cur = segs[si]
        if not cur then return false end
        pos = 1
        if for_chars then
            enc16 = bit.band(cur:byte(1) or 0, 1) == 1
            pos = 2
        end
        return true
    end
    local function u8()
        if avail() <= 0 and not next_seg(false) then return 0 end
        local b = cur:byte(pos); pos = pos + 1; return b
    end
    local function u16() local lo = u8(); return lo + u8() * 256 end
    local function u32() local a, b = u16(), u16(); return a + b * 65536 end
    local function skip(n)
        while n > 0 do
            if avail() <= 0 and not next_seg(false) then return end
            local take = math.min(n, avail())
            pos = pos + take; n = n - take
        end
    end
    local function chars(cch, high)
        enc16 = high
        local out, total = {}, 0
        while total < cch do
            if avail() <= 0 or (enc16 and avail() < 2) then
                if not next_seg(true) then break end
            end
            local take = cch - total
            if enc16 then
                take = math.min(take, math.floor(avail() / 2))
                if take > 0 then
                    out[#out + 1] = utf16_to_utf8(cur:sub(pos, pos + take * 2 - 1))
                    pos = pos + take * 2
                end
            else
                take = math.min(take, avail())
                if take > 0 then
                    out[#out + 1] = cur:sub(pos, pos + take - 1)
                    pos = pos + take
                end
            end
            total = total + take
        end
        return table.concat(out)
    end
    -- XLUnicodeRichExtendedString
    local function xl_string(cch_is_u16)
        local cch = cch_is_u16 and u16() or u8()
        local grbit = u8()
        local high = bit.band(grbit, 0x01) ~= 0
        local cRun = bit.band(grbit, 0x08) ~= 0 and u16() or 0
        local cbExt = bit.band(grbit, 0x04) ~= 0 and u32() or 0
        local s = chars(cch, high)
        if cRun > 0 then skip(cRun * 4) end
        if cbExt > 0 then skip(cbExt) end
        return s
    end
    return { xl_string = xl_string, u8 = u8, u16 = u16, u32 = u32 }
end

-- 遍历记录流：cb(rid, off, len)，off 为负载在 stream 里的 1 基起点
local function scan_records(stream, from, cb)
    local base = from + 1
    local n = #stream
    while base + 3 <= n do
        local rid = stream:byte(base) + stream:byte(base + 1) * 256
        local len = stream:byte(base + 2) + stream:byte(base + 3) * 256
        local off = base + 4
        if off + len - 1 > n then break end
        if cb(rid, off, len) == false then return end
        base = off + len
    end
end

-- 收集 SST：SST 记录 + 紧随其后的 CONTINUE 拼成段列表
local function read_sst(stream, starts)
    local segs = {}
    for _, s in ipairs(starts) do segs[#segs + 1] = s end
    local rd = sst_reader(segs)
    rd.u32()                                  -- cstTotal
    local unique = rd.u32()
    local out = {}
    for i = 1, unique do out[i] = tidy(rd.xl_string(true)) end
    return out
end

-- 工作表内联字符串（LABEL/RSTRING/STRING 用，cch 为 u16；短名用 u8）
local function inline_string(s, off, cch_is_u16)
    local i = off
    local cch
    if cch_is_u16 then
        cch = s:byte(i) + s:byte(i + 1) * 256; i = i + 2
    else
        cch = s:byte(i) or 0; i = i + 1
    end
    local grbit = s:byte(i) or 0; i = i + 1
    if cch <= 0 then return "" end
    if bit.band(grbit, 0x01) ~= 0 then
        return tidy(utf16_to_utf8(s:sub(i, i + cch * 2 - 1)))
    end
    return tidy(byte_to_utf8(s:sub(i, i + cch - 1)))
end

local function f64(s, off)
    local t = ffi.new("uint8_t[8]")
    for k = 0, 7 do t[k] = s:byte(off + k) or 0 end
    return ffi.cast("double *", t)[0]
end

-- 解析一张工作表 → rows（每行 {列号=文本}，列从 1 开始，与 xlsx 同形）
local function parse_sheet(stream, from, shared)
    local rows, rowof = {}, {}
    local p = ffi.cast("const uint8_t *", stream)
    local function w16(o) return rd16(p, o - 1) end
    local function put(r, c, text)
        text = tidy(text)
        if text == "" then return end
        local row = rows[rowof[r]]
        if not row then
            rowof[r] = #rows + 1
            row = {}
            rows[#rows + 1] = row
        end
        if row[c] == nil then row[c] = text end
    end

    local pending   -- FORMULA 结果为字符串时，等紧随的 STRING 记录
    scan_records(stream, from, function(rid, off, len)
        if rid == R.EOF then return false end
        if rid == R.LABELSST then
            local isst = rd32(p, off + 5)
            put(w16(off), w16(off + 2) + 1, shared[isst + 1] or "")
        elseif rid == R.LABEL or rid == R.RSTRING then
            put(w16(off), w16(off + 2) + 1, inline_string(stream, off + 6, true))
        elseif rid == R.NUMBER then
            put(w16(off), w16(off + 2) + 1, num_text(f64(stream, off + 6)))
        elseif rid == R.RK then
            put(w16(off), w16(off + 2) + 1, num_text(rk_value(rd32(p, off + 5))))
        elseif rid == R.MULRK then
            local r, c0 = w16(off), w16(off + 2)
            local pairs = math.floor((len - 6) / 6)
            for k = 0, pairs - 1 do
                put(r, c0 + k + 1, num_text(rk_value(rd32(p, off + 4 + k * 6 + 2))))
            end
        elseif rid == R.BOOLERR then
            local v, e = stream:byte(off + 6) or 0, stream:byte(off + 7) or 0
            if e == 0 then put(w16(off), w16(off + 2) + 1, v ~= 0 and "TRUE" or "FALSE") end
        elseif rid == R.FORMULA then
            local r, c = w16(off), w16(off + 2)
            if stream:byte(off + 12) == 0xFF and stream:byte(off + 13) == 0xFF then
                local kind = stream:byte(off + 6) or 0
                if kind == 0 then
                    pending = { r = r, c = c + 1 }
                elseif kind == 1 then
                    put(r, c, (stream:byte(off + 8) or 0) ~= 0 and "TRUE" or "FALSE")
                end
            else
                put(r, c, num_text(f64(stream, off + 6)))
            end
        elseif rid == R.STRING and pending then
            put(pending.r, pending.c, inline_string(stream, off, true))
            pending = nil
        else
            pending = nil
        end
    end)
    return rows
end

-- 打开 xls（BIFF8）→ { {name=, type=, rows={...}}, ... }
function M.read_sheets(data)
    local cfb, err = cfb_open(data)
    if not cfb then return nil, err end
    local wb = cfb:find("Workbook") or cfb:find("Book")
    if not wb then return nil, "CFB 里没有 Workbook 流" end
    local s, used = cfb.read(wb), wb.name
    if not s or #s < 8 then return nil, "Workbook 流为空" end
    local bof = s:byte(1) + s:byte(2) * 256
    if bof ~= R.BOF then return nil, "Workbook 流不以 BOF 开头" end
    local ver = s:byte(5) + s:byte(6) * 256
    if ver ~= 0x0600 then
        return nil, string.format("不是 BIFF8（版本 0x%04X），暂不支持", ver)
    end

    -- 全局区一趟：SST（含 CONTINUE）与 BOUNDSHEET
    local shared, sheets, cur_sst = {}, {}, nil
    -- 一旦离开「SST/CONTINUE」就连着解析，别等最后一趟（EOF 会把段清掉）
    local function flush()
        if cur_sst then
            shared = read_sst(s, cur_sst)
            cur_sst = nil
        end
    end
    scan_records(s, 0, function(rid, off, len)
        if rid == R.SST then
            flush()
            cur_sst = { s:sub(off, off + len - 1) }
            return
        elseif rid == R.CONTINUE and cur_sst then
            cur_sst[#cur_sst + 1] = s:sub(off, off + len - 1)
            return
        end
        flush()
        if rid == R.FILEPASS then
            err = "工作簿已加密（FILEPASS）"
            return false
        elseif rid == R.BOUNDSHEET then
            local pos = s:byte(off) + s:byte(off + 1) * 256
                      + s:byte(off + 2) * 65536 + s:byte(off + 3) * 16777216
            sheets[#sheets + 1] = {
                pos = pos, visible = (s:byte(off + 4) or 0) == 0,
                type = s:byte(off + 5) or 0,
                name = inline_string(s, off + 6, false),
            }
        elseif rid == R.EOF then
            return false
        end
    end)
    flush()
    if err then return nil, err end
    if #sheets == 0 then return nil, "没有工作表" end

    local out = {}
    for _, sh in ipairs(sheets) do
        out[#out + 1] = {
            name = sh.name ~= "" and sh.name or ("Sheet" .. #out + 1),
            visible = sh.visible,
            type = sh.type,
            rows = sh.type == 0 and parse_sheet(s, sh.pos, shared) or {},
        }
    end
    return out, { stream = used, size = #s, strings = #shared, sheets = #sheets }
end

function M.open(path)
    local f = io.open(path, "rb")
    if not f then return nil, "打不开文件: " .. path end
    local data = f:read("*a")
    f:close()
    return M.read_sheets(data)
end

-- 嗅探：CFB → "xls"，zip(PK) → "xlsx"
function M.kind(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local head = f:read(8) or ""
    f:close()
    if head:sub(1, 4) == "\208\207\17\224" then return "xls" end
    if head:sub(1, 2) == "PK" then return "xlsx" end
    return nil
end

return M
