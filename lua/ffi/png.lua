-- lua/ffi/png.lua — libpng 简化 API（png_image）读 PNG → RGBA / SDL 纹理
--
-- 用 libpng 的 simplified API（png.h: PNG_SIMPLIFIED_READ_SUPPORTED），只要
-- begin_read_from_file / finish_read / free 三个符号，不需要 setjmp/回调。
-- 输出格式固定 PNG_FORMAT_RGBA = PNG_FORMAT_FLAG_COLOR|PNG_FORMAT_FLAG_ALPHA = 3，
-- 内存字节序 R,G,B,A，正好对上 sdl.create_texture 的 SDL_PIXELFORMAT_ABGR8888
-- （小端 u32 = A<<24|B<<16|G<<8|R）。与 src/card/imgcache.cpp 同一套路。
--
--   local png = require("ffi.png")
--   local ent = png.to_texture(sdl, ren, "/path/cover.png")   -- {tex,w,h} 或 nil, err
--   local buf, w, h, stride = png.load("/path/cover.png")     -- 裸像素（RGBA）

local ffi = require("ffi")
local M = {}

local function cdef()
    if pcall(ffi.typeof, "reader_png_image_t") then return end
    -- 字段与 png.h 的 png_image 完全一致（名字不同只为避免与别的 cdef 撞名）。
    ffi.cdef[[
        typedef struct reader_png_control *reader_png_controlp;
        typedef struct {
            reader_png_controlp opaque;
            unsigned int version;
            unsigned int width;
            unsigned int height;
            unsigned int format;
            unsigned int flags;
            unsigned int colormap_entries;
            unsigned int warning_or_error;
            char message[64];
        } reader_png_image_t;
        int png_image_begin_read_from_file(reader_png_image_t *image, const char *file_name);
        int png_image_finish_read(reader_png_image_t *image, const void *background,
                                  void *buffer, int row_stride, void *colormap);
        void png_image_free(reader_png_image_t *image);
    ]]
end

local PNG_IMAGE_VERSION = 1
local PNG_FORMAT_RGBA = 3 -- COLOR(0x02) | ALPHA(0x01)

local function load_lib()
    if M._lib ~= nil then return M._lib or nil end
    cdef()
    for _, name in ipairs({ "png16", "png16.so.16", "png", "libpng16.so.16", "libpng16.so" }) do
        local ok, l = pcall(ffi.load, name)
        if ok and l then M._lib = l; return l end
    end
    M._lib = false
    return nil
end

-- PNG 文件 → RGBA 缓冲（调用方必须持有返回的 buf 直到用完；它自己管内存）
-- 返回 buf, w, h, stride；失败返回 nil, err
function M.load(path)
    local png = load_lib()
    if not png then return nil, "libpng unavailable" end
    path = tostring(path or "")
    local im = ffi.new("reader_png_image_t")
    im.opaque = nil
    im.version = PNG_IMAGE_VERSION
    if png.png_image_begin_read_from_file(im, path) == 0 then
        local msg = ffi.string(im.message)
        png.png_image_free(im)
        return nil, "begin_read: " .. (msg ~= "" and msg or ("cannot read " .. path))
    end
    local w, h = tonumber(im.width), tonumber(im.height)
    if w <= 0 or h <= 0 then
        png.png_image_free(im)
        return nil, "bad size"
    end
    im.format = PNG_FORMAT_RGBA
    local stride = w * 4
    local buf = ffi.new("uint8_t[?]", stride * h)
    local ok = png.png_image_finish_read(im, nil, buf, stride, nil)
    local msg = ok == 0 and ffi.string(im.message) or nil
    png.png_image_free(im)
    if ok == 0 then return nil, "finish_read: " .. (msg ~= "" and msg or "decode failed") end
    return buf, w, h, stride
end

-- PNG 文件 → SDL 纹理；调用方负责 sdl.destroy_texture(ent.tex)
-- 返回 { tex =, w =, h =, pixels = (保活) } 或 nil, err
function M.to_texture(sdl, ren, path)
    local buf, w, h, stride = M.load(path)
    if not buf then return nil, w end -- w 此时是错误串
    local tex = sdl.create_texture(ren, w, h)
    if not tex then return nil, "create_texture failed" end
    sdl.update_texture(tex, buf, stride)
    return { tex = tex, w = w, h = h, pixels = buf }
end

function M.available()
    return load_lib() ~= nil
end

return M
