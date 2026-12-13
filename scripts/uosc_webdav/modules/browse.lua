-- modules/browse.lua — WebDAV 目录获取与解析（异步）
-- PROPFIND 用 mp.command_native_async 发起，等待期间菜单显示 spinner 占位条目，
-- 数据到达后 update-menu 原地替换，加载期间不再阻塞脚本线程、菜单不再闪断。

local msg = require 'mp.msg'
local options = require "modules.options"
local utils = require "modules.utils"
local sort_mod = require "modules.sort"

local M = {}

local state = nil
local ui = nil  -- 由 main.lua 注入：{ render, render_loading, render_error }

local loading_gen = 0  -- 在途请求代际：abort 后回调仍会被投递（killed），
                       -- 同 URL 快速重发时按 URL 判断新旧会失效，故用单调递增 token

function M.init(s, ui_callbacks)
    state = s
    ui = ui_callbacks
end

--- 取消在途 PROPFIND（新请求取代旧请求 / 用户关闭菜单放弃加载）。
--- 先清 state.loading 再调 abort：回调的守卫据此丢弃被取消请求的结果。
function M.cancel_loading()
    if state.loading then
        local abort = state.loading.abort
        state.loading = nil
        if abort then abort() end
    end
end

--- 选中一台服务器：更新 current_server + 派生量缓存，重置浏览位置到其根目录。
--- dir_cache/dir_cursor/dir_sort 以完整 URL 为键，不同服务器天然隔离，无需清空。
--- 必须取消在途 PROPFIND：旧服务器的迟到响应会覆盖新会话状态，且后续操作会把
--- 新服务器凭据发往旧服务器主机（跨服务器凭据外泄）。历史记录恢复播放上下文
--- 从 playback.lua 复用同一套切换语义（含取消在途 / 清浏览态 / 中止跨服务器批量删除）。
--- @param state 全局状态表（与 init 注入的是同一张表，显式传参保证自包含）
--- @param srv 服务器表（state.servers 中的引用）
function M.select_server(state, srv)
    M.cancel_loading()
    state.current_server = srv
    state.current_loaded_url = ""
    state.cached_dir_items = {}
    state.is_delete_mode = false
    state.selected_files = {}
    state.selected_dirs = {}
    state.last_visited_url = srv.url
    -- 批量删除进行中切服务器：旧任务队列里的 URL 全属于旧服务器，
    -- 继续跑会拿新凭据删旧 URL，直接放弃剩余队列
    if state.delete_job.active then
        state.delete_job.active = false
        state.delete_job.queue = nil
        mp.osd_message("⏹️ 已切换服务器，进行中的批量删除已取消", 3)
    end
end

--- 异步 PROPFIND 结果处理：成功更新状态并原地刷新菜单，失败渲染错误态菜单。
--- ctx 为发起请求时的服务器派生量快照（闭包捕获——
--- 等待响应期间用户可能已切换服务器，回调时刻的 state 属于新服务器）。
--- on_ready（可选）：历史恢复路径的统一结果回调——设置后所有失败分支不再渲染
--- 错误菜单（防恢复流程强开菜单，OSD 提示由回调方负责），改回调
--- on_ready(false, hint)；成功分支在状态写回、渲染守卫之后回调 on_ready(true)。
--- 被取消/被顶替的请求不会走到这里（open_webdav_url 回调里的代际守卫先行丢弃），
--- 因此不会出现「取消后仍回调 on_ready」的路径。
local function handle_propfind_result(target_url, ctx, ok, res, on_ready)
    -- 失败出口统一收敛：on_ready 存在时回调而非渲染错误菜单
    local function report_failure(hint)
        if on_ready then
            on_ready(false, hint)
        else
            ui.render_error(target_url, hint)
        end
    end

    if not ok or res.status ~= 0 then
        local code = ok and res.status or -1
        local hint
        if     code == -2 then hint = "请求已取消"
        elseif code == -1 then hint = "请求失败或被中止"
        elseif code ==  6 then hint = "无法解析主机名，请检查 URL 中的域名/IP"
        elseif code ==  7 then hint = "连接被拒绝，请确认服务正在运行且端口正确"
        elseif code == 28 then hint = "连接超时，请检查网络或防火墙"
        elseif code == 35 or code == 51 or code == 60 then hint = "SSL/TLS 握手失败，证书可能有问题"
        elseif code == 67 then hint = "认证失败，请检查用户名和密码"
        else hint = string.format("curl 错误码 %d", code) end

        msg.error("WebDAV curl error " .. tostring(code) .. ": " .. ((res and res.stderr) or ""))
        report_failure(hint)
        return
    end

    local body, http_code_str = res.stdout:match("^(.*)\n---HTTP_CODE---(%d+)$")
    if not body then
        body = res.stdout
        http_code_str = "0"
    end
    local http_code = tonumber(http_code_str) or 0

    if     http_code == 401 then
        report_failure("认证失败 (401)，请检查用户名和密码")
        return
    elseif http_code == 403 then
        report_failure("无访问权限 (403)")
        return
    elseif http_code == 404 then
        report_failure("路径不存在 (404)，请检查 WebDAV URL")
        return
    elseif http_code == 405 then
        report_failure("服务器不支持 PROPFIND (405)，请确认 WebDAV 服务已启用")
        return
    elseif http_code >= 500 then
        report_failure(string.format("服务器内部错误 (%d)", http_code))
        return
    elseif http_code ~= 207 then
        report_failure(string.format("意外的 HTTP 响应码 %d", http_code))
        return
    end

    local current_path_decoded = utils.url_decode(target_url:match("https?://[^/]+(/.*)") or "/")
    local norm_current = current_path_decoded:gsub("/$", "")

    local new_items = {}
    for block in body:gmatch("<[Dd]:[Rr]esponse>(.-)</[Dd]:[Rr]esponse>") do
        local raw_href = block:match("<[Dd]:[Hh]ref>([^<]+)</[Dd]:[Hh]ref>")
        if not raw_href then goto continue end

        local lastmod_str = block:match("<[Dd]:[Gg]etlastmodified>([^<]+)</[Dd]:[Gg]etlastmodified>") or ""
        local size_str    = block:match("<[Dd]:[Gg]etcontentlength>([^<]+)</[Dd]:[Gg]etcontentlength>") or ""

        if raw_href:match("^https?://") then
            raw_href = raw_href:match("https?://[^/]+(/.*)")
        end

        -- 解码 XML 实体（&amp; → & 等），修复含 & 等特殊字符的目录/文件名
        raw_href = utils.xml_decode(raw_href)
        local decoded_href = utils.url_decode(raw_href)
        local norm_decoded = decoded_href:gsub("/$", "")

        if norm_decoded ~= norm_current then
            local is_dir = raw_href:sub(-1) == "/"
            local name   = decoded_href:match("([^/]+)/?$") or decoded_href

            if is_dir then
                table.insert(new_items, {
                    is_dir  = true,
                    name    = name,
                    url     = ctx.protocol .. ctx.domain .. raw_href,
                    lastmod = lastmod_str
                })
            else
                local ext        = name:match("%.([^%.]+)$")
                local ext_lower   = ext and ext:lower()
                local is_video    = ext_lower and options.video_exts[ext_lower]
                local is_audio    = ext_lower and options.audio_exts[ext_lower]
                local is_sub      = ext_lower and options.sub_exts[ext_lower]
                -- 专属图标：视频🎬 / 音频🎵 / 字幕💬 / 其他📄
                local icon        = is_video and "🎬" or (is_audio and "🎵" or (is_sub and "💬" or "📄"))

                table.insert(new_items, {
                    is_dir   = false,
                    name     = name,
                    play_url = ctx.auth_prefix .. raw_href,
                    file_url = ctx.protocol .. ctx.domain .. raw_href,
                    lastmod  = lastmod_str,
                    size     = size_str,
                    is_video = is_video,
                    is_audio = is_audio,
                    is_sub   = is_sub,
                    icon     = icon
                })
            end
        end

        ::continue::
    end

    state.is_delete_mode = false
    state.selected_files = {}
    state.selected_dirs  = {}
    state.cached_dir_items = new_items
    state.current_loaded_url = target_url
    state.last_visited_url = target_url

    state.dir_cache[target_url] = { items = utils.copy_items(new_items) }
    state.dir_cursor[target_url] = nil
    sort_mod.apply_sort()

    -- 菜单仍开着（spinner 占位被原地替换）才渲染；用户已 Esc 关闭则只更新数据，
    -- 不强制重开。这里实时读 user-data/uosc/menu/type：异步回调时刻读属性是准确的
    -- （不在 close 回调时机内），而经由 state 缓存一个布尔副本会因 close 事件的
    -- 竞态误判。原 state.menu_is_open 已彻底移除。
    if mp.get_property_native("user-data/uosc/menu/type") == "webdav_browser" then
        ui.render()
    end
    -- 恢复流程回调：状态已写回（cached_dir_items/current_loaded_url/last_visited_url），
    -- 通知编排层（playback._restore_context）继续建列表/挂字幕。渲染守卫在前——
    -- 菜单没开时只更新数据不渲染，回调时序不受影响。
    if on_ready then on_ready(true) end
end

--- silent=true：不渲染 spinner 占位（供删除完成后的后台刷新使用）——
--- 菜单已关时不强开（数据到达后本就有"菜单没开就不渲染"守卫），菜单开着则原地换新列表。
--- opts（可选第 4 参，历史恢复路径专用；既有调用点均不传，行为不变）：
---   quiet_render=true：缓存命中分支改为「菜单开着才渲染」（与 PROPFIND 路径尾部的
---     守卫同款）——恢复流程只后台恢复浏览状态，不弹菜单；
---   on_ready=fn(ok, hint)：PROPFIND 结果统一回调——缓存命中立即 ok=true（零网络）；
---     失败 ok=false + 可读提示；被用户导航取消的请求不回调（代际守卫丢弃，静默降级）。
function M.open_webdav_url(target_url, force_refresh, silent, opts)
    if not state.current_server then
        mp.osd_message("⚠️ 请先选择服务器", 2)
        return
    end
    local on_ready = opts and opts.on_ready or nil
    local quiet_render = opts and opts.quiet_render or false
    -- 发起时快照服务器派生量：异步回调到达时用户可能已切服务器，
    -- 闭包捕获保证 URL 拼接/凭据都用「发起时的那台」
    local ctx = options.server_ctx(state.current_server)
    if not ctx then
        mp.osd_message("❌ 当前服务器 URL 非法", 3)
        return
    end

    -- 任何新打开（含缓存命中）都必须先取消在途请求——旧请求的迟到回调
    -- 会无条件覆盖 current_loaded_url/cached_dir_items（见 handle_propfind_result），
    -- 缓存命中分支若提前 return 会留下这个覆盖窗口
    M.cancel_loading()

    if force_refresh then
        -- 强制刷新父目录时，同步失效该目录前缀下的目录缓存与子文件夹缓存（Subs/ / Audio/ 等），
        -- 防止曾点进 Subs/ 写入的 dir_cache 遮蔽新字幕
        utils.invalidate_prefix_cache(state.dir_cache, target_url)
        utils.invalidate_prefix_cache(state.sub_folder_cache, target_url)
    end

    if not force_refresh and state.dir_cache[target_url] then
        state.cached_dir_items = utils.copy_items(state.dir_cache[target_url].items)
        state.current_loaded_url = target_url
        state.last_visited_url = target_url
        state.is_delete_mode = false
        state.selected_files = {}
        state.selected_dirs = {}
        sort_mod.apply_sort()
        if quiet_render then
            -- 恢复流程专用：菜单开着才原地渲染，没开只更新数据、不弹菜单
            if mp.get_property_native("user-data/uosc/menu/type") == "webdav_browser" then
                ui.render()
            end
        else
            ui.render()
        end
        if on_ready then on_ready(true) end
        return
    end

    -- 立即渲染 spinner 占位菜单；若菜单已开则原地 update，全程不闪断
    if not silent then
        ui.render_loading(target_url)
    end

    local args = {
        "curl", "-s",
        "--connect-timeout", "5",
        "-w", "\n---HTTP_CODE---%{http_code}",
        "-X", "PROPFIND",
    }
    if ctx.has_auth then
        -- 凭据走 ctx 快照（发起时的那台），不读 state.current_server——
        -- 与 URL 拼接保持同一来源，结构上保证「凭据跟随 URL」；匿名服务器不发 -u
        table.insert(args, "-u")
        table.insert(args, ctx.user .. ":" .. ctx.pass)
    end
    table.insert(args, "-H")
    table.insert(args, "Depth: 1")
    table.insert(args, "--max-time")
    table.insert(args, "10")
    table.insert(args, target_url)

    loading_gen = loading_gen + 1
    local my_gen = loading_gen
    -- 第二道防线：记录请求属于哪台服务器，回调里双重校验（代际 + 服务器身份）
    state.loading = { url = target_url, gen = my_gen, abort = nil, srv = state.current_server }
    local handle, err = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args
    }, function(ok, res)
        -- 守卫：代际不匹配（请求已被取消或被更新请求取代，含同 URL 重发）
        -- 或服务器已切换（select_server 的 cancel_loading 先清了 state.loading，
        -- 这里是兜底——abort 后回调仍会被投递 killed 结果）则静默丢弃
        if not state.loading or state.loading.gen ~= my_gen then return end
        if state.loading.srv ~= state.current_server then return end
        state.loading = nil
        handle_propfind_result(target_url, ctx, ok, res, on_ready)
    end)

    if not handle then
        -- 启动失败：fn 仍会被异步调用指示失败，但此时 loading 已清空，守卫会丢弃
        state.loading = nil
        if on_ready then
            on_ready(false, "无法启动请求：" .. tostring(err))
        elseif not silent then
            ui.render_error(target_url, "无法启动请求：" .. tostring(err))
        end
        return
    end

    -- command_native_async 返回的是句柄 table（非函数），
    -- 中止需经 mp.abort_async_command（mpv 手册 scripting.md）
    state.loading.abort = function() mp.abort_async_command(handle) end
end

return M
