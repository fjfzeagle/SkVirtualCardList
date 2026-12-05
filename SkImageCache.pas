unit SkImageCache;

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections,
  System.Generics.Defaults, System.Threading, System.Net.HttpClient,
  System.IOUtils, System.Hash, System.SyncObjs, System.Skia,
  System.Types, System.Math;

type
  TImageLoadedProc = TProc;

  // 图片加载生命周期状态
  TSkImageState = (
    isNone,     // 未请求 / 空 URL
    isLoading,  // 正在下载 / 排队中 (脉冲占位)
    isSuccess,  // 成功加载 / 缓存命中
    isFailed    // 下载失败 / 离线 / 最终失败 (永久兜底，不再触发下载)
  );

  // 具备字节预算 LRU 淘汰、L2 磁盘容量管控、锁外下采样与安全 Token 订阅的图片缓存管理器
  TSkImageCache = class
  public const
    DEFAULT_MEMORY_BUDGET_BYTES = UInt64(64) * 1024 * 1024;  // L1 默认内存预算 64MB
    DEFAULT_DISK_BUDGET_BYTES   = UInt64(200) * 1024 * 1024; // L2 默认磁盘预算 200MB
    MAX_CONCURRENT_DOWNLOADS    = 4;                         // 最大同时进行的网络下载数
    ANONYMOUS_SUBSCRIBER_TOKEN  = UInt64(0);                 // 匿名订阅统一去重令牌
  private
    type
      TCacheEntry = record
        Image: ISkImage;
        ByteSize: UInt64;
      end;

      TCallbackInfo = record
        Token: UInt64;
        Proc: TImageLoadedProc;
        MaxWidth: Integer;  // 期望裁剪的最大宽度 (<= 0 表示保持原图)
        MaxHeight: Integer; // 期望裁剪的最大高度 (<= 0 表示保持原图)
      end;

      TDimSpec = record
        Width: Integer;
        Height: Integer;
      end;

      TScaledResult = record
        Key: string;
        Image: ISkImage;
      end;

      TDiskFileMeta = record
        Path: string;
        Size: Int64;
        LastWriteUtc: TDateTime;
      end;
  private
    class var FCache: TDictionary<string, TCacheEntry>;
    class var FLruOrder: TList<string>;
    class var FCurrentMemoryBytes: UInt64;
    class var FMemoryBudgetBytes: UInt64;
    class var FDiskBudgetBytes: UInt64;
    class var FPendingCallbacks: TDictionary<string, TList<TCallbackInfo>>;
    class var FWaitingQueue: TList<string>;
    class var FActiveDownloads: Integer;
    class var FShuttingDown: Boolean;
    class var FNotificationsValid: TFunc<Boolean>;
    class var FDisableNotifications: TProc;
    class var FLock: TObject;
    class var FDiskCacheDir: string;
    class var FDiskWritesSinceCleanup: Integer;
    class var FDiskCleanupRunning: Boolean;

    // 订阅令牌管理：消除对象指针复用漏洞与字典泄漏
    class var FNextSubscriberToken: UInt64;
    class var FActiveTokens: TDictionary<UInt64, Byte>;
    class var FOwnerTokens: TDictionary<TObject, UInt64>;

    // 失败追踪与永久熔断黑名单
    class var FFailedUrls: TDictionary<string, Integer>;
    class var FPermanentFailedUrls: TDictionary<string, Byte>;

    class constructor Create;
    class destructor Destroy;
    class function EstimateImageBytes(const AImage: ISkImage): UInt64;
    class function GetCacheKey(const AUrl: string; const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): string;
    class procedure TouchLRU(const AKey: string);
    class procedure PutImage(const AKey: string; const AImage: ISkImage);
    class function GetDiskCacheFilePath(const AUrl: string): string;
    class procedure ScheduleDiskCleanup(const AForce: Boolean = False);
    class procedure DispatchNextDownload;
    class procedure InternalDownloadUrl(const AUrl: string; const AIsRetry: Boolean = False);
    class procedure NotifyLoaded(const AUrl: string);
    class function DownsampleImage(const AImage: ISkImage; const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;
    class function ResolveOwnerTokenLocked(const AOwner: TObject): UInt64;
    class function InternalGetImageEx(const AUrl: string; const AOwner: TObject; const AExplicitToken: UInt64;
      const AUseExplicitToken: Boolean; const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
      const AMaxWidth, AMaxHeight: Integer): ISkImage;
  public
    // 订阅令牌生命周期（推荐用于持久上下文，避免 AOwner 指针复用与匿名无法去重）
    class function AcquireSubscriberToken: UInt64;
    class procedure ReleaseSubscriberToken(const AToken: UInt64);

    // 基于 Token 的图片获取接口
    class function GetImageByTokenEx(const AUrl: string; const AToken: UInt64;
      const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
      const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;
    class function GetImageByToken(const AUrl: string; const AToken: UInt64;
      const AOnLoaded: TImageLoadedProc;
      const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;

    // 兼容基于 AOwner 对象的图片获取接口
    class function GetImageEx(const AUrl: string; const AOwner: TObject;
      const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
      const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;
    class function GetImage(const AUrl: string; const AOwner: TObject;
      const AOnLoaded: TImageLoadedProc;
      const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;

    // 重试下载指定的 URL（清除失败熔断标记与本地脏文件）
    class procedure RetryUrl(const AUrl: string);
    // 查询当前是否有正在进行的网络下载或排队任务
    class function HasActiveDownloads: Boolean;
    // 注销旧 AOwner 关联的所有待触发回调与内部令牌
    class procedure Unsubscribe(const AOwner: TObject);
    // 清空内存缓存与失败状态
    class procedure ClearMemoryCache;
    // 获取当前内存缓存数量与估算字节占用
    class function MemoryCount: Integer;
    class function MemoryBytes: UInt64;
    class procedure SetMemoryBudgetBytes(const ABytes: UInt64);
    class procedure SetDiskBudgetBytes(const ABytes: UInt64);
  end;

implementation

{ TSkImageCache }

class constructor TSkImageCache.Create;
var
  NotificationsValid: Boolean;
begin
  NotificationsValid := True;
  FNotificationsValid := function: Boolean
  begin
    Result := NotificationsValid;
  end;
  FDisableNotifications := procedure
  begin
    NotificationsValid := False;
  end;

  FCache := TDictionary<string, TCacheEntry>.Create;
  FLruOrder := TList<string>.Create;
  FCurrentMemoryBytes := 0;
  FMemoryBudgetBytes := DEFAULT_MEMORY_BUDGET_BYTES;
  FDiskBudgetBytes := DEFAULT_DISK_BUDGET_BYTES;
  FPendingCallbacks := TDictionary<string, TList<TCallbackInfo>>.Create;
  FWaitingQueue := TList<string>.Create;
  FActiveDownloads := 0;
  FShuttingDown := False;
  FLock := TObject.Create;
  FNextSubscriberToken := 1;
  FActiveTokens := TDictionary<UInt64, Byte>.Create;
  FActiveTokens.Add(ANONYMOUS_SUBSCRIBER_TOKEN, 1);
  FOwnerTokens := TDictionary<TObject, UInt64>.Create;
  FFailedUrls := TDictionary<string, Integer>.Create;
  FPermanentFailedUrls := TDictionary<string, Byte>.Create;
  FDiskWritesSinceCleanup := 0;
  FDiskCleanupRunning := False;

  FDiskCacheDir := TPath.Combine(TPath.GetCachePath, 'SkiaImgCache');
  if not TDirectory.Exists(FDiskCacheDir) then
    ForceDirectories(FDiskCacheDir);

  ScheduleDiskCleanup(True);
end;

class destructor TSkImageCache.Destroy;
var
  List: TList<TCallbackInfo>;
begin
  FDisableNotifications();
  TMonitor.Enter(FLock);
  try
    FShuttingDown := True;
    FWaitingQueue.Clear;
    while (FActiveDownloads > 0) or FDiskCleanupRunning do
      TMonitor.Wait(FLock, 100);
  finally
    TMonitor.Exit(FLock);
  end;

  for List in FPendingCallbacks.Values do
    List.Free;
  FPendingCallbacks.Free;
  FWaitingQueue.Free;
  FCache.Free;
  FLruOrder.Free;
  FActiveTokens.Free;
  FOwnerTokens.Free;
  FFailedUrls.Free;
  FPermanentFailedUrls.Free;
  FLock.Free;
end;

class function TSkImageCache.EstimateImageBytes(const AImage: ISkImage): UInt64;
begin
  if AImage = nil then Exit(0);
  Result := UInt64(Max(1, AImage.Width)) * UInt64(Max(1, AImage.Height)) * 4;
end;

class function TSkImageCache.GetDiskCacheFilePath(const AUrl: string): string;
var
  UrlHash: string;
begin
  UrlHash := THashMD5.GetHashString(AUrl);
  Result := TPath.Combine(FDiskCacheDir, UrlHash + '.cache');
end;

class function TSkImageCache.GetCacheKey(const AUrl: string; const AMaxWidth: Integer; const AMaxHeight: Integer): string;
begin
  if (AMaxWidth > 0) and (AMaxHeight > 0) then
    Result := AUrl + '@' + IntToStr(AMaxWidth) + 'x' + IntToStr(AMaxHeight)
  else
    Result := AUrl;
end;

class procedure TSkImageCache.TouchLRU(const AKey: string);
begin
  FLruOrder.Remove(AKey);
  FLruOrder.Add(AKey);
end;

class procedure TSkImageCache.PutImage(const AKey: string; const AImage: ISkImage);
var
  OldestKey: string;
  OldEntry, NewEntry: TCacheEntry;
begin
  if AImage = nil then Exit;

  NewEntry.Image := AImage;
  NewEntry.ByteSize := EstimateImageBytes(AImage);

  // 若该 Key 已存在，先扣减旧条目字节数
  if FCache.TryGetValue(AKey, OldEntry) then
  begin
    if FCurrentMemoryBytes >= OldEntry.ByteSize then
      Dec(FCurrentMemoryBytes, OldEntry.ByteSize)
    else
      FCurrentMemoryBytes := 0;
  end;

  // 按字节预算淘汰最久未使用的条目
  while (FCurrentMemoryBytes + NewEntry.ByteSize > FMemoryBudgetBytes) and (FLruOrder.Count > 0) do
  begin
    OldestKey := FLruOrder[0];
    FLruOrder.Delete(0);
    if OldestKey = AKey then Continue;
    if FCache.TryGetValue(OldestKey, OldEntry) then
    begin
      if FCurrentMemoryBytes >= OldEntry.ByteSize then
        Dec(FCurrentMemoryBytes, OldEntry.ByteSize)
      else
        FCurrentMemoryBytes := 0;
      FCache.Remove(OldestKey);
    end;
  end;

  FCache.AddOrSetValue(AKey, NewEntry);
  Inc(FCurrentMemoryBytes, NewEntry.ByteSize);
  TouchLRU(AKey);
end;

class procedure TSkImageCache.ScheduleDiskCleanup(const AForce: Boolean);
var
  BudgetBytes: UInt64;
  CacheDir: string;
begin
  if FShuttingDown then Exit;

  TMonitor.Enter(FLock);
  try
    if FShuttingDown or FDiskCleanupRunning then Exit;
    if not AForce then
    begin
      Inc(FDiskWritesSinceCleanup);
      if FDiskWritesSinceCleanup < 20 then Exit;
    end;
    FDiskWritesSinceCleanup := 0;
    FDiskCleanupRunning := True;
    BudgetBytes := FDiskBudgetBytes;
    CacheDir := FDiskCacheDir;
  finally
    TMonitor.Exit(FLock);
  end;

  TTask.Run(procedure
  var
    SR: TSearchRec;
    MetaList: TList<TDiskFileMeta>;
    Meta: TDiskFileMeta;
    TotalBytes, TargetBytes: Int64;
    I: Integer;
  begin
    try
      if TDirectory.Exists(CacheDir) then
      begin
        MetaList := TList<TDiskFileMeta>.Create;
        try
          TotalBytes := 0;
          if FindFirst(TPath.Combine(CacheDir, '*.cache'), faAnyFile, SR) = 0 then
          begin
            try
              repeat
                if FShuttingDown then Break;
                if (SR.Attr and faDirectory) = 0 then
                begin
                  Meta.Path := TPath.Combine(CacheDir, SR.Name);
                  Meta.Size := SR.Size;
                  Meta.LastWriteUtc := SR.TimeStamp;
                  MetaList.Add(Meta);
                  Inc(TotalBytes, Meta.Size);
                end;
              until FindNext(SR) <> 0;
            finally
              FindClose(SR);
            end;
          end;

          if (not FShuttingDown) and (UInt64(TotalBytes) > BudgetBytes) then
          begin
            // 留出 15% 滞回空间，避免频繁触发磁盘清理
            TargetBytes := Round(BudgetBytes * 0.85);
            MetaList.Sort(TComparer<TDiskFileMeta>.Construct(
              function(const A, B: TDiskFileMeta): Integer
              begin
                if A.LastWriteUtc < B.LastWriteUtc then Result := -1
                else if A.LastWriteUtc > B.LastWriteUtc then Result := 1
                else Result := 0;
              end));

            for I := 0 to MetaList.Count - 1 do
            begin
              if FShuttingDown or (TotalBytes <= TargetBytes) then Break;
              try
                TFile.Delete(MetaList[I].Path);
                Dec(TotalBytes, MetaList[I].Size);
              except
              end;
            end;
          end;
        finally
          MetaList.Free;
        end;
      end;
    finally
      TMonitor.Enter(FLock);
      try
        FDiskCleanupRunning := False;
        TMonitor.PulseAll(FLock);
      finally
        TMonitor.Exit(FLock);
      end;
    end;
  end);
end;

class function TSkImageCache.AcquireSubscriberToken: UInt64;
begin
  if FShuttingDown then Exit(ANONYMOUS_SUBSCRIBER_TOKEN);
  TMonitor.Enter(FLock);
  try
    Result := FNextSubscriberToken;
    Inc(FNextSubscriberToken);
    FActiveTokens.AddOrSetValue(Result, 1);
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.ReleaseSubscriberToken(const AToken: UInt64);
var
  Url: string;
  CbList: TList<TCallbackInfo>;
  I: Integer;
begin
  if (AToken = ANONYMOUS_SUBSCRIBER_TOKEN) or FShuttingDown then Exit;

  TMonitor.Enter(FLock);
  try
    FActiveTokens.Remove(AToken);
    for Url in FPendingCallbacks.Keys do
    begin
      CbList := FPendingCallbacks[Url];
      for I := CbList.Count - 1 downto 0 do
      begin
        if CbList[I].Token = AToken then
          CbList.Delete(I);
      end;
    end;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSkImageCache.ResolveOwnerTokenLocked(const AOwner: TObject): UInt64;
begin
  if AOwner = nil then
    Exit(ANONYMOUS_SUBSCRIBER_TOKEN);

  if not FOwnerTokens.TryGetValue(AOwner, Result) then
  begin
    Result := FNextSubscriberToken;
    Inc(FNextSubscriberToken);
    FOwnerTokens.Add(AOwner, Result);
    FActiveTokens.AddOrSetValue(Result, 1);
  end;
end;

class function TSkImageCache.MemoryCount: Integer;
begin
  if FShuttingDown then Exit(0);
  TMonitor.Enter(FLock);
  try
    Result := FCache.Count;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSkImageCache.MemoryBytes: UInt64;
begin
  if FShuttingDown then Exit(0);
  TMonitor.Enter(FLock);
  try
    Result := FCurrentMemoryBytes;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.SetMemoryBudgetBytes(const ABytes: UInt64);
var
  OldestKey: string;
  OldEntry: TCacheEntry;
begin
  if FShuttingDown then Exit;
  TMonitor.Enter(FLock);
  try
    FMemoryBudgetBytes := Max(UInt64(1024), ABytes);
    while (FCurrentMemoryBytes > FMemoryBudgetBytes) and (FLruOrder.Count > 0) do
    begin
      OldestKey := FLruOrder[0];
      FLruOrder.Delete(0);
      if FCache.TryGetValue(OldestKey, OldEntry) then
      begin
        if FCurrentMemoryBytes >= OldEntry.ByteSize then
          Dec(FCurrentMemoryBytes, OldEntry.ByteSize)
        else
          FCurrentMemoryBytes := 0;
        FCache.Remove(OldestKey);
      end;
    end;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.SetDiskBudgetBytes(const ABytes: UInt64);
begin
  if FShuttingDown then Exit;
  TMonitor.Enter(FLock);
  try
    FDiskBudgetBytes := Max(UInt64(64 * 1024), ABytes);
  finally
    TMonitor.Exit(FLock);
  end;
  ScheduleDiskCleanup(True);
end;

class procedure TSkImageCache.ClearMemoryCache;
begin
  if FShuttingDown then Exit;
  TMonitor.Enter(FLock);
  try
    FCache.Clear;
    FLruOrder.Clear;
    FCurrentMemoryBytes := 0;
    FFailedUrls.Clear;
    FPermanentFailedUrls.Clear;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.Unsubscribe(const AOwner: TObject);
var
  Token: UInt64;
  Url: string;
  CbList: TList<TCallbackInfo>;
  I: Integer;
begin
  if (AOwner = nil) or FShuttingDown then Exit;

  TMonitor.Enter(FLock);
  try
    if FOwnerTokens.TryGetValue(AOwner, Token) then
    begin
      FOwnerTokens.Remove(AOwner);
      FActiveTokens.Remove(Token);
      for Url in FPendingCallbacks.Keys do
      begin
        CbList := FPendingCallbacks[Url];
        for I := CbList.Count - 1 downto 0 do
        begin
          if CbList[I].Token = Token then
            CbList.Delete(I);
        end;
      end;
    end;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSkImageCache.GetImageByToken(const AUrl: string; const AToken: UInt64;
  const AOnLoaded: TImageLoadedProc;
  const AMaxWidth: Integer; const AMaxHeight: Integer): ISkImage;
var
  LState: TSkImageState;
begin
  Result := GetImageByTokenEx(AUrl, AToken, AOnLoaded, LState, AMaxWidth, AMaxHeight);
end;

class function TSkImageCache.GetImageByTokenEx(const AUrl: string; const AToken: UInt64;
  const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
  const AMaxWidth: Integer; const AMaxHeight: Integer): ISkImage;
begin
  Result := InternalGetImageEx(AUrl, nil, AToken, True, AOnLoaded, AState, AMaxWidth, AMaxHeight);
end;

class function TSkImageCache.GetImage(const AUrl: string; const AOwner: TObject;
  const AOnLoaded: TImageLoadedProc;
  const AMaxWidth: Integer; const AMaxHeight: Integer): ISkImage;
var
  LState: TSkImageState;
begin
  Result := GetImageEx(AUrl, AOwner, AOnLoaded, LState, AMaxWidth, AMaxHeight);
end;

class function TSkImageCache.GetImageEx(const AUrl: string; const AOwner: TObject;
  const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
  const AMaxWidth: Integer; const AMaxHeight: Integer): ISkImage;
begin
  Result := InternalGetImageEx(AUrl, AOwner, ANONYMOUS_SUBSCRIBER_TOKEN, False,
    AOnLoaded, AState, AMaxWidth, AMaxHeight);
end;

class function TSkImageCache.InternalGetImageEx(const AUrl: string; const AOwner: TObject;
  const AExplicitToken: UInt64; const AUseExplicitToken: Boolean;
  const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
  const AMaxWidth, AMaxHeight: Integer): ISkImage;
var
  LKey: string;
  Entry, OrigEntry: TCacheEntry;
  LOrigImg, LScaledImg: ISkImage;
  CbInfo: TCallbackInfo;
  CbList: TList<TCallbackInfo>;
  LToken: UInt64;
  I: Integer;
begin
  Result := nil;
  AState := isNone;
  if FShuttingDown or AUrl.Trim.IsEmpty then Exit;

  LKey := GetCacheKey(AUrl, AMaxWidth, AMaxHeight);
  LOrigImg := nil;

  TMonitor.Enter(FLock);
  try
    if FShuttingDown then Exit;

    // 0. 永久失败黑名单判定
    if FPermanentFailedUrls.ContainsKey(AUrl) then
    begin
      AState := isFailed;
      Exit;
    end;

    // 1. 命中目标尺寸 L1 内存缓存
    if FCache.TryGetValue(LKey, Entry) then
    begin
      TouchLRU(LKey);
      AState := isSuccess;
      Exit(Entry.Image);
    end;

    // 1.1 若请求裁剪图且内存中恰好已有原图，提取接口引用后到锁外下采样
    if (AMaxWidth > 0) and (AMaxHeight > 0) and FCache.TryGetValue(AUrl, OrigEntry) then
      LOrigImg := OrigEntry.Image;

    // 1.2 未命中直接缓存且无原图时，直接在本轮锁内注册回调与入队
    if LOrigImg = nil then
    begin
      AState := isLoading;
      if AUseExplicitToken then
      begin
        LToken := AExplicitToken;
        if not FActiveTokens.ContainsKey(LToken) then
          FActiveTokens.AddOrSetValue(LToken, 1);
      end
      else
        LToken := ResolveOwnerTokenLocked(AOwner);

      CbInfo.Token := LToken;
      CbInfo.Proc := AOnLoaded;
      CbInfo.MaxWidth := AMaxWidth;
      CbInfo.MaxHeight := AMaxHeight;

      if FPendingCallbacks.TryGetValue(AUrl, CbList) then
      begin
        // 按 (Token, MaxWidth, MaxHeight) 去重：既防止匿名重复堆积，又不吞并同订阅者多尺寸请求
        if Assigned(AOnLoaded) then
        begin
          for I := 0 to CbList.Count - 1 do
            if (CbList[I].Token = LToken) and
               (CbList[I].MaxWidth = AMaxWidth) and
               (CbList[I].MaxHeight = AMaxHeight) then
              Exit;
          CbList.Add(CbInfo);
        end;
        Exit;
      end;

      CbList := TList<TCallbackInfo>.Create;
      if Assigned(AOnLoaded) then
        CbList.Add(CbInfo);
      FPendingCallbacks.Add(AUrl, CbList);

      FWaitingQueue.Add(AUrl);
      DispatchNextDownload;
      Exit;
    end;
  finally
    TMonitor.Exit(FLock);
  end;

  // 2. 锁外执行 CPU 密集型下采样，不阻塞其他线程与渲染
  LScaledImg := DownsampleImage(LOrigImg, AMaxWidth, AMaxHeight);
  LOrigImg := nil;

  TMonitor.Enter(FLock);
  try
    if FShuttingDown then Exit;
    if FCache.TryGetValue(LKey, Entry) then
    begin
      TouchLRU(LKey);
      Result := Entry.Image;
    end
    else
    begin
      PutImage(LKey, LScaledImg);
      Result := LScaledImg;
    end;
    AState := isSuccess;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.RetryUrl(const AUrl: string);
var
  DiskFile: string;
begin
  if FShuttingDown or AUrl.Trim.IsEmpty then Exit;
  TMonitor.Enter(FLock);
  try
    FPermanentFailedUrls.Remove(AUrl);
    FFailedUrls.Remove(AUrl);

    DiskFile := GetDiskCacheFilePath(AUrl);
    if TFile.Exists(DiskFile) then
    begin
      try
        TFile.Delete(DiskFile);
      except
      end;
    end;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class function TSkImageCache.HasActiveDownloads: Boolean;
begin
  if FShuttingDown then Exit(False);
  TMonitor.Enter(FLock);
  try
    Result := (FActiveDownloads > 0) or (FWaitingQueue.Count > 0);
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.DispatchNextDownload;
var
  NextUrl: string;
  IsRetry: Boolean;
  FailCount: Integer;
begin
  // 必须在 FLock 保护下调用
  while (not FShuttingDown) and (FActiveDownloads < MAX_CONCURRENT_DOWNLOADS) and (FWaitingQueue.Count > 0) do
  begin
    NextUrl := FWaitingQueue[0];
    FWaitingQueue.Delete(0);

    if FPermanentFailedUrls.ContainsKey(NextUrl) then
      Continue;

    IsRetry := False;
    if FFailedUrls.TryGetValue(NextUrl, FailCount) and (FailCount >= 1) then
      IsRetry := True;

    Inc(FActiveDownloads);
    InternalDownloadUrl(NextUrl, IsRetry);
  end;
end;

class function TSkImageCache.DownsampleImage(const AImage: ISkImage; const AMaxWidth: Integer; const AMaxHeight: Integer): ISkImage;
var
  SrcW, SrcH, Scale: Single;
  DstW, DstH: Integer;
  Surface: ISkSurface;
  SrcRect, DstRect: TRectF;
begin
  Result := AImage;
  if (AImage = nil) or (AMaxWidth <= 0) or (AMaxHeight <= 0) then Exit;

  SrcW := AImage.Width;
  SrcH := AImage.Height;
  if (SrcW <= AMaxWidth) and (SrcH <= AMaxHeight) then Exit;

  Scale := System.Math.Min(AMaxWidth / SrcW, AMaxHeight / SrcH);
  DstW := System.Math.Max(1, Round(SrcW * Scale));
  DstH := System.Math.Max(1, Round(SrcH * Scale));

  Surface := TSkSurface.MakeRaster(DstW, DstH);
  if Surface = nil then Exit;

  SrcRect := RectF(0, 0, SrcW, SrcH);
  DstRect := RectF(0, 0, DstW, DstH);
  Surface.Canvas.DrawImageRect(AImage, SrcRect, DstRect);

  Result := Surface.MakeImageSnapshot;
end;

class procedure TSkImageCache.InternalDownloadUrl(const AUrl: string; const AIsRetry: Boolean);
var
  DiskFile: string;
begin
  DiskFile := GetDiskCacheFilePath(AUrl);

  System.Threading.TTask.Run(procedure
  var
    LHttp: THTTPClient;
    LStream: TMemoryStream;
    LResponse: IHTTPResponse;
    LSkImage: ISkImage;
    LStatusCode: Integer;
    LFailCount: Integer;
    LIsFatalError: Boolean;
    LDiskSaved: Boolean;
    CbList: TList<TCallbackInfo>;
    CbItem: TCallbackInfo;
    DimSpecs: TList<TDimSpec>;
    ScaledList: TList<TScaledResult>;
    NeedOriginal: Boolean;
    Dim: TDimSpec;
    ScaledItem: TScaledResult;
    LKey: string;
    I, J: Integer;
    ExistsDim: Boolean;
  begin
    LSkImage := nil;
    LIsFatalError := False;
    LDiskSaved := False;
    DimSpecs := nil;
    ScaledList := nil;

    try
      try
        // A. 先检查磁盘二级缓存 (磁盘中保存原始编码图片)
        if TFile.Exists(DiskFile) then
        begin
          try
            LSkImage := TSkImage.MakeFromEncodedFile(DiskFile);
          except
            LSkImage := nil;
          end;

          if LSkImage = nil then
          begin
            try
              TFile.Delete(DiskFile);
            except
            end;
          end;
        end;

        // B. 磁盘未命中或无效，走 HTTP 下载
        if LSkImage = nil then
        begin
          LHttp := THTTPClient.Create;
          LStream := TMemoryStream.Create;
          try
            try
              LHttp.ConnectionTimeout := 2500;
              LHttp.ResponseTimeout := 2500;
              LResponse := LHttp.Get(AUrl, LStream);
              LStatusCode := LResponse.StatusCode;

              if LStatusCode = 200 then
              begin
                LStream.Position := 0;
                try
                  LSkImage := TSkImage.MakeFromEncodedStream(LStream);
                except
                  LSkImage := nil;
                end;

                if LSkImage <> nil then
                begin
                  try
                    LStream.Position := 0;
                    LStream.SaveToFile(DiskFile);
                    LDiskSaved := True;
                  except
                  end;
                end;
              end
              else
              begin
                if (LStatusCode >= 400) and (LStatusCode < 500) then
                  LIsFatalError := True;
                LSkImage := nil;
              end;
            except
              LSkImage := nil;
            end;
          finally
            LStream.Free;
            LHttp.Free;
          end;
        end;

        // C. 锁外完成全部尺寸下采样，绝不在 FLock 内执行栅格缩放
        if (LSkImage <> nil) and (not FShuttingDown) then
        begin
          DimSpecs := TList<TDimSpec>.Create;
          ScaledList := TList<TScaledResult>.Create;
          NeedOriginal := False;

          TMonitor.Enter(FLock);
          try
            if FPendingCallbacks.TryGetValue(AUrl, CbList) then
            begin
              for I := 0 to CbList.Count - 1 do
              begin
                CbItem := CbList[I];
                if (CbItem.MaxWidth > 0) and (CbItem.MaxHeight > 0) then
                begin
                  ExistsDim := False;
                  for J := 0 to DimSpecs.Count - 1 do
                    if (DimSpecs[J].Width = CbItem.MaxWidth) and (DimSpecs[J].Height = CbItem.MaxHeight) then
                    begin
                      ExistsDim := True;
                      Break;
                    end;
                  if not ExistsDim then
                  begin
                    Dim.Width := CbItem.MaxWidth;
                    Dim.Height := CbItem.MaxHeight;
                    DimSpecs.Add(Dim);
                  end;
                end
                else
                  NeedOriginal := True;
              end;
            end;
          finally
            TMonitor.Exit(FLock);
          end;

          for I := 0 to DimSpecs.Count - 1 do
          begin
            if FShuttingDown then Break;
            LKey := GetCacheKey(AUrl, DimSpecs[I].Width, DimSpecs[I].Height);
            try
              ScaledItem.Key := LKey;
              ScaledItem.Image := DownsampleImage(LSkImage, DimSpecs[I].Width, DimSpecs[I].Height);
              if ScaledItem.Image <> nil then
                ScaledList.Add(ScaledItem);
            except
            end;
          end;

          // D. 短暂持锁写入结果并触发通知（仅当明确存在原图需求时才将原图驻留 L1）
          TMonitor.Enter(FLock);
          try
            if NeedOriginal or (ScaledList.Count = 0) then
              PutImage(AUrl, LSkImage);
            for I := 0 to ScaledList.Count - 1 do
              PutImage(ScaledList[I].Key, ScaledList[I].Image);

            FFailedUrls.Remove(AUrl);
            FPermanentFailedUrls.Remove(AUrl);
            if not FShuttingDown then
              NotifyLoaded(AUrl);

            Dec(FActiveDownloads);
            DispatchNextDownload;
            TMonitor.PulseAll(FLock);
          finally
            TMonitor.Exit(FLock);
          end;

          if LDiskSaved then
            ScheduleDiskCleanup(False);
          Exit;
        end;
      finally
        DimSpecs.Free;
        ScaledList.Free;
      end;

      // E. 失败分支：清理坏文件与处理重试/熔断
      TMonitor.Enter(FLock);
      try
        if TFile.Exists(DiskFile) then
        begin
          try
            TFile.Delete(DiskFile);
          except
          end;
        end;

        if LIsFatalError or AIsRetry or (FFailedUrls.TryGetValue(AUrl, LFailCount) and (LFailCount >= 1)) then
        begin
          FPermanentFailedUrls.AddOrSetValue(AUrl, 1);
          FFailedUrls.Remove(AUrl);
          if not FShuttingDown then
            NotifyLoaded(AUrl);
        end
        else
        begin
          FFailedUrls.AddOrSetValue(AUrl, 1);
          FWaitingQueue.Add(AUrl);
        end;

        Dec(FActiveDownloads);
        DispatchNextDownload;
        TMonitor.PulseAll(FLock);
      finally
        TMonitor.Exit(FLock);
      end;
    except
      // 兜底确保 FActiveDownloads 绝对平衡
      TMonitor.Enter(FLock);
      try
        if FActiveDownloads > 0 then
          Dec(FActiveDownloads);
        DispatchNextDownload;
        TMonitor.PulseAll(FLock);
      finally
        TMonitor.Exit(FLock);
      end;
    end;
  end);
end;

class procedure TSkImageCache.NotifyLoaded(const AUrl: string);
var
  NotificationsValid: TFunc<Boolean>;
begin
  NotificationsValid := FNotificationsValid;
  System.Classes.TThread.Queue(nil, procedure
  var
    CbList: TList<TCallbackInfo>;
    Cb: TCallbackInfo;
    I: Integer;
    CanInvoke: Boolean;
  begin
    if not NotificationsValid() then Exit;
    CbList := nil;
    TMonitor.Enter(FLock);
    try
      if FPendingCallbacks.TryGetValue(AUrl, CbList) then
        FPendingCallbacks.Remove(AUrl);
    finally
      TMonitor.Exit(FLock);
    end;

    if CbList = nil then Exit;

    try
      for I := 0 to CbList.Count - 1 do
      begin
        Cb := CbList[I];
        TMonitor.Enter(FLock);
        try
          CanInvoke := FActiveTokens.ContainsKey(Cb.Token);
        finally
          TMonitor.Exit(FLock);
        end;

        if CanInvoke and Assigned(Cb.Proc) then
        begin
          try
            Cb.Proc();
          except
          end;
        end;
      end;
    finally
      CbList.Free;
    end;
  end);
end;

end.
