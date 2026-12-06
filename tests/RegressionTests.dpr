program RegressionTests;

{$APPTYPE CONSOLE}
{$ASSERTIONS ON}

uses
  System.SysUtils, System.Types, System.Classes, System.Math, System.Hash,
  System.IOUtils, System.Generics.Collections, System.Skia,
  FMX.Forms, FMX.Skia, FMX.StdCtrls,
  SkZones in '../SkZones.pas',
  SkAsync in '../SkAsync.pas',
  SkImageCache in '../SkImageCache.pas',
  SkVirtualList.Core in '../SkVirtualList.Core.pas',
  SkUiDsl in '../SkUiDsl.pas',
  SkUiDsl.Json in '../SkUiDsl.Json.pas',
  SkCardRenderers.Biz in '../SkCardRenderers.Biz.pas',
  Biz.OrderModel in '../Biz.OrderModel.pas',
  Biz.OrderRenderer in '../Biz.OrderRenderer.pas',
  Unit1 in '../Unit1.pas';

type
  TCountingRenderer = class(TSingleProductCardRenderer)
  public
    Builds: Integer;
    HeightMeasures: Integer;
    function GetItemHeight(AContext: TSkRenderContext; AColWidth: Single;
      AItem: TObject = nil): Single; override;
    function BuildLayout(AItem: TObject): IUiNode; override;
    function HasCachedItem(AItem: TObject): Boolean;
    function HasImageNode(AItem: TObject): Boolean;
  end;

  TProbeVirtualListView = class(TSkVirtualListView)
  public
    property Slots;
    property SlotsDirty;
    property ActiveSnaps;
    property AnimationTimer;
    function ProbeVisibleRange(const AViewTop, AViewBottom: Single;
      out AStartIdx, AEndIdx: Integer): Boolean;
    procedure ProbeStartSnap(AItem: TObject; const AStartOffset, ATargetOffset: Single;
      const AIndexDelta: Integer; const ADurationMs: Single);
    procedure ProbeDraw(const ACanvas: ISkCanvas; const ADest: TRectF);
  end;

function TCountingRenderer.GetItemHeight(AContext: TSkRenderContext;
  AColWidth: Single; AItem: TObject): Single;
begin
  Inc(HeightMeasures);
  Result := inherited GetItemHeight(AContext, AColWidth, AItem);
end;

function TCountingRenderer.BuildLayout(AItem: TObject): IUiNode;
begin
  Inc(Builds);
  Result := inherited BuildLayout(AItem);
end;

function TCountingRenderer.HasCachedItem(AItem: TObject): Boolean;
begin
  Result := FCache.ContainsKey(AItem);
end;

function TCountingRenderer.HasImageNode(AItem: TObject): Boolean;
begin
  Result := FImageNodes.ContainsKey(AItem);
end;

function TProbeVirtualListView.ProbeVisibleRange(const AViewTop, AViewBottom: Single;
  out AStartIdx, AEndIdx: Integer): Boolean;
begin
  Result := QueryVisibleSlotRange(AViewTop, AViewBottom, AStartIdx, AEndIdx);
end;

procedure TProbeVirtualListView.ProbeStartSnap(AItem: TObject; const AStartOffset, ATargetOffset: Single;
  const AIndexDelta: Integer; const ADurationMs: Single);
begin
  TriggerSnapAnimationForTest(AItem, AStartOffset, ATargetOffset, AIndexDelta, ADurationMs);
end;

procedure TProbeVirtualListView.ProbeDraw(const ACanvas: ISkCanvas; const ADest: TRectF);
begin
  Draw(ACanvas, ADest, 1.0);
end;

procedure ProcessFor(const Milliseconds: Cardinal);
var
  Deadline: UInt64;
begin
  Deadline := TThread.GetTickCount64 + Milliseconds;
  repeat
    Application.ProcessMessages;
    CheckSynchronize(0);
    TThread.Sleep(5);
  until TThread.GetTickCount64 >= Deadline;
end;

procedure TestFailedFetch;
var
  List: TSkVirtualListView;
begin
  List := TSkVirtualListView.Create(nil);
  try
    List.PageIndex := 2;
    List.HasMore := True;
    List.IsLoadingMore := True;
    List.FinishFetch(False, False);
    Assert(List.HasMore, 'A failed request must remain retryable');
    Assert(List.PageIndex = 2, 'A failed request must retain its page');
    Assert(not List.IsLoadingMore, 'A failed request must release its loading flag');
    List.IsLoadingMore := True;
    {$WARNINGS OFF}
    List.FinishFetch(0, False);
    {$WARNINGS ON}
    Assert(List.HasMore, 'The item-count overload must also retain HasMore on failure');
    List.IsLoadingMore := True;
    List.Clear;
    Assert(not List.IsLoadingMore, 'Clear must reset the loading state');
  finally
    List.Free;
  end;
end;

procedure TestIncrementalFetch;
var
  List: TSkVirtualListView;
  Renderer: ISkCardRenderer;
  Counter: TCountingRenderer;
  I: Integer;
begin
  Counter := TCountingRenderer.Create;
  Renderer := Counter;
  List := TSkVirtualListView.Create(nil);
  try
    List.Width := 400;
    List.Renderer := Renderer;
    for I := 1 to 3 do List.AddItem(TProductItem.Create);
    List.UpdateLayout;
    Counter.HeightMeasures := 0;
    for I := 1 to 2 do List.AddItem(TProductItem.Create);
    List.IsLoadingMore := True;
    List.FinishFetch(True, False, 2);
    Assert(Counter.HeightMeasures = 2, 'FinishFetch must measure only appended items');
  finally
    List.Free;
  end;
end;

procedure TestTextLimit;
var
  Context: TSkRenderContext;
  Node: IUiNode;
  OneLine, Limited, Unlimited: TSizeF;
begin
  Context := TSkRenderContext.Create;
  try
    Node := SkText('x').Wrap(True);
    OneLine := Node.Measure(Context, 40, 1000);
    Node := SkText(StringOfChar('x', 200)).MaxLines(2);
    Limited := Node.Measure(Context, 40, 1000);
    Assert(SameValue(Limited.cy, OneLine.cy * 2, 0.1), 'MaxLines(2) must measure two lines');
    Node := SkText(StringOfChar('x', 200)).Wrap(True);
    Unlimited := Node.Measure(Context, 40, 1000);
    Assert(Unlimited.cy > Limited.cy, 'Wrap alone must retain unlimited address lines');
  finally
    Context.Free;
  end;
end;

procedure TestCarouselLayoutReuse;
var
  Context: TSkRenderContext;
  Renderer: ISkCardRenderer;
  Counter: TCountingRenderer;
  Product: TProductItem;
  Surface: ISkSurface;
  I: Integer;
begin
  Context := TSkRenderContext.Create;
  Product := TProductItem.Create;
  Counter := TCountingRenderer.Create;
  Renderer := Counter;
  try
    Product.Images := ['', '', ''];
    Surface := TSkSurface.MakeRaster(400, 200);
    Renderer.DrawCard(Surface.Canvas, Context, Product, RectF(0, 0, 400, 142), False, ZONE_NONE);
    for I := 1 to 10 do
    begin
      Renderer.OnImageSwipe(Product, -I * 5);
      Renderer.DrawCard(Surface.Canvas, Context, Product, RectF(0, 0, 400, 142), False, ZONE_NONE);
    end;
    Renderer.OnImageSwipeFinished(Product, 1);
    Renderer.DrawCard(Surface.Canvas, Context, Product, RectF(0, 0, 400, 142), False, ZONE_NONE);
    Assert(Counter.Builds = 1, 'Carousel animation must reuse the card layout');
    Renderer.ClearItemCache(Product);
    Renderer.DrawCard(Surface.Canvas, Context, Product, RectF(0, 0, 400, 142), False, ZONE_NONE);
    Assert(Counter.Builds = 2, 'A data change must still rebuild the card');
  finally
    Renderer := nil;
    Product.Free;
    Context.Free;
  end;
end;

procedure TestModeAndRequestLifetime;
var
  Form: TForm1;
  List: TSkVirtualListView;
  OrderButton: TButton;
  I: Integer;
begin
  Form := TForm1.Create(nil);
  try
    Form.Hide;
    List := nil;
    OrderButton := nil;
    for I := 0 to Form.ComponentCount - 1 do
    begin
      if Form.Components[I] is TSkVirtualListView then
        List := TSkVirtualListView(Form.Components[I]);
      if (Form.Components[I] is TButton) and
         (TButton(Form.Components[I]).Text = #$8BA2#$5355) then
        OrderButton := TButton(Form.Components[I]);
    end;
    Assert((List <> nil) and (OrderButton <> nil), 'Demo components must exist');
    OrderButton.OnClick(OrderButton);
    ProcessFor(750);
    Assert((List.ItemCount = 5) and (List.Items[0] is TOrder),
      'The delayed initial mixed load must not overwrite the selected mode');

    List.IsLoadingMore := True;
    List.OnPageFetch(List, 2, False);
    OrderButton.OnClick(OrderButton);
    ProcessFor(750);
    Assert((List.ItemCount = 5) and (List.PageIndex = 1),
      'An old page must not be appended after a mode reload');

    List.IsLoadingMore := True;
    List.OnPageFetch(List, 2, False);
  finally
    Form.Free;
  end;
  ProcessFor(500);
end;

procedure TestFinallyAfterCallbackException;
var
  Promise: IAsyncPromise<Integer>;
  Done: Boolean;
  Deadline: UInt64;
begin
  Done := False;
  Promise := TAsync.Run<Integer>(function: Integer
    begin
      Result := 1;
    end)
    .OnSuccess(procedure(Value: Integer)
    begin
      raise EAbort.Create('test callback error');
    end)
    .&Finally(procedure
    begin
      Done := True;
    end);
  Deadline := TThread.GetTickCount64 + 5000;
  repeat
    try
      CheckSynchronize(10);
    except
      on E: EAbort do ;
    end;
  until Done or (TThread.GetTickCount64 >= Deadline);
  Assert(Done, 'Finally must run even when a completion callback raises');
end;

procedure TestZoneConstantsUniqueness;
var
  Zones: array[0..7] of Integer;
  I, J: Integer;
  Node: IUiNode;
begin
  Zones[0] := ZONE_NONE;
  Zones[1] := ZONE_CARD_MAIN;
  Zones[2] := ZONE_IMAGE_CAROUSEL;
  Zones[3] := ZONE_FAVORITE_HEART;
  Zones[4] := ZONE_ACTION_BUY;
  Zones[5] := ZONE_BTN_CANCEL;
  Zones[6] := ZONE_BTN_LOGISTICS;
  Zones[7] := ZONE_BTN_PAY;

  Assert(ZONE_NONE = 0, 'ZONE_NONE must be 0 sentinel');
  Assert(ZONE_CARD_MAIN <> ZONE_NONE, 'ZONE_CARD_MAIN must differ from ZONE_NONE');
  for I := 0 to High(Zones) do
    for J := I + 1 to High(Zones) do
      Assert(Zones[I] <> Zones[J], 'All core and business Zone IDs must be unique');

  // 测试开启 FavoriteHeart 后不再与 ZONE_ACTION_BUY 撞号
  Node := Box.Size(200, 150).Child(
    HStack.AlignStart.Children([
      AsyncImage('').Size(100, 100).FavoriteHeart(True).OnClick(ZONE_IMAGE_CAROUSEL)
    ])
  );
  Node.Measure(nil, 200, 150);
  Node.Layout(RectF(0, 0, 200, 150));
  Assert(Node.HitTest(PointF(90, 10)) = ZONE_FAVORITE_HEART, 'Heart area must hit ZONE_FAVORITE_HEART');
  Assert(Node.HitTest(PointF(20, 50)) = ZONE_IMAGE_CAROUSEL, 'Image area must hit ZONE_IMAGE_CAROUSEL');
  Assert(Node.HitTest(PointF(160, 100)) = ZONE_NONE, 'Empty box area must hit ZONE_NONE');
end;

procedure TestSkeletonNoRedrawLoopAndTimerState;
var
  List: TProbeVirtualListView;
  Surface: ISkSurface;
  RedrawCalls: Integer;
  Renderer: ISkCardRenderer;
begin
  Renderer := TSingleProductCardRenderer.Create;
  List := TProbeVirtualListView.Create(nil);
  try
    List.Width := 400;
    List.Height := 600;
    List.Renderer := Renderer;
    List.EnableAutoCruise := False;
    Assert(not List.AnimationTimer.Enabled, 'Idle list without auto-cruise must disable timer');

    RedrawCalls := 0;
    List.Context.OnNeedRedraw := procedure
    begin
      Inc(RedrawCalls);
    end;

    List.IsLoading := True;
    Assert(List.AnimationTimer.Enabled, 'Skeleton loading must enable timer');
    Assert(List.AnimationTimer.Interval = 60, 'Skeleton timer must be throttled around 60ms');

    Surface := TSkSurface.MakeRaster(400, 600);
    List.ProbeDraw(Surface.Canvas, RectF(0, 0, 400, 600));
    Assert(RedrawCalls = 0, 'Draw must never trigger Redraw synchronously');

    List.IsLoading := False;
    Assert(not List.AnimationTimer.Enabled, 'Timer must stop once skeleton stops and cruise is off');
  finally
    List.Free;
  end;
end;

procedure TestItemDeletionCleansReferencesAndLayout;
var
  List: TProbeVirtualListView;
  Counter: TCountingRenderer;
  Renderer: ISkCardRenderer;
  P1, P2, P3, P4: TProductItem;
  Surface: ISkSurface;
begin
  Counter := TCountingRenderer.Create;
  Renderer := Counter;
  List := TProbeVirtualListView.Create(nil);
  try
    List.Width := 400;
    List.Height := 600;
    List.Renderer := Renderer;

    P1 := TProductItem.Create; P1.Images := ['', ''];
    P2 := TProductItem.Create; P2.Images := ['', ''];
    P3 := TProductItem.Create; P3.Images := ['', ''];
    List.AddItems([P1, P2, P3]);
    List.UpdateLayout;

    Surface := TSkSurface.MakeRaster(400, 600);
    List.ProbeDraw(Surface.Canvas, RectF(0, 0, 400, 600));
    List.ProbeStartSnap(P1, -20, 0, 0, 160);
    Assert(List.ActiveSnaps.Count = 1, 'Snap animation must be registered');
    Assert(Counter.HasCachedItem(P1) and Counter.HasImageNode(P1), 'Caches must hold P1 before delete');

    // 删除 P1 后再添加 P4（制造“删 1 加 1”数量相等边界）
    List.DeleteItem(0);
    Assert(List.ActiveSnaps.Count = 0, 'Deleting P1 must purge its snap animation');
    Assert((not Counter.HasCachedItem(P1)) and (not Counter.HasImageNode(P1)),
      'Deleting P1 must clear renderer caches for P1');
    Assert(List.SlotsDirty, 'Deleting an item must mark slots dirty');

    P4 := TProductItem.Create;
    List.AddItem(P4);
    Assert(Length(List.Slots) = 3, 'Slots length matches item count before draw');
    Assert(List.SlotsDirty, 'Delete+Add must retain SlotsDirty flag');

    List.ProbeDraw(Surface.Canvas, RectF(0, 0, 400, 600));
    Assert(not List.SlotsDirty, 'Draw must rebuild dirty slots even when count matches');
  finally
    List.Free;
  end;
end;

procedure TestVisibleRangeBinarySearch;
var
  List: TProbeVirtualListView;
  ProdRenderer: ISkCardRenderer;
  MerchRenderer: ISkCardRenderer;
  I, J, StartIdx, EndIdx: Integer;
  Prod: TProductItem;
  Merch: TMerchantItem;
  ViewTop, ViewBottom: Single;
  LinearVisible, BinaryVisible: TList<Integer>;
  YOffsets: array[0..3] of Single;
  Y: Single;
begin
  ProdRenderer := TSingleProductCardRenderer.Create;
  MerchRenderer := TDoubleMerchantCardRenderer.Create;
  List := TProbeVirtualListView.Create(nil);
  LinearVisible := TList<Integer>.Create;
  BinaryVisible := TList<Integer>.Create;
  try
    List.Width := 400;
    List.Height := 600;
    List.RegisterRenderer(TProductItem, ProdRenderer);
    List.RegisterRenderer(TMerchantItem, MerchRenderer);

    for I := 0 to 299 do
    begin
      if (I mod 7) = 0 then
      begin
        Prod := TProductItem.Create;
        Prod.MultiLineAddress := True;
        Prod.Address := StringOfChar('X', 30 + (I mod 5) * 35);
        List.AddItem(Prod);
      end
      else
      begin
        Merch := TMerchantItem.Create;
        if (I mod 3) = 0 then Merch.Rating := 4.9 else Merch.Rating := 4.4;
        List.AddItem(Merch);
      end;
    end;
    List.UpdateLayout;

    YOffsets[0] := 0;
    YOffsets[1] := 1200;
    YOffsets[2] := 4500;
    YOffsets[3] := Max(0, List.Slots[High(List.Slots)].Rect.Bottom - 500);

    for Y in YOffsets do
    begin
      ViewTop := Y - 80;
      ViewBottom := Y + List.Height + 100;

      LinearVisible.Clear;
      for I := 0 to High(List.Slots) do
        if (List.Slots[I].Rect.Bottom >= ViewTop) and (List.Slots[I].Rect.Top <= ViewBottom) then
          LinearVisible.Add(I);

      BinaryVisible.Clear;
      if List.ProbeVisibleRange(ViewTop, ViewBottom, StartIdx, EndIdx) then
      begin
        for J := StartIdx to EndIdx do
          if List.Slots[J].Rect.Bottom >= ViewTop then
            BinaryVisible.Add(J);
      end;

      Assert(LinearVisible.Count = BinaryVisible.Count, 'Binary range count must match linear scan');
      for I := 0 to LinearVisible.Count - 1 do
        Assert(LinearVisible[I] = BinaryVisible[I], 'Binary range items must match linear scan exactly');
    end;
  finally
    LinearVisible.Free;
    BinaryVisible.Free;
    List.Free;
  end;
end;

procedure TestImageCacheBudgetAndDedupe;
var
  CacheDir, FakeUrl, DiskFile: string;
  Surface: ISkSurface;
  Img, RetImg1, RetImg2: ISkImage;
  State: TSkImageState;
  CallbackCount: Integer;
  Deadline: UInt64;
begin
  TSkImageCache.ClearMemoryCache;
  TSkImageCache.SetMemoryBudgetBytes(TSkImageCache.DEFAULT_MEMORY_BUDGET_BYTES);
  FakeUrl := 'https://unit.test.local/fake_200x200_sample.png';
  CacheDir := TPath.Combine(TPath.GetCachePath, 'SkiaImgCache');
  ForceDirectories(CacheDir);
  DiskFile := TPath.Combine(CacheDir, THashMD5.GetHashString(FakeUrl) + '.cache');

  Surface := TSkSurface.MakeRaster(200, 200);
  Surface.Canvas.Clear($FF336699);
  Img := Surface.MakeImageSnapshot;
  Assert(Img.EncodeToFile(DiskFile, TSkEncodedImageFormat.PNG, 90), 'Must encode test PNG to disk cache');
  try
    CallbackCount := 0;
    // Token=0（匿名）连续注册两次同 URL 同尺寸：应去重为 1 次回调
    RetImg1 := TSkImageCache.GetImageByTokenEx(FakeUrl, 0,
      procedure begin Inc(CallbackCount); end, State, 50, 50);
    Assert((RetImg1 = nil) and (State = isLoading), 'First cold fetch must be isLoading');

    RetImg1 := TSkImageCache.GetImageByTokenEx(FakeUrl, 0,
      procedure begin Inc(CallbackCount); end, State, 50, 50);

    Deadline := TThread.GetTickCount64 + 5000;
    repeat
      CheckSynchronize(10);
      Application.ProcessMessages;
    until (CallbackCount > 0) or (TThread.GetTickCount64 >= Deadline);

    Assert(CallbackCount = 1, 'Anonymous duplicate subscriptions must be deduplicated to 1');

    RetImg1 := TSkImageCache.GetImageByTokenEx(FakeUrl, 0, nil, State, 50, 50);
    Assert((RetImg1 <> nil) and (State = isSuccess), 'Downsampled 50x50 must now hit L1');
    Assert((RetImg1.Width = 50) and (RetImg1.Height = 50), 'L1 image must be downsampled to 50x50');
    Assert(TSkImageCache.MemoryBytes = UInt64(50 * 50 * 4),
      'L1 must not retain unrequested 200x200 original image');

    // 同 Token 请求不同尺寸 100x100，从磁盘异步解码并下采样
    CallbackCount := 0;
    RetImg2 := TSkImageCache.GetImageByTokenEx(FakeUrl, 0,
      procedure begin Inc(CallbackCount); end, State, 100, 100);
    Deadline := TThread.GetTickCount64 + 5000;
    repeat
      CheckSynchronize(10);
      Application.ProcessMessages;
    until (CallbackCount > 0) or (TThread.GetTickCount64 >= Deadline);
    RetImg2 := TSkImageCache.GetImageByTokenEx(FakeUrl, 0, nil, State, 100, 100);
    Assert((RetImg2 <> nil) and (RetImg2.Width = 100), 'Second size 100x100 must succeed independently');

    // 验证字节预算淘汰：降到 42000 字节（只够放 100x100=40000，容不下 50x50+100x100=50000）
    TSkImageCache.SetMemoryBudgetBytes(42000);
    Assert(TSkImageCache.MemoryBytes <= 42000, 'Byte budget must evict oldest entries');
  finally
    TSkImageCache.ClearMemoryCache;
    TSkImageCache.SetMemoryBudgetBytes(TSkImageCache.DEFAULT_MEMORY_BUDGET_BYTES);
    if TFile.Exists(DiskFile) then
      TFile.Delete(DiskFile);
  end;
end;

procedure TestSingleBuildOnDynamicCard;
var
  Context: TSkRenderContext;
  Counter: TCountingRenderer;
  Renderer: ISkCardRenderer;
  Prod: TProductItem;
  Surface: ISkSurface;
  H: Single;
begin
  Context := TSkRenderContext.Create;
  Prod := TProductItem.Create;
  Counter := TCountingRenderer.Create;
  Renderer := Counter;
  try
    Prod.Title := '动态高度测试商品';
    Prod.MultiLineAddress := True;
    Prod.Address := '高新技术产业园区科技大道88号创新产业大厦A座18层1808室完整多行地址测试';
    H := Renderer.GetItemHeight(Context, 380, Prod);
    Surface := TSkSurface.MakeRaster(400, 400);
    Renderer.DrawCard(Surface.Canvas, Context, Prod, RectF(0, 0, 380, H), False, ZONE_NONE);
    Assert(Counter.Builds = 1, 'Dynamic-height card must BuildLayout only once across measure and first draw');
  finally
    Renderer := nil;
    Prod.Free;
    Context.Free;
  end;
end;

procedure TestFontPoolingIsolation;
var
  Context: TSkRenderContext;
  FontLarge, FontSmall: ISkFont;
begin
  Context := TSkRenderContext.Create;
  try
    FontLarge := Context.Font(18.0, True);
    FontSmall := Context.Font(10.0, False);
    Assert(SameValue(FontLarge.Size, 18.0, 0.01), 'Cached large font size must remain isolated');
    Assert(SameValue(FontSmall.Size, 10.0, 0.01), 'Cached small font size must be accurate');
  finally
    Context.Free;
  end;
end;

procedure TestAsyncCancel;
var
  Promise: IAsyncPromise<Integer>;
  SuccessCalled, FinallyCalled: Boolean;
  Deadline: UInt64;
begin
  SuccessCalled := False;
  FinallyCalled := False;
  Promise := TAsync.Run<Integer>(function: Integer
    begin
      TThread.Sleep(30);
      Result := 42;
    end)
    .OnSuccess(procedure(Value: Integer)
    begin
      SuccessCalled := True;
    end)
    .&Finally(procedure
    begin
      FinallyCalled := True;
    end);
  Promise.Cancel;
  Deadline := TThread.GetTickCount64 + 5000;
  repeat
    CheckSynchronize(10);
  until FinallyCalled or (TThread.GetTickCount64 >= Deadline);
  Assert(FinallyCalled, 'Finally must still run after Cancel');
  Assert(not SuccessCalled, 'OnSuccess must be skipped after Cancel');
end;

procedure TestJsonDslBuilderAndHotReload;
const
  JsonV1 =
    '{"spanCount":1,"itemHeight":140,"autoFitHeight":true,' +
    '"root":{"type":"Box","fill":"#FFFFFFFF","radius":8,"padding":8,' +
    '"child":{"type":"HStack","spacing":10,"align":"start","children":[' +
    '{"type":"AsyncImage","url":"","width":80,"height":80,"favoriteHeart":true,"onClick":"ZONE_IMAGE_CAROUSEL"},' +
    '{"type":"VStack","flex":1,"spacing":4,"children":[' +
    '{"type":"SkText","text":"{{Title}}","size":"FONT_SIZE_TITLE","bold":true},' +
    '{"type":"SkBadge","visibleIf":"ShopTag","text":"{{ShopTag}}"},' +
    '{"type":"Box","fill":"#FFE6432E","padding":[8,4],"onClick":"ZONE_ACTION_BUY","child":{"type":"SkText","text":"¥{{Price|0.0}}","size":"FONT_SIZE_PRICE","color":"#FFFFFFFF"}}]}]}}}';
  JsonV2 =
    '{"spanCount":1,"itemHeight":160,"autoFitHeight":false,' +
    '"root":{"type":"Box","fill":"#FFFFF7ED","radius":10,"padding":10,' +
    '"child":{"type":"SkText","text":"热更新后:{{Title}}","size":"FONT_SIZE_TITLE","onClick":"ZONE_BTN_PAY"}}}';
  OrderJson =
    '{"spanCount":1,"itemHeight":180,"autoFitHeight":true,' +
    '"root":{"type":"Box","fill":"#FFFFFFFF","padding":10,"child":{"type":"VStack","spacing":4,"children":[' +
    '{"type":"SkText","text":"{{OrderId}}","size":"FONT_SIZE_BODY"},' +
    '{"type":"HStack","repeat":"Details","spacing":8,"children":[' +
    '{"type":"AsyncImage","url":"","width":40,"height":40,"onClick":"ZONE_ORDER_IMAGE_BASE+$index"},' +
    '{"type":"SkText","text":"{{ProductName}}","flex":1}]}]}}}';
var
  Context: TSkRenderContext;
  RendererObj: TJsonCardRenderer;
  Renderer: ISkCardRenderer;
  Prod: TProductItem;
  Order: TOrder;
  Surface: ISkSurface;
  H1, H2: Single;
  HitZ: Integer;
begin
  Context := TSkRenderContext.Create;
  Prod := TProductItem.Create;
  Order := TOrder.Create('ORD001', '2026-12-06', '待发货');
  RendererObj := TJsonCardRenderer.Create(JsonV1);
  Renderer := RendererObj;
  try
    Prod.Title := 'JSON动态测试商品';
    Prod.ShopTag := '官方直营';
    Prod.Price := 99.5;

    Surface := TSkSurface.MakeRaster(400, 300);
    H1 := Renderer.GetItemHeight(Context, 380, Prod);
    Assert(H1 >= 140, 'JSON card height must be measured');
    Renderer.DrawCard(Surface.Canvas, Context, Prod, RectF(0, 0, 380, H1), False, ZONE_NONE);

    // 验证热区与 favoriteHeart 解析正确
    HitZ := Renderer.HitTestCard(Prod, RectF(0, 0, 380, H1), PointF(78, 18));
    Assert(HitZ = ZONE_FAVORITE_HEART, 'JSON AsyncImage favoriteHeart must hit ZONE_FAVORITE_HEART');

    // 验证 ReloadFromJson 热更新生效
    RendererObj.ReloadFromJson(JsonV2);
    H2 := Renderer.GetItemHeight(Context, 380, Prod);
    Assert(SameValue(H2, 160, 0.1), 'ReloadFromJson must update itemHeight metadata');
    Renderer.DrawCard(Surface.Canvas, Context, Prod, RectF(0, 0, 380, H2), False, ZONE_NONE);
    HitZ := Renderer.HitTestCard(Prod, RectF(0, 0, 380, H2), PointF(30, 20));
    Assert(HitZ = ZONE_BTN_PAY, 'Reloaded JSON template must bind new ZoneID');

    // 验证 repeat 数组循环与 $index 热区偏移
    Order.AddDetail('商品A', '', '规格1', 10, 1);
    Order.AddDetail('商品B', '', '规格2', 20, 2);
    RendererObj.ReloadFromJson(OrderJson);
    H1 := Renderer.GetItemHeight(Context, 380, Order);
    Renderer.DrawCard(Surface.Canvas, Context, Order, RectF(0, 0, 380, H1), False, ZONE_NONE);
    HitZ := Renderer.HitTestCard(Order, RectF(0, 0, 380, H1), PointF(25, 95));
    Assert(HitZ = ZONE_ORDER_IMAGE_BASE + 1, 'Repeat row #1 must compute ZONE_ORDER_IMAGE_BASE + $index');
  finally
    Renderer := nil;
    Order.Free;
    Prod.Free;
    Context.Free;
  end;
end;

begin
  try
    GlobalUseSkia := True;
    Application.Initialize;
    TestFailedFetch;
    TestIncrementalFetch;
    TestTextLimit;
    TestCarouselLayoutReuse;
    TestModeAndRequestLifetime;
    TestFinallyAfterCallbackException;
    TestZoneConstantsUniqueness;
    TestSkeletonNoRedrawLoopAndTimerState;
    TestItemDeletionCleansReferencesAndLayout;
    TestVisibleRangeBinarySearch;
    TestImageCacheBudgetAndDedupe;
    TestSingleBuildOnDynamicCard;
    TestFontPoolingIsolation;
    TestAsyncCancel;
    TestJsonDslBuilderAndHotReload;
    Writeln('All regression tests passed.');
  except
    on E: Exception do
    begin
      Writeln(E.ClassName + ': ' + E.Message);
      ExitCode := 1;
    end;
  end;
end.
