-- modules/collate.lua — 名称排序的区域比较器
--
-- 背景：Lua 的字符串 `<` 是字节比较（LuaJIT 用 memcmp，不走 strcoll），
-- 中文名按 UTF-8 字节序 = Unicode 码点序排列，不是拼音序（issue #7）。
--
-- Windows + LuaJIT ffi 可用时调用 shlwapi!StrCmpLogicalW（资源管理器文件
-- 列表同款比较器）：
--   * 中文按「用户默认区域」排序，中文 Windows 即拼音序；
--   * 数字段按数值比较（第2季 < 第10季、EP01 < EP1）；
--   * 英文大小写不敏感（abc == ABC）。
-- 其余环境（非 Windows / 无 ffi / 符号缺失）available=false，调用方回退
-- utils.natural_compare_lua（纯 Lua 自然排序）。

local msg = require 'mp.msg'

local M = { available = false }

local ok_ffi, ffi = pcall(require, "ffi")
if not ok_ffi then
    msg.verbose("collate: 无 ffi，名称排序回退纯 Lua 自然排序")
    return M
end

local ok_init, init_err = pcall(function()
    ffi.cdef [[
        int __stdcall StrCmpLogicalW(const wchar_t *psz1, const wchar_t *psz2);
        int __stdcall MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags,
            const char *lpMultiByteStr, int cbMultiByte,
            wchar_t *lpWideCharStr, int cchWideChar);
    ]]
    local shlwapi  = ffi.load("shlwapi.dll")
    local kernel32 = ffi.load("kernel32.dll")
    local CP_UTF8  = 65001

    -- Lua 字符串（UTF-8）→ UTF-16 缓冲。非法字节序列被替换为 U+FFFD，
    -- 不会失败；空串得到空宽字符串。
    local function to_wide(s)
        local n = kernel32.MultiByteToWideChar(CP_UTF8, 0, s, #s, nil, 0)
        local buf = ffi.new("wchar_t[?]", n + 1)
        -- 第二次转换不检查返回值：入参与第一次相同、中间无状态变化，
        -- 失败概率可忽略；真失败时 buf 保持全零，按空串参与比较，不会崩溃。
        kernel32.MultiByteToWideChar(CP_UTF8, 0, s, #s, buf, n)
        return buf
    end

    -- 自检：调用一次。符号缺失 / 平台不符会在这里抛错，被外层 pcall 捕获后回退；
    -- 无需断言返回值类型（ffi 的 C int 在 LuaJIT 中恒为 number）。
    shlwapi.StrCmpLogicalW(to_wide("a"), to_wide("b"))

    --- 返回 <0 / 0 / >0，与 strcmp 同约定
    function M.compare(a, b)
        return shlwapi.StrCmpLogicalW(to_wide(a), to_wide(b))
    end
    M.available = true
end)

if M.available then
    msg.verbose("collate: 名称排序使用 Windows 资源管理器规则")
else
    msg.verbose("collate: 原生比较器不可用，回退纯 Lua 自然排序: " .. tostring(init_err))
end

return M
