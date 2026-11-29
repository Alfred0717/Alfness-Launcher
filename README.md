# Alfness-Launcher
与Harness-deepseek-v4.1-flash合作完成的基于命令行的Minecraft Java Windows版离线启动器

**一个单文件、开箱即用的 Minecraft Java 版启动器。**
把 JDK、游戏本体、资源、OptiFine、显卡适配全部包办，双击就能玩。

- 绿色便携，**全部逻辑都是可读的 PowerShell 源码**，改一行就生效
- 只用 Windows 自带组件（PowerShell 5.1 / .NET Framework），不装任何运行库
- 官方源下载（Mojang / Adoptium / optifine.net），不夹带修改版客户端

---

## 一、它能干什么

### 启动

| 能力 | 说明 |
| --- | --- |
| 自动装 Java | 先在本机找**版本对得上**的 JDK（Oracle / OpenJDK / 官方启动器自带的都算），找不到才下载 |
| 自动下游戏 | 官方 `piston-meta` / `piston-data` 拉取客户端、依赖库、460MB 资源对象，全程 SHA1 校验 |
| 版本随便选 | 官方清单里的任意正式版 / 快照，或者本地已经装好的任何版本 |
| 多套登录配置 | 「配置1：离线XX」「配置2：离线XXX」，选完版本再选用哪套 |
| 二次启动秒开 | 之后只做**本地完整性校验（不联网）**，文件坏了只补坏的那几个 |

### OptiFine

| 能力 | 说明 |
| --- | --- |
| 自动列版本 | 直接解析 optifine.net 下载页，列出该 Minecraft 版本官方提供的所有 OptiFine |
| 走镜像通道 | 用 `(Mirror)` 链路（`adloadx` → `downloadx`），绕开广告跳转，四级兜底 |
| 失败不挡路 | 拿不到 jar 就自动跳过，照常启动原版，只在日志里记一笔 |

### 没有显卡也能跑

| 能力 | 说明 |
| --- | --- |
| 自动识别 | 认到 NVIDIA / AMD / Intel 就用显卡；ASPEED、Microsoft Basic Display、Hyper-V 等一律走软渲染 |
| CPU 当 GPU | 自动装 Mesa3D 的 `opengl32.dll` 到 JDK 目录，用 llvmpipe 纯 CPU 渲染 |
| 不用你配 | 环境变量、DLL 位置全部自动处理 |

### 兼容别人的启动器

| 能力 | 说明 |
| --- | --- |
| 版本隔离 | 自动识别 PCL2 / HMCL 的隔离设置，隔离版本的 `--gameDir` 会正确指向版本目录，mod 和资源包才生效 |
| 直接开别人的版本 | 本地已装的版本（PCL2 / HMCL / 官方装的）**不重新下载**，直接用它自己的 json 启动 |
| 不碰你的东西 | 不动对方的 OptiFine、mod、存档；配置文件改过的也不会被覆盖 |

### 体验细节

| 能力 | 说明 |
| --- | --- |
| 实时进度 | 单行刷新：进度条 + 已下/总大小 + **实时速度** + 剩余时间 |
| 日志窗口 | 启动器自己关掉，另开一个 cmd 专门显示 Minecraft 日志，崩溃时停留 60 秒让你看清错误 |
| 右下角角标 | 游戏窗口右下角显示 `Alfness-Launcher`，进主菜单自动隐藏 |
| 单文件分发 | 只要一个 150KB 的 exe，脚本全在里面 |

---

## 二、优势

### 1. 全部逻辑可见、可改

不是编译好的黑盒。`McLauncher.ps1` 就是全部实现，2000 多行、中文注释、函数分块清晰。
想改内存策略、想换下载源、想加自己的角标文字——打开就能改，改完 `build\build.cmd` 重新打包。

### 2. 零运行库依赖

只用 Windows 自带的 **PowerShell 5.1** 和 **.NET Framework 4.x**，不需要装 Java（它会自己装）、不需要 Node、不需要 Python。
打包用的 `csc.exe` 也是系统自带的，**离线就能重新编译**。

### 3. 便携、绿色

所有数据都在 `app\` 里：设置、登录配置、日志、JDK、游戏目录。
删文件夹就是卸载，不写注册表、不留残留。

### 4. 该聪明的都聪明了

- JDK 不是无脑下载：先扫三个位置（本启动器 / Program Files\Java / 官方启动器 runtime），版本号必须精确匹配
- 显卡不是猜的：白名单判定，认不到真显卡就用 CPU
- 版本隔离不是猜的：先读 PCL2 的 `Setup.ini`、再读 HMCL 的配置、最后才看目录特征，还可以手动 `i` 覆盖
- 下载不是傻等：大文件流式带速度，小文件 48 并发

### 5. 行为可预测

每个动作都写日志（`app\logs\launcher-*.log`），启动命令原样保存成 `app\state\last-command.txt`，出问题能对着复现，不用猜。

### 6. 有测试兜底

9 个离线测试脚本 + 内置自检，**共 189 项断言**，覆盖版本解析、类路径拼装、版本隔离、向导流程、OptiFine 页面解析、JDK 检测、下载进度、jar 识别。
改完代码跑一遍就知道有没有砸坏东西。

---

## 三、怎么用

1. 把 `Alfness-Launcher.exe` 放到任意有写权限的目录（**不要放 `C:\Program Files`**）
2. 双击
3. 第一次会问四件事：**游戏目录 → 启动还是下载 → 版本 → 登录配置**

之后每次双击：

```
  ================= Minecraft =================
    [1] 启动已下载的版本（34 个）
    [2] 下载新版本
    [ s] 重新设置
    当前版本：26.1.2-OptiFine_K1_pre2
    回车 = 启动 26.1.2-OptiFine_K1_pre2
```

**回车就走人。**

### 命令行

```bat
Alfness-Launcher.exe                   :: 正常启动（弹菜单）
Alfness-Launcher.exe -Setup            :: 重新走设置向导
Alfness-Launcher.exe -GameDir "D:\MC\.minecraft"
Alfness-Launcher.exe -SkipOptiFine     :: 本次不加载 OptiFine
Alfness-Launcher.exe -ForceUpdate      :: 强刷清单 / 修复
Alfness-Launcher.exe -DeepVerify       :: 连 SHA1 一起校验
Alfness-Launcher.exe -CheckOnly        :: 只校验不启动
Alfness-Launcher.exe -DryRun           :: 只打印命令行
Alfness-Launcher.exe -SelfTest         :: 跑内置自检
```

---

## 四、适合谁

**适合**
- 想在**没有显卡的服务器 / 云主机**上跑 Minecraft（软渲染自动配好）
- 平时用 PCL2 / HMCL，但想要一个**能改、能审计**的备用启动器
- 需要**批处理 / 定时启动**（有完整命令行参数）
- 讨厌装一堆运行库，想要绿色便携

**不适合**
- 需要正版账号联机（本项目只做**离线模式**，单人 / 局域网）
- 需要 mod 管理器、整合包市场、存档云同步（用 PCL2 / HMCL 更合适）
- 需要 OptiFine 全自动安装（官方安装器必须手点一次 Install）

---

## 五、已知限制

| 限制 | 原因 |
| --- | --- |
| 只能离线玩 | 不处理微软账号登录，联机进正版验证服务器会失败 |
| OptiFine 要手点一次 | 官方安装器没有命令行静默参数 |
| 独占全屏看不到角标 | Windows 不允许外部窗口盖在独占全屏上 |
| 无显卡时帧率低 | CPU 软渲染，1080p 大约 5–15 FPS，属正常 |
| 需要桌面会话 | GLFW 要建窗口，纯后台 / 无登录会话跑不起来（RDP 可以） |
| 未签名 | 可能被杀软误报，加信任区即可 |

---

## 六、文件结构

```
Alfness-Launcher.exe          ← 只给这一个文件就能跑
app\                          ← 首次运行自动生成
  McLauncher.ps1                主逻辑
  AlfnessOverlay.ps1            右下角角标
  config.ini                    高级选项（改过的不会被覆盖）
  config.ini.template           新版默认配置
  state\                        设置、登录配置、安装清单
  logs\                         启动器日志
  runtime\                      自动下载的 JDK
  .minecraft\                   便携游戏目录（如果选了这个）
build\
  build.cmd                     重新打包 exe
  sign.cmd / sign.ps1           签名
  Program.cs                    exe 外壳源码
```

---

写在最后
如果要基于这个开发，请引用仓库链接
——Alfred Chen