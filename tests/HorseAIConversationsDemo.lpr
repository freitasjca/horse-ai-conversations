program HorseAIConversationsDemo;

{$APPTYPE CONSOLE}
{$IF DEFINED(FPC)}{$MODE DELPHI}{$H+}{$ENDIF}

(*
  Minimal CrossSocket demo server for the horse-ai-conversations live gate.

  Build with -dHORSE_PROVIDER_CROSSSOCKET and CrossSocket/CS provider in -Fu.
  Port: PORT env var (default 19097).

  Endpoints:
    GET  /ping                     readiness probe, no auth
    GET  /auth/token/alice         issues a JWT for alice (roles: user)
    GET  /auth/token/bob           issues a JWT for bob   (roles: admin,user)
    POST /conversations            create conversation (requires auth)
                                   response: 'created:<conv-id>'
    GET  /conversations/:id        get conversation (requires auth, ownership check)
                                   response: 'owner:<principal>:conv:<id>'
    POST /conversations/:id/messages  append a test message (requires auth, ownership)
                                      response: 'appended'
    DELETE /conversations/:id      logical delete (requires auth, ownership)
                                   response: 'deleted' or 'not-found'
    POST /conversations/:id/streams   start a stub stream (requires auth, ownership)
                                      response: 'stream:<stream-id>'
    DELETE /streams/:id            cancel a stream (requires auth, ownership check)
                                   response: 'cancelled' | 'not-found' | 403 'Forbidden'

  Credentials wired:
    JWT secret   : TEST_JWT_SECRET (32 bytes)

  DEMO / TEST ONLY. The /auth/token/* endpoints issue tokens without any
  password check and must never be used outside a local test environment.
*)

uses
{$IF DEFINED(FPC)}
  {$IF DEFINED(UNIX)}cthreads,{$ENDIF}
  SysUtils,
  Classes,
{$ELSE}
  System.SysUtils,
  System.Classes,
{$IFEND}
  Horse,
  Horse.Session.Types,
  Horse.Session.Middleware,
  Horse.Session.Authorize,
  Horse.Session.Jwt,
  Horse.Session.Crypto,
  Horse.AI.Types,
  Horse.AI.StreamManager,
  Horse.AI.Conversations.Types,
  Horse.AI.Conversations;

const
  (* Exactly 32 bytes -- the minimum HMAC-SHA256 key floor. *)
  TEST_JWT_SECRET = 'test-aiconvs-hs256-key-32bytes!!';

// ---------------------------------------------------------------------------
// JWT issuance helper (demo only -- no password check)
// ---------------------------------------------------------------------------

function IssueJwt(const ASubject, ATenant, ARolesJson: string): string;
var
  LHeader, LPayload, LSigningInput: string;
  LSecretBytes, LSig: TBytes;
  LExp: Int64;
begin
  LExp := UnixNowUtc + 3600;
  LHeader  := Base64UrlEncode(Utf8BytesOf('{"alg":"HS256","typ":"JWT"}'));
  LPayload := Base64UrlEncode(Utf8BytesOf(
    '{"sub":"' + ASubject + '"' +
    ',"tenant":"' + ATenant + '"' +
    ',"roles":' + ARolesJson +
    ',"exp":' + IntToStr(LExp) + '}'));
  LSigningInput := LHeader + '.' + LPayload;
  LSecretBytes  := Utf8BytesOf(TEST_JWT_SECRET);
  LSig          := HmacSha256(LSecretBytes, Utf8BytesOf(LSigningInput));
  Result := LSigningInput + '.' + Base64UrlEncode(LSig);
end;

// ---------------------------------------------------------------------------
// Global conversations facade (accessible from plain FPC procedure handlers)
// ---------------------------------------------------------------------------

var
  GConversations: THorseAIConversations;

// ---------------------------------------------------------------------------
// Route handlers  (plain procedures -- FPC has no function-reference THorseCallback)
// ---------------------------------------------------------------------------

procedure HandlePing(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
begin
  Res.Status(200).Send('pong');
end;

procedure HandleAuthTokenAlice(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
begin
  Res.Status(200).Send(IssueJwt('alice', 'demo', '["user"]'));
end;

procedure HandleAuthTokenBob(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
begin
  Res.Status(200).Send(IssueJwt('bob', 'demo', '["admin","user"]'));
end;

procedure HandleCreateConversation(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
var
  LConv: TAIConversation;
begin
  THorseAuthorize.DemandAuthenticated(Req, Res);
  (* DemandAuthenticated raises EHorseCallbackInterrupted on 401;
     only reaches here when the principal is authenticated. *)
  LConv := GConversations.CreateFor(Req, 'gate-conv');
  Res.Status(201).Send('created:' + LConv.Id);
end;

procedure HandleGetConversation(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
var
  LConv: TAIConversation;
  LMessages: TAIMessages;
begin
  THorseAuthorize.DemandAuthenticated(Req, Res);
  if GConversations.GetFor(Req, Req.Params['id'], LConv, LMessages) then
    Res.Status(200).Send('owner:' + LConv.PrincipalId + ':conv:' + LConv.Id)
  else
    Res.Status(404).Send('not-found');
end;

procedure HandleAppendMessage(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
var
  LMsg: TAIMessage;
  LPart: TAIContentPart;
begin
  THorseAuthorize.DemandAuthenticated(Req, Res);
  try
    LPart.Kind := ckText;
    LPart.Text := 'gate-test-message';
    LPart.ToolUseId := '';
    LPart.ToolName := '';
    LPart.ToolArguments := '';
    LPart.IsError := False;
    LPart.ProviderBlockJson := '';
    LMsg.Role := 'user';
    SetLength(LMsg.Content, 1);
    LMsg.Content[0] := LPart;
    GConversations.AppendFor(Req, Req.Params['id'], LMsg);
    Res.Status(200).Send('appended');
  except
    on E: EHorseAIConversationNotFound do
      Res.Status(404).Send('not-found');
  end;
end;

procedure HandleDeleteConversation(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
begin
  THorseAuthorize.DemandAuthenticated(Req, Res);
  if GConversations.DeleteFor(Req, Req.Params['id']) then
    Res.Status(200).Send('deleted')
  else
    Res.Status(404).Send('not-found');
end;

procedure HandleStartStream(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
var
  LReq: TAIRequest;
  LStreamId: string;
begin
  THorseAuthorize.DemandAuthenticated(Req, Res);
  try
    LReq.Model := 'stub';
    LReq.SystemPrompt := '';
    LReq.ExtraJson := '';
    LReq.Messages := nil;
    LReq.Tools := nil;
    LReq.MaxTokens := 0;
    LStreamId := GConversations.StartStreamFor(
      Req, Req.Params['id'], 'stub', LReq);
    Res.Status(201).Send('stream:' + LStreamId);
  except
    on E: EHorseAIConversationNotFound do
      Res.Status(404).Send('not-found');
  end;
end;

procedure HandleCancelStream(Req: THorseRequest; Res: THorseResponse; Next: TNextProc);
begin
  THorseAuthorize.DemandAuthenticated(Req, Res);
  try
    if GConversations.CancelForRequest(Req, Req.Params['id']) then
      Res.Status(200).Send('cancelled')
    else
      Res.Status(404).Send('not-found');
  except
    on E: EHorseAIStreamForbidden do
      Res.Status(403).Send('Forbidden');
  end;
end;

// ---------------------------------------------------------------------------
// Main
// ---------------------------------------------------------------------------

var
  LPort: Integer;
  LSessionConfig: THorseSessionConfig;
  LConvConfig: THorseAIConversationsConfig;

begin
  LPort := StrToIntDef(GetEnvironmentVariable('PORT'), 19097);

  // Session middleware: JWT resolver only (no API key needed in this demo)
  LSessionConfig := THorseSessionConfig.Default;
  SetLength(LSessionConfig.Resolvers, 1);
  LSessionConfig.Resolvers[0] := TJwtHS256Resolver.New(TEST_JWT_SECRET);
  THorse.Use(THorseSession.New(LSessionConfig));

  // Conversations facade: in-memory store + THorseAIStreamManager.Default stub
  LConvConfig := THorseAIConversationsConfig.Default;
  LConvConfig.StreamManager := THorseAIStreamManager.Default;
  GConversations := THorseAIConversations.Create(LConvConfig);

  THorse.Get('/ping',                             HandlePing);
  THorse.Get('/auth/token/alice',                 HandleAuthTokenAlice);
  THorse.Get('/auth/token/bob',                   HandleAuthTokenBob);
  THorse.Post('/conversations',                   HandleCreateConversation);
  THorse.Get('/conversations/:id',                HandleGetConversation);
  THorse.Post('/conversations/:id/messages',      HandleAppendMessage);
  THorse.Delete('/conversations/:id',             HandleDeleteConversation);
  THorse.Post('/conversations/:id/streams',       HandleStartStream);
  THorse.Delete('/streams/:id',                   HandleCancelStream);

  Writeln('horse-ai-conversations demo listening on ', LPort);
  Flush(Output);
  THorse.Listen(LPort);

  GConversations.Free;
end.
