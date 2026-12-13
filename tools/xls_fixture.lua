-- 造最小 CFB + BIFF8 工作簿（1 表 / SST 4 串 / 4 个 LABELSST），用于 .xls 解析回归
local function make_xls(path)
    local bit = require("bit")
    local u8  = function(v) return string.char(v % 256) end
    local u16 = function(v) return u8(v % 256) .. u8(math.floor(v / 256) % 256) end
    local u32s= function(v) return u16(bit.band(v, 0xFFFF)) .. u16(bit.band(bit.rshift(v, 16), 0xFFFF)) end
    local rec = function(rid, p) return u16(rid) .. u16(#p) .. p end
    local function utf16le(s)
        local out, i = {}, 1
        while i <= #s do
            local c = s:byte(i); local cp, adv
            if c < 0x80 then cp, adv = c, 1
            elseif c < 0xE0 then cp, adv = bit.band(c,0x1F)*0x40 + bit.band(s:byte(i+1),0x3F), 2
            else cp, adv = bit.band(c,0x0F)*0x1000 + bit.band(s:byte(i+1),0x3F)*0x40 + bit.band(s:byte(i+2),0x3F), 3 end
            out[#out+1] = u16(cp); i = i + adv
        end
        return table.concat(out)
    end
    -- SST：压缩串(ASCII)与 16 位串(中文)各两条
    local strs = { {"abandon", false}, {"放弃；抛弃", true}, {"ability", false}, {"能力", true} }
    local sst = u32s(#strs) .. u32s(#strs)
    for _, it in ipairs(strs) do
        local body = it[2] and utf16le(it[1]) or it[1]
        sst = sst .. u16(#body / (it[2] and 2 or 1)) .. u8(it[2] and 1 or 0) .. body
    end
    local sheet = rec(0x0809, u16(0x0600) .. u16(0x0010) .. string.rep("\0", 12))
        .. rec(0x00FD, u16(0) .. u16(0) .. u16(0) .. u32s(0))
        .. rec(0x00FD, u16(0) .. u16(1) .. u16(0) .. u32s(1))
        .. rec(0x00FD, u16(1) .. u16(0) .. u16(0) .. u32s(2))
        .. rec(0x00FD, u16(1) .. u16(1) .. u16(0) .. u32s(3))
        .. rec(0x000A, "")
    local name = "Sheet1"
    local glob = function(pos)
        return rec(0x0809, u16(0x0600) .. u16(0x0005) .. string.rep("\0", 12))
            .. rec(0x00FC, sst)
            .. rec(0x0085, u32s(pos) .. u16(0) .. u8(#name) .. u8(0) .. name)
            .. rec(0x000A, "")
    end
    local g1 = glob(0)
    local stream = glob(#g1) .. sheet      -- 第二趟把 BOUNDSHEET 的 lbPlyPos 填对

    local function dirent(nm, typ, start, size)
        local nb = utf16le(nm)
        local e = nb .. string.rep("\0", 64 - #nb)
        e = e .. u16((#nm + 1) * 2) .. u8(typ) .. u8(1)
        e = e .. u32s(-1) .. u32s(-1) .. u32s(-1)
        e = e .. string.rep("\0", 16) .. u32s(0) .. string.rep("\0", 16)
        e = e .. u32s(start) .. u32s(size) .. u32s(0)     -- start@116, size 低 32 位@120
        return e
    end
    local SS, nd = 512, math.ceil(#stream / 512)
    local fat = { [0] = -3, [1] = -2 }                     -- 0=FAT, 1=目录, 2..=流
    for i = 0, nd - 1 do fat[2 + i] = (i == nd - 1) and -2 or (3 + i) end
    local fb = {}
    for i = 0, 127 do fb[#fb + 1] = u32s(fat[i] or -1) end
    local dir = dirent("Root Entry", 5, -2, 0) .. dirent("Workbook", 2, 2, #stream)
    dir = dir .. string.rep("\0", SS - #dir)
    local h = "\208\207\17\224\161\177\26\225"             -- D0CF11E0A1B11AE1
        .. string.rep("\0", 16) .. u16(0x3E) .. u16(3) .. u16(0xFFFE) .. u16(9) .. u16(6)
        .. string.rep("\0", 6)
        .. u32s(0) .. u32s(1) .. u32s(1) .. u32s(0)        -- dirs/FAT 数/首目录扇区/事务
        .. u32s(0) .. u32s(-2) .. u32s(0) .. u32s(-2) .. u32s(0)   -- cutoff=0 → 全走普通 FAT
        .. u32s(0)
    for _ = 1, 108 do h = h .. u32s(-1) end
    assert(#h == 512 and #fb == 128, "CFB 头部长度")
    local f = assert(io.open(path, "wb"))
    f:write(h, table.concat(fb), dir, stream, string.rep("\0", nd * SS - #stream))
    f:close()
    return path
end
return make_xls
