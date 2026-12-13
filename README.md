基于上游优秀的`mpv`配置 [mpv-config](https://github.com/dyphire/mpv-config)，针对我个人需求做了部分修改以及补充一些脚本（部分来自其他仓库,部分基本完全借助`ai`编写）

---

## 🚀 二次修改或者新增脚本说明

<details>
<summary>点击展开脚本说明</summary>

### [`autocopyshot.lua`](scripts/autocopyshot.lua)
* **功能描述**：在触发`mpv`原生视频截图的同时复制到系统剪贴板
* **[`input.conf`](input.conf)写法示例**：

```ini
Ctrl+c      script-message screenshot-subtitles-copy   #menu: 截取 > 截屏 > Autocopyshot > 同源尺寸 - 有字幕 - 无 OSD-单帧

Ctrl+alt+c  script-message screenshot-video-copy       #menu: 截取 > 截屏 > Autocopyshot > 同源尺寸 - 无字幕 - 无 OSD-单帧

Ctrl+shift+c script-message screenshot-window-copy     #menu: 截取 > 截屏 > Autocopyshot > 实际尺寸 - 有字幕 - 有 OSD-单帧
```

### [`bangumi_sync`](scripts/bangumi_sync)
* **来源**：[x-Armin/mpv_bangumi_sync](https://github.com/x-Armin/mpv_bangumi_sync)
* **功能描述**：基于`uosc`框架，同步和回传 Bangumi 观看记录
* **[`input.conf`](input.conf)写法示例**：参考原仓库说明

### [`clock.lua`](scripts/clock.lua)
* **功能描述**：实现时钟效果，显示当前系统时间、观看当前视频还需时间及视频结束时间
* **[`input.conf`](input.conf)写法示例**：

```ini
t                 script-message-to clock toggle                                                                       #menu: 其他 > 开启/关闭 时间显示
```

### [`cut_sub.lua`](scripts/cut_sub.lua)
* **功能描述**：裁剪与视频同目录下近似名称的字幕和弹幕文件
* **[`input.conf`](input.conf)写法示例**：

```ini
#                script-message cut_sub_ab                                                                              #menu: 截取 > 字幕&弹幕 > 标记 A/B 点
#                script-message cut_sub_clear                                                                           #menu: 截取 > 字幕&弹幕 > 清除标记
```

### [`dir_subs.lua`](scripts/dir_subs.lua)
* **功能描述**：记录和恢复视频的字幕大小和位置状态，会影响同目录下所有视频的字幕状态

### [`embedded-lyrics.lua`](scripts/embedded-lyrics.lua)
* **功能描述**：自动提取音乐文件中的内嵌歌词并以字幕形式加载
* **[`input.conf`](input.conf)写法示例**：

```ini
#                script-message embedded-lyrics-toggle                                                                  #menu: 功能 > 歌词 > 开/关 自动加载内嵌歌词
#                script-message embedded-lyrics-save                                                                    #menu: 功能 > 歌词 > 提取并保存内嵌歌词
```

### [`extract_fonts.lua`](scripts/extract_fonts.lua)
* **功能描述**：导出视频中的内封字体
* **[`input.conf`](input.conf)写法示例**：

```ini
Ctrl+S           script-binding extract-fonts                                                                           #menu: 截取 > 视频 > 提取MKV视频内封字体
```

### [`music-reset.lua`](scripts/music-reset.lua)
* **功能描述**：检测到带封面的音频文件时，自动将播放进度重置到开头，解决历史记录脚本对音乐文件恢复进度的问题

### [`skip_sponsorblock.lua`](scripts/skip_sponsorblock.lua)
* **功能描述**：参考上游 [chapterskip.lua](https://github.com/dyphire/mpv-config/blob/master/scripts/chapterskip.lua) 与 [sponsorblock_minimal.lua](https://github.com/dyphire/mpv-config/blob/master/scripts/sponsorblock_minimal.lua)，实现流媒体播放时识别 B 站和 YouTube 的各种特殊片段，插入章节信息并提供交互按钮。可配合油猴脚本 [play-with-mpv](https://github.com/Ladersbt/userscript/tree/main/play-with-mpv)（参考修改自 [akiirui/userscript](https://github.com/akiirui/userscript/tree/main/play-with-mpv) 和 [LuckyPuppy514/external-player](https://github.com/LuckyPuppy514/external-player)）使用，在上游基础上增加了若干功能并调整了 UI

### [`speed_manager.lua`](scripts/speed_manager.lua)
* **功能描述**：记录和恢复播放速度，支持回档至上次速度
* **[`input.conf`](input.conf)写法示例**：

```ini
KP1              script-message toggle_speed; script-message-to uosc flash-speed                                        #menu: 播放 > 速度调整 > 速度 重置/恢复
```

### [`sub_export.lua`](scripts/sub_export.lua)
* **功能描述**：在上游 [sub_export.lua](https://github.com/dyphire/mpv-config/blob/master/scripts/sub_export.lua) 基础上实现导出 SRT 字幕的同时自动转换并生成一份 ASS 字幕
* **[`input.conf`](input.conf)写法示例**：

```ini
CTRL+s           script-message-to sub_export export-selected-subtitles                                                 #menu: 字幕 > 导出当前内封字幕
```

### [`uosc`](scripts/uosc)
* **来源**：整合 [上游](https://github.com/dyphire/mpv-config/tree/master/scripts/uosc) 和 [hooke007/mpv_PlayKit](https://github.com/hooke007/mpv_PlayKit/tree/main/portable_config/scripts/uosc) 特性

### [`uosc_webdav`](scripts/uosc_webdav)
* **来源**：参考修改自 [webdav.lua](https://gist.github.com/HedioKojima/fdbfdd73570650b01c809afb5ae7829b)
* **功能描述**：基于`uosc`框架，实现 WebDAV 远程目录浏览与播放：
  * **多服务器管理**：列表切换、`mp.input` 问答录入、剪贴板整串导入、测试连接、`default_server` 直入；菜单改动可写盘（`persist_changes`）
  * **目录浏览**：多种排序（含继承 WebDAV 目录排序）、菜单实时搜索、方向键导航（右键激活选中项、左键/退格返回上一级）
  * **播放高亮与光标定位**：正在播放的文件及其上级目录在列表中高亮（删除模式显示「播放中」）；打开菜单时光标优先落在正在播放的条目，从子目录返回时优先落回原子目录；菜单保持打开期间连播切集会原地刷新高亮。高亮依赖 uosc 菜单项的 `active` 字段
  * **连播列表**：按所点条目的类型装配同目录连播列表——点视频只收视频、点音频只收音频；其它扩展名在 `video_only=yes` 时单文件播放，`video_only=no` 时按同扩展名聚合连播（如改了扩展名的 `.pdf`/`.dat`）；nfo、字体、校验等辅助文件始终不入列。未配置时按 `video_only=yes` 处理
  * **字幕与外挂音轨**：自动匹配挂载外挂字幕（同目录平级 + `subs`、`字幕` 等字幕文件夹）与外挂音轨（同目录平级 + `audio`、`音轨` 等音轨文件夹，评论轨不抢主音轨），内封字幕按语言优先级自动选轨；字幕文件点击主行或 ➕ 按钮即挂载为字幕轨，音频文件点 ➕ 按钮挂载为音轨（`cached` 原生去重，支持跨目录/跨服务器；无正在播放的视频时仅 OSD 提示，菜单保持打开）
  * **凭据兼容**：账号密码中的特殊字符（如邮箱账号的 `@`）自动做百分号编码，录入地址时内嵌的账号密码自动拆出；支持无账号密码的匿名服务器
  * **删除**：单文件删除与多选批量删除，均带确认；批量删除有进度提示
  * **历史直开自动恢复**：从历史/收藏等入口直开 WebDAV 视频时自动恢复播放上下文——后台读取父目录恢复浏览状态（此后打开 WebDAV 菜单停在该目录）、不重载当前文件原地重建连播列表并挂载字幕与外挂音轨。仅当 URL 命中已配置服务器且播放列表仅 1 条时触发（`file-loaded` 自动生效，无键位/菜单入口），目录不可达时 OSD 短提示并降级单文件播放。默认开启，`history_restore=no` 关闭
* **[`input.conf`](input.conf)写法示例**：

```ini
#                script-message open-webdav                                                                             #menu: 导航 > WebDAV > 打开 WebDAV 目录
Q                script-message open-webdav-root                                                                        #menu: 导航 > WebDAV > 回到 WebDAV 根目录
q                script-message webdav-back                                                                             ## 返回上一级
c                script-message webdav-cycle-sort                                                                       #menu: 导航 > WebDAV > 切换 WebDAV 目录排序
#                script-message webdav-toggle-sync-sort                                                                 #menu: 导航 > WebDAV > 开/关 继承 WebDAV 目录排序
#                script-message webdav-toggle-video-only                                                                #menu: 导航 > WebDAV > 开/关 仅播放视频
#                script-message webdav-open-servers                                                                     #menu: 导航 > WebDAV > 管理 WebDAV 服务器
#                script-message webdav-toggle-persist                                                                   #menu: 导航 > WebDAV > 开/关 改动持久化
```

* **配置**：[`script-opts/uosc_webdav.conf`](script-opts/uosc_webdav.conf)（开关与默认服务器）+ `script-opts/uosc_webdav_servers.json`（多服务器列表，运行时生成；缺失或损坏时自动回退 conf 里的单服务器配置）

> **Note**: 旧单文件 [`uosc_webdav.lua`](scripts/uosc_webdav.lua) 已由群组版本（[`scripts/uosc_webdav/`](scripts/uosc_webdav) 目录）替代
>
> 群组版本新增**模块依赖**：公共写盘模块 [`script-modules/conf-persist.lua`](script-modules/conf-persist.lua)——菜单里改动的开关由它原位写回 [`script-opts/uosc_webdav.conf`](script-opts/uosc_webdav.conf)。部署时需连同 [`script-modules/`](script-modules) 目录一起放置，缺失时启动会 OSD 报错并给出补拷指引。

### [`uosc_history`](scripts/uosc_history)
* **来源**：[Koopex/uosc_history_menu](https://github.com/Koopex/uosc_history_menu)
* **功能描述**：基于`uosc`框架，实现历史记录与收藏夹功能；收藏夹独立存储于单独文件（[`script-opts/uosc_history.conf`](script-opts/uosc_history.conf) 中可配置路径），便于手动预设与编辑；搜索支持 `*` 通配符
* **收藏夹迁移逻辑**：
  * 首次运行（无任何文件）：空收藏，退出后生成历史与收藏两个独立文件
  * 迁移场景（旧文件含收藏、新收藏文件不存在）：自动从旧文件加载收藏，退出时写入新文件
  * 向后兼容：`storage.load()` 仍返回旧文件中的 `bookmark_entries` 作为迁移回退源；`storage.save()` 不再写入该字段，首次保存后历史文件中的旧收藏数据自动清理
* **[`input.conf`](input.conf)写法示例**：参考原仓库说明

> **Note**: 已由群组版本替代（[`scripts/uosc_history/`](scripts/uosc_history) 目录）

### [`winisland.lua`](scripts/winisland.lua)
* **功能描述**：与 [WinIsland](https://github.com/Eatgrapes/WinIsland) 联动以在 mpv 播放音乐时实现类似手机音乐软件的灵动岛效果

</details>

---

## 🔄 与上游同步说明
* 只保留和跟进经过二次修改后的上游脚本

## 🤝 致谢

* 感谢上游项目 [mpv-config](https://github.com/dyphire/mpv-config) 的优秀`mpv`配置
* 感谢 mpv 社区中的各位脚本开发者，收录了一些他们编写的实用脚本
* 感谢 mpv 社区中提供灵感与参考的各位，除了上游项目，还参考和借鉴了许多 github 内仓库中的`mpv`脚本