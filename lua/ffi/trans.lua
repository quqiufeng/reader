-- lua/ffi/trans.lua — Hunyuan-MT 段落批量翻译，绑定 reader_trans C ABI。
--
--   local T = require("ffi/trans")
--   if T.available() then
--       local out, err = T.paras({ "para one", "para two" }, "Chinese")
--       -- out[1], out[2] 与输入一一对应；nil = 该段没译好（调用方跳过）
--   end
--
-- 特点：
--   * 逐段对齐（C 侧 [n] 行号 + JSON Schema 强制同 id），任何一段质检不过就留空，
--     绝不把半截鬼话写进右栏；
--   * 落盘缓存（原文段 hash → 译文），同一本书第二次打开零请求；
--   * 服务不可用（llama-server 没起 / 模型还在加载）时 available() 为 false，
--     调用方自动退回单栏，原文排版一律不动。

local ffi = require("ffi")

ffi.cdef [[
const char *rd_trans_host(void);
const char *rd_trans_error(void);
int         rd_trans_ping(void);
char       *rd_trans_paras(const char *srcs_json, const char *target, int budget);
void        rd_trans_free(char *p);
]]

local root = os.getenv("READER_ROOT") or "."
local candidates = {
    root .. "/build/libreader_trans.so",
    root .. "/lib/libreader_trans.so",
    "libreader_trans.so",
}
local lib, load_err
for _, p in ipairs(candidates) do
    local ok, h = pcall(ffi.load, p)
    if ok then
        lib = h
        break
    end
    load_err = tostring(h)
end

local M = { lib = lib, load_error = load_err }

local cjson = require("cjson")

---------------------------------------------------------------- cache (TSV) --
local function cache_default()
    local base = os.getenv("XDG_DATA_HOME")
    if not base or base == "" then
        base = (os.getenv("HOME") or ".") .. "/.local/share"
    end
    return base .. "/native-reader/trans_cache.tsv"
end

local Cache = {}
Cache.__index = Cache

function Cache.open(path)
    local self = setmetatable({ path = path, map = {}, dirty = false }, Cache)
    local f = io.open(path, "rb")
    if f then
        for line in f:lines() do
            -- key \t 译文；译文不含换行与制表符
            local k, v = line:match("^(%x+:%d+)\t(.*)$")
            if k and v and v ~= "" then self.map[k] = v end
        end
        f:close()
    end
    return self
end

-- 64 位多项式哈希（LuaJIT 无位运算，uint64 cdata 自然回绕即可）+ 长度前缀：
-- 键 = hash:长度，长度相同且哈希相撞才会误命中，对一本书（几千段）不可能发生。
local U64 = require("ffi").typeof("uint64_t")
local function fnv64(s)
    local h = U64(0xcbf29ce484222325ULL)
    for i = 1, #s do
        h = h * 0x100000001b3ULL + U64(s:byte(i))
    end
    return (tostring(h):gsub("ULL$", ""))
end

function Cache:keyable(src, target) return target .. "\1" .. src end

function Cache:get(src, target)
    return self.map[fnv64(self:keyable(src, target)) .. ":" .. #src]
end

function Cache:put(src, target, trans)
    if not trans or trans == "" then return end
    local k = fnv64(self:keyable(src, target)) .. ":" .. #src
    if self.map[k] == trans then return end
    self.map[k] = trans
    self.dirty = true
end

function Cache:save()
    if not self.dirty then return true end
    local dir = self.path:match("^(.*)/[^/]+$")
    if dir then os.execute("mkdir -p '" .. dir .. "'") end
    local tmp = self.path .. ".tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    for k, v in pairs(self.map) do
        f:write(k, "\t", (v:gsub("[\t\r\n]+", " ")), "\n")
    end
    f:close()
    local ok = os.rename(tmp, self.path)
    if ok then self.dirty = false end
    return ok and true or false
end

local cache
function M.cache()
    if not cache then
        cache = Cache.open(os.getenv("READER_TRANS_CACHE") or cache_default())
    end
    return cache
end

---------------------------------------------------------------------- API --
function M.available()
    if not lib then return false end
    local ok, r = pcall(lib.rd_trans_ping)
    return ok and r == 1
end

function M.host()
    if not lib then return nil, load_err end
    return ffi.string(lib.rd_trans_host())
end

function M.error()
    if not lib then return load_err or "libreader_trans.so not found" end
    return ffi.string(lib.rd_trans_error())
end

-- paras(list, target, opts) -> out(list, nil=未译出), err
--   opts.budget  单批字符预算（默认 C 侧 800）
--   opts.nocache 跳过缓存
--   opts.stats   传入 table 时回填 {hit=,miss=,fail=}
function M.paras(list, target, opts)
    if not lib then return nil, load_err or "no lib" end
    if type(list) ~= "table" or #list == 0 then return {}, nil end
    opts = opts or {}
    target = target or "Chinese"
    local stats = opts.stats or {}

    local c = (not opts.nocache) and M.cache() or nil
    local out, todo, todo_idx = {}, {}, {}
    local hit = 0
    for i = 1, #list do
        local src = list[i]
        if type(src) ~= "string" or src:match("^%s*$") then
            out[i] = nil
        else
            local cached = c and c:get(src, target)
            if cached then
                out[i] = cached
                hit = hit + 1
            else
                todo[#todo + 1] = src
                todo_idx[#todo_idx + 1] = i
            end
        end
    end
    stats.hit = hit

    if #todo == 0 then
        stats.miss, stats.fail = 0, 0
        return out, nil
    end

    local body = cjson.encode(todo)
    local raw = lib.rd_trans_paras(body, target, opts.budget or 0)
    if raw == nil then
        stats.miss, stats.fail = #todo, #todo
        return out, M.error()
    end
    local ok, res = pcall(cjson.decode, ffi.string(raw))
    lib.rd_trans_free(raw)
    if not ok or type(res) ~= "table" or type(res.out) ~= "table" then
        stats.miss, stats.fail = #todo, #todo
        return out, "bad response"
    end

    local fail = 0
    for k, i in ipairs(todo_idx) do
        local t = res.out[k]
        if type(t) == "string" and t ~= "" then
            out[i] = t
            if c then c:put(list[i], target, t) end
        else
            fail = fail + 1
        end
    end
    if c then c:save() end
    stats.miss, stats.fail = #todo, fail
    return out, (res.error ~= "" and res.error) or nil
end

-- 单段便捷入口
function M.para(src, target, opts)
    local out = M.paras({ src }, target, opts)
    return out and out[1]
end

return M
