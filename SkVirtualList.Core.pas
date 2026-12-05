unit SkVirtualList.Core;

interface

uses
  System.SysUtils, System.Types, System.UITypes, System.Classes, System.Math,
  System.Generics.Collections, System.IOUtils, System.Skia, FMX.Skia,
  FMX.Types, FMX.Controls, FMX.Graphics, FMX.InertialMovement,
  SkImageCache, SkZones;

const
  SVG_EMPTY_BOX = 'M20.54 5.23l-1.39-1.68C18.88 3.21 18.47 3 18 3H6c-.47 0-.88.21-1.16.55L3.46 5.23C3.17 5.57 3 6.02 3 6.5V19c0 1.1.9 2 2 2h14c1.1 0 2-.9 2-2V6.5c0-.48-.17-.93-.46-1.27zM6.24 5h11.52l.83 1H5.42l.82-1zM5 19V8h14v11H5zm3-7h8v2H8z';

  // 兼容别名：实际热区 ID 已统一收口至 SkZones
  ZONE_CARD_MAIN      = SkZones.ZONE_CARD_MAIN;
  ZONE_ACTION_BUY     = SkZones.ZONE_ACTION_BUY;
  ZONE_IMAGE_CAROUSEL = SkZones.ZONE_IMAGE_CAROUSEL;

type
  // 共享渲染上下文：跨卡片复用画笔、字体池与矢量缓存，实现低堆内存分配绘制
  TSkRenderContext = class
  private
    FRegularTypeface: ISkTypeface;
    FBoldTypeface: ISkTypeface;

    // 复用画笔与字体缓存池
    FPaintFill: ISkPaint;
    FPaintStroke: ISkPaint;
    FPaintShadow: ISkPaint;
    FFontCache: TDictionary<Integer, ISkFont>;

    // SVG 路径解析缓存
    FSvgCache: TDictionary<string, ISkPath>;
    FOnNeedRedraw: TProc;
    FShimmerPhase: Single;
    FScreenScale: Single;
    FSubscriberToken: UInt64;

    procedure InitTypefaces;
  public
    constructor Create;
    destructor Destroy; override;

    // 画笔与字体复用获取器
    function FillPaint(const AColor: TAlphaColor): ISkPaint;
    function StrokePaint(const AColor: TAlphaColor; const AWidth: Single): ISkPaint;
    function Font(const ASize: Single; const ABold: Boolean = False): ISkFont;

    // 字体度量辅助
    function GetCenterBaseline(const AFont: ISkFont; const ARect: TRectF): Single;
    function GetFontHeight(const AFont: ISkFont): Single;

    // 常用高效 UI 绘制原语
    procedure DrawCardBox(const ACanvas: ISkCanvas; const ARect: TRectF;
      const AFillColor: TAlphaColor; const ARadius: Single;
      const AStrokeColor: TAlphaColor = 0; const AStrokeWidth: Single = 0;
      const AHasShadow: Boolean = True);

    procedure DrawFastText(const ACanvas: ISkCanvas; const AText: string;
      const ARect: TRectF; const AFontSize: Single; const AColor: TAlphaColor;
      const ABold: Boolean = False; const ACenterVert: Boolean = True;
      const AStrikethrough: Boolean = False);

    procedure DrawEllipsisText(const ACanvas: ISkCanvas; const AText: string;
      const X, Y, AMaxWidth: Single; const AFontSize: Single;
      const AColor: TAlphaColor; const ABold: Boolean = False);

    procedure DrawSvgPath(const ACanvas: ISkCanvas; const ASvgPathStr: string;
      const ADestRect: TRectF; const AColor: TAlphaColor);

    property OnNeedRedraw: TProc read FOnNeedRedraw write FOnNeedRedraw;
    property ShimmerPhase: Single read FShimmerPhase write FShimmerPhase;
    property ScreenScale: Single read FScreenScale write FScreenScale;
    property SubscriberToken: UInt64 read FSubscriberToken;
  end;

  // 渲染器策略契约接口：解耦业务外观、几何尺寸、命中测试与滚动引擎
  ISkCardRenderer = interface
    ['{8B4F2A10-5C3E-4D9A-9F1B-2E6D8C7A0E31}']
    function GetSpanCount: Integer; // 列数 (1=单列通栏, 2=双列网格)
    function GetItemHeight(AContext: TSkRenderContext; AColWidth: Single; AItem: TObject = nil): Single;
    procedure DrawCard(const ACanvas: ISkCanvas; AContext: TSkRenderContext;
      AItem: TObject; const ARect: TRectF; AIsPressed: Boolean; APressedZoneID: Integer);
    function HitTestCard(AItem: TObject; const ARect: TRectF; const APoint: TPointF): Integer;
    procedure ClearCache;
    procedure ClearItemCache(AItem: TObject);

    // 手势画廊轮播扩展协议
    function CanSwipeImage(AItem: TObject; AZoneID: Integer; out AWidth: Single): Boolean;
    function CanAutoCruise(AItem: TObject; AZoneID: Integer; out AWidth: Single): Boolean;
    procedure OnImageSwipe(AItem: TObject; const ADeltaX: Single);
    procedure OnImageSwipeEnd(AItem: TObject; const ADeltaX, AImgWidth: Single);
    function ResolveSwipeTarget(AItem: TObject; const ADeltaX, AImgWidth: Single;
      out ATargetOffset: Single; out AIndexDelta: Integer): Boolean;
    procedure OnImageSwipeFinished(AItem: TObject; const AIndexDelta: Integer);
  end;

  TTouchMode = (tmNone, tmDeciding, tmVerticalScroll, tmHorizontalSwipe);

  TOnVirtualItemEvent = procedure(Sender: TObject; AIndex: Integer; AItem: TObject; AZoneID: Integer) of object;

  // 统一分页拉取事件 (APage: 请求目标页码; AIsRefresh: True 为下拉刷新，False 为上拉加载)
  TOnPageFetchEvent = procedure(Sender: TObject; const APage: Integer; const AIsRefresh: Boolean) of object;

  // 轮播图平滑缓动动画单元
  TSnapAnimation = record
    Item: TObject;
    StartOffset: Single;
    TargetOffset: Single;
    IndexDelta: Integer;
    StartTime: UInt64;
    DurationMs: Single;
  end;

  // 虚拟卡片槽位（紧凑值类型记录，含前缀最大底边用于 O(log n) 二分视口裁剪）
  TVirtualSlot = record
    Rect: TRectF;
    PrefixMaxBottom: Single;
    Renderer: ISkCardRenderer;
  end;

  // 高性能通用虚拟滚动列表引擎
  TSkVirtualListView = class(TSkPaintBox)
  private
    FAniCalculations: TAniCalculations;
    FContext: TSkRenderContext;
    FItems: TObjectList<TObject>;
    FRenderer: ISkCardRenderer;
    FRendererMap: TDictionary<TClass, ISkCardRenderer>;
    FRendererList: TArray<TPair<TClass, ISkCardRenderer>>;
    FSlots: TArray<TVirtualSlot>;
    FSlotsDirty: Boolean;
    FIsClearing: Boolean;
    FTotalContentHeight: Single;
    FItemSpacing: Single;
    FScrollY: Single; // 由 FAniCalculations 单向同步的滚动偏移状态

    // 触控交互与精准命中测试状态
    FIsMouseDown: Boolean;
    FIsVerticalTracking: Boolean;
    FDownPos: TPointF;
    FHasDragged: Boolean;
    FPressedIndex: Integer;
    FPressedZoneID: Integer;
    FTouchMode: TTouchMode;
    FActiveSwipeItem: TObject;
    FSwipeImgWidth: Single;

    // 轮播图平滑缓动动画队列
    FActiveSnaps: TList<TSnapAnimation>;

    // 回到顶部悬浮自绘按钮与平滑回滚微动画
    FEnableBackToTop: Boolean;
    FBackToTopAlpha: Single;
    FIsScrollingToTop: Boolean;
    FScrollToTopStart: Single;
    FScrollToTopStartTime: UInt64;
    FScrollToTopDuration: Single;
    FBackToTopPressed: Boolean;

    // 自动巡航与骨架流光节流状态
    FEnableAutoCruise: Boolean;
    FAutoCruiseIntervalMs: Cardinal;
    FLastUserActionTime: UInt64;
    FLastAutoCruiseTime: UInt64;
    FLastShimmerRedrawTime: UInt64;

    // 上拉加载更多与分页控制器
    FOnLoadMore: TNotifyEvent;
    FIsLoadingMore: Boolean;
    FHasMore: Boolean;
    FPageIndex: Integer;
    FPageSize: Integer;
    FTargetPageIndex: Integer;
    FNoMoreText: string;
    FLoadingMoreText: string;
    FShowNoMoreFooter: Boolean;
    FOnPageFetch: TOnPageFetchEvent;

    // 下拉刷新
    FOnRefresh: TNotifyEvent;
    FIsRefreshing: Boolean;
    FEnablePullRefresh: Boolean;

    // 骨架屏与空状态
    FIsLoading: Boolean;
    FEmptyPrompt: string;

    FOnItemClick: TOnVirtualItemEvent;
    FAnimationTimer: TTimer;

    // 瀑布流与多列分栏排版记忆状态
    FColBottomY: array[0..1] of Single;
    FColX: array[0..1] of Single;
    FColWidth: Single;

    procedure HandleItemsNotify(Sender: TObject; const Item: TObject; Action: TCollectionNotification);
    procedure CleanupItemReferences(const AItem: TObject);
    procedure UpdateTimerState;
    procedure LayoutSlots(const AStartIdx, AEndIdx: Integer);
    function GetVisibleSlotRange(const AViewTop, AViewBottom: Single; out AStartIdx, AEndIdx: Integer): Boolean;
    procedure UpdateScrollTargets;
    procedure HandleAnimationTimer(Sender: TObject);
    procedure StartSnapAnimation(AItem: TObject; const AStartOffset, ATargetOffset: Single;
      const AIndexDelta: Integer; const ADurationMs: Single);
    procedure SetEnableAutoCruise(const AValue: Boolean);
    procedure SetIsLoading(const AValue: Boolean);
    procedure DrawSkeleton(const ACanvas: ISkCanvas);
    procedure DrawEmptyState(const ACanvas: ISkCanvas);
    procedure HandleAniChange(Sender: TObject);
    function GetTotalContentHeight: Single;
    procedure InternalHitTest(const AScreenPt: TPointF; out AHitIdx, AHitZoneID: Integer);
    procedure CheckLoadMore;
    function GetBackToTopRect: TRectF;
    function GetItemCount: Integer;
  protected
    property Slots: TArray<TVirtualSlot> read FSlots;
    property SlotsDirty: Boolean read FSlotsDirty;
    property ActiveSnaps: TList<TSnapAnimation> read FActiveSnaps;
    property AnimationTimer: TTimer read FAnimationTimer;
    function QueryVisibleSlotRange(const AViewTop, AViewBottom: Single; out AStartIdx, AEndIdx: Integer): Boolean;
    procedure TriggerSnapAnimationForTest(AItem: TObject; const AStartOffset, ATargetOffset: Single;
      const AIndexDelta: Integer; const ADurationMs: Single);
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure MouseMove(Shift: TShiftState; X, Y: Single); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Single); override;
    procedure Draw(const ACanvas: ISkCanvas; const ADest: TRectF; const AOpacity: Single); override;
    procedure Resize; override;
  public
    constructor Create(AOwner: TComponent); override;
    destructor Destroy; override;

    procedure RegisterRenderer(const AItemClass: TClass; const ARenderer: ISkCardRenderer);
    function GetRendererForItem(AItem: TObject): ISkCardRenderer;
    procedure MouseWheel(Shift: TShiftState; WheelDelta: Integer; var Handled: Boolean); override;
    procedure EndUpdate; override;
    procedure UpdateLayout;

    // 受控数据集合操作接口
    function AddItem(const AItem: TObject): Integer;
    procedure AddItems(const AItems: array of TObject);
    procedure InsertItem(const AIndex: Integer; const AItem: TObject);
    procedure DeleteItem(const AIndex: Integer);
    function RemoveItem(const AItem: TObject): Integer;
    procedure ClearItems;

    // 局部更新与增量排版核心接口
    procedure NotifyItemChanged(const AIndex: Integer; const AHeightChanged: Boolean = False); overload;
    procedure NotifyItemChanged(const AItem: TObject; const AHeightChanged: Boolean = False); overload;
    procedure NotifyItemRangeChanged(const AStartIndex, ACount: Integer; const AHeightChanged: Boolean = False);
    procedure NotifyItemsAppended(const ANewCount: Integer);
    procedure Clear;
    procedure ScrollToTop;
    procedure SmoothScrollToTop;
    procedure TriggerEntranceAnimation;
    procedure FinishRefreshing;
    procedure FinishFetch(const ASuccess: Boolean; const AHasMore: Boolean; const ANewCount: Integer = -1); overload;
    procedure FinishFetch(const ANewItemsCount: Integer; const ASuccess: Boolean = True); overload; deprecated '请使用 FinishFetch(ASuccess, AHasMore, ANewCount)';

    property Context: TSkRenderContext read FContext;
    property Items: TObjectList<TObject> read FItems;
    property ItemCount: Integer read GetItemCount;
    property Renderer: ISkCardRenderer read FRenderer write FRenderer;
    property ItemSpacing: Single read FItemSpacing write FItemSpacing;
    property OnItemClick: TOnVirtualItemEvent read FOnItemClick write FOnItemClick;
    property OnLoadMore: TNotifyEvent read FOnLoadMore write FOnLoadMore;
    property IsLoadingMore: Boolean read FIsLoadingMore write FIsLoadingMore;
    property HasMore: Boolean read FHasMore write FHasMore;
    property PageIndex: Integer read FPageIndex write FPageIndex;
    property PageSize: Integer read FPageSize write FPageSize;
    property NoMoreText: string read FNoMoreText write FNoMoreText;
    property LoadingMoreText: string read FLoadingMoreText write FLoadingMoreText;
    property ShowNoMoreFooter: Boolean read FShowNoMoreFooter write FShowNoMoreFooter;
    property OnPageFetch: TOnPageFetchEvent read FOnPageFetch write FOnPageFetch;
    property OnRefresh: TNotifyEvent read FOnRefresh write FOnRefresh;
    property IsRefreshing: Boolean read FIsRefreshing;
    property EnablePullRefresh: Boolean read FEnablePullRefresh write FEnablePullRefresh;
    property EnableBackToTop: Boolean read FEnableBackToTop write FEnableBackToTop;
    property IsLoading: Boolean read FIsLoading write SetIsLoading;
    property EmptyPrompt: string read FEmptyPrompt write FEmptyPrompt;
    property EnableAutoCruise: Boolean read FEnableAutoCruise write SetEnableAutoCruise;
    property AutoCruiseIntervalMs: Cardinal read FAutoCruiseIntervalMs write FAutoCruiseIntervalMs;
  end;

implementation

{ TSkRenderContext }

constructor TSkRenderContext.Create;
begin
  inherited Create;
  FSvgCache := TDictionary<string, ISkPath>.Create;
  FFontCache := TDictionary<Integer, ISkFont>.Create;
  FScreenScale := 1.0;
  FSubscriberToken := TSkImageCache.AcquireSubscriberToken;

  FPaintFill := TSkPaint.Create;
  FPaintFill.AntiAlias := True;
  FPaintFill.Style := TSkPaintStyle.Fill;

  FPaintStroke := TSkPaint.Create;
  FPaintStroke.AntiAlias := True;
  FPaintStroke.Style := TSkPaintStyle.Stroke;

  FPaintShadow := TSkPaint.Create;
  FPaintShadow.AntiAlias := True;
  FPaintShadow.Style := TSkPaintStyle.Fill;
  FPaintShadow.Color := $12000000;
  FPaintShadow.MaskFilter := TSkMaskFilter.MakeBlur(TSkBlurStyle.Normal, 4);

  InitTypefaces;
end;

destructor TSkRenderContext.Destroy;
begin
  TSkImageCache.ReleaseSubscriberToken(FSubscriberToken);
  TSkImageCache.Unsubscribe(Self);
  FOnNeedRedraw := nil;
  FFontCache.Free;
  FSvgCache.Free;
  inherited Destroy;
end;

procedure TSkRenderContext.InitTypefaces;
const
  AndroidRegularFonts: array[0..8] of string = (
    '/system/fonts/NotoSansCJK-Regular.ttc',
    '/system/fonts/NotoSansSC-Regular.otf',
    '/system/fonts/NotoSansSC-Regular.ttf',
    '/system/fonts/MiSans-Regular.ttf',
    '/system/fonts/MiSans-Normal.ttf',
    '/system/fonts/HarmonyOS_Sans_SC.ttf',
    '/system/fonts/OPlusSans-Regular.ttf',
    '/system/fonts/SourceHanSansCN-Regular.otf',
    '/system/fonts/DroidSansFallback.ttf'
  );
  AndroidBoldFonts: array[0..6] of string = (
    '/system/fonts/NotoSansCJK-Bold.ttc',
    '/system/fonts/NotoSansSC-Bold.otf',
    '/system/fonts/NotoSansSC-Bold.ttf',
    '/system/fonts/MiSans-Bold.ttf',
    '/system/fonts/HarmonyOS_Sans_SC_Bold.ttf',
    '/system/fonts/OPlusSans-Bold.ttf',
    '/system/fonts/SourceHanSansCN-Bold.otf'
  );
  DesktopCandidates: array[0..4] of string = (
    'Microsoft YaHei', 'PingFang SC', 'Source Han Sans CN',
    'Noto Sans CJK SC', 'SimHei'
  );
var
  FontName, LowerName: string;
  {$IFDEF ANDROID}
  FontPath: string;
  {$ENDIF}
  Tf: ISkTypeface;
begin
  FRegularTypeface := nil;
  FBoldTypeface := nil;

  {$IFDEF ANDROID}
  for FontPath in AndroidRegularFonts do
  begin
    if TFile.Exists(FontPath) then
    begin
      FRegularTypeface := TSkTypeface.MakeFromFile(FontPath);
      if FRegularTypeface <> nil then Break;
    end;
  end;

  for FontPath in AndroidBoldFonts do
  begin
    if TFile.Exists(FontPath) then
    begin
      FBoldTypeface := TSkTypeface.MakeFromFile(FontPath);
      if FBoldTypeface <> nil then Break;
    end;
  end;

  if (FBoldTypeface = nil) and (FRegularTypeface <> nil) then
    FBoldTypeface := FRegularTypeface;

  if (FRegularTypeface = nil) and TDirectory.Exists('/system/fonts') then
  begin
    for FontPath in TDirectory.GetFiles('/system/fonts') do
    begin
      LowerName := ExtractFileName(FontPath).ToLower;
      if LowerName.Contains('cjk') or LowerName.Contains('hans') or
         LowerName.Contains('sc') or LowerName.Contains('chinese') or
         LowerName.Contains('fallback') or LowerName.Contains('misans') or
         LowerName.Contains('harmony') or LowerName.Contains('oplus') then
      begin
        FRegularTypeface := TSkTypeface.MakeFromFile(FontPath);
        if FRegularTypeface <> nil then
        begin
          FBoldTypeface := FRegularTypeface;
          Break;
        end;
      end;
    end;
  end;
  {$ENDIF}

  if FRegularTypeface = nil then
  begin
    for FontName in DesktopCandidates do
    begin
      Tf := TSkTypeface.MakeFromName(FontName, TSkFontStyle.Normal);
      if Tf <> nil then
      begin
        LowerName := Tf.FamilyName.ToLower;
        if LowerName.Contains('yahei') or LowerName.Contains('pingfang') or
           LowerName.Contains('simhei') or LowerName.Contains('cjk') or
           LowerName.Contains('han') then
        begin
          FRegularTypeface := Tf;
          FBoldTypeface := TSkTypeface.MakeFromName(FontName, TSkFontStyle.Bold);
          Break;
        end;
      end;
    end;
  end;

  if FRegularTypeface = nil then
    FRegularTypeface := TSkTypeface.MakeDefault;
  if FBoldTypeface = nil then
    FBoldTypeface := FRegularTypeface;
end;

function TSkRenderContext.FillPaint(const AColor: TAlphaColor): ISkPaint;
begin
  FPaintFill.Color := AColor;
  Result := FPaintFill;
end;

function TSkRenderContext.StrokePaint(const AColor: TAlphaColor; const AWidth: Single): ISkPaint;
begin
  FPaintStroke.Color := AColor;
  FPaintStroke.StrokeWidth := AWidth;
  Result := FPaintStroke;
end;

function TSkRenderContext.Font(const ASize: Single; const ABold: Boolean): ISkFont;
var
  Key: Integer;
  Tf: ISkTypeface;
begin
  // 按 (Size * 10, Bold) 缓存独立 ISkFont 实例，杜绝共享字号突变污染
  Key := Round(Max(1.0, ASize) * 10) * 2 + Ord(ABold);
  if not FFontCache.TryGetValue(Key, Result) then
  begin
    if ABold then
      Tf := FBoldTypeface
    else
      Tf := FRegularTypeface;
    Result := TSkFont.Create(Tf, ASize);
    FFontCache.Add(Key, Result);
  end;
end;

function TSkRenderContext.GetCenterBaseline(const AFont: ISkFont; const ARect: TRectF): Single;
var
  M: TSkFontMetrics;
begin
  AFont.GetMetrics(M);
  Result := ARect.CenterPoint.Y - (M.Ascent + M.Descent) / 2;
end;

function TSkRenderContext.GetFontHeight(const AFont: ISkFont): Single;
var
  M: TSkFontMetrics;
begin
  AFont.GetMetrics(M);
  Result := M.Descent - M.Ascent;
end;

procedure TSkRenderContext.DrawCardBox(const ACanvas: ISkCanvas; const ARect: TRectF;
  const AFillColor: TAlphaColor; const ARadius: Single;
  const AStrokeColor: TAlphaColor; const AStrokeWidth: Single;
  const AHasShadow: Boolean);
var
  RRect: ISkRoundRect;
  ShadowRect: TRectF;
begin
  if AHasShadow then
  begin
    ShadowRect := ARect;
    ShadowRect.Offset(0, 2);
    ACanvas.DrawRoundRect(TSkRoundRect.Create(ShadowRect, ARadius, ARadius), FPaintShadow);
  end;

  if ARadius > 0 then
  begin
    RRect := TSkRoundRect.Create(ARect, ARadius, ARadius);
    ACanvas.DrawRoundRect(RRect, FillPaint(AFillColor));
    if (AStrokeColor <> 0) and (AStrokeWidth > 0) then
      ACanvas.DrawRoundRect(RRect, StrokePaint(AStrokeColor, AStrokeWidth));
  end
  else
  begin
    ACanvas.DrawRect(ARect, FillPaint(AFillColor));
    if (AStrokeColor <> 0) and (AStrokeWidth > 0) then
      ACanvas.DrawRect(ARect, StrokePaint(AStrokeColor, AStrokeWidth));
  end;
end;

procedure TSkRenderContext.DrawFastText(const ACanvas: ISkCanvas; const AText: string;
  const ARect: TRectF; const AFontSize: Single; const AColor: TAlphaColor;
  const ABold: Boolean; const ACenterVert: Boolean; const AStrikethrough: Boolean);
var
  LFont: ISkFont;
  LPaint: ISkPaint;
  BaselineY: Single;
  TextW: Single;
  M: TSkFontMetrics;
  StrikeY: Single;
begin
  if AText.IsEmpty then Exit;

  LFont := Font(AFontSize, ABold);
  LPaint := FillPaint(AColor);
  LFont.GetMetrics(M);

  if ACenterVert then
    BaselineY := ARect.CenterPoint.Y - (M.Ascent + M.Descent) / 2
  else
    BaselineY := ARect.Top - M.Ascent;

  ACanvas.DrawSimpleText(AText, ARect.Left, BaselineY, LFont, LPaint);

  if AStrikethrough then
  begin
    TextW := LFont.MeasureText(AText);
    StrikeY := BaselineY + (M.Ascent * 0.35);
    ACanvas.DrawLine(PointF(ARect.Left, StrikeY), PointF(ARect.Left + TextW, StrikeY),
      StrokePaint(AColor, 1.0));
  end;
end;

procedure TSkRenderContext.DrawEllipsisText(const ACanvas: ISkCanvas; const AText: string;
  const X, Y, AMaxWidth: Single; const AFontSize: Single;
  const AColor: TAlphaColor; const ABold: Boolean);
var
  LFont: ISkFont;
  LPaint: ISkPaint;
  Ellipsis: string;
  EllipsisW: Single;
  AvailableW: Single;
  LowIdx, HighIdx, MidIdx, BestIdx: Integer;
  SubStr: string;
begin
  if AText.IsEmpty or (AMaxWidth <= 0) then Exit;

  LFont := Font(AFontSize, ABold);
  LPaint := FillPaint(AColor);

  if LFont.MeasureText(AText) <= AMaxWidth then
  begin
    ACanvas.DrawSimpleText(AText, X, Y, LFont, LPaint);
    Exit;
  end;

  Ellipsis := '...';
  EllipsisW := LFont.MeasureText(Ellipsis);
  AvailableW := AMaxWidth - EllipsisW;
  if AvailableW <= 0 then Exit;

  LowIdx := 1;
  HighIdx := Length(AText);
  BestIdx := 1;

  while LowIdx <= HighIdx do
  begin
    MidIdx := (LowIdx + HighIdx) div 2;
    SubStr := Copy(AText, 1, MidIdx);
    if LFont.MeasureText(SubStr) <= AvailableW then
    begin
      BestIdx := MidIdx;
      LowIdx := MidIdx + 1;
    end
    else
      HighIdx := MidIdx - 1;
  end;

  ACanvas.DrawSimpleText(Copy(AText, 1, BestIdx) + Ellipsis, X, Y, LFont, LPaint);
end;

procedure TSkRenderContext.DrawSvgPath(const ACanvas: ISkCanvas; const ASvgPathStr: string;
  const ADestRect: TRectF; const AColor: TAlphaColor);
var
  LPath: ISkPath;
  ScaleX, ScaleY: Single;
  Bounds: TRectF;
begin
  if ASvgPathStr.IsEmpty or (ADestRect.Width <= 0) or (ADestRect.Height <= 0) then Exit;

  if not FSvgCache.TryGetValue(ASvgPathStr, LPath) then
  begin
    try
      LPath := TSkPath.Create(ASvgPathStr);
      if LPath <> nil then
        FSvgCache.Add(ASvgPathStr, LPath);
    except
      LPath := nil;
    end;
  end;

  if LPath = nil then Exit;

  Bounds := LPath.Bounds;
  if (Bounds.Width <= 0) or (Bounds.Height <= 0) then Exit;

  ScaleX := ADestRect.Width / Bounds.Width;
  ScaleY := ADestRect.Height / Bounds.Height;

  ACanvas.Save;
  try
    ACanvas.Translate(ADestRect.Left - Bounds.Left * ScaleX,
                      ADestRect.Top - Bounds.Top * ScaleY);
    ACanvas.Scale(ScaleX, ScaleY);
    ACanvas.DrawPath(LPath, FillPaint(AColor));
  finally
    ACanvas.Restore;
  end;
end;

{ TSkVirtualListView }

constructor TSkVirtualListView.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  HitTest := True;
  CanFocus := True;
  AutoCapture := True;

  FContext := TSkRenderContext.Create;
  FContext.OnNeedRedraw := procedure
  begin
    UpdateTimerState;
    Redraw;
  end;
  FItems := TObjectList<TObject>.Create(True);
  FItems.OnNotify := HandleItemsNotify;
  FRendererMap := TDictionary<TClass, ISkCardRenderer>.Create;
  FRendererList := nil;
  FSlotsDirty := False;
  FIsClearing := False;
  FItemSpacing := 8;
  FScrollY := 0;
  FPressedIndex := -1;
  FPressedZoneID := ZONE_NONE;
  FTouchMode := tmNone;
  FIsMouseDown := False;
  FIsVerticalTracking := False;
  FActiveSwipeItem := nil;
  FSwipeImgWidth := 0;

  FIsLoadingMore := False;
  FHasMore := True;
  FPageIndex := 1;
  FPageSize := 20;
  FTargetPageIndex := 1;
  FNoMoreText := '— 已显示全部内容 —';
  FLoadingMoreText := '正在加载更多...';
  FShowNoMoreFooter := True;
  FIsRefreshing := False;
  FEnablePullRefresh := True;
  FIsLoading := False;
  FEmptyPrompt := '暂无相关数据';
  FActiveSnaps := TList<TSnapAnimation>.Create;
  FTotalContentHeight := 0;

  FEnableBackToTop := True;
  FBackToTopAlpha := 0;
  FIsScrollingToTop := False;
  FBackToTopPressed := False;
  FEnableAutoCruise := True;
  FAutoCruiseIntervalMs := 3500;
  FLastUserActionTime := TThread.GetTickCount64;
  FLastAutoCruiseTime := TThread.GetTickCount64;
  FLastShimmerRedrawTime := 0;

  FAniCalculations := TAniCalculations.Create(nil);
  FAniCalculations.Animation := True;
  FAniCalculations.Averaging := True;
  FAniCalculations.TouchTracking := [ttVertical];
  FAniCalculations.OnChanged := HandleAniChange;

  FAnimationTimer := TTimer.Create(Self);
  FAnimationTimer.Interval := 250;
  FAnimationTimer.OnTimer := HandleAnimationTimer;
  FAnimationTimer.Enabled := False;
end;

destructor TSkVirtualListView.Destroy;
begin
  FIsClearing := True;
  FAnimationTimer.Free;
  FActiveSnaps.Free;
  TSkImageCache.Unsubscribe(Self);
  FAniCalculations.Free;
  FItems.Free;
  FRendererMap.Free;
  FContext.Free;
  inherited Destroy;
end;

function TSkVirtualListView.GetItemCount: Integer;
begin
  Result := FItems.Count;
end;

procedure TSkVirtualListView.CleanupItemReferences(const AItem: TObject);
var
  I: Integer;
begin
  if AItem = nil then Exit;

  if FActiveSwipeItem = AItem then
  begin
    FActiveSwipeItem := nil;
    if FTouchMode = tmHorizontalSwipe then
      FTouchMode := tmNone;
  end;

  for I := FActiveSnaps.Count - 1 downto 0 do
    if FActiveSnaps[I].Item = AItem then
      FActiveSnaps.Delete(I);

  if FRenderer <> nil then
    FRenderer.ClearItemCache(AItem);
  for I := 0 to High(FRendererList) do
    if FRendererList[I].Value <> nil then
      FRendererList[I].Value.ClearItemCache(AItem);
end;

procedure TSkVirtualListView.HandleItemsNotify(Sender: TObject; const Item: TObject; Action: TCollectionNotification);
begin
  if FIsClearing then Exit;

  if Action in [cnRemoved, cnExtracted] then
  begin
    CleanupItemReferences(Item);
    FPressedIndex := -1;
    FPressedZoneID := ZONE_NONE;
    FSlotsDirty := True;
    UpdateTimerState;
  end
  else if Action = cnAdded then
  begin
    // 仅当非尾部追加（如中间 Insert）时才破坏历史槽位；尾部追加保持 FSlotsDirty 以支持增量排版
    if (FItems.Count = 0) or (FItems[FItems.Count - 1] <> Item) then
      FSlotsDirty := True;
    UpdateTimerState;
  end;
end;

procedure TSkVirtualListView.UpdateTimerState;
var
  NeedHighFreq, NeedLowFreq: Boolean;
begin
  if (csDestroying in ComponentState) or FIsClearing then
  begin
    FAnimationTimer.Enabled := False;
    Exit;
  end;

  NeedHighFreq := FIsScrollingToTop or (FActiveSnaps.Count > 0);
  NeedLowFreq := (FIsLoading and (FItems.Count = 0)) or
                 TSkImageCache.HasActiveDownloads or
                 (FEnableAutoCruise and (FItems.Count > 0));

  if NeedHighFreq then
  begin
    FAnimationTimer.Interval := 16;
    FAnimationTimer.Enabled := True;
  end
  else if NeedLowFreq then
  begin
    if (FIsLoading and (FItems.Count = 0)) or TSkImageCache.HasActiveDownloads then
      FAnimationTimer.Interval := 60
    else
      FAnimationTimer.Interval := 250;
    FAnimationTimer.Enabled := True;
  end
  else
    FAnimationTimer.Enabled := False;
end;

procedure TSkVirtualListView.SetEnableAutoCruise(const AValue: Boolean);
begin
  if FEnableAutoCruise <> AValue then
  begin
    FEnableAutoCruise := AValue;
    FLastAutoCruiseTime := TThread.GetTickCount64;
    UpdateTimerState;
  end;
end;

function TSkVirtualListView.QueryVisibleSlotRange(const AViewTop, AViewBottom: Single;
  out AStartIdx, AEndIdx: Integer): Boolean;
begin
  Result := GetVisibleSlotRange(AViewTop, AViewBottom, AStartIdx, AEndIdx);
end;

procedure TSkVirtualListView.TriggerSnapAnimationForTest(AItem: TObject; const AStartOffset, ATargetOffset: Single;
  const AIndexDelta: Integer; const ADurationMs: Single);
begin
  StartSnapAnimation(AItem, AStartOffset, ATargetOffset, AIndexDelta, ADurationMs);
end;

procedure TSkVirtualListView.StartSnapAnimation(AItem: TObject; const AStartOffset, ATargetOffset: Single;
  const AIndexDelta: Integer; const ADurationMs: Single);
var
  I: Integer;
  Anim: TSnapAnimation;
begin
  if AItem = nil then Exit;
  for I := 0 to FActiveSnaps.Count - 1 do
  begin
    if FActiveSnaps[I].Item = AItem then
    begin
      Anim := FActiveSnaps[I];
      Anim.StartOffset := AStartOffset;
      Anim.TargetOffset := ATargetOffset;
      Anim.IndexDelta := AIndexDelta;
      Anim.StartTime := TThread.GetTickCount64;
      Anim.DurationMs := ADurationMs;
      FActiveSnaps[I] := Anim;
      UpdateTimerState;
      Exit;
    end;
  end;

  Anim.Item := AItem;
  Anim.StartOffset := AStartOffset;
  Anim.TargetOffset := ATargetOffset;
  Anim.IndexDelta := AIndexDelta;
  Anim.StartTime := TThread.GetTickCount64;
  Anim.DurationMs := ADurationMs;
  FActiveSnaps.Add(Anim);
  UpdateTimerState;
end;

procedure TSkVirtualListView.HandleAnimationTimer(Sender: TObject);
var
  NowTick, SnapElapsed, ScrollElapsed: UInt64;
  CruiseRenderer, ItemRenderer: ISkCardRenderer;
  CruiseImgW, AutoTargetOffset, SnapProgress, SnapEaseT, SnapCurOffset: Single;
  AutoIndexDelta, I, StartIdx, EndIdx: Integer;
  SnapAnim: TSnapAnimation;
  HasTriggered, HasDownloads: Boolean;
  CruiseItem: TObject;
  ScrollProgress, ScrollEaseT: Single;
begin
  NowTick := TThread.GetTickCount64;

  // 1. 回到顶部平滑动画 (260ms Cubic-Ease-Out)
  if FIsScrollingToTop then
  begin
    ScrollElapsed := NowTick - FScrollToTopStartTime;
    ScrollProgress := Min(1.0, ScrollElapsed / FScrollToTopDuration);
    ScrollEaseT := 1.0 - Power(1.0 - ScrollProgress, 3);
    FScrollY := FScrollToTopStart * (1.0 - ScrollEaseT);
    FAniCalculations.ViewportPosition := TPointD.Create(0, FScrollY);
    if ScrollProgress >= 1.0 then
    begin
      FIsScrollingToTop := False;
      FScrollY := 0;
      FAniCalculations.ViewportPosition := TPointD.Create(0, 0);
      UpdateTimerState;
    end;
    Redraw;
    Exit;
  end;

  // 2. 空列表加载中骨架屏动画节流推进 (替代原 Draw 内自激 Redraw)
  if (FItems.Count = 0) and FIsLoading then
  begin
    Redraw;
    Exit;
  end;

  if FIsMouseDown then Exit;
  if (Length(FSlots) = 0) or (FItems.Count = 0) then
  begin
    UpdateTimerState;
    Exit;
  end;

  // 3. 轮播图平滑缓动动画
  if FActiveSnaps.Count > 0 then
  begin
    for I := FActiveSnaps.Count - 1 downto 0 do
    begin
      SnapAnim := FActiveSnaps[I];
      ItemRenderer := GetRendererForItem(SnapAnim.Item);
      SnapElapsed := NowTick - SnapAnim.StartTime;
      SnapProgress := Min(1.0, SnapElapsed / SnapAnim.DurationMs);
      SnapEaseT := 1.0 - Power(1.0 - SnapProgress, 3);
      SnapCurOffset := SnapAnim.StartOffset + (SnapAnim.TargetOffset - SnapAnim.StartOffset) * SnapEaseT;

      if ItemRenderer <> nil then
        ItemRenderer.OnImageSwipe(SnapAnim.Item, SnapCurOffset);

      if SnapProgress >= 1.0 then
      begin
        if ItemRenderer <> nil then
          ItemRenderer.OnImageSwipeFinished(SnapAnim.Item, SnapAnim.IndexDelta);
        FActiveSnaps.Delete(I);
      end;
    end;
    if FActiveSnaps.Count = 0 then
      UpdateTimerState;
    Redraw;
    Exit;
  end;

  // 4. 自动巡航（仅扫描 O(log n + k) 可见区间）
  if FEnableAutoCruise and (NowTick - FLastUserActionTime >= 3000) and (NowTick - FLastAutoCruiseTime >= FAutoCruiseIntervalMs) then
  begin
    HasTriggered := False;
    if GetVisibleSlotRange(FScrollY, FScrollY + Height, StartIdx, EndIdx) then
    begin
      for I := StartIdx to EndIdx do
      begin
        if (FSlots[I].Rect.Bottom > FScrollY) and (FSlots[I].Rect.Top < FScrollY + Height) then
        begin
          CruiseItem := FItems[I];
          CruiseRenderer := FSlots[I].Renderer;
          if CruiseRenderer = nil then
            CruiseRenderer := GetRendererForItem(CruiseItem);
          if (CruiseRenderer <> nil) and CruiseRenderer.CanAutoCruise(CruiseItem, ZONE_IMAGE_CAROUSEL, CruiseImgW) then
          begin
            if CruiseRenderer.ResolveSwipeTarget(CruiseItem, -CruiseImgW * 0.35, CruiseImgW, AutoTargetOffset, AutoIndexDelta) then
            begin
              StartSnapAnimation(CruiseItem, 0, AutoTargetOffset, AutoIndexDelta, 240.0);
              HasTriggered := True;
            end;
          end;
        end;
      end;
    end;

    if HasTriggered then
    begin
      FLastAutoCruiseTime := NowTick;
      Redraw;
    end;
  end;

  // 5. 后台下载中图片脉冲扫光重绘节流
  HasDownloads := TSkImageCache.HasActiveDownloads;
  if HasDownloads and (not FIsMouseDown) and
     (NowTick - FLastUserActionTime >= 500) and
     (NowTick - FLastShimmerRedrawTime >= 80) then
  begin
    FLastShimmerRedrawTime := NowTick;
    Redraw;
  end
  else if not HasDownloads then
    UpdateTimerState;
end;

function TSkVirtualListView.GetBackToTopRect: TRectF;
begin
  Result := RectF(Width - 52, Height - 56, Width - 14, Height - 18);
end;

procedure TSkVirtualListView.SmoothScrollToTop;
begin
  if FScrollY <= 1 then Exit;
  if FAniCalculations <> nil then
  begin
    FAniCalculations.Animation := False;
    FAniCalculations.Animation := True;
  end;
  FIsScrollingToTop := True;
  FScrollToTopStart := FScrollY;
  FScrollToTopStartTime := TThread.GetTickCount64;
  FScrollToTopDuration := 260.0;
  FBackToTopAlpha := 0.0;
  FBackToTopPressed := False;
  UpdateTimerState;
  Redraw;
end;

procedure TSkVirtualListView.TriggerEntranceAnimation;
begin
  Redraw;
end;

procedure TSkVirtualListView.RegisterRenderer(const AItemClass: TClass; const ARenderer: ISkCardRenderer);
var
  I: Integer;
begin
  FRendererMap.AddOrSetValue(AItemClass, ARenderer);
  for I := 0 to High(FRendererList) do
  begin
    if FRendererList[I].Key = AItemClass then
    begin
      FRendererList[I].Value := ARenderer;
      Exit;
    end;
  end;
  SetLength(FRendererList, Length(FRendererList) + 1);
  FRendererList[High(FRendererList)] := TPair<TClass, ISkCardRenderer>.Create(AItemClass, ARenderer);
end;

function TSkVirtualListView.GetRendererForItem(AItem: TObject): ISkCardRenderer;
var
  I: Integer;
begin
  Result := nil;
  if AItem = nil then Exit;

  // O(1) 精确类命中，零枚举器分配
  if FRendererMap.TryGetValue(AItem.ClassType, Result) then
    Exit;

  // 派生类回退遍历紧凑数组，避免字典枚举器堆分配
  for I := 0 to High(FRendererList) do
  begin
    if AItem.InheritsFrom(FRendererList[I].Key) then
      Exit(FRendererList[I].Value);
  end;

  Result := FRenderer;
end;

function TSkVirtualListView.AddItem(const AItem: TObject): Integer;
begin
  Result := FItems.Add(AItem);
end;

procedure TSkVirtualListView.AddItems(const AItems: array of TObject);
var
  Item: TObject;
begin
  for Item in AItems do
    FItems.Add(Item);
end;

procedure TSkVirtualListView.InsertItem(const AIndex: Integer; const AItem: TObject);
begin
  FItems.Insert(AIndex, AItem);
end;

procedure TSkVirtualListView.DeleteItem(const AIndex: Integer);
begin
  if (AIndex >= 0) and (AIndex < FItems.Count) then
    FItems.Delete(AIndex);
end;

function TSkVirtualListView.RemoveItem(const AItem: TObject): Integer;
begin
  Result := FItems.Remove(AItem);
end;

procedure TSkVirtualListView.ClearItems;
begin
  Clear;
end;

function TSkVirtualListView.GetTotalContentHeight: Single;
begin
  Result := FTotalContentHeight;
  if (not FHasMore) and (FItems.Count > 0) and FShowNoMoreFooter then
    Result := Result + 42;
end;

procedure TSkVirtualListView.CheckLoadMore;
var
  TotalH: Single;
begin
  if (not FIsLoading) and (not FIsRefreshing) and (not FIsLoadingMore) and FHasMore and (Assigned(FOnLoadMore) or Assigned(FOnPageFetch)) then
  begin
    TotalH := GetTotalContentHeight;
    if ((TotalH > Height) and ((FScrollY + Height) >= (TotalH - 200))) or
       ((TotalH <= Height) and (FItems.Count > 0)) then
    begin
      FIsLoadingMore := True;
      FTargetPageIndex := FPageIndex + 1;
      if Assigned(FOnPageFetch) then
        FOnPageFetch(Self, FTargetPageIndex, False)
      else if Assigned(FOnLoadMore) then
        FOnLoadMore(Self);
    end;
  end;
end;

procedure TSkVirtualListView.HandleAniChange(Sender: TObject);
var
  MinY, MaxY: Single;
begin
  if FIsRefreshing then
    MinY := -60
  else if FEnablePullRefresh then
    MinY := -100
  else
    MinY := 0;

  MaxY := Max(0, GetTotalContentHeight - Height);
  FScrollY := EnsureRange(FAniCalculations.ViewportPosition.Y, MinY, MaxY);
  FLastUserActionTime := TThread.GetTickCount64;
  CheckLoadMore;
  Redraw;
end;

procedure TSkVirtualListView.ScrollToTop;
begin
  FIsScrollingToTop := False;
  if FAniCalculations <> nil then
  begin
    FAniCalculations.Animation := False;
    FAniCalculations.Animation := True;
    FAniCalculations.ViewportPosition := TPointD.Create(0, 0);
  end;
  FScrollY := 0;
  UpdateTimerState;
  Redraw;
end;

procedure TSkVirtualListView.Clear;
var
  I: Integer;
begin
  FIsClearing := True;
  try
    if FAniCalculations <> nil then
    begin
      FAniCalculations.Animation := False;
      FAniCalculations.Animation := True;
    end;
    FActiveSnaps.Clear;
    FActiveSwipeItem := nil;
    FTouchMode := tmNone;
    FPressedIndex := -1;
    FPressedZoneID := ZONE_NONE;
    FIsScrollingToTop := False;
    FIsVerticalTracking := False;
    FIsLoading := False;
    FIsLoadingMore := False;
    FIsRefreshing := False;
    if FIsMouseDown or FBackToTopPressed then ReleaseCapture;
    FBackToTopPressed := False;
    FIsMouseDown := False;
    FItems.Clear;
    FSlotsDirty := False;
    FPageIndex := 1;
    FTargetPageIndex := 1;
    FHasMore := True;
    if FRenderer <> nil then
      FRenderer.ClearCache;
    for I := 0 to High(FRendererList) do
      if FRendererList[I].Value <> nil then
        FRendererList[I].Value.ClearCache;
  finally
    FIsClearing := False;
  end;
  UpdateLayout;
  ScrollToTop;
  UpdateTimerState;
end;

procedure TSkVirtualListView.FinishRefreshing;
var
  Targets: array[0..1] of TAniCalculations.TTarget;
begin
  if not FIsRefreshing then Exit;
  FIsRefreshing := False;
  Targets[0].TargetType := TAniCalculations.TTargetType.Min;
  Targets[0].Point := TPointD.Create(0, 0);
  Targets[1].TargetType := TAniCalculations.TTargetType.Max;
  Targets[1].Point := TPointD.Create(0, Max(0, GetTotalContentHeight - Height));
  FAniCalculations.SetTargets(Targets);
  FAniCalculations.ViewportPosition := TPointD.Create(0, 0);
  FScrollY := 0;
  Redraw;
end;

procedure TSkVirtualListView.FinishFetch(const ASuccess: Boolean; const AHasMore: Boolean; const ANewCount: Integer);
var
  ActualAdded: Integer;
begin
  FIsLoading := False;
  if ASuccess then
    FHasMore := AHasMore;

  if FIsRefreshing then
  begin
    if ASuccess then
      FPageIndex := 1;
    FinishRefreshing;
    UpdateLayout;
  end
  else if FIsLoadingMore then
  begin
    if ASuccess then
      FPageIndex := FTargetPageIndex;
    FIsLoadingMore := False;
    ActualAdded := FItems.Count - Length(FSlots);
    if ASuccess and (not FSlotsDirty) and (ActualAdded > 0) and
       ((ANewCount < 0) or (ANewCount = ActualAdded)) then
      NotifyItemsAppended(ActualAdded)
    else
      UpdateLayout;
  end
  else
    UpdateLayout;

  UpdateTimerState;

  if ASuccess and FHasMore and (FItems.Count > 0) and (GetTotalContentHeight <= Height) then
    CheckLoadMore;
end;

procedure TSkVirtualListView.FinishFetch(const ANewItemsCount: Integer; const ASuccess: Boolean);
begin
  FinishFetch(ASuccess, ANewItemsCount >= FPageSize, ANewItemsCount);
end;

procedure TSkVirtualListView.UpdateScrollTargets;
var
  Targets: array[0..1] of TAniCalculations.TTarget;
  MinY: Single;
begin
  if FIsRefreshing then
    MinY := -60
  else
    MinY := 0;

  Targets[0].TargetType := TAniCalculations.TTargetType.Min;
  Targets[0].Point := TPointD.Create(0, MinY);
  Targets[1].TargetType := TAniCalculations.TTargetType.Max;
  Targets[1].Point := TPointD.Create(0, Max(0, GetTotalContentHeight - Height));
  FAniCalculations.SetTargets(Targets);
end;

procedure TSkVirtualListView.LayoutSlots(const AStartIdx, AEndIdx: Integer);
var
  I, SpanCount, CurCol: Integer;
  ItemRenderer: ISkCardRenderer;
  ItemH, CurY, PrevMaxBottom: Single;
begin
  if (AStartIdx < 0) or (AStartIdx > AEndIdx) or (AEndIdx >= FItems.Count) then Exit;

  if AStartIdx > 0 then
    PrevMaxBottom := FSlots[AStartIdx - 1].PrefixMaxBottom
  else
    PrevMaxBottom := 0;

  for I := AStartIdx to AEndIdx do
  begin
    ItemRenderer := GetRendererForItem(FItems[I]);
    FSlots[I].Renderer := ItemRenderer;

    if ItemRenderer = nil then
    begin
      FSlots[I].Rect := TRectF.Empty;
      FSlots[I].PrefixMaxBottom := PrevMaxBottom;
      Continue;
    end;

    SpanCount := ItemRenderer.GetSpanCount;
    if SpanCount <= 1 then
    begin
      CurY := Max(FColBottomY[0], FColBottomY[1]);
      ItemH := ItemRenderer.GetItemHeight(FContext, Width - (FItemSpacing * 2), FItems[I]);
      FSlots[I].Rect := RectF(FItemSpacing, CurY, Width - FItemSpacing, CurY + ItemH);
      CurY := CurY + ItemH + FItemSpacing;

      FColBottomY[0] := CurY;
      FColBottomY[1] := CurY;
    end
    else
    begin
      if FColBottomY[0] <= FColBottomY[1] then
        CurCol := 0
      else
        CurCol := 1;

      ItemH := ItemRenderer.GetItemHeight(FContext, FColWidth, FItems[I]);
      FSlots[I].Rect := RectF(FColX[CurCol], FColBottomY[CurCol], FColX[CurCol] + FColWidth, FColBottomY[CurCol] + ItemH);
      FColBottomY[CurCol] := FColBottomY[CurCol] + ItemH + FItemSpacing;
    end;

    PrevMaxBottom := Max(PrevMaxBottom, FSlots[I].Rect.Bottom);
    FSlots[I].PrefixMaxBottom := PrevMaxBottom;
  end;

  FTotalContentHeight := Max(FColBottomY[0], FColBottomY[1]);
end;

function TSkVirtualListView.GetVisibleSlotRange(const AViewTop, AViewBottom: Single;
  out AStartIdx, AEndIdx: Integer): Boolean;
var
  MaxIdx, Low, High, Mid: Integer;
begin
  Result := False;
  AStartIdx := 0;
  AEndIdx := -1;
  MaxIdx := Min(System.High(FSlots), FItems.Count - 1);
  if MaxIdx < 0 then Exit;

  // 1. 二分下界：定位第一个 PrefixMaxBottom >= AViewTop 的槽位
  Low := 0;
  High := MaxIdx;
  AStartIdx := MaxIdx + 1;
  while Low <= High do
  begin
    Mid := (Low + High) div 2;
    if FSlots[Mid].PrefixMaxBottom >= AViewTop then
    begin
      AStartIdx := Mid;
      High := Mid - 1;
    end
    else
      Low := Mid + 1;
  end;

  if AStartIdx > MaxIdx then Exit;

  // 2. 二分上界：利用 Rect.Top 单调非递减性质定位最后一个 Rect.Top <= AViewBottom 的槽位
  Low := AStartIdx;
  High := MaxIdx;
  AEndIdx := AStartIdx - 1;
  while Low <= High do
  begin
    Mid := (Low + High) div 2;
    if FSlots[Mid].Rect.Top <= AViewBottom then
    begin
      AEndIdx := Mid;
      Low := Mid + 1;
    end
    else
      High := Mid - 1;
  end;

  Result := (AStartIdx <= AEndIdx);
end;

procedure TSkVirtualListView.EndUpdate;
begin
  inherited EndUpdate;
  if not IsUpdating then
  begin
    UpdateLayout;
    Redraw;
  end;
end;

procedure TSkVirtualListView.UpdateLayout;
var
  TotalCols, C: Integer;
begin
  FSlotsDirty := False;
  SetLength(FSlots, FItems.Count);
  if FItems.Count = 0 then
  begin
    FTotalContentHeight := 0;
    FColBottomY[0] := 0;
    FColBottomY[1] := 0;
    UpdateScrollTargets;
    UpdateTimerState;
    Redraw;
    Exit;
  end;

  TotalCols := 2;
  FColWidth := Max(10, (Width - (FItemSpacing * (TotalCols + 1))) / TotalCols);
  for C := 0 to TotalCols - 1 do
  begin
    FColX[C] := FItemSpacing + C * (FColWidth + FItemSpacing);
    FColBottomY[C] := FItemSpacing;
  end;

  LayoutSlots(0, FItems.Count - 1);
  UpdateScrollTargets;
  UpdateTimerState;
  Redraw;
end;

procedure TSkVirtualListView.NotifyItemsAppended(const ANewCount: Integer);
var
  OldCount, ActualAdded: Integer;
begin
  OldCount := Length(FSlots);
  ActualAdded := FItems.Count - OldCount;

  // 守卫校验：增量为负、曾发生元素删除(OldCount > 0 且 Dirty)或实际数不符时安全回退全量排版
  if (ANewCount <= 0) or (ActualAdded <= 0) or (OldCount = 0) or (FColWidth <= 0) then
  begin
    Assert((ANewCount <= 0) or (ActualAdded = ANewCount) or FSlotsDirty,
      'NotifyItemsAppended 增量计数与列表实际新增数不一致');
    UpdateLayout;
    Exit;
  end;

  if (ANewCount <> ActualAdded) then
  begin
    Assert(False, Format('NotifyItemsAppended 传入增量(%d)与实际新增(%d)不一致，已回退 UpdateLayout',
      [ANewCount, ActualAdded]));
    UpdateLayout;
    Exit;
  end;

  FSlotsDirty := False;
  SetLength(FSlots, FItems.Count);
  LayoutSlots(OldCount, FItems.Count - 1);
  UpdateScrollTargets;
  UpdateTimerState;
  Redraw;
end;

procedure TSkVirtualListView.NotifyItemChanged(const AIndex: Integer; const AHeightChanged: Boolean);
var
  ItemRenderer: ISkCardRenderer;
  AItem: TObject;
  OldH, NewH, DeltaH, PrevMax: Single;
  I: Integer;
begin
  if (AIndex < 0) or (AIndex >= FItems.Count) then Exit;
  if FSlotsDirty or (Length(FSlots) <> FItems.Count) then
  begin
    UpdateLayout;
    Exit;
  end;

  AItem := FItems[AIndex];
  ItemRenderer := GetRendererForItem(AItem);
  if ItemRenderer <> nil then
    ItemRenderer.ClearItemCache(AItem);

  if not AHeightChanged then
  begin
    Redraw;
    Exit;
  end;

  if ItemRenderer = nil then Exit;

  OldH := FSlots[AIndex].Rect.Height;
  if ItemRenderer.GetSpanCount <= 1 then
    NewH := ItemRenderer.GetItemHeight(FContext, Width - (FItemSpacing * 2), FItems[AIndex])
  else
    NewH := ItemRenderer.GetItemHeight(FContext, FColWidth, FItems[AIndex]);

  DeltaH := NewH - OldH;
  if Abs(DeltaH) < 0.5 then
  begin
    Redraw;
    Exit;
  end;

  if ItemRenderer.GetSpanCount <= 1 then
  begin
    FSlots[AIndex].Rect.Bottom := FSlots[AIndex].Rect.Top + NewH;
    if AIndex > 0 then
      PrevMax := FSlots[AIndex - 1].PrefixMaxBottom
    else
      PrevMax := 0;
    FSlots[AIndex].PrefixMaxBottom := Max(PrevMax, FSlots[AIndex].Rect.Bottom);
    PrevMax := FSlots[AIndex].PrefixMaxBottom;

    for I := AIndex + 1 to High(FSlots) do
    begin
      FSlots[I].Rect.Top := FSlots[I].Rect.Top + DeltaH;
      FSlots[I].Rect.Bottom := FSlots[I].Rect.Bottom + DeltaH;
      PrevMax := Max(PrevMax, FSlots[I].Rect.Bottom);
      FSlots[I].PrefixMaxBottom := PrevMax;
    end;
    FTotalContentHeight := FTotalContentHeight + DeltaH;
    FColBottomY[0] := FColBottomY[0] + DeltaH;
    FColBottomY[1] := FColBottomY[1] + DeltaH;
    UpdateScrollTargets;
    Redraw;
  end
  else
    UpdateLayout;
end;

procedure TSkVirtualListView.NotifyItemChanged(const AItem: TObject; const AHeightChanged: Boolean);
var
  Idx: Integer;
begin
  if AItem = nil then Exit;
  Idx := FItems.IndexOf(AItem);
  if Idx >= 0 then
    NotifyItemChanged(Idx, AHeightChanged);
end;

procedure TSkVirtualListView.NotifyItemRangeChanged(const AStartIndex, ACount: Integer; const AHeightChanged: Boolean);
var
  I, EndIdx: Integer;
  R: ISkCardRenderer;
begin
  EndIdx := Min(FItems.Count - 1, AStartIndex + ACount - 1);
  for I := Max(0, AStartIndex) to EndIdx do
  begin
    R := GetRendererForItem(FItems[I]);
    if R <> nil then
      R.ClearItemCache(FItems[I]);
  end;

  if (not AHeightChanged) and (not FSlotsDirty) and (Length(FSlots) = FItems.Count) then
    Redraw
  else
    UpdateLayout;
end;

procedure TSkVirtualListView.Resize;
begin
  inherited Resize;
  UpdateLayout;
end;

procedure TSkVirtualListView.InternalHitTest(const AScreenPt: TPointF; out AHitIdx, AHitZoneID: Integer);
var
  I, StartIdx, EndIdx: Integer;
  AbsPt: TPointF;
  CardRect: TRectF;
begin
  AHitIdx := -1;
  AHitZoneID := ZONE_NONE;
  if FItems.Count = 0 then Exit;
  if FSlotsDirty or (Length(FSlots) <> FItems.Count) then
    UpdateLayout;
  if Length(FSlots) = 0 then Exit;

  AbsPt := PointF(AScreenPt.X, AScreenPt.Y + FScrollY);
  if not GetVisibleSlotRange(AbsPt.Y, AbsPt.Y, StartIdx, EndIdx) then Exit;

  for I := StartIdx to EndIdx do
  begin
    if FSlots[I].Rect.Contains(AbsPt) then
    begin
      AHitIdx := I;
      CardRect := RectF(
        FSlots[I].Rect.Left,
        FSlots[I].Rect.Top - FScrollY,
        FSlots[I].Rect.Right,
        FSlots[I].Rect.Bottom - FScrollY
      );
      if (I < FItems.Count) and (FSlots[I].Renderer <> nil) then
        AHitZoneID := FSlots[I].Renderer.HitTestCard(FItems[I], CardRect, AScreenPt)
      else
        AHitZoneID := ZONE_CARD_MAIN;
      Break;
    end;
  end;
end;

procedure TSkVirtualListView.MouseDown(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
var
  HitIdx, HitZoneID: Integer;
  ItemRenderer: ISkCardRenderer;
begin
  inherited MouseDown(Button, Shift, X, Y);
  if Button = TMouseButton.mbLeft then
  begin
    if FAniCalculations <> nil then
    begin
      FAniCalculations.Animation := False;
      FAniCalculations.Animation := True;
    end;

    FIsScrollingToTop := False;
    FIsVerticalTracking := False;
    FActiveSnaps.Clear;
    UpdateTimerState;

    if FEnableBackToTop and (FScrollY > 180) and GetBackToTopRect.Contains(PointF(X, Y)) then
    begin
      if CanFocus then SetFocus;
      FBackToTopPressed := True;
      Capture;
      Redraw;
      Exit;
    end;

    if CanFocus then SetFocus;
    FIsMouseDown := True;
    FDownPos := PointF(X, Y);
    FHasDragged := False;
    FTouchMode := tmDeciding;
    FActiveSwipeItem := nil;
    FSwipeImgWidth := 0;
    FLastUserActionTime := TThread.GetTickCount64;
    Capture;

    InternalHitTest(FDownPos, HitIdx, HitZoneID);
    FPressedIndex := HitIdx;
    FPressedZoneID := HitZoneID;

    if (HitIdx >= 0) and (HitIdx < FItems.Count) then
    begin
      ItemRenderer := GetRendererForItem(FItems[HitIdx]);
      if (ItemRenderer <> nil) and ItemRenderer.CanSwipeImage(FItems[HitIdx], HitZoneID, FSwipeImgWidth) then
        FActiveSwipeItem := FItems[HitIdx];
    end;
    Redraw;
  end;
end;

procedure TSkVirtualListView.MouseMove(Shift: TShiftState; X, Y: Single);
var
  CurPos: TPointF;
  DeltaX, DeltaY: Single;
  ItemRenderer: ISkCardRenderer;
begin
  inherited MouseMove(Shift, X, Y);
  if FEnableBackToTop and FBackToTopPressed then
  begin
    Redraw;
    Exit;
  end;
  if not FIsMouseDown then Exit;

  FLastUserActionTime := TThread.GetTickCount64;
  CurPos := PointF(X, Y);

  if (FTouchMode = tmDeciding) and (CurPos.Distance(FDownPos) > 6) then
  begin
    FHasDragged := True;
    FPressedIndex := -1;
    FPressedZoneID := ZONE_NONE;

    DeltaX := CurPos.X - FDownPos.X;
    DeltaY := CurPos.Y - FDownPos.Y;

    if (FActiveSwipeItem <> nil) and (Abs(DeltaX) > Abs(DeltaY)) then
      FTouchMode := tmHorizontalSwipe
    else
    begin
      FTouchMode := tmVerticalScroll;
      // 唯一垂直滚动权威：仅在裁决为垂直滚动瞬间接入 TAniCalculations
      FIsVerticalTracking := True;
      FAniCalculations.MouseDown(X, Y);
    end;
  end;

  case FTouchMode of
    tmVerticalScroll:
      FAniCalculations.MouseMove(X, Y);

    tmHorizontalSwipe:
      begin
        if FActiveSwipeItem <> nil then
        begin
          ItemRenderer := GetRendererForItem(FActiveSwipeItem);
          if ItemRenderer <> nil then
          begin
            ItemRenderer.OnImageSwipe(FActiveSwipeItem, CurPos.X - FDownPos.X);
            Redraw;
          end;
        end;
      end;
  end;
end;

procedure TSkVirtualListView.MouseUp(Button: TMouseButton; Shift: TShiftState; X, Y: Single);
var
  HitIdx, HitZoneID, NextIndexDelta: Integer;
  DeltaX, TargetOffset: Single;
  ItemRenderer: ISkCardRenderer;
  WasVerticalTracking: Boolean;
begin
  inherited MouseUp(Button, Shift, X, Y);
  if Button = TMouseButton.mbLeft then
  begin
    ReleaseCapture;
    if FEnableBackToTop and FBackToTopPressed then
    begin
      FBackToTopPressed := False;
      if GetBackToTopRect.Contains(PointF(X, Y)) then
        SmoothScrollToTop;
      Redraw;
      Exit;
    end;

    FIsMouseDown := False;
    WasVerticalTracking := FIsVerticalTracking;
    FIsVerticalTracking := False;
    FLastUserActionTime := TThread.GetTickCount64;

    if (FTouchMode = tmHorizontalSwipe) and (FActiveSwipeItem <> nil) then
    begin
      DeltaX := PointF(X, Y).X - FDownPos.X;
      ItemRenderer := GetRendererForItem(FActiveSwipeItem);
      if (ItemRenderer <> nil) and ItemRenderer.ResolveSwipeTarget(FActiveSwipeItem, DeltaX, FSwipeImgWidth, TargetOffset, NextIndexDelta) then
        StartSnapAnimation(FActiveSwipeItem, DeltaX, TargetOffset, NextIndexDelta, 160.0)
      else if ItemRenderer <> nil then
        ItemRenderer.OnImageSwipeEnd(FActiveSwipeItem, DeltaX, FSwipeImgWidth);

      FActiveSwipeItem := nil;
      Redraw;
    end
    else
    begin
      if WasVerticalTracking then
      begin
        // 下拉刷新判定统一读取由 FAniCalculations 同步出的唯一权威 FScrollY
        if FEnablePullRefresh and (not FIsLoading) and (not FIsLoadingMore) and (not FIsRefreshing) and
           (Assigned(FOnRefresh) or Assigned(FOnPageFetch)) and (FScrollY <= -50) then
        begin
          FIsRefreshing := True;
          FTargetPageIndex := 1;
          UpdateScrollTargets;
          FAniCalculations.MouseUp(X, Y);
          if Assigned(FOnPageFetch) then
            FOnPageFetch(Self, 1, True)
          else if Assigned(FOnRefresh) then
            FOnRefresh(Self);
        end
        else
          FAniCalculations.MouseUp(X, Y);
      end;

      if not FHasDragged then
      begin
        InternalHitTest(PointF(X, Y), HitIdx, HitZoneID);
        if (HitIdx >= 0) and (HitIdx < FItems.Count) and Assigned(FOnItemClick) then
          FOnItemClick(Self, HitIdx, FItems[HitIdx], HitZoneID);
      end;
    end;

    FTouchMode := tmNone;
    FPressedIndex := -1;
    FPressedZoneID := ZONE_NONE;
    Redraw;
  end;
end;

procedure TSkVirtualListView.SetIsLoading(const AValue: Boolean);
begin
  if FIsLoading <> AValue then
  begin
    FIsLoading := AValue;
    UpdateTimerState;
    Redraw;
  end;
end;

procedure TSkVirtualListView.DrawSkeleton(const ACanvas: ISkCanvas);
var
  SpanCount, R, C: Integer;
  ColWidth, CardHeight: Single;
  CardRect: TRectF;
  ShimmerColor: TAlphaColor;
  ShimmerPaint: ISkPaint;
  CRec: TAlphaColorRec;
  GrayVal: Integer;
  PhaseRad: Single;
begin
  SpanCount := 1;
  if FRenderer <> nil then
    SpanCount := Max(1, FRenderer.GetSpanCount);

  CRec.A := $FF;
  PhaseRad := FContext.ShimmerPhase * 2 * Pi;

  if SpanCount = 1 then
  begin
    ColWidth := Max(10, Width - (FItemSpacing * 2));
    CardHeight := 142;
    if FRenderer <> nil then
      CardHeight := FRenderer.GetItemHeight(FContext, ColWidth);

    for R := 0 to 4 do
    begin
      CardRect := RectF(
        FItemSpacing,
        FItemSpacing + R * (CardHeight + FItemSpacing) - FScrollY,
        FItemSpacing + ColWidth,
        FItemSpacing + R * (CardHeight + FItemSpacing) + CardHeight - FScrollY
      );
      if (CardRect.Bottom < 0) or (CardRect.Top > Height) then Continue;

      FContext.DrawCardBox(ACanvas, CardRect, TAlphaColors.White, 8, 0, 0, True);

      GrayVal := EnsureRange(Round(236 + 10 * Sin(PhaseRad + R * 0.4)), 0, 255);
      CRec.R := GrayVal;
      CRec.G := GrayVal;
      CRec.B := GrayVal;
      ShimmerColor := CRec.Color;
      ShimmerPaint := FContext.FillPaint(ShimmerColor);

      ACanvas.DrawRoundRect(
        RectF(CardRect.Left + 8, CardRect.Top + 8, CardRect.Left + 104, CardRect.Top + 122), 6, 6,
        ShimmerPaint);
      ACanvas.DrawRoundRect(
        RectF(CardRect.Left + 114, CardRect.Top + 12, CardRect.Right - 36, CardRect.Top + 28), 4, 4,
        ShimmerPaint);
      ACanvas.DrawRoundRect(
        RectF(CardRect.Left + 114, CardRect.Top + 36, CardRect.Right - 90, CardRect.Top + 48), 4, 4,
        ShimmerPaint);
      ACanvas.DrawRoundRect(
        RectF(CardRect.Left + 114, CardRect.Top + 58, CardRect.Left + 176, CardRect.Top + 70), 3, 3,
        ShimmerPaint);
      ACanvas.DrawRoundRect(
        RectF(CardRect.Left + 114, CardRect.Bottom - 30, CardRect.Left + 180, CardRect.Bottom - 12), 4, 4,
        ShimmerPaint);
      ACanvas.DrawRoundRect(
        RectF(CardRect.Right - 82, CardRect.Bottom - 34, CardRect.Right - 8, CardRect.Bottom - 8), 4, 4,
        ShimmerPaint);
    end;
  end
  else
  begin
    ColWidth := Max(10, (Width - (FItemSpacing * (SpanCount + 1))) / SpanCount);
    CardHeight := 202;
    if FRenderer <> nil then
      CardHeight := FRenderer.GetItemHeight(FContext, ColWidth);

    for R := 0 to 2 do
    begin
      for C := 0 to SpanCount - 1 do
      begin
        CardRect := RectF(
          FItemSpacing + C * (ColWidth + FItemSpacing),
          FItemSpacing + R * (CardHeight + FItemSpacing) - FScrollY,
          FItemSpacing + C * (ColWidth + FItemSpacing) + ColWidth,
          FItemSpacing + R * (CardHeight + FItemSpacing) + CardHeight - FScrollY
        );
        if (CardRect.Bottom < 0) or (CardRect.Top > Height) then Continue;

        FContext.DrawCardBox(ACanvas, CardRect, TAlphaColors.White, 8, 0, 0, True);

        GrayVal := EnsureRange(Round(236 + 10 * Sin(PhaseRad + (R * SpanCount + C) * 0.4)), 0, 255);
        CRec.R := GrayVal;
        CRec.G := GrayVal;
        CRec.B := GrayVal;
        ShimmerColor := CRec.Color;
        ShimmerPaint := FContext.FillPaint(ShimmerColor);

        ACanvas.DrawRoundRect(
          RectF(CardRect.Left + 8, CardRect.Top + 8, CardRect.Right - 8, CardRect.Top + 120), 6, 6,
          ShimmerPaint);
        ACanvas.DrawRoundRect(
          RectF(CardRect.Left + 8, CardRect.Top + 130, CardRect.Right - 24, CardRect.Top + 146), 4, 4,
          ShimmerPaint);
        ACanvas.DrawRoundRect(
          RectF(CardRect.Left + 8, CardRect.Top + 154, CardRect.Right - 48, CardRect.Top + 166), 4, 4,
          ShimmerPaint);
        ACanvas.DrawRoundRect(
          RectF(CardRect.Left + 8, CardRect.Top + 176, CardRect.Left + 72, CardRect.Bottom - 8), 4, 4,
          ShimmerPaint);
      end;
    end;
  end;
end;

procedure TSkVirtualListView.DrawEmptyState(const ACanvas: ISkCanvas);
var
  CenterX, CenterY: Single;
  BoxRect: TRectF;
  Prompt: string;
  LFont: ISkFont;
  TextW: Single;
begin
  CenterX := Width / 2;
  CenterY := Height / 2 - 20;

  BoxRect := RectF(CenterX - 30, CenterY - 40, CenterX + 30, CenterY + 20);
  FContext.DrawSvgPath(ACanvas, SVG_EMPTY_BOX, BoxRect, $FFCCCCCC);

  Prompt := FEmptyPrompt;
  if Prompt.IsEmpty then
    Prompt := '暂无相关数据';

  LFont := FContext.Font(12.0, False);
  TextW := LFont.MeasureText(Prompt);
  ACanvas.DrawSimpleText(Prompt, Max(0, (Width - TextW) / 2), CenterY + 42, LFont,
    FContext.FillPaint($FF9E9E9E));
end;

procedure TSkVirtualListView.MouseWheel(Shift: TShiftState; WheelDelta: Integer; var Handled: Boolean);
begin
  inherited MouseWheel(Shift, WheelDelta, Handled);
  FLastUserActionTime := TThread.GetTickCount64;
  FAniCalculations.MouseWheel(0, -WheelDelta * 1.5);
  Handled := True;
end;

procedure TSkVirtualListView.Draw(const ACanvas: ISkCanvas; const ADest: TRectF; const AOpacity: Single);
var
  I, StartIdx, EndIdx: Integer;
  CardRect, LoadingRect, HeaderRect, BackToTopRect, FooterRect: TRectF;
  LFont: ISkFont;
  LoadText, RefreshText, TipText: string;
  Baseline, TextW, PullH, ViewTop, ViewBottom: Single;
  FooterH, FooterY, TextLeft, CenterX, LineY: Single;
  BtnCenterX, BtnCenterY: Single;
  CRec: TAlphaColorRec;
  ArrowPaint, LinePaint: ISkPaint;
begin
  ACanvas.Save;
  try
    ACanvas.ClipRect(ADest);
    FContext.ShimmerPhase := ((TThread.GetTickCount64 mod 1200) / 1200.0);
    if Scene <> nil then
      FContext.ScreenScale := Max(1.0, Scene.GetSceneScale)
    else
      FContext.ScreenScale := 1.0;

    // 1. 顶部“下拉刷新”自绘提示
    if (FScrollY < 0) or FIsRefreshing then
    begin
      PullH := Max(0, -FScrollY);
      if PullH > 4 then
      begin
        HeaderRect := RectF(0, 0, Width, PullH);
        LFont := FContext.Font(11.0, False);
        Baseline := FContext.GetCenterBaseline(LFont, HeaderRect);
        if FIsRefreshing then
          RefreshText := '正在刷新数据...'
        else if PullH >= 50 then
          RefreshText := '释放立即刷新'
        else
          RefreshText := '下拉即可刷新...';

        TextW := LFont.MeasureText(RefreshText);
        ACanvas.DrawSimpleText(RefreshText, Max(0, (Width - TextW) / 2), Baseline, LFont,
          FContext.FillPaint($FF888888));
      end;
    end;

    if (FRenderer = nil) and (FRendererMap.Count = 0) then Exit;

    // 2. 空列表分支：仅执行纯绘制，动画由 FAnimationTimer 统一节流驱动
    if FItems.Count = 0 then
    begin
      if FIsLoading then
        DrawSkeleton(ACanvas)
      else
        DrawEmptyState(ACanvas);
      Exit;
    end;

    // 3. 懒同步布局槽位
    if FSlotsDirty or (Length(FSlots) <> FItems.Count) then
      UpdateLayout;

    // 4. O(log n + k) 二分定位可见槽位范围并渲染
    ViewTop := FScrollY - 80;
    ViewBottom := FScrollY + Height + 100;

    if GetVisibleSlotRange(ViewTop, ViewBottom, StartIdx, EndIdx) then
    begin
      for I := StartIdx to EndIdx do
      begin
        if FSlots[I].Rect.Bottom < ViewTop then Continue;

        CardRect := RectF(
          FSlots[I].Rect.Left,
          FSlots[I].Rect.Top - FScrollY,
          FSlots[I].Rect.Right,
          FSlots[I].Rect.Bottom - FScrollY
        );

        if (I < FItems.Count) and (FSlots[I].Renderer <> nil) then
          FSlots[I].Renderer.DrawCard(ACanvas, FContext, FItems[I], CardRect,
            (FPressedIndex = I), FPressedZoneID);
      end;
    end;

    // 5. 若本帧绘制触发了图片异步下载且动画表未启用，延迟拉起扫光节流定时器
    if (not FAnimationTimer.Enabled) and TSkImageCache.HasActiveDownloads then
      UpdateTimerState;

    // 6. 底部加载/无更多数据提示
    if FIsLoadingMore and (FTotalContentHeight > 0) then
    begin
      LoadingRect := RectF(0, FTotalContentHeight - FScrollY - 34, Width, FTotalContentHeight - FScrollY);
      LFont := FContext.Font(10.5, False);
      Baseline := FContext.GetCenterBaseline(LFont, LoadingRect);
      LoadText := FLoadingMoreText;
      if LoadText = '' then LoadText := '正在加载更多...';
      TextW := LFont.MeasureText(LoadText);
      ACanvas.DrawSimpleText(LoadText, Max(0, (Width - TextW) / 2), Baseline, LFont,
        FContext.FillPaint($FF999999));
    end
    else if (not FHasMore) and (FItems.Count > 0) and FShowNoMoreFooter and (FTotalContentHeight > 0) then
    begin
      FooterH := 42;
      FooterY := FTotalContentHeight - FScrollY;
      if (FooterY < Height) and (FooterY + FooterH > 0) then
      begin
        FooterRect := RectF(0, FooterY, Width, FooterY + FooterH);
        LFont := FContext.Font(10.5, False);
        Baseline := FContext.GetCenterBaseline(LFont, FooterRect);
        TipText := FNoMoreText;
        if TipText = '' then TipText := '— 已显示全部内容 —';
        TextW := LFont.MeasureText(TipText);
        CenterX := Width / 2;
        TextLeft := Max(0, CenterX - TextW / 2);

        ACanvas.DrawSimpleText(TipText, TextLeft, Baseline, LFont, FContext.FillPaint($FFAAAAAA));

        if Width > (TextW + 80) then
        begin
          LineY := FooterRect.CenterPoint.Y;
          LinePaint := FContext.StrokePaint($FFE0E0E0, 1.0);
          ACanvas.DrawLine(PointF(TextLeft - 36, LineY), PointF(TextLeft - 10, LineY), LinePaint);
          ACanvas.DrawLine(PointF(TextLeft + TextW + 10, LineY), PointF(TextLeft + TextW + 36, LineY), LinePaint);
        end;
      end;
    end;

    // 7. 回到顶部悬浮按钮
    if FEnableBackToTop and (not FIsScrollingToTop) and (FScrollY > 180) then
      FBackToTopAlpha := 1.0
    else
      FBackToTopAlpha := 0.0;

    if FBackToTopAlpha > 0.01 then
    begin
      BackToTopRect := GetBackToTopRect;
      ACanvas.Save;
      try
        ACanvas.ClipRect(RectF(0, 0, Width, Height));

        CRec.A := EnsureRange(Round(FBackToTopAlpha * 242), 0, 255);
        if FBackToTopPressed then
        begin
          CRec.R := 236; CRec.G := 236; CRec.B := 236;
        end
        else
        begin
          CRec.R := 255; CRec.G := 255; CRec.B := 255;
        end;
        FContext.DrawCardBox(ACanvas, BackToTopRect, CRec.Color, BackToTopRect.Width / 2, 0, 0, True);

        CRec.A := EnsureRange(Round(FBackToTopAlpha * 255), 0, 255);
        CRec.R := 230; CRec.G := 67; CRec.B := 46;
        ArrowPaint := FContext.StrokePaint(CRec.Color, 2.2);
        ArrowPaint.StrokeCap := TSkStrokeCap.Round;
        ArrowPaint.StrokeJoin := TSkStrokeJoin.Round;

        BtnCenterX := BackToTopRect.CenterPoint.X;
        BtnCenterY := BackToTopRect.CenterPoint.Y;

        ACanvas.DrawLine(PointF(BtnCenterX - 5.5, BtnCenterY + 2), PointF(BtnCenterX, BtnCenterY - 3.5), ArrowPaint);
        ACanvas.DrawLine(PointF(BtnCenterX, BtnCenterY - 3.5), PointF(BtnCenterX + 5.5, BtnCenterY + 2), ArrowPaint);
        ACanvas.DrawLine(PointF(BtnCenterX, BtnCenterY - 3.5), PointF(BtnCenterX, BtnCenterY + 6), ArrowPaint);
      finally
        ACanvas.Restore;
      end;
    end;
  finally
    ACanvas.Restore;
  end;
end;

end.
