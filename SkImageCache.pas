unit SkImageCache;

interface

uses
  System.SysUtils, System.Classes, System.Generics.Collections,
  System.Threading, System.Net.HttpClient, System.IOUtils, System.Hash,
  System.SyncObjs, System.Skia, System.Types, System.Math;

type
  TImageLoadedProc = TProc;

  // 图片加载生命周期状态
  TSkImageState = (
    isNone,     // 未请求 / 空 URL
    isLoading,  // 正在下载 / 排队中 (脉冲占位)
    isSuccess,  // 成功加载 / 缓存命中
    isFailed    // 下载失败 / 离线 / 最终失败 (永久兜底，不再触发下载)
  );

  // 具备 LRU 淘汰、本地磁盘持久化、请求合并、并发限流与生命周期安全的图片缓存管理器
  TSkImageCache = class
  public const
    MAX_LRU_CAPACITY = 80;        // 内存最多驻留 80 张图片
    MAX_CONCURRENT_DOWNLOADS = 4; // 最大同时进行的网络下载数
  private
    type
      TCallbackInfo = record
        Owner: TObject;
        Proc: TImageLoadedProc;
        OwnerVersion: UInt64;
        MaxWidth: Integer;  // 期望裁剪的最大宽度 (0 表示原图无损)
        MaxHeight: Integer; // 期望裁剪的最大高度 (0 表示原图无损)
      end;
  private
    class var FCache: TDictionary<string, ISkImage>;
    class var FLruOrder: TList<string>;
    class var FPendingCallbacks: TDictionary<string, TList<TCallbackInfo>>;
    class var FWaitingQueue: TList<string>;
    class var FActiveDownloads: Integer;
    class var FShuttingDown: Boolean;
    class var FNotificationsValid: TFunc<Boolean>;
    class var FDisableNotifications: TProc;
    class var FLock: TObject;
    class var FDiskCacheDir: string;
    class var FOwnerVersions: TDictionary<TObject, UInt64>;

    // 失败追踪与永久熔断黑名单：
    // FFailedUrls: 记录重试次数 (初次失败记录为 1 次)
    // FPermanentFailedUrls: 最终失败黑名单 (初次 404/403 或重试 1 次仍失败后进入，后续绝不再次触发下载)
    class var FFailedUrls: TDictionary<string, Integer>;
    class var FPermanentFailedUrls: TDictionary<string, Byte>;

    class constructor Create;
    class destructor Destroy;
    class function GetCacheKey(const AUrl: string; const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): string;
    class procedure TouchLRU(const AKey: string);
    class procedure PutImage(const AKey: string; const AImage: ISkImage);
    class function GetDiskCacheFilePath(const AUrl: string): string;
    class procedure DispatchNextDownload;
    class procedure InternalDownloadUrl(const AUrl: string; const AIsRetry: Boolean = False);
    class procedure NotifyLoaded(const AUrl: string);
    class function DownsampleImage(const AImage: ISkImage; const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;
  public
    // 获取图片并返回当前生命周期状态 (isNone / isLoading / isSuccess / isFailed)
    // AMaxWidth, AMaxHeight: 指定在下载前/解码时的裁剪尺寸；默认为 0 则保持原始高清无损图
    class function GetImageEx(const AUrl: string; const AOwner: TObject;
      const AOnLoaded: TImageLoadedProc; out AState: TSkImageState;
      const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;
    // 获取图片：若命中内存直接返回；未命中则异步拉取并通知 AOnLoaded
    class function GetImage(const AUrl: string; const AOwner: TObject;
      const AOnLoaded: TImageLoadedProc;
      const AMaxWidth: Integer = 0; const AMaxHeight: Integer = 0): ISkImage;
    // 重试下载指定的 URL（清除失败熔断标记与本地脏文件）
    class procedure RetryUrl(const AUrl: string);
    // 查询当前是否有正在进行的网络下载或排队任务（用于驱动占位脉冲动效）
    class function HasActiveDownloads: Boolean;
    // 当组件销毁时调用，安全清理待触发的回调，防止访问已释放的内存
    class procedure Unsubscribe(const AOwner: TObject);
    // 清空内存缓存与失败状态
    class procedure ClearMemoryCache;
    // 获取当前内存缓存数量
    class function MemoryCount: Integer;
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
  FCache := TDictionary<string, ISkImage>.Create;
  FLruOrder := TList<string>.Create;
  FPendingCallbacks := TDictionary<string, TList<TCallbackInfo>>.Create;
  FWaitingQueue := TList<string>.Create;
  FActiveDownloads := 0;
  FLock := TObject.Create;
  FOwnerVersions := TDictionary<TObject, UInt64>.Create;
  FFailedUrls := TDictionary<string, Integer>.Create;
  FPermanentFailedUrls := TDictionary<string, Byte>.Create;

  FDiskCacheDir := TPath.Combine(TPath.GetCachePath, 'SkiaImgCache');
  if not TDirectory.Exists(FDiskCacheDir) then
    ForceDirectories(FDiskCacheDir);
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
    while FActiveDownloads > 0 do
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
  FOwnerVersions.Free;
  FFailedUrls.Free;
  FPermanentFailedUrls.Free;
  FLock.Free;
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
begin
  if AImage = nil then Exit;

  while FCache.Count >= MAX_LRU_CAPACITY do
  begin
    if FLruOrder.Count > 0 then
    begin
      OldestKey := FLruOrder[0];
      FLruOrder.Delete(0);
      FCache.Remove(OldestKey);
    end
    else
      Break;
  end;

  FCache.AddOrSetValue(AKey, AImage);
  TouchLRU(AKey);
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

class procedure TSkImageCache.ClearMemoryCache;
begin
  if FShuttingDown then Exit;
  TMonitor.Enter(FLock);
  try
    FCache.Clear;
    FLruOrder.Clear;
    FFailedUrls.Clear;
    FPermanentFailedUrls.Clear;
  finally
    TMonitor.Exit(FLock);
  end;
end;

class procedure TSkImageCache.Unsubscribe(const AOwner: TObject);
var
  Url: string;
  CbList: TList<TCallbackInfo>;
  I: Integer;
  Version: UInt64;
begin
  if (AOwner = nil) or FShuttingDown then Exit;

  TMonitor.Enter(FLock);
  try
    Version := 0;
    FOwnerVersions.TryGetValue(AOwner, Version);
    FOwnerVersions.AddOrSetValue(AOwner, Version + 1);
    for Url in FPendingCallbacks.Keys do
    begin
      CbList := FPendingCallbacks[Url];
      for I := CbList.Count - 1 downto 0 do
      begin
        if CbList[I].Owner = AOwner then
          CbList.Delete(I);
      end;
    end;
  finally
    TMonitor.Exit(FLock);
  end;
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
var
  LKey: string;
  LOrigImg: ISkImage;
  CbInfo: TCallbackInfo;
  CbList: TList<TCallbackInfo>;
  I: Integer;
begin
  Result := nil;
  AState := isNone;
  if FShuttingDown or AUrl.Trim.IsEmpty then Exit;

  TMonitor.Enter(FLock);
  try
    if FShuttingDown then Exit;

    // 0. 检查永久失败黑名单：一旦确定失败或 404，后续绝对不再触发下载与扫光，0 开销秒级返回兜底态
    if FPermanentFailedUrls.ContainsKey(AUrl) then
    begin
      AState := isFailed;
      Exit;
    end;

    // 1. 检查指定尺寸的 L1 内存缓存
    LKey := GetCacheKey(AUrl, AMaxWidth, AMaxHeight);
    if FCache.TryGetValue(LKey, Result) then
    begin
      TouchLRU(LKey);
      AState := isSuccess;
      Exit;
    end;

    // 1.1 若请求的是特定裁剪尺寸，但原图已在内存中，直接从内存原图派生裁剪图，0 I/O 秒级完成
    if (AMaxWidth > 0) and (AMaxHeight > 0) and FCache.TryGetValue(AUrl, LOrigImg) then
    begin
      Result := DownsampleImage(LOrigImg, AMaxWidth, AMaxHeight);
      PutImage(LKey, Result);
      AState := isSuccess;
      Exit;
    end;

    // 2. 未命中，记录回调订阅
    AState := isLoading;
    CbInfo.Owner := AOwner;
    CbInfo.Proc := AOnLoaded;
    CbInfo.OwnerVersion := 0;
    CbInfo.MaxWidth := AMaxWidth;
    CbInfo.MaxHeight := AMaxHeight;
    if AOwner <> nil then
      FOwnerVersions.TryGetValue(AOwner, CbInfo.OwnerVersion);

    if FPendingCallbacks.TryGetValue(AUrl, CbList) then
    begin
      // 同一 Owner 对同一 URL 仅保留一份重绘订阅，彻底杜绝 60fps 堆积
      if Assigned(AOnLoaded) then
      begin
        if AOwner <> nil then
          for I := 0 to CbList.Count - 1 do
            if CbList[I].Owner = AOwner then Exit;
        CbList.Add(CbInfo);
      end;
      Exit;
    end;

    CbList := TList<TCallbackInfo>.Create;
    if Assigned(AOnLoaded) then
      CbList.Add(CbInfo);
    FPendingCallbacks.Add(AUrl, CbList);

    // 3. 加入下载调度队列
    FWaitingQueue.Add(AUrl);
    DispatchNextDownload;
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

    // 清理本地磁盘可能存在的脏文件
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

    // 若已被标记为永久失败，直接丢弃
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
  // 若未指定目标尺寸，或尺寸非法，保持原图品质，绝不裁剪！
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
    CbList: TList<TCallbackInfo>;
    CbItem: TCallbackInfo;
    LKey: string;
    I: Integer;
  begin
    LSkImage := nil;
    LStatusCode := 0;
    LIsFatalError := False;

    try
      // A. 先检查磁盘二级缓存 (磁盘中保存未被压缩破坏的原始完整图片)
      if TFile.Exists(DiskFile) then
      begin
        try
          LSkImage := TSkImage.MakeFromEncodedFile(DiskFile);
        except
          LSkImage := nil;
        end;

        // 若磁盘文件读取失败或解码无效（残缺脏文件），立即物理删除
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
            // 极速连接与响应超时 (2500ms)，绝不长期霸占工作线程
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

              // 真正解码为有效图像后，才写入本地磁盘持久化缓存 (保存完整原图)
              if LSkImage <> nil then
              begin
                try
                  LStream.Position := 0;
                  LStream.SaveToFile(DiskFile);
                except
              end;
            end;
          end
          else
          begin
            // 404, 403, 410 等客户端不可恢复错误，直接视为致命错误，无需重复下载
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
  finally
    // D. 处理下载结果、按订阅者指定尺寸生成缓存、重试调度与熔断状态
    TMonitor.Enter(FLock);
    try
      if LSkImage <> nil then
      begin
        // 1. 始终将完整原图存入主缓存 (Key = AUrl)，保障大图/详情页 100% 高清无损
        PutImage(AUrl, LSkImage);

        // 2. 遍历该 URL 的所有等待者，若指定了裁剪尺寸，则按需下采样生成独立尺寸的缓存
        if FPendingCallbacks.TryGetValue(AUrl, CbList) then
        begin
          for I := 0 to CbList.Count - 1 do
          begin
            CbItem := CbList[I];
            if (CbItem.MaxWidth > 0) and (CbItem.MaxHeight > 0) then
            begin
              LKey := GetCacheKey(AUrl, CbItem.MaxWidth, CbItem.MaxHeight);
              if not FCache.ContainsKey(LKey) then
              begin
                try
                  PutImage(LKey, DownsampleImage(LSkImage, CbItem.MaxWidth, CbItem.MaxHeight));
                except
                end;
              end;
            end;
          end;
        end;

        FFailedUrls.Remove(AUrl);
        FPermanentFailedUrls.Remove(AUrl);
        if not FShuttingDown then
          NotifyLoaded(AUrl);
      end
      else
      begin
          // 下载或解码失败：若磁盘上残留任何坏文件，立即物理清除
          if TFile.Exists(DiskFile) then
          begin
            try
              TFile.Delete(DiskFile);
            except
            end;
          end;

          // 核心重试与熔断判定：
          // 1. 若为不可恢复错误 (如 404/403)；
          // 2. 或本次已是重试 (AIsRetry = True)；
          // 3. 或之前已有 1 次失败记录；
          // => 达到“初次失败至多重试1次”上限，永久标记为 isFailed，后续绝不再次触发下载！
          if LIsFatalError or AIsRetry or (FFailedUrls.TryGetValue(AUrl, LFailCount) and (LFailCount >= 1)) then
          begin
            FPermanentFailedUrls.AddOrSetValue(AUrl, 1);
            FFailedUrls.Remove(AUrl);
            // 通知订阅者切换为 isFailed 静态兜底态 (避免一直在 isLoading 占位)
            if not FShuttingDown then
              NotifyLoaded(AUrl);
          end
          else
          begin
            // 首次普通失败 (如网络偶发抖动)：记录失败 1 次，至多允许在后台自动重试 1 次
            FFailedUrls.AddOrSetValue(AUrl, 1);
            FWaitingQueue.Add(AUrl);
          end;
        end;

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
    Version: UInt64;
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
        CanInvoke := True;
        if Cb.Owner <> nil then
        begin
          TMonitor.Enter(FLock);
          try
            Version := 0;
            FOwnerVersions.TryGetValue(Cb.Owner, Version);
            CanInvoke := Version = Cb.OwnerVersion;
          finally
            TMonitor.Exit(FLock);
          end;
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
