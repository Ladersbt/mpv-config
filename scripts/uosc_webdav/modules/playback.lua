-- modules/playback.lua — 播放与播放列表管理
--
-- 两条播放来源共用本模块：
--   1. 菜单点击（webdav-play 消息 → M.play_file）：目录已浏览，直接装配播放列表；
--   2. 历史直开（uosc_history 等入口的 loadfile replace → file-loaded 钩子）：
--      播放列表被 replace 清空、浏览态缺失，由钩子检测后走 _restore_context 恢复。

local msg = require 'mp.msg'
local options = require "modules.options"
local utils = require "modules.utils"
local sort_mod = require "modules.sort"
local subtitle_mod = require "modules.subtitle"
-- 恢复流程需要：严格反查服务器（servers.resolve_server）与浏览态恢复（browse）。
-- 依赖方向 playback → servers/browse，均无回指，不产生循环 require。
local servers_mod = require "modules.servers"
local browse_mod = require "modules.browse"

local M = {}

local state = nil

-- 恢复请求本地代际（兜底防御）：与 browse.lua 的 loading_gen（用户导航代际）独立。
-- 当前调度下「恢复 vs 恢复」互顶不可达——让位守卫使第二个恢复在第一个在途时
-- 根本不会启动，而 on_ready 在 browse 的异步回调里同步分发、无滞留窗口——保留
-- 代际只为防未来调度变更（如 on_ready 被改为异步缓冲/延迟分发），属防御性代码。
local restore_gen = 0

--- 内封字幕 slang 选轨（0.3s 延时，等 demuxer 出轨道）。
--- 供两路复用：file-loaded 现状分支（count>1 / 恢复失败回落）与恢复流程 on_ready 末尾。
local function schedule_embedded_sub_select()
    mp.add_timeout(0.3, function()
        local track_count = mp.get_property_number("track-list/count") or 0
        local best_sid = nil
        local best_priority = math.huge

        for i = 0, track_count - 1 do
            local t_type = mp.get_property(string.format("track-list/%d/type", i))
            if t_type == "sub" then
                local selected = mp.get_property(string.format("track-list/%d/selected", i))
                if selected == "yes" then best_sid = nil; break end
                local lang  = mp.get_property(string.format("track-list/%d/lang", i)) or ""
                local title = mp.get_property(string.format("track-list/%d/title", i)) or ""
                local candidate = (lang .. " " .. title):lower()
                for j, tag in ipairs(options.slang) do
                    if utils.slang_match(tag, candidate) and j < best_priority then
                        best_priority = j
                        best_sid = mp.get_property_number(string.format("track-list/%d/id", i))
                    end
                end
            end
        end

        if best_sid then
            mp.set_property_number("sid", best_sid)
            msg.info(string.format("内封字幕已选轨 sid=%d", best_sid))
        end
    end)
end

--- 按目标条目媒体类型收集可装配播放列表的同目录文件（同类型智能建表）。
--- 供 M.play_file 与 build_playlist_around 共用，保证菜单点击与历史恢复建表结果完全一致。
--- 规则矩阵：
---   · 标准视频（is_video）：无论 video_only 真假，仅收同目录视频；
---   · 标准音频（is_audio）：无论 video_only 真假，仅收同目录音频（音乐专辑可连播）；
---   · 字幕（is_sub）或纯辅助文件（non_media_aux_exts）：返回空列表，走单文件不建表；
---   · 其他/伪装扩展名：video_only=yes 返回空列表（单文件）；video_only=no 收集同小写扩展名的非辅助非字幕非音视频文件。
--- @return table file_items, string icon_str, string file_label
function M.collect_playlist_items(dir_items, target_item, video_only, sync_sort)
    if type(dir_items) ~= "table" or type(target_item) ~= "table" or target_item.is_dir then
        return {}, "🎬", video_only and "个视频" or "个文件"
    end

    local file_items = {}
    local icon_str = "🎬"
    local file_label = "个文件"

    if target_item.is_video then
        icon_str = "🎬"
        file_label = "个视频"
        for _, item in ipairs(dir_items) do
            if not item.is_dir and item.is_video then
                table.insert(file_items, item)
            end
        end
    elseif target_item.is_audio then
        icon_str = "🎵"
        file_label = "首音频"
        for _, item in ipairs(dir_items) do
            if not item.is_dir and item.is_audio then
                table.insert(file_items, item)
            end
        end
    elseif target_item.is_sub then
        return {}, "💬", "个字幕"
    else
        local target_ext = (target_item.name:match("%.([^%.]+)$") or ""):lower()
        if target_ext ~= "" and options.non_media_aux_exts[target_ext] then
            return {}, "📄", "个文件"
        end
        if video_only then
            return {}, "🎬", "个视频"
        end
        icon_str = "🎬"
        file_label = "个文件"
        for _, item in ipairs(dir_items) do
            if not item.is_dir and not item.is_sub and not item.is_video and not item.is_audio then
                local ext = (item.name:match("%.([^%.]+)$") or ""):lower()
                if not (ext ~= "" and options.non_media_aux_exts[ext]) and ext == target_ext then
                    table.insert(file_items, item)
                end
            end
        end
    end

    if #file_items > 0 and not sync_sort then
        table.sort(file_items, function(a, b) return utils.natural_compare(a.name, b.name) end)
    end
    return file_items, icon_str, file_label
end

--- 以已加载并正在播放的目标文件为锚，重建完整播放列表（历史直开场景）。
--- 镜像 M.play_file 的装配逻辑（collect_playlist_items / 标题映射 /
--- append + playlist-move 落位），唯一区别是不 loadfile 目标——
--- 目标已在 playlist[0]（历史条目 replace 清表后仅剩它），直接以它为锚：
--- append/move 是纯播放列表元数据操作，不中断当前播放、不重新缓冲。
--- 调用前提：open_webdav_url 已成功恢复浏览状态（cached_dir_items 为目标目录）。
--- @param play_url string 目标文件的带凭据播放 URL（mp path 原文）
local function build_playlist_around(play_url)
    -- 跨形态锚点定位：兼容升级前存入 uosc_history 的旧编码/旧凭据 URL
    local bare_url = utils.strip_url_userinfo(play_url)
    local target_item = nil
    for _, item in ipairs(state.cached_dir_items) do
        if not item.is_dir and (item.play_url == play_url or (bare_url ~= nil and item.file_url == bare_url)) then
            target_item = item
            break
        end
    end

    local file_items, icon_str, file_label = M.collect_playlist_items(
        state.cached_dir_items, target_item, options.opts.video_only, state.sync_playlist_sort
    )

    -- 标题映射（play_file 同款，key 与播放列表中的 play_url 完全一致）：
    -- uosc 播放列表菜单读取该表显示文件名而非带凭据的完整链接；写在守卫之前，
    -- 守卫失败路径同样不让正在播放的条目把凭据 URL 落进列表显示。
    -- 对 play_url（playlist[0] 原文）与 target_item.play_url 双写，确保历史旧 URL 形态也能正确显示标题。
    local title_map = mp.get_property_native('user-data/playlist_title_resolver/titles') or {}
    for _, item in ipairs(file_items) do
        title_map[item.play_url] = item.name
    end
    if target_item then
        title_map[play_url] = target_item.name
        title_map[target_item.play_url] = target_item.name
    end
    mp.set_property_native('user-data/playlist_title_resolver/titles', title_map)

    -- 按引用 item == target_item 定位，防止历史旧 URL 形态重复 append 当前播放项
    local target_pos = nil
    for i, item in ipairs(file_items) do
        if item == target_item then
            target_pos = i - 1
            break
        end
    end
    if target_pos == nil then
        msg.verbose("恢复：目标不在目录文件列表中，跳过播放列表重建")
        return
    end

    -- 重建守卫 2：无兄弟条目（目录仅此一个文件）→ 不建列表，
    -- 避免对单视频目录做无意义的 append/move/OSD
    if #file_items <= 1 then
        msg.verbose("恢复：目录内没有其他文件，跳过播放列表重建")
        return
    end

    -- append 其余条目 → playlist-move 落位（play_file 的 index2 paradox 处理同款）
    local target_idx = target_pos + 1
    for i = 1, #file_items do
        if i ~= target_idx then
            mp.commandv("loadfile", file_items[i].play_url, "append")
        end
    end
    if target_pos > 0 then
        -- 传 target_pos+1：playlist-move 的 index2 指向"目标条目"而非移动后下标，
        -- 当 index1(0) < index2 时移动后实际停在 index2-1（mpv 手册明确此 paradox）
        mp.commandv("playlist-move", 0, target_pos + 1)
    end

    -- OSD 提示与 play_file 保持一致：历史直开的观感与菜单点击相同
    local mode_hint = state.sync_playlist_sort
        and ("继承 WebDAV 目录排序: " .. options.sort_labels[sort_mod.get_sort_mode()]) or "名称 A→Z"
    mp.osd_message(icon_str .. " 播放列表共 " .. #file_items .. " " .. file_label .. " [" .. mode_hint .. "]", 3)
end

--- 历史直开（播放列表仅 1 条）时的播放上下文恢复编排。
--- 前置：on_file_loaded 已确认 path 严格命中已配置服务器且 playlist-count == 1。
--- 时序：让位守卫 → 切服务器 → 静默 PROPFIND 父目录 → on_ready 双守卫 →
--- 建列表 + 挂字幕/音轨 + 内封选轨。失败静默降级为单文件播放；让位仅放弃恢复
---（目录上下文/播放列表不重建），字幕/音轨兜底照挂（见让位分支注释）。
--- @param srv        resolve_server 命中的服务器表（state.servers 引用）
--- @param parent_dir 目标父目录 URL（无凭据形态、带尾斜杠，resolve_server 推导）
--- @param play_url   发起恢复时的完整播放 URL（带凭据，mp path 原文）
function M._restore_context(srv, parent_dir, play_url)
    -- 让位守卫（必须置于 select_server 之前）：state.loading 非 nil 说明有
    -- 任何在途 PROPFIND（用户导航 / 删除后后台刷新 delete.lua 的 refresh 同占
    -- 此槽）。恢复是后台增益，永不与用户活动竞争：整体让位——不启动、不
    -- select_server、不取消任何在途请求。若不先让位，select_server 与
    -- open_webdav_url（含缓存命中分支）内部的 cancel_loading 会反向杀掉用户的
    -- 在途请求，菜单停在 spinner 永不更新。
    if state.loading ~= nil then
        -- 让位放弃恢复，字幕与音轨兜底照挂（对每个命中服务器的 WebDAV URL 都 attach +
        -- 选轨，与钩子一贯语义一致）。注意此刻 cached_dir_items 可能属于别的
        -- 目录（在途加载尚未写回状态），同名平级字幕存在误挂可能——既有语义。
        msg.verbose("恢复让位：有在途的目录加载，仅挂字幕与音轨不恢复上下文")
        subtitle_mod.attach_subs_for(play_url)
        subtitle_mod.attach_audios_for(play_url)
        schedule_embedded_sub_select()
        return
    end

    -- 会话内尚未选中服务器（本会话从未开过 WebDAV 菜单的常态）/ 当前是另一台：
    -- 切到命中那台（内部含取消在途、清浏览态、中止跨服务器批量删除）。
    -- 同一台则不动浏览态之外的一切（open_webdav_url 自己会更新目录状态）。
    if srv ~= state.current_server then
        browse_mod.select_server(state, srv)
    end

    restore_gen = restore_gen + 1
    local my_gen = restore_gen
    msg.verbose(string.format("历史直开命中服务器「%s」，恢复播放上下文：%s",
        tostring(srv.name), parent_dir))

    -- silent=true：不渲染 spinner 占位；quiet_render=true：缓存命中时菜单开着才渲染
    --（恢复只后台恢复浏览状态，绝不弹菜单）；
    -- on_ready：PROPFIND 完成/失败/缓存命中的统一回调。
    browse_mod.open_webdav_url(parent_dir, false, true, {
        quiet_render = true,
        on_ready = function(ok, hint)
            -- 守卫 1（代际，兜底防御）：当前调度下不可达（restore_gen 定义处
            -- 注释），防未来调度变更下旧恢复的迟到结果顶替新恢复
            if restore_gen ~= my_gen then return end
            -- 守卫 2（path）：播放已换文件/换集 → 迟到结果丢弃
            --（换集守卫同款语义，见 subtitle.lua mount_if_still_current）
            if (mp.get_property("path") or "") ~= play_url then
                msg.verbose("恢复回调到达时已换文件，丢弃")
                return
            end
            if not ok then
                -- 失败（404 / 断网 / 401 …）：OSD 短提示 + 日志留痕，
                -- 播放维持单文件，不强开任何菜单
                mp.osd_message("⚠️ WebDAV 目录不可达，未恢复播放列表", 2)
                msg.warn("播放上下文恢复失败：" .. tostring(hint) .. "（" .. parent_dir .. "）")
                return
            end
            -- 成功：浏览状态已由 open_webdav_url 写回（cached_dir_items /
            -- current_loaded_url / last_visited_url / dir_cache），此后打开 WebDAV
            -- 菜单即显示该目录页面（可返回/回根/排序/删除，与正常浏览完全一致）。
            -- 不重载当前文件，原地重建播放列表，再挂外挂字幕 + 内封选轨。
            build_playlist_around(play_url)
            subtitle_mod.attach_subs_for(play_url)
            subtitle_mod.attach_audios_for(play_url)
            schedule_embedded_sub_select()
        end,
    })
end

--- file-loaded 统一入口。注册点在 M.init：钩子必须在会话一开始就存在——
--  若惰性注册在 play_file 内部，从未打开过 WebDAV 菜单的会话（历史直开场景）
--  里钩子根本不存在，恢复无从谈起。对每个 file-loaded 都会执行，前置闸门
--  全部是字符串比较/表查询/属性读取，非 WebDAV 文件微秒级放行。
--  分流：
--    非 WebDAV URL → return（什么都不做）；
--    count>1（菜单点击多文件目录 / 播放列表自动连播）→ 挂字幕+选轨；
--    count==1 → 开关开则进恢复流程，开关关或严格反查不命中则回落普通挂字幕。
local function on_file_loaded()
    local path = mp.get_property("path") or ""

    -- 服务器判定：多服务器下 path 匹配任一台的 domain 即视为本 WebDAV 来源
    --（子串包含，理论上可误命中——既有语义；恢复路径另有 resolve_server 的
    -- 严格前缀反查，更严）。
    -- 不能只匹配 current_server——播放列表可能残留切服务器之前加载的条目。
    local is_webdav = false
    for _, srv in ipairs(state.servers or {}) do
        local ctx = options.server_ctx(srv)
        if ctx and path:find(ctx.domain, 1, true) then
            is_webdav = true
            break
        end
    end
    if not is_webdav then return end

    -- 分流 ①：播放列表多于 1 条 = 菜单点击装配完成 / 播放列表自动连播。
    -- commandv 同步派发、demux 异步，append 必先于 file-loaded 完成，
    -- 因此此处 count>1 恒为菜单点击路径，不进恢复。
    if (mp.get_property_number("playlist-count") or 0) > 1 then
        subtitle_mod.attach_subs_for(path)
        subtitle_mod.attach_audios_for(path)
        schedule_embedded_sub_select()
        return
    end

    -- 分流 ②③：count==1（历史直开 / 单文件目录菜单点击 / 命令行直开）。
    -- 开关关闭 → 完全走普通挂字幕；开关开启但严格反查不命中（非配置根下的
    -- URL、前缀歧义、残缺形态）→ 同样走普通挂字幕——只多几次字符串比较，
    -- 零网络请求。两条回落路径行为一致，合并书写。
    local srv, parent_dir
    if options.opts.history_restore then
        -- resolve_server 返回 (srv, ctx, parent_dir) 三元组；ctx 供字幕反查等
        -- 其他调用方使用，恢复编排不需要（凭据走 open_webdav_url 内部现算），
        -- 此处仅取 srv 与 parent_dir
        srv, _, parent_dir = servers_mod.resolve_server(state.servers, path)
    end
    if srv and parent_dir then
        M._restore_context(srv, parent_dir, path)
    else
        subtitle_mod.attach_subs_for(path)
        subtitle_mod.attach_audios_for(path)
        schedule_embedded_sub_select()
    end
end

function M.init(s)
    state = s
    mp.register_event("file-loaded", on_file_loaded)
end

function M.play_file(play_url)
    -- 在当前目录定位目标条目：单文件点击是显式意图，非视频文件也放行
    -- （video_only 只约束下方播放列表的构建范围，不拦单击）
    local target_item = nil
    for _, item in ipairs(state.cached_dir_items) do
        if not item.is_dir and item.play_url == play_url then
            target_item = item
            break
        end
    end
    if not target_item then
        mp.osd_message("⚠️ 目标文件不在当前目录", 2)
        return
    end

    local file_items, icon_str, file_label = M.collect_playlist_items(
        state.cached_dir_items, target_item, options.opts.video_only, state.sync_playlist_sort
    )

    -- 先把每个条目的显示名写入标题映射表（key 与播放列表中的 play_url 完全一致）：
    -- uosc 播放列表菜单读取该表直接显示文件名，而不是带凭据的完整链接。
    -- 先读回现有表再合并，避免清掉其他来源已写入的条目；即使未安装
    -- playlist_title_resolver.lua，该表依然会被 uosc 的 serializer 读取。
    local title_map = mp.get_property_native('user-data/playlist_title_resolver/titles') or {}
    for _, item in ipairs(file_items) do
        title_map[item.play_url] = item.name
    end
    title_map[play_url] = target_item.name
    mp.set_property_native('user-data/playlist_title_resolver/titles', title_map)

    local target_pos = nil
    for i, item in ipairs(file_items) do
        if item == target_item then
            target_pos = i - 1
            break
        end
    end
    if target_pos == nil then
        -- 目标不在同类型播放列表范围内（如 metadata / video_only=yes 的伪装后缀 / 直开字幕）：单独播放
        mp.commandv("loadfile", play_url, "replace")
        mp.osd_message(icon_str .. " 播放：" .. target_item.name, 2)
        return
    end

    if #file_items == 0 then return end

    -- 先加载目标文件（立即播放正确文件，无闪烁），再追加其余文件，最后用 playlist-move 修正位置
    local target_idx = target_pos + 1
    mp.commandv("loadfile", file_items[target_idx].play_url, "replace")
    for i = 1, #file_items do
        if i ~= target_idx then
            mp.commandv("loadfile", file_items[i].play_url, "append")
        end
    end
    if target_pos > 0 then
        -- 传 target_pos+1：playlist-move 的 index2 指向"目标条目"而非移动后下标，
        -- 当 index1(0) < index2 时移动后实际停在 index2-1（mpv 手册明确此 paradox）
        mp.commandv("playlist-move", 0, target_pos + 1)
    end

    local mode_hint = state.sync_playlist_sort
        and ("继承 WebDAV 目录排序: " .. options.sort_labels[sort_mod.get_sort_mode()]) or "名称 A→Z"
    mp.osd_message(icon_str .. " 播放列表共 " .. #file_items .. " " .. file_label .. " [" .. mode_hint .. "]", 3)
end

return M