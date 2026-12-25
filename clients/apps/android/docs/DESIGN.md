# comma-android 视觉规范

视觉以 Mac 客户端为准。本文把 Mac 客户端的设计 token 映射到 Android。

- 来源：`clients/packages/ui/src/tokens/`（Figma 文件 `VnkgBb2xCr5bRp4KHrLrqs`）和聊天页样式 `clients/packages/app/src/styles.css`。token 有变化时，以 `clients/packages/ui` 为准。
- 单位换算：CSS 的 px 对应 Android 的 dp。字号的 px 对应 sp。
- 具体取值在代码里：颜色在 `res/values/colors_tokens.xml` 和 `res/values-night/colors_tokens.xml`，间距和圆角在 `res/values/dimens*.xml`，动效在 `DesignMotion.kt`。用法见 [design-foundation.md](design-foundation.md)。

## 1. 主题范围

- 支持浅色和深色，跟随系统设置。
- 不做 Mac 客户端的主题色调（`--cue-theme-l/c/h` 的 oklch 变换），只用中性的基础色。
- 用 Material 3 的主题做底，但颜色、字体、圆角全部用本规范的值覆盖。不用 Material 的动态取色。

## 2. 颜色

- 基础色和 markdown 色沿用 Mac 客户端的同名 token（`background.*`、`text.*`、`border.*`、`foreground.*`、`markdown.*`）。
- 首页标志（`token_mark_*`）和语音通话卡片（`token_call_*`）是安卓自有的 token。缩小后的通话卡片在两种主题下都是深色。
- 任务标签色来自 `clients/packages/app/src/components/tasks/labelColor.tsx`（预设名）和 `app/src/styles.css` 的 `.cue-label-dot`（取色）。浅色和深色主题共用同一个值。标签的 `color` 是预设名或用户自定义的 `#rrggbb`。没有颜色时按 gray 显示。

## 3. 字体

- 无衬线：**Inter Variable**。常规字重是 **450**，不是 400。字重：regular 450、medium 500、semibold 600、bold 700。
- 代码块和行内代码用系统等宽字体。
- 中文等 Inter 没有的字走系统回退字体（Noto Sans CJK）。回退字重统一用 `cjkFallbackWeight`：正文级（≤ 500）的中文取 500，600 和 700 不变。拉丁字形的字重不变。Inter（`DesignFonts`）和聊天用的系统 Roboto（`UiSansTypeface` / `uiSansAt`）都走这条规则。
- 数学公式用 KaTeX 字体（OFL，随公式排版库打包），只用来画公式里的字形。`\text{}` 里它没有的字走正文字体。这是唯一不走上面字体的地方。
- 非聊天界面沿用 Mac 的字号档位（micro、mini、small、regular、large、title3、title2、title1），不整体上调。`DesignTypography` 的“上调一档”开关保持关闭。

### 3.1 聊天内容排版

聊天消息的 Markdown 排版沿用 Nothing Chat 在手机上调好的数值，不用 Mac 的字号档位。颜色仍然用 §2 的 token。数值在 `MessageLayoutPrecomputer.kt`、`ChatHeadings.kt` 和 `SelectableText.kt`。主要取值：

- 正文 16sp。助手行高 27sp，用户气泡行高 22sp。加粗字重 600。
- 标题取字号档位：h1 是 title2（24sp），h2 是 title3（20sp），h3 是 large（18sp），h4 到 h6 和正文同为 16sp，只靠字重区分。标题不会比正文小。字距跟档位走。
- 标题上方留 28dp，下方留 10dp，让标题贴着它领起的内容。
- 列表相邻两项的间距比折行大，看得出是两项。
- 汉字紧挨拉丁字母或数字时自动留八分之一字宽的空（`HanLatinGap`），与 iOS 和桌面端一致。只影响绘制，不改文字本身。
- 气泡里的文字最宽 600dp（含内边距），宽屏上也不会一行太长。表格、代码和图片不受限。
- 左右页边距 28dp。气泡边缘间距：同一方连续消息 6dp，用户到助手 12dp，助手到用户 20dp，与 iOS 一致。

## 4. 间距、圆角、描边

- 间距（dp）：xxs 2、xs 4、sm 6、md 8、lg 12、xl 16、2xl 20、3xl 24、4xl 32、5xl 40、6xl 48。
- 圆角（dp）：xs 4、sm 6、md 8、lg 10、xl 12、2xl 16、3xl 20、4xl 24、5xl 32。5xl 是安卓自有的一档，用于浮在页面上的菜单卡片。
- 非聊天页面的左右边距是 16dp（Mac token `container.paddingMobile`）。
- 描边：0.5 和 1。0.5dp 的线用 1 个物理像素画，否则会糊。

## 5. 聊天页

- 用户气泡：底色 background.brandSolid，文字白色，圆角 20，内边距上下 12dp、左右 13dp。
- 聊天页的助手消息也用气泡：左对齐，底色 markdown.bgMessage，尺寸规则和用户气泡对称。气泡里的代码块和行内代码底色用 background.primary。只有图片的消息不加气泡。任务页不加气泡。
- 代码块和表格可以单独横向滚动。
- 回复不逐字显示。草稿进行中只显示正在回复的小气泡。正式消息一到就完整显示。
- 任务卡片、附件和出错卡片不是气泡。系统消息是居中的状态行。

## 6. 动效

- 时长和曲线沿用 Mac 客户端的 `tokens/motion.ts`。Android 上用 `PathInterpolator` 实现。
- 系统打开“移除动画”时，所有动效都要关掉，直接跳到终点。
- **流式文字不用弹簧动画**，只用透明度淡入。
- 靠缩放出现或消失的东西，缩放范围保持完整（避免跳动），缩到一半及以下时必须完全看不见：透明度用 `DesignMotion.seenAt(scale)`，一半大小时为 0，原大时为 1。各端规则相同。

### 6.1 弹簧

**规则**：位移、缩放、旋转、尺寸（宽高）一律用弹簧。只有透明度、颜色和流式文字的淡入用时长加曲线。

**例外**（不用弹簧，也不算违规）：

- 循环的加载指示，例如匀速无限循环的转圈。
- 由系统逐帧驱动的位置，例如跟随键盘动画（`WindowInsetsAnimationCompat`）时输入框的位置。
- `:scroll` 自带的滚动、惯性和越界回弹物理。
- router 聊天从 tab 栏圆按钮展开和收回（`RouterLayer`）：容器变形的交叉淡化跟随形状进度，不用时长。设 f 为聊天展开的形状进度（0 在圆按钮，1 全屏）。圆按钮的透明度是 `min(1, (1 − f) / 0.65)`，取自 iOS 系统 zoom 的实测。聊天页内容的透明度是 1 减去它，所以靠近圆按钮时内容已经看不见，不留残影。小尺寸时由圆按钮代表聊天，所以聊天页也不用 §6 的 `seenAt`：圆按钮看得见时，形状就是圆按钮，圆角至少是宽度的一半，带圆按钮的描边和 mark。转场中形状的底色是不透明的玻璃色。形状比全屏小时有投影，变回圆按钮时投影也变回圆按钮自己的。

Android 用 `androidx.dynamicanimation` 的 `SpringForce`（质量为 1）。Mac 的 `response / dampingRatio` 换算成 `stiffness = (2π / response)²`，`dampingRatio` 不变。弹簧 token 在 `DesignMotion.kt`。`springScale` 和 `springRotation` 是暂定值，需要在真机上调。

router 聊天开合的弹簧来自 iOS 系统 zoom 转场的逐帧实测：

| token              | stiffness | dampingRatio | 用途                                     |
| ------------------ | --------- | ------------ | ---------------------------------------- |
| `zoomOpen`         | 357       | 1.00         | 打开，形状的所有量共用                   |
| `zoomClose`        | 339       | 0.92         | 程序关闭：关闭按钮、返回键、换 Workspace |
| `zoomSpringBack`   | 576       | 0.96         | 下拉或侧滑返回没有关闭，松手后弹回       |
| `zoomReleaseMove`  | 182       | 0.81         | 松手关闭：形状中心，初速度是手指速度     |
| `zoomReleaseScale` | 210       | 0.80         | 松手关闭：缩放                           |
| `zoomReleaseShape` | 240       | 0.99         | 松手关闭：高宽比、圆角和交叉淡化         |

Tab 栏菜单开合的弹簧和 iOS 端同名参数一致（`response / dampingRatio` 换算）：

| token               | stiffness | dampingRatio | 用途                                 |
| ------------------- | --------- | ------------ | ------------------------------------ |
| `tabMenuOpen`       | 322       | 0.72         | 底栏玻璃长高成菜单                   |
| `tabMenuClose`      | 504       | 0.94         | 菜单收回底栏                         |
| `tabMenuPinchOpen`  | 158       | 1.00         | 展开时沿底栏收窄 20%，由一次冲量激发 |
| `tabMenuPinchClose` | 305       | 1.00         | 收起时沿底栏收窄 18%                 |
| `tabMenuRow`        | 273       | 0.58         | 菜单行自下而上逐行升起               |

玻璃的高度和收窄由 `TabMenuMorph` 自己按 1/480 秒一步积分，不用 `SpringAnimation`：标签行淡出、菜单行淡入和指示器的位置都从玻璃高度读出，所以画面始终和玻璃的大小一致，开合中途反向时同一根弹簧从当前位置带着当前速度折返。

**用法约定**：

- 改变目标时用 `animateToFinalPosition` 接着走，保留当前速度。不要每次从 0 重新开始。
- 手势松手时，把手指的速度作为弹簧的初始速度。
- 根据进度插值时**不要把进度钳在 0 到 1 之间**，否则回弹的那一段会被裁掉。

## 7. 图标

- 安卓把 Central Icons 转成 VectorDrawable（`res/drawable/ic_composer_*`、`ic_task_*`），保留原 viewBox 和路径，颜色由代码着色。
- 授权：Central Icons 是商业授权，可以用在 App 里，但**不能公开分享或再分发图标文件**。仓库私有期间可以放 VectorDrawable。**开源前必须移走或改成构建时生成**。
- 每个图标的来源登记在 `app/src/main/java/surf/comma/android/ui/icons/IconSources.kt`，开源前按它移除或替换。`IconSourcesTest` 检查登记和资源一致。
- VectorDrawable 不支持虚线。虚线图标要把虚线烤成一段段弧线。

## 7.5 App 图标

- dev 橙色，staging 蓝色，prod 白底黑色标志，照 Mac 客户端 `clients/apps/electron/build/icons/`。
- Mac 的 PNG 自带 macOS 圆角方块和透明边，**不能直接当 Android 图标用**。
- 用 Android 自适应图标，放在各 flavor 的 res 目录，同时提供 round 版本和单色层。标志矢量来自 `build/icons/tray/CommaTemplate.svg`。细节见 [design-foundation.md](design-foundation.md)。

## 8. 待确认

- 用户气泡在手机上的折叠阈值（§5）。

## 9. 玻璃材质（实验性）

设置里的“玻璃材质（实验性）”打开后，浮动 chrome 用 `LiquidGlass.kt` 的 AGSL 着色器绘制。默认关闭。关闭时走原来的磨砂路径。切换后界面重建。

- 材质按 iOS 27 系统的 regular glass 逐像素还原（`GlassSheet`）。数值一部分读自系统图层的参数，其余在同一组形状、54 种背景、浅色和深色下对系统玻璃的实拍拟合，都写在着色器和 `GlassOptics` 里，不走颜色 token：改它要重新对实拍。着色器负责成色、描边和外投影，浮层自身的填充是透明的，也不设 elevation。
- 一块玻璃的成色顺序：玻璃下的页面取半分辨率（系统也是）；面板再按深度模糊；和一层 16dp 的宽模糊各半叠加，再被这层宽模糊提亮 90%（深色是压暗），所以浅色下深色细字被洗掉、深色下亮字被压掉，色块留下；过色调曲线（浅色把黑抬到约 0.52，深色把黑抬到约 0.125，越亮压得越狠）；大面板再混进约 10% 周围很宽的光晕。边缘 `min(短边/4, 20)dp` 内沿法线向里取样，最多 `min(短边/2, 60)dp`，只弯清晰的那层，宽模糊不弯。最外面 1dp 反过来向外看：按 60% 混进玻璃外 `0.875 × max(16, 短边/4)dp` 处的页面，只模糊 5dp，所以贴边的那条线带着玻璃外面的颜色。上下受光的高光、内环阴影、两侧外圈的暗线和下方的投影叠在最后。
- 材质随尺寸变：短边 64dp 以内是控件（不糊页面），160dp 起是面板（中间模糊 6.8dp、靠边 4.8dp，深色下压得更暗，投影更宽），之间线性过渡。底栏长成菜单、输入框变高时材质自己跟着变，没有单独的菜单材质。
- 圆角是系统的连续圆角，不是正圆弧：直边提前 0.43 个半径开始弯，最多比圆弧向里 0.017 个半径。圆和胶囊的两端没有直边，保持正圆。
- 每块玻璃只取自身外 `max(16, 0.35 × 短边)dp` 的页面，到窗口边缘为止。更远的内容进不了它的模糊，模糊在边界上延伸边缘的像素。
- 采样靠 `BackdropBlurLayout`：chrome 必须浮在它上面，用 patch 或 group 声明形状。没有 patch 的 chrome 不要用透明填充。
- 菜单（`ActionMenu`、消息操作）打开时放进所在窗口的 `GlassMenuLayer`，不用 `PopupWindow`。
- Tab 栏和 iOS 端一致（`ShellTabBar`）：Home、收件箱、People 三个标签，第 4 格代表菜单里的页面（应用、Drive、插件、设置），显示上次选中的那一页的图标（设置显示头像）和一个 chevron，右侧是 Comma 圆钮。尺寸在 `TabBarMetrics`，取自 iOS 端的同名数值：栏高 62，槽位 76，窗口够宽时槽位渐宽到 94 并整组居中；窗口高度不足 480dp（手机横屏）时栏高 44，底栏靠起始边、圆钮靠结束边。没开玻璃材质时结构和菜单动画相同，底栏用磨砂底色，没有镜片。
- Tab 栏按住时，选中胶囊升起成透明大镜片（`TabBarLens`）：连续跟手，镜片经过的图标原地放大 1.15 倍，松手才切换。胶囊和镜片是同一个东西，不是两个元素交叉淡化：升起时镜片盖住胶囊，在自己内部画出胶囊的材质，折射、描边和阴影随升起量出现；落下后镜片和胶囊一样平，等胶囊完全显出才撤走。镜片升起期间整条底栏放大 1.0486 倍并提亮，贴近圆钮时两块玻璃连成一体，镜片开始下落时才放开。尺寸、放大倍率、边缘折射和色散都按 iOS 真机录屏逐帧测得。手指停在两个 Tab 之间时，镜片留在原处。
- 第 4 格展开成菜单：底栏自己的玻璃向上长成一块面板（`TabMenuMorph`，弹簧见 §6.1），标签行模糊淡出，菜单行自下而上逐行升起。玻璃随着长高从控件的材质变成面板的材质，菜单行的文字才读得清。按住第 4 格立即展开，同一根手指上滑可以直接选行；把镜片拖到第 4 格上停 0.3 秒，或在它上面松手，也会展开，镜片在玻璃长高的前 35% 里变成菜单的灰色指示器。选中菜单里的页面后，指示器随收起落回第 4 格，成为底栏的选中胶囊。未读点和提醒点浮在镜片和菜单之上，不被玻璃折射，随标签行淡出。
- Tab 栏的触感只有轻震（`selectionTick`），一次切换只震一下。点按切到另一个 Tab，在松手切换时震，按下不震；点已选中的 Tab 不震。按住拖动镜片时，手指每移到另一格震一下，在已经震过的那一格松手不再震。菜单展开时震一下，手指在菜单里每移到一行震一下，松手选中不震。
- Tab 栏的选中胶囊和菜单指示器由玻璃自己画（`GlassMark`、`GlassSelection`），做法和 iOS 系统 Tab 栏一样：取它下面已经成好色的玻璃，在胶囊自己的范围内模糊 2dp，再过系统的色彩矩阵，浅色暗一档，深色压到接近黑。它不是叠在玻璃上的一层灰。没开玻璃材质时用 `token_glass_tab_selection`。未选中的图标浅色 94%、深色 99%。
- 镜片（`GlassLens`）是 clear 玻璃，按 iOS 真机录屏逐帧调：边缘折射和色散、贴边的亮线和暗线。取色在 `token_glass_tint_lens`、`token_glass_rim`、`token_glass_line`。它录的是底栏已经成好色的玻璃和图标。
- iOS 的高光比页面白亮 25–30%（HDR），截图是 SDR，看不出来。Android 这里不用 HDR：窗口进入 HDR 后，Tab 镜片内部会从 254 变灰到 240，原因未查明。
- 滚动到底部按钮下面有内容滚过，用采样玻璃。它的位置、缩放和透明度逐帧同步给玻璃。
- 背后没有内容滚过的控件（Home 和收件箱的按钮组、sheet 的按钮）用 `GlassSurface`，对一块纯色做同样的成色、边缘和投影，不需要采样。按钮组用 `GlassCapsule`，单个按钮用 `GlassIconButton`。
- 小玻璃控件打开菜单时，控件连续变成菜单（`GlassMenuMorph`）。路径取自 iOS 录屏：打开时先长高、宽度几乎不变，随后才变宽，圆角直到最后才收成 26dp，行内容从比卡片更大的模糊状态落定。关闭时水滴先略微收窄，再由两形状融合吸回控件。节奏不回弹：iOS 模拟器有过冲，但 macOS 菜单没有，真机上过冲显得过于活跃，所以这里取临界阻尼附近。阴影由玻璃着色器按同一形状绘制，不用系统投影：系统投影跟不上形状，会一跳一跳。动画等第一帧画完才开始，否则这一帧的耗时会让弹簧跳过开头。菜单盖在控件上打开；大锚点（如消息气泡）仍是原来的弹出。
- 玻璃支持着色：`glassControl(tint = ...)`，对应 iOS 的 `.glassProminent`。品牌色玻璃几乎不透明，只保留边缘和阴影；禁用时变成灰色玻璃，不是半透明的品牌色。按下时颜色向白色提升约三分之一，取自 iOS 模拟器录屏。
- 可交互的玻璃用 `GlassPress`，参数来自 iOS 按钮的逐帧实测：约 150ms 放大 1.47 倍，拖动时只偏移约 2dp，沿方向拉伸约 3%；松手约 85ms 回到原尺寸再回弹。长胶囊按宽高比缩小放大量，这部分 iOS 没有基准。跟手的光也没有基准：iOS 模拟器不渲染它，强度是估的。按下时表面只变亮，不压暗，这和 iOS 一致。按下效果都在页面白以内。不要用 HDR 做超白：页面窗口、独立图层和独立窗口都试过，只要屏幕余量变化，整屏就会闪一下，因为面板亮度和页面压暗不同步；按钮大小的图层系统也不提亮。指尖会挡住它下面的光，所以轮廓上也有一段亮线跟手，范围比光晕大。脚本截图没有手指，判断可见性时要考虑遮挡。
- 做不到的地方：Dialog 里看不到下面的页面，`SurfaceView` 的视频画面也采样不到。这些表面保持原样。
- 校验：`GlassSheetTest` 用硬件渲染离屏画玻璃，对系统玻璃在黑、灰、白页面上的色阶（差 2 以内）、选中胶囊、面板的模糊、最外 1dp 向外看、窗口边缘和圆角各有一条。
