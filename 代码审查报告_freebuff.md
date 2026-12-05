# SkVirtualCardList 源码审查报告（freebuff）

- 审查对象：`D:\develop\borland\SkVirtualCardList`
- 技术栈：Delphi FMX + Skia（SkCardListView / SkUiDsl / SkImageCache）
- 审查方式：静态通读全部参与编译的单元 + 定向 grep 核对
- 审查日期：2026-11-28
- 审查结论性质：**纯静态推断，未编译、未运行**（本机为 Git Bash on Windows，无 RAD Studio / Delphi 工具链）

---

## 0. 总体判断

工程主体结构清晰，分层合理（核心容器 `SkVirtualList.Core` → DSL/渲染器 `SkUiDsl` → 业务渲染器 `SkCardRenderers.Biz` / `Biz.OrderRenderer` → 图片缓存 `SkImageCache` → 异步 `SkAsync` → 界面装配 `Unit1`），虚拟化、槽位复用、图片四态兜底、异步生命周期接力等设计都有明确的工程意图。

但存在若干**会直接导致功能错误**的问题（热区 ID 冲突、`Draw` 内触发重绘），以及一批与文档宣传不符的性能/内存问题（"单帧零堆分配"、"全分辨率缓存"）。建议按第 6 节的顺序修复。

一句话结论：**架构可用，正确性与内存边界需要收口后才适合上生产。**

---

## 1. 亮点（值得保留的部分）

1. **槽位复用 + 渲染器缓存**：`Draw` 使用 `FSlots[I].Renderer`，而非每帧调用 `GetRendererForItem`，避免了逐帧 DSL 重建。
2. **图片四态状态机**：`SkImageCache` 对 Pending / Ready / Failed / 熔断 有明确状态与重试策略，超时 2500ms、并发上限 4，适合移动网络。
3. **异步生命周期接力**：`SkAsync.Run<T>` 配合 `Unit1.HandlePageFetch` 的 `IsCurrent` 闭包，能丢弃过期分页结果。
4. **巡航与动画节流**：图片扫光有 `NowTick - FLastUserActionTime >= 500` 且 `FLastShimmerRedrawTime >= 80` 双重节流；巡航有 3000ms 静止保护。
5. **文档齐全**：README、使用文档、优化方案、对话记录，能看出演进思路。

---

## 2. P0 — 正确性缺陷（必须修）

### P0-1 热区 Zone ID 冲突，点收藏会触发加购

- `SkUiDsl.pas:25` 定义 `ZONE_FAVORITE_HEART = 1001`
- `SkVirtualList.Core.pas:92` 定义 `ZONE_ACTION_BUY = 1001`

两处重号。命中测试按 Zone 分发时，点击"收藏红心"会走进"加入购物车"分支（取决于判断顺序）。

附带问题：`ZONE_CARD_MAIN = 0` 与"0 表示无热区"的哨兵值冲突，若命中测试用 `Zone <> 0` 判断是否命中，则卡片主体点击会被漏判或误判。

**修复**：把全部 Zone 常量集中到一个单元（如 `SkZones.pas`），用区间划分归属（例如 `1000..1099` 核心交互、`2000+` 业务动态分配），并为"无热区"保留独立哨兵（如 `-1` 或 `ZONE_NONE`）。

### P0-2 `Draw` 内调用 `Redraw`，自激重绘

- `SkVirtualList.Core.pas:1688-1697`：骨架屏分支在 `Draw` 内部调用 `Redraw`。

`Draw` 属于绘制阶段，在其中请求重绘会形成"绘制 → 请求重绘 → 再绘制"的自激循环；在空列表 + 骨架屏场景下等于持续满载重绘，直接吃掉帧预算与电量。

**修复**：删除 `Draw` 内的 `Redraw`，改由 `FAnimationTimer`（20ms）节流推进骨架动画，或用 `Invalidate` 标记在下一帧统一处理。

### P0-3 双滚动源写同一字段，下拉刷新阈值脆弱

- `SkVirtualList.Core.pas:1376-1382`：`ScrollByDelta(-DeltaY)` 与 `FAniCalculations.MouseMove(X, Y)` 同时写 `FScrollY`。

两个来源各写一次，实际位移取决于调用顺序与 `FAniCalculations` 内部状态，容易出现"位移翻倍"或"位移被吞"。下拉刷新用 `FScrollY <= -50` 做阈值判断，在双写下极易误触发或永不触发。

**修复**：确立唯一滚动权威（建议由 `FAniCalculations` 单向驱动，`ScrollByDelta` 只转换为对它的输入），并在手势结束时用单一来源读取最终位移。

### P0-4 缺少删除元素的通告链路，存在悬空引用

- `Items` 直接暴露可变 `TObjectList`，外部可 `Delete` / `Clear` 而不通知容器。
- `TSnapAnimation.Item` 与 `SkCardRenderers.Biz` 的 `FImageNodes` 字典持有元素引用。

元素被删除后，槽位、动画目标、图片节点仍指向已释放对象 → 悬空指针 / 访问违例。

**修复**：
1. `Items` 改为只读视图，增删统一走 `AddItem` / `RemoveItem` / `ClearItems` 并在内部触发 `UpdateLayout` + 槽位失效。
2. 删除时同步清理 `TSnapAnimation.Item`、`FImageNodes`、`FSlots[].Renderer`。
3. 元素用引用计数或"墓碑 + 延迟回收"避免动画期间释放。

### P0-5 `FinishFetch` 两个重载语义不一致，增量不符时静默不布局

- `FinishFetch` 存在两个重载，行为语义不同（一个按总数、一个按增量），调用方容易混用。
- `NotifyItemsAppended(ANewCount)` 传入的增量与实际新增数不一致时，`SkVirtualList.Core.pas:1048` 的守卫会直接返回，**不重新布局且无任何提示**。

表现：列表尾部空白、滚动范围不更新，且难以定位。

**修复**：合并为单一 `FinishFetch(ATotalCount, AAppendedCount)`；守卫失败时断言 + 回退到全量 `UpdateLayout`，并在 Debug 下 Log。

---

## 3. P1 — 性能与内存

### P1-6 图片按全分辨率缓存，内存风险数百 MB

- `SkUiDsl.pas:1690`：`FClipWidth/FClipHeight := 0`，即默认不做尺寸裁剪。
- `TCarouselNode` 无 Clip 设置。

后果：一张 4000×3000 JPEG 解码后约 48MB，L1 上限 80 张 → 理论峰值数百 MB，Android 上极易 OOM。

**修复**：渲染节点必须携带目标像素尺寸（`ClipWidth/ClipHeight` 由布局阶段写入），下载/解码时按目标尺寸下采样；`TCarouselNode` 补 Clip。L1 上限改用**字节预算**（如 64MB）而不是张数。

### P1-7 `SplitTextLines` 每字符测量，且每帧重算

- `SkUiDsl.pas:1434`：`SplitTextLines` 对每个字符调用 `MeasureText`；`Draw` 每帧重新折行。

O(n) 次 Skia 文本测量在长文本 + 多卡片下非常昂贵。

**修复**：按 (文本, 字体, 宽度) 三元组缓存折行结果；折行改为按词/字二分 + 测量缓存，避免逐字符。

### P1-8 "单帧零堆分配"宣传不成立

实际存在多处逐帧堆分配：
- `TSkRoundRect.Create`（每帧新建圆角矩形对象）
- `SkVirtualList.Core.pas:843` 附近的词典枚举产生枚举器/临时对象
- 省略号处理中的子串 `Copy`

**修复**：要么真正池化（圆角矩形缓存、枚举用 `for-in` 于数组快照），要么**修正文档措辞**，不要把未达成的指标写成既有事实。见 P3-5。

### P1-9 布局与命中测试为 O(n) 线性扫描

- `UpdateLayout`、`InternalHitTest`、`SkVirtualList.Core.pas:771`、`:1710` 均为线性扫描。

数据量到几千条时，滚动中的命中测试每帧 O(n) 会成为瓶颈。

**修复**：维护"累积偏移数组"，用二分查找定位可见区间与命中项（`O(log n)`）。单列/双列各自维护。

### P1-10 全局锁内做下采样

- `SkImageCache.pas:287`：`DownsampleImage` 在全局 `FLock` 内执行栅格合成。

下采样是 CPU 密集操作，持锁期间所有图片请求（含已缓存命中）全部阻塞 → 滚动卡顿。

**修复**：锁内只取引用/占位，锁外完成解码与下采样，最后再加锁写回缓存。

### P1-11 磁盘缓存无上限、无淘汰

- `SkImageCache.pas:113`：`FDiskCacheDir` 只写不清理。

长期使用会无限增长（移动端可到数百 MB）。

**修复**：设置目录字节上限 + LRU 淘汰（按最后访问时间）；启动时做一次清理；文件名已是 MD5，可直接做索引。

### P1-12 基类 swipe 回调清空整棵 DSL 缓存

- `SkUiDsl.pas:2715-2738`：基类所有 swipe 回调都 `FCache.Remove`。

任何 swipe 都会导致下一帧重建整棵 DSL 树。（`Biz.OrderRenderer` 恰好绕开了这条路径，所以问题被掩盖。）

**修复**：swipe 只失效受影响节点的缓存；基类默认改为"标记脏"而非"删除全部"。

### P1-13 常驻 20ms 定时器 + 巡航 O(n)

- `FAnimationTimer.Interval := 20`，常驻运行；巡航逻辑对全部槽位做 O(n) 扫描。

即使完全静止也在耗电。

**修复**：无动画/无巡航需求时停表；巡航只扫描可见区间。

### P1-14 `Owner = nil` 时订阅去重失效

- `SkImageCache.pas:300-318`：订阅去重依赖 Owner 身份。

`Owner = nil` 的订阅会重复注册，回调被多次调用。

**修复**：用"订阅者令牌"（自增 ID）而非 Owner 指针做去重键。

---

## 4. P2 — 设计问题

1. **硬编码尺寸**：`SkCardRenderers.Biz.pas:160` 与 `:344` 硬编码 `96`（图片尺寸/间距），应抽为布局常量或按 DPI 缩放。
2. **死参数**：`FOwner` 参数在若干构造/工厂中未被使用，易误导调用方。
3. **字体就地改 Size**：`SkVirtualList.Core.pas:425` 对单个 `ISkFont` 直接修改 `Size`，若该字体被多处共享会造成全局副作用。应 `Clone` 后修改。
4. **`SkAsync` 回调槽单一且无取消**：同一 `TAsync` 实例只能挂一个回调，无法取消已发起任务；分页快速切换时依赖 `IsCurrent` 兜底，属于"事后补丁"。
5. **仅覆盖 Mouse\*，无 Touch/手势抽象**：移动端实际走的是 Touch，当前实现依赖 FMX 的 Mouse 模拟，滚动手感与多指场景不可控。
6. **单文件过大**：`SkUiDsl.pas`（2741 行）、`SkVirtualList.Core.pas`（1817 行），可读性与协作成本高。
7. **注释含满分断言**（"零分配""无锁""O(1)"）与实际实现不符，会误导后续维护者。
8. **主线无测试**：`codex分析结果/SkVirtualCardList-main/tests/RegressionTests.dpr` 存在于副本中，未纳入主线。

---

## 5. P3 — 工程卫生

1. **仓库体积**：`codex分析结果/` 是 35MB 的项目副本，应移出仓库或加 `.gitignore`。
2. **构建产物入库**：根目录 7 个 `*.dcu`、`Project1.identcache`、`Project1.dproj.local` 应忽略。
3. **legacy 文件未归档**：`SkCardListView.pas`（847 行）为第一代原型，文件头已声明为历史归档，且不在 `Project1.dpr` 中，建议移到 `legacy/` 或删除。
4. **自动生成文件入库**：`Androidapi.JNIBridge.pas` 为工具生成，建议不纳入版本控制或明确标注来源。
5. **文档需修正**：`README.md:9` 与 `使用文档.md:56` 的"零堆内存分配"表述应改为"低分配/无逐帧分配"之类的可验证措辞。
6. **权限声明已覆盖**：`Project1.dproj:109` `AUP_INTERNET=true` 已声明，Android 侧未见权限缺失（此项无问题，记录以备核对）。

---

## 6. 建议修复顺序

1. **P0-1** 集中 Zone 常量，消除 1001 冲突与 0 哨兵歧义。
2. **P0-2** 删除 `Draw` 内 `Redraw`，改由定时器节流推进。
3. **P0-3** 统一滚动权威，单源读取位移后再判定下拉刷新。
4. **P1-6** 图片按目标尺寸下采样 + L1 改字节预算（内存风险最高，优先于其他性能项）。
5. **P1-7** 折行结果缓存。
6. **P0-4 / P0-5** `Items` 收口 + 删除通知链路；`FinishFetch` 合并重载。
7. **P1-10 / P1-11 / P1-14** 锁外下采样、磁盘上限与淘汰、订阅令牌去重。
8. **P1-9 / P1-12 / P1-13** 二分定位、精细化缓存失效、按需定时器。

---

## 7. 审查范围与验证局限

**已通读（参与编译的单元，共 10 个文件 + 工程文件）**

| 文件 | 行数 | 说明 |
| --- | --- | --- |
| `SkVirtualList.Core.pas` | 1817 | 容器/槽位/手势/骨架/空态 |
| `SkUiDsl.pas` | 2741 | DSL 与渲染器基类 |
| `SkImageCache.pas` | 641 | 四态缓存/熔断/重试/磁盘 |
| `SkCardRenderers.Biz.pas` | 483 | 单列/双列业务卡 |
| `Biz.OrderRenderer.pas` | 300 | 复合订单卡 |
| `Biz.OrderModel.pas` | 79 | 订单模型 |
| `Unit1.pas` | 925 | 窗体与数据装配 |
| `SkAsync.pas` | 203 | 异步生命周期 |
| `Project1.dpr` | 23 | 工程入口 |

另核对：`README.md`、`使用文档.md`、`.gitignore`、`Project1.dproj`、`AndroidManifest.template.xml`、`SkCardListView.pas`（文件头）、`局部更新与离线图片兜底优化方案.md`、`跟gemini的聊天过程.md`。

**已执行的核对**

- `grep -rn "TODO\|FIXME\|HACK"` → 无结果
- `git status --short` → 无输出（工作区干净，或 git 元数据不可用）
- `.dproj` 平台列表：Win32 / Win64 / Android / Android64 / iOS / OSX / Linux

**未执行（重要）**

- **未编译**：本机无 RAD Studio / Delphi 编译器。
- **未运行**：未启动 App，未做帧率、内存、滚动实测。
- 因此所有行为性结论（自激重绘、双写冲突、悬空引用等）均为**静态代码推断**，未经运行时验证。
- 移动端触摸与多指手势表现未实测。

**若要闭环验证**，需要：Delphi 12 + Skia4Delphi 环境，编译 Android 目标后实测帧率/内存曲线，并对手势与下拉刷新做真机验证。

---

*本报告由 freebuff 生成，仅做静态审查，未修改项目任何文件。*
