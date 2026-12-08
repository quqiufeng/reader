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

-- 两个后端，同一套 cache 与调用面：
--   backend="local"  → 进程内 Hunyuan-MT（libreader_trans.so）
--   backend="api"    → OpenAI 兼容 HTTP（DeepSeek 等，libreader_api.so）
-- 选哪个由设置决定，调用方（bilingual / bil_tick）不用关心。

local ffi = require("ffi")

ffi.cdef [[
int usleep(unsigned int us);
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

------------------------------------------------------------------ backend --
-- backend 三档 + 关闭：
--   "auto"  本机优先：本机模型可用就用它，没有/译不出再走在线 API（默认）
--   "local" 只走本机
--   "api"   只走在线
--   "off"   不做翻译
local cfg = { backend = "auto", key = "", model = "" }
local api_mod, api_err

local function api()
    if api_mod == nil then
        local ok, mod = pcall(require, "ffi/api")
        if ok then api_mod = mod else api_mod = false; api_err = tostring(mod) end
    end
    return api_mod or nil
end

local MODES = { ["auto"] = true, ["local"] = true, ["api"] = true, ["off"] = true }

-- 本机 ping 每次都要 fopen 一下模型文件，而 bil.api_mode() 每帧都问，
-- 所以解析结果缓存 2 秒；setup() 时清掉。声明必须在 setup 之前，
-- 否则 setup 里那句清空会写成全局，切后端时一直读旧值。
local resolved, resolved_at = nil, -1

-- setup{backend="auto"|"local"|"api"|"off", key=, model=}；地址固定在 ffi/api.ENDPOINT
function M.setup(o)
    o = o or {}
    if o.backend then
        cfg.backend = MODES[o.backend] and o.backend or "auto"
        resolved = nil
    end
    cfg.key, cfg.model = o.key or cfg.key, o.model or cfg.model
    local a = api()
    if a then
        -- 地址写死在 ffi/api.ENDPOINT，这里只传 key / model。
        -- 「本机优先」也要把 API 配好：本机没起来或某段译不出时才有得退。
        if cfg.backend == "off" or cfg.key == "" then a.configure("", "")
        else a.configure(cfg.key, cfg.model) end
    end
    return M.backend()
end

local function local_up()
    if not lib then return false end
    local ok, r = pcall(lib.rd_trans_ping)
    return (ok and r == 1) or false
end

function M.backend()
    if cfg.backend == "off" then return nil end
    local now = os.time()
    if resolved ~= nil and now - resolved_at < 2 then return resolved or nil end

    local v
    if cfg.backend == "api" then
        local a = api()
        v = (a and a.available()) and "api" or false
    else
        -- local / auto 都先看本机
        v = local_up() and "local" or false
        if not v and cfg.backend == "auto" then
            local a = api()
            if a and a.available() then v = "api" end
        end
    end
    resolved, resolved_at = v, now
    return v or nil
end

-- 在线后端是否可用（不改变当前选择）：本机某段译不出时用它兜底
function M.api_ready()
    if cfg.backend == "off" then return false end
    local a = api()
    return (a and a.available()) or false
end

function M.mode() return cfg.backend end

function M.config() return cfg end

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
    return M.backend() ~= nil
end

function M.host()
    local b = M.backend()
    if b == "api" then
        local a = api()
        return "API " .. (a and a.ENDPOINT or "(未配置)")
    end
    if not lib then return nil, load_err end
    return ffi.string(lib.rd_trans_host())
end

function M.error()
    if cfg.backend == "api" then
        local a = api()
        if not a then return api_err or "libreader_api.so not found" end
        return a.error()
    end
    if not lib then return load_err or "libreader_trans.so not found" end
    return ffi.string(lib.rd_trans_error())
end

-- 把 cache 命中的先填好，剩下的进 todo（两个后端共用）
local function collect(list, target, opts)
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
    return out, todo, todo_idx, c, hit
end

-- 把后端返回的数组按位置写回 out 并落缓存
local function merge(out, list, todo_idx, arr, c)
    local fail = 0
    for k, i in ipairs(todo_idx) do
        local t = arr and arr[k]
        if type(t) == "string" and t ~= "" then
            out[i] = t
            if c then c:put(list[i], "\1", t) end
        else
            fail = fail + 1
        end
    end
    if c then c:save() end
    return fail
end

-- 本机后端跑一批：返回 arr(按 todo 位置，失败位缺), err
local function run_local(todo, target, budget)
    if not lib then return nil, load_err or "no lib" end
    local raw = lib.rd_trans_paras(cjson.encode(todo), target, budget or 0)
    if raw == nil then return nil, M.error() end
    local ok, res = pcall(cjson.decode, ffi.string(raw))
    lib.rd_trans_free(raw)
    if not ok or type(res) ~= "table" or type(res.out) ~= "table" then
        return nil, "bad response"
    end
    return res.out, (type(res.error) == "string" and res.error ~= "") and res.error or nil
end

-- 在线后端跑一批（同步等结果，给自动化 / 兜底用；UI 走 submit_async）
local function run_api(todo, target, wait)
    local a = api()
    if not a then return nil, api_err or "libreader_api.so not found" end
    if a.submit(todo, target) ~= 0 then
        -- 上一次请求还没回来：等它收掉再提交，别丢这一段
        for _ = 1, math.max(1, math.floor((wait or 90) * 50)) do
            local res = a.poll()
            if res ~= nil then break end
            ffi.C.usleep(20000)
        end
        if a.submit(todo, target) ~= 0 then return nil, "翻译请求忙" end
    end
    -- 每轮 20ms：用轮询次数计时，os.clock 是 CPU 时间，睡眠时几乎不走
    local rounds = math.max(1, math.floor((wait or 90) * 50))
    for _ = 1, rounds do
        local res, err = a.poll()
        if res ~= nil or err ~= nil then return res, err end
        ffi.C.usleep(20000)
    end
    return nil, "API 超时"
end

-- paras(list, target, opts) -> out(list, nil=未译出), err
--   opts.budget  单批字符预算（本地后端默认 800）
--   opts.nocache 跳过缓存
--   opts.stats   传入 table 时回填 {hit=,miss=,fail=}
--   opts.wait    API 后端最长等几秒（默认 90）；0 = 不等，只提交，缺的留 nil
-- API 后端是异步的：wait>0 时这里轮询等结果（自动化/同步调用方便），
-- 阅读器走 submit_async + poll_async，绝不阻塞主循环。
function M.paras(list, target, opts)
    if type(list) ~= "table" or #list == 0 then return {}, nil end
    opts = opts or {}
    target = target or "Chinese"
    local stats = opts.stats or {}
    local backend = M.backend()
    if not backend then
        return nil, (cfg.backend == "api") and M.error() or (load_err or "翻译后端不可用")
    end

    local out, todo, todo_idx, c, hit = collect(list, target, opts)
    stats.hit = hit
    if #todo == 0 then
        stats.miss, stats.fail = 0, 0
        return out, nil
    end

    if backend == "local" then
        local arr, lerr = run_local(todo, target, opts.budget or 0)
        -- 本机优先：本机整批失败或部分段译不出时，用在线后端补剩下的
        if cfg.backend == "auto" and not opts.no_fallback and M.api_ready() then
            local missing, midx = {}, {}
            for k, src in ipairs(todo) do
                if type(arr and arr[k]) ~= "string" or arr[k] == "" then
                    missing[#missing + 1] = src
                    midx[#midx + 1] = k
                end
            end
            if #missing > 0 then
                local aarr, aerr = run_api(missing, target, opts.wait or 90)
                if arr == nil then arr = {} end
                if aarr then
                    for j, k in ipairs(midx) do
                        if type(aarr[j]) == "string" and aarr[j] ~= "" then
                            arr[k] = aarr[j]
                        end
                    end
                    if aerr then lerr = aerr end
                elseif lerr == nil then
                    lerr = aerr or "本机译不出，在线兜底也失败"
                end
            end
        end
        if arr == nil then
            stats.miss, stats.fail = #todo, #todo
            return out, lerr or M.error()
        end
        local fail = 0
        for k, i in ipairs(todo_idx) do
            local t = arr[k]
            if type(t) == "string" and t ~= "" then
                out[i] = t
                if c then c:put(list[i], target, t) end
            else
                fail = fail + 1
            end
        end
        if c then c:save() end
        stats.miss, stats.fail = #todo, fail
        return out, lerr
    end

    -- 只走在线
    if not api() then
        stats.miss, stats.fail = #todo, #todo
        return out, api_err or "libreader_api.so not found"
    end
    local arr, aerr = run_api(todo, target, opts.wait or 90)
    if arr == nil then
        stats.miss, stats.fail = #todo, #todo
        return out, aerr or "等待中"
    end
    local fail = 0
    for k, i in ipairs(todo_idx) do
        local t = arr[k]
        if type(t) == "string" and t ~= "" then
            out[i] = t
            if c then c:put(list[i], target, t) end
        else
            fail = fail + 1
        end
    end
    if c then c:save() end
    stats.miss, stats.fail = #todo, fail
    return out, aerr
end

-- 给 bil_tick 用的两段式：一次把整页待译段丢出去，之后每帧 poll
-- 返回 0=已提交 / -1=忙 / -2=不可用
function M.submit_async(list, target)
    local a = api()
    -- 只在线，或本机优先但本机这段译不出（兜底）时都走这里
    if not a or not M.api_ready() then return -2 end
    return a.submit(list, target or "Chinese")
end

-- 返回 arr(未就绪时 nil), err
function M.poll_async()
    local a = api()
    if not a then return nil, "no api" end
    return a.poll()
end

-- async 结果写缓存（bil_tick 收到后调用）
function M.cache_put(list, target, arr)
    local c = M.cache()
    if not c then return end
    for i, src in ipairs(list) do
        local t = arr and arr[i]
        if type(t) == "string" and t ~= "" then c:put(src, target or "Chinese", t) end
    end
    c:save()
end

-- 单段便捷入口
function M.para(src, target, opts)
    local out = M.paras({ src }, target, opts)
    return out and out[1]
end

return M
