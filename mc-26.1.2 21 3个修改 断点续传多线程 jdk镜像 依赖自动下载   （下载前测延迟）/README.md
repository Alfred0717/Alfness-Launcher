# Minecraft Java 一键启动器（通用版）

双击 `start-minecraft.bat`，第一次会问你三件事：**离线玩家名 / Minecraft 版本 / 要不要 OptiFine**。
选完自动保存，以后每次双击就是「校验 + 启动」。

同一套脚本通吃两种情况：**没显卡的服务器**（自动装 Mesa，用 CPU 软渲染）和**有核显/独显的机器**（直接用显卡）。

## 文件说明

| 文件 | 作用 |
| --- | --- |
| **`Alfness-Launcher.exe`** | **双击这个**。单文件，脚本都打包在里面 |
| `start-minecraft.bat` | 备用入口（直接跑同目录的 .ps1，调试用） |
| `McLauncher.ps1` | 主逻辑 |
| `AlfnessOverlay.ps1` | 游戏窗口右下角的角标 |
| `config.ini` | 高级选项 |
| `介绍.md` | 功能与优势介绍（给别人看的那份，**不打包进 exe**） |
| `build\` | exe 的源码和打包脚本（`build.cmd` 重新生成 exe） |
| `tests\` | 离线测试脚本（改完代码可以跑一下） |

### exe 怎么工作

exe 里嵌入了 `McLauncher.ps1`、`AlfnessOverlay.ps1`、`config.ini`、`README.md`、`start-minecraft.bat`。
运行时释放到**exe 同目录的 `app\`** 下（放不下就退到 `%LOCALAPPDATA%\Alfness-Launcher\app`），然后调用
`powershell -File app\McLauncher.ps1`，把参数原样传进去。

所以数据都在 `app\` 里：

```
Alfness-Launcher.exe
app\
  McLauncher.ps1  AlfnessOverlay.ps1  start-minecraft.bat
  config.ini                              ← 你改过的不会被覆盖
  config.ini.template                     ← 新版默认配置，供对比
  state\                                   ← 设置、登录配置、安装清单
  logs\                                    ← 启动器日志
  runtime\                                 ← 自动下载的 JDK
  .minecraft\                              ← 便携游戏目录（如果选了便携）
```

给朋友的只需要**一个 exe**。改了脚本想重新打包：跑 `build\build.cmd`。

运行时自动生成：`runtime\`（JDK）、`.minecraft\`（游戏）、`state\`（设置 + 文件清单）、`logs\`（日志）。

> 放在**有写权限**的位置（如 `D:\Minecraft\`），别放 `C:\Program Files\`。路径里有中文和空格没问题。

## 第一次运行

### 1. 游戏目录

```
  -- 游戏目录（.minecraft） --
        1 = 本目录下的 .minecraft（便携，推荐）
        2 = 官方启动器的 %APPDATA%\.minecraft（已存在，可复用存档 / 资源包）
        3 = 手动输入路径
```

选 2 就能直接接着官方启动器那套存档 / 资源包 / 光影包用。
命令行也能指定：`start-minecraft.bat -GameDir "D:\MC\.minecraft"`。

### 2. 接下来做什么（**只有这个目录里已经有版本时才会问**）

选完目录会立刻扫一遍本地版本。如果已经有已下载的版本：

```
  这个目录里已经有 34 个已下载的版本
  -- 接下来做什么 --
    [1] 启动已下载的版本
    [2] 下载新版本
```

- 选 **1** → 直接列本地版本挑一个启动，**不会让你重下任何东西**
- 选 **2** → 走下载流程

目录里一个版本都没有时，跳过这一问，直接进下载流程。

### 3. 选版本

- **启动**分支：列本地已下载的版本（`26.1.2-OptiFine_K1_pre2` / `1.21.11-Fabric` / …），序号或版本名都能选
- **下载**分支：列官方正式版清单，已下载的标 `已装`

### 4. OptiFine（只有下载分支才问）

自动读取 <https://optifine.net/downloads> 里**这个版本**官方提供的 OptiFine：

```
        [ 0] 不装 OptiFine（只玩原版）
        [ 1] OptiFine HD U K1 pre2     22.06.2026
        [ 2] OptiFine HD U K1 pre1     09.06.2026
```

选了某个的话，安装时会弹一次官方安装器，**需要点一次 Install**（官方没有静默参数）。

### 5. 额外组件（只有下载分支才问）

OptiFine 选完之后**逐个**问，回车就是不装：

```
  -- 额外组件（逐个询问，回车 = 不装） --
    给 26.1.2 装 Fabric 加载器？ [y/N]
    顺带下载 Fabric API？ [Y/n]        ← 只有上面答 y 才会问
    装 Forge？ [y/N]
```

| 组件 | 从哪来 | 做了什么 |
| --- | --- | --- |
| **Fabric 加载器** | `meta.fabricmc.net` 官方 meta | 取它给的版本 JSON（`inheritsFrom` 原版）+ 把它自带的库下到 `libraries\`，生成 `versions\fabric-loader-<loader>-<mc>\` |
| **Fabric API** | Modrinth 官方 API | 找 `fabric-api` 里匹配该 MC 版本 + `fabric` 加载器的文件，下到该版本的 `mods\` |
| **Forge** | `maven.minecraftforge.net` | 下官方安装器，用 `java -jar forge-*.jar --installClient` 装，再把它生成的版本目录收进当前游戏目录 |

几点说明：

- 装过就**不会重复装**（Fabric/Forge 按版本目录认，Fabric API 按 `mods\fabric-api-*.jar` 认）
- 选过之后只**生效一次**，装完这三个开关会自动改回 `false`，之后启动直接指向加载器版本
- **OptiFine 和 Fabric/Forge 一般不能叠加**：同时选了会提示，并自动让 OptiFine 不参与
- 某个组件装失败**不影响启动**——日志里记一笔，继续往下走

### 6. 离线玩家名

3–16 位，字母 / 数字 / 下划线。回车用默认值。

⚠️ 离线 UUID 是按名字算的，**改名等于换玩家**，旧存档的背包会留在旧名字身上。

## 下载源（这决定快不快）

默认 `download_source = mirror`：**下载开始前先测一次延迟**（TCP 连 443，各采样 2 次取最快），
默认用 BMCLAPI 镜像，但**官方延迟更低就整个会话走官方**。之后再叠加"连续失败 3 次回官方"的兜底。

```
测延迟：镜像 35 ms / 官方 480 ms → 用镜像
测延迟：镜像 320 ms / 官方 60 ms → 官方更快，本次全部走官方源
测延迟：镜像 连不上 / 官方 90 ms → 官方更快，本次全部走官方源
```

| 值 | 说明 |
| --- | --- |
| `mirror` | 先用镜像，连续失败 3 次回官方（**默认**） |
| `official` | 一开始就用 Mojang 官方 |

镜像地址映射（按 BMCLAPI 官方文档）：

```
libraries.minecraft.net/xxx        → <镜像>/maven/xxx
maven.fabricmc.net/xxx             → <镜像>/maven/xxx
maven.minecraftforge.net/xxx       → <镜像>/maven/xxx
resources.download.minecraft.net/xx/hash → <镜像>/assets/xx/hash
piston-meta / piston-data / launchermeta / launcher → 只换域名，路径不变
meta.fabricmc.net/xxx              → <镜像>/fabric-meta/xxx
```

注意 BMCLAPI 对大文件会先 302 到 OpenBMCLAPI 节点或 `mirrors.cernet.edu.cn/bmclapi/...`，
客户端必须跟随重定向（本启动器已开）。

JDK（Adoptium）、Modrinth、OptiFine 不走镜像，仍是官方地址。

某个文件镜像上没有时，会立刻用官方地址重试一次，不会卡住。

## 下载时会看到什么

单个文件是流式的，边下边刷新一行：

```
  client.jar [##########----------]  46.2%   17.6 MB / 38.1 MB   6.4 MB/s   ETA 0m03s
```

- 大文件（客户端 jar 38MB、JDK 200MB 等，≥8MB）走**分片并行下载**：用 HTTP Range 把文件切成 2–16 段（按 8MB 一片、上限取 download_threads），多条连接同时拉，再按顺序合并。单连接被限速时提升最明显
- 服务器不支持 Range 就自动退回单连接流式，不会失败
- 几千个小资源文件走**滚动窗口并发**：始终保持 N 个请求在飞，**每完成一个就刷一次速度**
- **自动调速**：如果测到 2.5 秒内平均速度低于 400 KB/s 且还有很多文件，并发自动翻倍（16 → 32 → 64，最多提 3 次），日志里会写"当前 xxx/s，偏慢，并发提到 32 线程"
- 速度是瞬时值做了指数平滑，不会乱跳；网络断了会自动重试（最多 3 次）

并发数按下载源分开设（大文件分片数也用它，上限 64）：

```ini
download_threads_mirror   = 16   # 国内镜像（BMCLAPI / 清华 / 中科大）
download_threads_official = 64   # 官方（Mojang / Adoptium / GitHub）
```

上限 64，下限 1，填 0 或乱填会自动夹到合理值。

## 然后自动做的事

1. **找 Java** — 先在本机找**版本对得上**的 JDK（Oracle / OpenJDK / 官方启动器自带的都算），找不到才下载。详见下面「JDK 检测」。
2. **下原版** — 官方 `piston-meta` / `piston-data` / `libraries.minecraft.net` / `resources.download.minecraft.net`，约 500MB，带 SHA1 校验 + 48 并发。
3. **下 OptiFine**（如果选了）— 走官方 `(Mirror)` 链路。
4. **装 Mesa**（仅限没有显卡的机器）— 把 `opengl32.dll` 放进 JDK 的 `bin`。
5. **装 OptiFine**（如果选了）— 弹安装器，点一次 Install，脚本轮询检测到就自动继续。
6. **启动**。

## JDK 检测

**不会无脑下载。** 需要哪个 Java 版本由游戏版本的 JSON 决定（26.1.2 是 Java 25，1.21.11 是 Java 21…），脚本按这个去本机找：

| 来源 | 位置 |
| --- | --- |
| 本启动器自己装的 | `runtime\jdk<主版本>` |
| **Oracle** | `C:\Program Files\Java\jdk-25` / `jdk-21` / `jre1.8.0_x` … |
| 其它发行版 | `Eclipse Adoptium`、`Microsoft`、`Amazon Corretto`、`Zulu`、`BellSoft`、`Semeru` |
| **官方启动器自带** | `%APPDATA%\.minecraft\runtime\java-runtime-*\windows-x64\...` |

每个候选都会真的跑一次 `java -version` 取主版本号，**必须完全等于**该游戏版本要求的版本才算数（Java 21 跑不了 26.1.2，Java 26 也不一定兼容 Mojang 的启动参数）。

找到了就打印：

```
[OK] 检测到本机已有的 Java 25：C:\Program Files\Java\jdk-25.0.4.1
```

都没有才下载 Temurin 到 `runtime\jdk<主版本>`。

想钉死某个 JDK：`config.ini` 里取消注释 `jdk_dir = D:\Java\jdk-25`（但仍会校验版本号，对不上会忽略并继续找）。

## 第二次及以后

双击后先问你要干什么：

```
  ================= Minecraft =================
    [1] 启动已下载的版本（34 个）
    [2] 下载新版本
    [ s] 重新设置（目录 / 名字 / OptiFine）
    当前版本：26.1.2
    回车 = 启动 26.1.2
```

- **回车** → 直接启动当前版本（只查本地，不联网）
- **[1]** → 列出本地已下载的版本，挑一个启动
- **[2]** → 列出官方正式版清单，挑一个下载
- **[s]** → 重开设置向导

### [1] 已下载列表

```
  ========== 启动已下载的版本 ==========
    [1] 26.1.2-OptiFine_K1_pre2        OptiFine   ← 当前
    [2] 1.21.11-Fabric 0.19.2          OptiFine
    [3] 1.17.1                         原版
    [ i] 手动切换当前版本的隔离状态
    [ b] 返回
```

选序号或直接输版本名都行；`i` 改隔离状态，`b` 回上一层。

### [2] 下载列表

```
  ========== 下载新版本 ==========
    [ 1] 26.3         2026-09-15
    [ 2] 26.1.2       2026-04-09  已装
    [ 3] 1.21.11      2025-12-09  已装
    [ m] 手动输入版本号（正式版 / 快照都行）
    [ b] 返回
```

已下载的会标 `已装`，挑它们**等于直接启动**，不会重新下载。
挑一个没装过的才会进入下载流程（先问 OptiFine，再开始下载）。

选完只做**本地完整性校验**：比对 `state\install-manifest.json`，通过就直接启动。文件坏了只补坏的那几个。

嫌每次多按一次回车：`config.ini` 里 `ask_version = false`，就变成纯一键启动。

```bat
start-minecraft.bat                 :: 日常：版本列表 → 校验 → 启动
start-minecraft.bat -Setup          :: 重新设置 名字 / 版本 / OptiFine
start-minecraft.bat -SkipOptiFine   :: 这次不加载 OptiFine
start-minecraft.bat -ReinstallOptiFine
start-minecraft.bat -DeepVerify     :: 连 SHA1 一起校验
start-minecraft.bat -CheckOnly      :: 只校验不启动（不弹版本列表）
start-minecraft.bat -ForceUpdate    :: 强制刷新官方清单 / 修复
start-minecraft.bat -DryRun         :: 只打印启动命令行（不弹版本列表）
start-minecraft.bat -SelfTest       :: 跑内置自检
```

## 游戏窗口右下角的角标（默认关闭）

> **默认 `badge = false`，不启用。**
> 这个功能的透明背景在部分显卡 / 渲染环境下不生效，会变成一个盖在加载页上的**黑块**，
> 所以默认关掉了。想试再改成 `true`。

打开后：Minecraft 加载完（窗口出来）时，窗口**右下角**叠一行 `Alfness-Launcher`，
**进主菜单（单人游戏 / 多人游戏）后自动隐藏**。

实现是一个置顶、点击穿透的小窗口，跟着游戏窗口移动：不挡操作、不抢焦点、最小化时隐藏、游戏退出后消失。
**全屏独占模式下看不到**（系统不允许外部窗口盖在上面）。

### 怎么判断"加载完了"

游戏没有专门日志说"到主菜单了"，所以用两个信号：

1. **Realms 可用性检查** —— 只有进主菜单才会跑，日志里出现 `RealmsAvailability` / `Couldn't connect to realms` 就立刻隐藏
2. **日志停止增长** —— 资源加载完成后游戏停在主菜单，`latest.log` 不再变大；连续 3 秒没新增、且距角标出现已 8 秒，就隐藏

```ini
badge = false                # 默认关
badge_text = Alfness-Launcher
badge_hide_on_menu = true    # false = 一直显示到游戏退出
```

### 和「品牌名」的区别

游戏里有两处可以放自己的名字，别搞混：

| | 是什么 | 在哪显示 | 默认 | 26.1 之后 |
| --- | --- | --- | --- | --- |
| `launcher_brand` | 传给游戏的 `-Dminecraft.launcher.brand`，原理同 PCL 的「自定义信息」 | 主界面左下角 / F3 左上角 | **开** | Mojang 移除了这个显示，填了也不显示 |
| `badge_text` | 本项目自己画的浮层 | 游戏窗口右下角（加载期间） | **关** | 能用（但透明可能失效） |

```ini
launcher_brand = Alfness-Launcher
```

所以现在的状态是：**1.21.x 及以前能看到 `(Alfness-Launcher)` 品牌名；26.1 及以后什么都没有**
（Mojang 删了官方通道，浮层又因为黑块问题默认关了）。

想调角标：字号、颜色、位置偏移在 `AlfnessOverlay.ps1` 里（`$fontSize`、`ForeColor`、末尾 `-4 / -3`），
三个判定阈值（8 秒 / 3 秒 / 120 秒兜底）也在那个文件里。

## 启动后的窗口

默认 `log_window = true`：**启动器窗口自己关掉，另开一个 cmd 窗口跑游戏**，Minecraft 的日志就打在那边。

```
 ------------------------------------------------------------
  Minecraft 26.1.2-OptiFine_K1_pre2
  This window shows the game log.
  Closing this window will also stop Minecraft.
 ------------------------------------------------------------
[21:26:04] [main/INFO]: Launching target 'fabricclient' with arguments [...]
...
 ============================================================
  Minecraft exited with code 1
  Window stays open 60 seconds so you can read the error.
 ============================================================
```

- 用 `start` 开的窗口，**真正独立的控制台**，启动器窗口关掉不影响游戏
- 报错退出时窗口会停 60 秒（正常退出停 3 秒），不会一闪而过
- 每次启动会把完整命令写进 `state\run-last.cmd`，它自带 `cd /d` 切目录，**可以直接双击复现**
- 想完全静默（后台 `javaw`，不弹窗口）：`log_window = false`；
  这时还想在启动器窗口里看输出就开 `keep_console = true`

> 两个坑踩过：`pause` 在 stdin 被重定向时会立刻返回（窗口闪一下就没）；直接
> `Start-Process` 一个 .cmd 时子进程可能挂在启动器的控制台上，父窗口一关就被带走。
> 现在用 `start` 开新控制台 + `ping` 做延时，两个问题都绕开了。

## 登录配置（多套离线账号）

第一次运行时填的玩家名会**自动存成「配置1」**（`state\profiles.json`）。
以后每次**选完版本**都会问用哪套：

```
  -- 选择登录配置 --
    [1] 配置1：离线999        ← 当前
    [2] 配置2：离线Extra_1
    [3] 新建配置
    选择 [1/3]，回车 = 当前
```

- 只有**一套**配置时不会问，直接用
- 选 `新建配置` 会再问一次名字，存成 `配置N`
- 名字重复不会新建第二份，直接复用已有的那套
- 选中的那套会覆盖 `settings.json` 里的 `username`，下次默认还是它

配置文件长这样（`state\profiles.json`）：

```json
{
  "profiles": [
    { "id": 1, "name": "配置1", "username": "999",     "created": "..." },
    { "id": 2, "name": "配置2", "username": "Extra_1", "created": "..." }
  ]
}
```

> 离线 UUID 是按名字算的，**不同配置 = 不同玩家**，各自的存档进度互不相干。

## 版本隔离（mods / 资源包分版本放）

不同电脑上的 `.minecraft` 可能来自不同启动器（PCL2 / HMCL / 官方 / 手搓），里面隔离和公用的版本混着放。
脚本**不绑定任何启动器**，按下面四级判定，任何一台机器都能用：

| 优先级 | 依据 | 说明 |
|---|---|---|
| 1 | `config.ini` 的 `version_isolation` | `always` / `never` 一锤定音，压过一切 |
| 2 | `versions\<版本>\.mclauncher-isolation` | 单个版本手动纠正，内容写 `isolated` 或 `shared` |
| 3 | 启动器自己的记录 | PCL2 的 `PCL\Setup.ini`（`VersionArgumentIndieV2` / `VersionArgumentIndie`）、HMCL 的 `hmcl.json` → `versionConfigs[].independent`、`hmclversion.cfg` |
| 4 | 目录内容特征 | 版本目录里有 `mods` / `resourcepacks` / `saves` / `shaderpacks` / `options.txt` / `config` 就算隔离 |

第 4 级是真正的兜底：**不管哪个启动器做的隔离，都会在版本目录里留下这些文件夹**。

判定结果决定 `--gameDir`：

| 指向 | 隔离版本 | 公用版本 |
|---|---|---|
| `--gameDir` | `<.minecraft>\versions\<版本>` | `<.minecraft>` |
| `--assetsDir` | `.minecraft\assets`（始终公共） | 同左 |
| `-cp` 类路径 | `.minecraft\libraries`（始终公共） | 同左 |
| natives | `.minecraft\natives\<版本>` | 同左 |

### 判错了怎么办

启动时菜单里按 **`i`** 直接切换当前版本的隔离状态：

```
    [ n] 安装 / 下载其它版本…
    [ s] 重新设置（目录 / 名字 / 版本 / OptiFine）
    [ i] 切换 26.1.2 的隔离状态（现在：公用）
```

切换会把结果写到 `versions\<版本>\.mclauncher-isolation`，永久生效、换电脑带回目录也跟着走。
也可以直接改 `config.ini` 的 `version_isolation`：`auto`（默认）/ `always` / `never`。

## 用别家启动器装的版本

如果某个版本是你用 PCL2 / HMCL / 官方启动器装的（`.minecraft\versions\<版本>\` 里有 json 和 jar），
脚本**直接用它自己的 json 启动，不重新下载**，也不碰它自带的 OptiFine / mod：

```
[STEP] == 使用本地已有版本 26.1.2-OptiFine_K1_pre2（不重新下载） ==
[OK  ] 检测到本机已有的 Java 25：C:\Program Files\Java\jdk-25.0.4.1
[OK  ] 版本隔离：游戏目录 → D:\Minecraft\.minecraft\versions\26.1.2-OptiFine_K1_pre2
```

版本菜单里会标出来：`[1] 26.1.2-OptiFine_K1_pre2   隔离+OptiFine`。
列表超过 20 个时可以直接输入版本名选中。

## OptiFine 下载细节

官方有两个按钮：

- **Download** → `adfoc.us` 广告跳转，中间还夹一层，脚本不碰。
- **(Mirror)** → `optifine.net/adloadx?f=<文件>`，**不经过广告站**，一般 302 到 `downloadx?f=<文件>&x=<令牌>`，重定向完直接就是 jar。

脚本走 **(Mirror)**，依次尝试：

1. `adloadx?f=<文件>` 直连（跟随重定向）
2. 上一步若返回网页，从里面抠出 `downloadx?f=...&x=...` 再下一次
3. `config.ini` 里的 `optifine_url`（从浏览器抓到的完整链接）
4. `downloadx?f=<文件>` 直连

每一步都验文件头是不是 `PK`（zip/jar），拿到网页就换下一个。**全部失败就自动跳过 OptiFine，照常启动原版**，只在日志里记警告——不会卡住你。

要更稳的话：浏览器下好 jar，填 `config.ini` 的 `optifine_jar_path`，跟令牌完全无关。

## 显卡：自动判断

判定是**白名单**：检测到 `Intel(R)` / `AMD Radeon` / `NVIDIA` 才用硬件 OpenGL，其他（ASPEED 服务器 BMC、Microsoft Basic Display、Hyper-V、VMware、查不到）一律装 Mesa 走 CPU。

- 有显卡：不下载 Mesa，不需要 7-Zip。
- 无显卡：Mesa 的 `opengl32.dll` 落在 `runtime\jdk25\bin`，并设 `GALLIUM_DRIVER=llvmpipe`。

**远程桌面是个例外**：RDP 会话里硬件 OpenGL 通常只有 1.1，MC 会崩在 `GLFW error` 或黑屏。
这时把 `config.ini` 的 `software_gl` 改成 `always`，改走 CPU 渲染。

## 配置分工

| 文件 | 管什么 |
| --- | --- |
| `state\settings.json` | 向导的答案（名字 / 版本 / OptiFine），**优先级高** |
| `config.ini` | 内存、显卡模式、目录、兜底链接等 |

想改名字/版本/OptiFine → `-Setup`。
想改内存/显卡 → 直接编辑 `config.ini`。

## 给 exe 签名

Windows 看一个 exe 可不可信，看的是**代码签名证书**，不是文件名。有两条路：

### 路线 A：自签名（免费，只适合自己用）

```bat
cd build
sign.cmd
```

它做的事：

1. 生成一张 5 年期的代码签名证书（`CN=Alfness Launcher`），存进 `当前用户\个人`
2. 导出成 `Alfness-Launcher.cer`
3. 把这证书导入「**当前用户 → 受信任的根证书颁发机构**」（只有这台机器信）
4. 用 `Set-AuthenticodeSignature` 签名，带时间戳
5. 验证并打印状态

**局限**：别人拿到你的 exe 仍然会警告——因为他们的电脑里没有这张自签证书。
想给别人用，把 `Alfness-Launcher.cer` 一起发过去，让他们手动导入到「受信任的根」。

> 自签名**不能让杀软闭嘴**。360/火绒 判定看的是行为特征和信誉，不是有没有签名。

### 路线 B：正式证书（要给很多人用时）

1. 找 CA 买代码签名证书（DigiCert / Sectigo / SSL.com），约 ¥1000–3000/年
2. **2023 年 6 月起，OV/EV 证书必须放硬件 UKey 或云 HSM**，不能再下载 pfx
3. 用 CA 给的工具（或 `signtool`）签名：

```bat
signtool sign /sha1 <证书指纹> /fd sha256 /tr http://timestamp.digicert.com /td sha256 Alfness-Launcher.exe
```

`signtool.exe` 在 Windows SDK 的「Signing Tools for Desktop Apps」里，或者装 Visual Studio 时勾上。

- **EV 证书**：SmartScreen 立刻就有信誉，双击不弹警告
- **OV 证书**：刚开始还是会弹，要下载量攒几周才消

如果你已经有 pfx（比如从 UKey 导出过），可以直接：

```bat
cd build
sign.cmd -PfxPath D:\cert\mycert.pfx -PfxPassword 你的密码
```

### 其实你可能不需要签名

自己用的话，签名解决不了什么——真正烦人的是杀软误报，而签名不影响它。更实际的做法：

- Windows Defender：设置 → 病毒和威胁防护 → 排除项 → 添加 `D:\Java harness\mc-26.1.2` 文件夹
- 360/火绒：信任区里加同一个路径
- 或者干脆用 `start-minecraft.bat` 当入口（脚本文件不会被当 PE 扫描得那么狠）

## 排查

日志：`logs\launcher-*.log`（脚本）、`.minecraft\logs\latest.log`（游戏）。

| 现象 | 处理 |
| --- | --- |
| 向导里读不到版本列表 | 没网或 Mojang 被墙；可以选「手动输入版本号」 |
| OptiFine 那步跳过 | 正常降级。看日志里 4 个入口各自失败原因，或用 `optifine_jar_path` 手动指定 |
| `GLFW error` / 黑屏 | 多半是 RDP 里跑，改 `software_gl = always` |
| 改版本后启动失败 | 换版本会重新下载该版本文件；`-ForceUpdate` 重来一次 |
| 提示文件缺失 | `start-minecraft.bat -ForceUpdate` |
| Java 版本报错 | 删掉 `runtime\jdk25` 重跑 |

## 注意

- 离线模式只适合**单人 / 局域网**，联机进正版验证服务器需要正版账号。
- 下载的都是官方文件（Mojang CDN、Adoptium、optifine.net），不含修改版客户端。
- OptiFine 预览版可能与 Forge 不兼容，官方页面有标注。
