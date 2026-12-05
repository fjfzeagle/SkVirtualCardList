unit SkAsync;

{==============================================================================
  SkAsync - 基于 Delphi 原生 System.Threading 的轻量级流式异步执行器

  设计要点：
    1. 零第三方依赖：基于 System.Threading.TTask 与 TThreadPool；
    2. 线程安全切换：.OnSuccess / .OnError / .&Finally 自动通过 TThread.ForceQueue 投递至主线程；
    3. 脱锁回调派发：提取回调局部变量并释放 FLock 后再执行用户闭包，消除持锁重入与弹窗阻塞风险；
    4. 支持取消语义：Cancel 后跳过 OnSuccess / OnError，仍保证 &Finally 可靠收尾；
    5. 闭环生命周期管理：LTaskHolder -> LQueueHolder 接口引用接力，避免栈帧销毁引发 AV。
==============================================================================}

interface

uses
  System.SysUtils, System.Classes, System.Threading, System.SyncObjs;

type
  IAsyncPromise<T> = interface
    ['{8A2B9C3D-4E5F-6A7B-8C9D-0E1F2A3B4C5D}']
    function OnSuccess(const ACallback: TProc<T>): IAsyncPromise<T>;
    function OnError(const ACallback: TProc<Exception>): IAsyncPromise<T>;
    function &Finally(const ACallback: TProc): IAsyncPromise<T>;
    procedure Cancel;
    function IsCancelled: Boolean;
  end;

  TAsyncPromise<T> = class(TInterfacedObject, IAsyncPromise<T>)
  private
    FWorkerFunc: TFunc<T>;
    FSuccessCallback: TProc<T>;
    FErrorCallback: TProc<Exception>;
    FFinallyCallback: TProc;
    FResultValue: T;
    FException: Exception;
    FIsCompleted: Boolean;
    FCancelled: Boolean;
    FLock: TCriticalSection;

    procedure FlushCallbacks;
  public
    constructor Create(AWorkerFunc: TFunc<T>);
    destructor Destroy; override;

    function OnSuccess(const ACallback: TProc<T>): IAsyncPromise<T>;
    function OnError(const ACallback: TProc<Exception>): IAsyncPromise<T>;
    function &Finally(const ACallback: TProc): IAsyncPromise<T>;
    procedure Cancel;
    function IsCancelled: Boolean;
  end;

  TAsync = class
  public
    class function Run<T>(AWorkerFunc: TFunc<T>): IAsyncPromise<T>;
  end;

implementation

{ TAsync }

class function TAsync.Run<T>(AWorkerFunc: TFunc<T>): IAsyncPromise<T>;
begin
  Result := TAsyncPromise<T>.Create(AWorkerFunc);
end;

{ TAsyncPromise<T> }

constructor TAsyncPromise<T>.Create(AWorkerFunc: TFunc<T>);
var
  LTaskHolder: IAsyncPromise<T>;
begin
  inherited Create;
  FLock := TCriticalSection.Create;
  FWorkerFunc := AWorkerFunc;
  FIsCompleted := False;
  FCancelled := False;
  FException := nil;

  LTaskHolder := Self;

  TTask.Run(procedure
  var
    LQueueHolder: IAsyncPromise<T>;
    LFunc: TFunc<T>;
    LSkipped: Boolean;
  begin
    try
      try
        FLock.Enter;
        try
          LSkipped := FCancelled;
          LFunc := FWorkerFunc;
        finally
          FLock.Leave;
        end;

        if (not LSkipped) and Assigned(LFunc) then
          FResultValue := LFunc();
      except
        on E: Exception do
          FException := Exception(AcquireExceptionObject);
      end;
    finally
      FWorkerFunc := nil;
      LFunc := nil;

      LQueueHolder := LTaskHolder;
      LTaskHolder := nil;

      TThread.ForceQueue(nil, procedure
      begin
        try
          FLock.Enter;
          try
            FIsCompleted := True;
          finally
            FLock.Leave;
          end;
          FlushCallbacks;
        finally
          LQueueHolder := nil;
        end;
      end);
    end;
  end);
end;

destructor TAsyncPromise<T>.Destroy;
begin
  if FException <> nil then
    FException.Free;
  FLock.Free;
  inherited Destroy;
end;

procedure TAsyncPromise<T>.Cancel;
begin
  FLock.Enter;
  try
    FCancelled := True;
    FSuccessCallback := nil;
    FErrorCallback := nil;
  finally
    FLock.Leave;
  end;
end;

function TAsyncPromise<T>.IsCancelled: Boolean;
begin
  FLock.Enter;
  try
    Result := FCancelled;
  finally
    FLock.Leave;
  end;
end;

function TAsyncPromise<T>.OnSuccess(const ACallback: TProc<T>): IAsyncPromise<T>;
var
  CompletedNow: Boolean;
begin
  FLock.Enter;
  try
    if not FCancelled then
      FSuccessCallback := ACallback;
    CompletedNow := FIsCompleted;
  finally
    FLock.Leave;
  end;
  if CompletedNow then
    FlushCallbacks;
  Result := Self;
end;

function TAsyncPromise<T>.OnError(const ACallback: TProc<Exception>): IAsyncPromise<T>;
var
  CompletedNow: Boolean;
begin
  FLock.Enter;
  try
    if not FCancelled then
      FErrorCallback := ACallback;
    CompletedNow := FIsCompleted;
  finally
    FLock.Leave;
  end;
  if CompletedNow then
    FlushCallbacks;
  Result := Self;
end;

function TAsyncPromise<T>.&Finally(const ACallback: TProc): IAsyncPromise<T>;
var
  CompletedNow: Boolean;
begin
  FLock.Enter;
  try
    FFinallyCallback := ACallback;
    CompletedNow := FIsCompleted;
  finally
    FLock.Leave;
  end;
  if CompletedNow then
    FlushCallbacks;
  Result := Self;
end;

procedure TAsyncPromise<T>.FlushCallbacks;
var
  LSuccess: TProc<T>;
  LError: TProc<Exception>;
  LFinally: TProc;
  LCancelled: Boolean;
begin
  FLock.Enter;
  try
    if not FIsCompleted then Exit;
    LCancelled := FCancelled;
    LSuccess := FSuccessCallback;
    LError := FErrorCallback;
    LFinally := FFinallyCallback;

    FSuccessCallback := nil;
    FErrorCallback := nil;
    FFinallyCallback := nil;
  finally
    FLock.Leave;
  end;

  try
    if not LCancelled then
    begin
      if FException <> nil then
      begin
        if Assigned(LError) then
          LError(FException);
      end
      else if Assigned(LSuccess) then
        LSuccess(FResultValue);
    end;
  finally
    if Assigned(LFinally) then
      LFinally();
  end;
end;

end.
