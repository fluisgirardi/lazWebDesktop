# WebDesktop (Lazarus/FreePascal)

Componente que cria **desktops X11 virtuais** (Xvfb) com resolução definida no
componente e os transmite para o **navegador** (HTTP + WebSocket), com login e
gerenciamento de sessões — no espírito de RDP/XRdp, mas com cliente 100% web.
Diferente do GTK Broadway, funciona com **qualquer aplicação X11** (LCL gtk2/qt5,
GTK, Qt, um WM ou um DE inteiro), pois captura o servidor X, não o toolkit.

## Requisitos

- Execução: `Xvfb`, `libXtst`, `libXfixes`, `libzstd` (Linux x86_64).
- Pacotes Lazarus: `syWebSocket`, `laz_synapse`, `FCL`.

## Estrutura

| Arquivo | Papel |
|---|---|
| `src/webdesktopserver.pas` | `TWebDesktopServer`: HTTP, WebSocket, login, housekeeping, eventos |
| `src/wd_session.pas` | sessões e `TWDSessionManager` (políticas, ociosidade, conexões) |
| `src/wd_auth.pas` | `TWDCustomAuthenticator`, `TWDUserListAuthenticator`, tokens |
| `src/wd_xdisplay.pas` | Xvfb + cookie MIT-MAGIC-COOKIE próprio + processos da sessão |
| `src/wd_capture.pas` | captura XShm, XOR, faixa alterada, zstd, cursor (XFixes), entrada (XTEST) |
| `src/wd_protocol.pas` | protocolo v1 (documentado no cabeçalho da unit) |
| `src/wd_simd.pas` | XOR/soma/troca R↔B com SSE2/AVX2 (derivado de `cross_simd.pas`) |
| `client/` | cliente web; embutido via `tools/gen_client_inc.sh` → `src/wd_clientfiles.inc` |
| `demo/` | `webdesktopdemo` (LCL) e `webdesktopconsole` (serviço/console) |
| `tests/test_simd.pas` | compara as rotinas SIMD com a referência escalar |

## Uso

```pascal
Users := TWDUserListAuthenticator.Create(Self);
Users.AddUser('fabio', TWDUserListAuthenticator.HashPassword('segredo'), True);

WD := TWebDesktopServer.Create(Self);
WD.Authenticator  := Users;
WD.Width := 1366;  WD.Height := 768;
WD.SessionCommand := 'xfwm4 & exec /opt/minhaapp/minhaapp';
WD.SessionPolicy  := spPerUser;   // spShared | spPerUser | spPerConnection
WD.Active := True;                // http://host:8080/
```

Em aplicações **console/serviço** chame `CheckSynchronize` em laço (o syWebSocket
entrega eventos via `TThread.Queue`) — veja `demo/webdesktopconsole.lpr`.
Ative/desative sempre na thread principal.

Após editar `client/`, rode `tools/gen_client_inc.sh` (ou defina `ClientDir`
para servir os arquivos do disco durante o desenvolvimento).

## Gerenciamento de usuários/sessões (pontos de extensão)

- **Autenticação**: herde `TWDCustomAuthenticator.DoAuthenticate` (PAM, LDAP,
  banco…) ou use `OnAuthenticate`. `TWDAuthInfo` carrega ajustes por usuário
  (resolução, comando, admin).
- **SSO/login externo**: `IssueToken(Info)` emite token sem senha.
- **Admin**: `GET /api/sessions` e `POST /api/sessions/close` (token de usuário
  `IsAdmin`); em código: `Sessions`, `CloseSession`, `LaunchInSession`.
- **Rotas extras**: `OnHTTPRequest`.
- **Engatilhado (TODO)**: `TWDAuthInfo.SystemUser` (rodar a sessão como outro
  usuário do SO), `TWDConnection.CanControl` (somente visualização), mensagem
  `z w h` (redimensionar), `WD_MSG_POINTER` (ponteiro remoto para espectadores).

## Segurança

Senhas `sha256:` (sem salt — para produção prefira um authenticator próprio),
limite de tentativas de login por IP, tokens aleatórios com validade, Xvfb com
`-nolisten tcp` e cookie próprio. **Não há TLS**: em rede, publique atrás de um
proxy reverso HTTPS/WSS e informe `WebSocketURL` (ex.: `wss://host/wd-ws`).

## Limitações conhecidas

- syWebSocket: porta separada da HTTP, bind sem `SO_REUSEADDR` (reativar logo
  após uso pode falhar por ~60 s — `Activate` detecta e avisa; a correção é
  `FSock.EnableReuse(True)` antes do `Bind` em `TsyWebSocketServer.Execute`),
  envio bloqueante (cliente lento atrasa os demais da sessão), entrada passa
  pela thread principal.
- Delta por faixa de linhas inteiras (sem tiles); sem áudio, clipboard ou
  redimensionamento dinâmico ainda.
