# ScrollArea

需要可见滚动条的 client 区域统一用本组件，不用原生 `overflow-*` 和局部 scrollbar CSS 重建。

## 滚动条与滚轮

- `scrollbarVisibility`：`always`、`hover`、`scroll`（默认）、`scrollbar-hover`；`scrollbarRevealSource="interaction"` 只在读者输入后约 250ms 内的滚动显示滚动条。
- 滚动由浏览器原生完成；业务组件不接管 `wheel`、不 `preventDefault`、不为滚轮改写 `scrollTop`/`scrollLeft`。唯一的脚本滚轮是**确实横向溢出**的横向区域把纵向滚轮映射为横向。
- 链式滚动由 `overscroll-behavior` 决定：最外层 `contain`（不传到页面、不触发前进后退），嵌套区域 `auto`，Portal 弹层仍是 `contain`。
- 内容层 `.comma-scroll-area__content` 是包含块；要钉在区域上的浮层放在 ScrollArea 旁边，不放进内容。
- 内容里不声明窗口 app region：Electron 按未裁剪矩形登记拖拽区，滚出可视区的 region 会在窗口栏上挖出 no-drag 的洞（`styles.css` 默认 `-webkit-app-region: initial`）。

## 使用约束

- `edgeEffect` 只选 `none`、`mask`、`blur`，方向由 `orientation` 推导；不要用延时或关键帧给边缘补出现动画。
- 尺寸变化用 `onContentResize` / `onViewportResize`（共享 observer），不为实例新增 `ResizeObserver`。回调在帧的共享布局读阶段（`@comma/ui/clock` 的 `scheduleLayoutRead`）内调用，要写样式或 DOM 时由 `onViewportResize` 返回写函数，不直接写。窗口拖拽中需要逐帧跟随时传 `notifyViewportResizeDuringWindowResize` / `notifyContentResizeDuringWindowResize`。
- 子内容以可视高度为基准时，用 `viewportClassName` 设 `container-type: size` 并用 `100cqb`，不把 viewport 尺寸发布成 CSS 变量。
- 随滚动翻转的状态（`data-scrolling`、`data-visible`）在消费它的元素上；业务 CSS 不用根节点的滚动态属性选后代。
- 分页列表用 `ScrollAreaLoadMore`（旧记录在上方用 `edge="start"`），不放"加载更多"按钮；宿主如实传 `loading`、`failed`（不自动重试）；多列共享分页用 `onlyWhenScrollable`，已有加载样式用 `quiet`。
- 大型文档可用 `freezeContentInlineSizeOnWindowResize` 冻结窗口拖拽中的内容 inline 尺寸；拖拽中需改变内部断点的内容不要用。
