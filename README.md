# LCAdvancedBackground

LiveContainer 高级后台多任务插件（dylib），当前版本 **v96**。

## 上游项目

本插件的上游项目是 [LiveContainer](https://github.com/LiveContainer/LiveContainer) —— 本项目是为 LiveContainer 开发的插件，运行在 LiveContainer 之内，依赖其多任务与 Tweaks 加载机制。感谢 LiveContainer 项目及其开发者提供的容器与多任务基础。

给 LiveContainer 加一套自己的多任务界面：悬浮球入口、卡片式任务切换、全屏运行 guest app、实时内存显示。iPhone 和 iPad 都能用，布局分别适配。
我啥也不懂，想要这个功能喊MUSE写的，有问题别问

## 功能

- **悬浮球入口**：半透明毛玻璃圆球，三圈白色同心圆。自由拖动摆放，大小可调（设置里滑杆无级调节）。放在屏幕边缘时自动半隐藏。点按时放大、松手回弹。
  - 在 LiveContainer 首页点悬浮球：没有任务时打开应用选择器（picker），有任务时打开多任务界面。
  - 在 guest app 内点悬浮球：打开多任务界面。
  - 长按悬浮球：打开设置。
- **多任务卡片**：
  - iPhone：横向滑动卡片，卡片约占屏宽 68%，左右相邻卡片露出边缘；也可切网格布局，任务越少卡片越大、铺满屏幕。
  - iPad：强制网格布局，1 个任务大卡、2 个并排、3–4 个 2×2 靠拢居中、5 个以上三列；预览保持 app 真实比例，不裁切、不拉伸。
  - 卡片只显示图标和名称，顺序按打开顺序固定，切换不重排，新打开的排在最后。
  - 上滑卡片关闭该 app，关闭后停留在多任务界面，全部关完才回首页。
  - 底部一行：左边内存汇总，中间「一键清除」，右边设置齿轮。
- **实时内存**：每个 guest app 自己上报内存占用，卡片上显示 MB 数，底部显示总计和可用内存。数据超过 10 秒没更新显示 `--`，不造假数。
- **启动遮罩**：从选择器或首页打开 app 时有启动遮罩，不闪 LiveContainer 原生多任务界面、Dock、窗口栏。
- **同时操作（可选）**：设置里打开后可直接在卡片里操作 app，点头部全屏，长按头部出菜单。默认关闭。
- **长按确认（可选）**：长按关闭类操作默认弹确认，可在设置里关掉。
- **内置 app 原生打开**：三合一 LiveContainer（LiveContainer + SideStore + StikDebug）的内置 SideStore、StikDebug **不走插件多任务通路**，点开走 LiveContainer 原生标准启动（classic 模式），不进多任务、不出遮罩。其他 app 照常走多任务。v90–v95 曾因插件接管内置 app 启动导致崩溃/打不开，v96 已修复：内置 app 启动前清掉多任务标记、传 classic=YES，插件加载时也不再强制打开多任务模式。

## 安装

1. 把 `LCAdvancedBackground.dylib` 导入 LiveContainer 的 **Tweaks**（全局 Tweaks 根目录，不要放子文件夹）。
2. 重新签名 LiveContainer。
3. 打开 LiveContainer → 设置 → 连点版本号五次 → 打开 **Load Tweaks to LiveContainer Itself**。
4. 杀掉 LiveContainer 重新打开。
5. 开启多任务模式，或用首页悬浮球打开选择器选 app。

> 只保留一个版本。多个版本 dylib 同时放在 Tweaks 里会互相套娃、出问题。升级时删掉旧版，只留新版。

## 设置

长按悬浮球，或点多任务界面右下角齿轮打开设置。主要选项：

- **首页悬浮球开关**：唯一能关插件的开关，只在 LiveContainer 首页生效。app 内和多任务界面里悬浮球强制开着，防止把自己锁在外面关不掉。
- **悬浮球大小**：滑杆无级调节。
- **同时操作**：开 = 在卡片里直接操作 app，点头部全屏、长按头部出菜单（长按关闭要点标题/头部区域）。默认关。
- **长按确认**：默认开，可关。
- 设置页顶部显示当前版本（v96）。

## 恢复方法（出问题时）

- 关掉 LiveContainer 设置里的 **Load Tweaks to LiveContainer Itself**，杀掉重开。
- 或在「文件」app 里找到 LiveContainer 容器 `Documents/Tweaks/`，删掉或改名 `LCAdvancedBackground.dylib`。
- 日志在 LiveContainer 容器 `Documents/LCAdvancedBackground.log`，排查问题看尾巴。设置里可清日志/复制日志。

## 编译

单文件 Objective-C，无第三方依赖，arm64，iOS 16+：

```sh
./build.sh
```

需要 iPhoneOS SDK（Xcode 或等价工具链）。产物 `LCAdvancedBackground.dylib` 未签名，导入 LiveContainer 后随 LiveContainer 一起签名。

## 说明

- 插件只在 LiveContainer 本体内激活（检测到 `DecoratedAppSceneViewController` 才工作），guest app 里只跑内存上报，不接管界面。
- 本项目是 LiveContainer 的第三方插件，与 LiveContainer、SideStore、StikDebug 官方无关；上游项目见上。
- 许可证：MIT。
