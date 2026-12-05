# 回归验证

`RegressionTests.dpr` 是不依赖测试框架的 Delphi 断言入口，使用真实的列表、文本测量、轮播渲染器、图片缓存与异步执行器。

## 编译与运行（Delphi 12 / RAD Studio 23.0）

```bat
call "C:\Program Files (x86)\Embarcadero\Studio\23.0\bin\rsvars.bat"
pushd tests
dcc32 -B -Q -NSSystem;System.Win;Data;Datasnap;Web;Soap;Winapi;FMX;FMX.Skia;System.Skia -I.. -U.. -E..\Win32\Debug -N0..\Win32\Debug RegressionTests.dpr
..\Win32\Debug\RegressionTests.exe
popd
```

成功输出 `All regression tests passed.`，失败返回非零退出码。

## 自动化测试覆盖

1. **分页与生命周期**：`TestFailedFetch`、`TestIncrementalFetch`、`TestModeAndRequestLifetime`、`TestFinallyAfterCallbackException`、`TestAsyncCancel`。
2. **排版与热区契约**：`TestTextLimit`、`TestCarouselLayoutReuse`、`TestSingleBuildOnDynamicCard`、`TestZoneConstantsUniqueness`、`TestFontPoolingIsolation`。
3. **核心稳定性与性能**：`TestSkeletonNoRedrawLoopAndTimerState`、`TestItemDeletionCleansReferencesAndLayout`、`TestVisibleRangeBinarySearch`。
4. **多级图片缓存**：`TestImageCacheBudgetAndDedupe`（磁盘解码、物理下采样、L1 字节预算淘汰、匿名去重与同 Token 多尺寸）。
