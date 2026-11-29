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

## Vários usuários e isolamento entre sessões

Com `SessionPolicy = spPerUser` cada usuário recebe o próprio Xvfb (reconectar
retoma o mesmo desktop). Para testar, cadastre vários usuários (no demo LCL,
um por linha `usuario:senha[:uid][:admin]`; no console, `WD_USERS="ana:1:1001,bruno:2:1002"`)
e entre com cada um em uma aba/janela anônima diferente — o token fica no
`sessionStorage`, que é por aba.

O que cada sessão tem de próprio:

| Recurso | Como |
|---|---|
| Tela, teclado, mouse, clipboard X | Xvfb próprio, cookie MIT-MAGIC próprio |
| Ambiente | `IsolateSessions` (padrão `True`): só `PATH`, `LANG`, `LC_*`, `USER`, `SHELL`… do servidor; nada de `SSH_AUTH_SOCK`, `DBUS_*`, `SESSION_MANAGER`, `WAYLAND_DISPLAY` |
| `XDG_RUNTIME_DIR` | `<runtime da sessão>/run` (0700), apagado ao encerrar |
| D-Bus de sessão | `dbus-daemon` próprio: apps "instância única" (navegador, Dolphin, Nautilus…) não abrem janela no desktop de outro usuário |
| `HOME` | `UserHomeBase/<usuario>` (criado de `/etc/skel`) ou `TWDUserItem.HomeDir`; vazio = HOME real do processo |
| Identidade do usuário web | `WEBDESKTOP_USER` (login), `WEBDESKTOP_UID` (`TWDAuthInfo.UserId` / `TWDUserItem.UserId`; vazio = login), `WEBDESKTOP_SESSION` |

Limite: todos os processos ainda rodam com o **mesmo usuário do SO** — um
usuário que abra um terminal consegue ler os arquivos do outro. Isolamento de
permissões exige rodar a sessão como outro usuário do SO (`SystemUser`, TODO).

**Fim do programa = logout.** Com `CloseSessionOnAppExit` (padrão `True`), quando
o programa principal (`SessionCommand`) termina, a sessão inteira é encerrada
(gerenciador de janelas e apps abertos depois morrem junto), o token usado é
revogado e o navegador volta para a tela de login. Só o programa principal
conta: apps abertos via `LaunchInSession` não seguram a sessão. Encerrar por
`CloseSession` (admin) também faz logout; sessão ociosa expirada não.

**Fim do programa = logout.** Com `CloseSessionOnAppExit` (padrão `True`), quando
o programa principal (`SessionCommand`) termina, a sessão inteira é encerrada
(gerenciador de janelas e apps abertos depois morrem junto), o token usado é
revogado e o navegador volta para a tela de login. Só o programa principal
conta: apps abertos via `LaunchInSession` não seguram a sessão. Encerrar por
`CloseSession` (admin) também faz logout; sessão ociosa expirada não.

Se o processo servidor morrer sem desativar (kill -9, crash, "parar" no
depurador), o próximo `Activate` encerra os Xvfb/dbus/apps órfãos e apaga os
diretórios de runtime deles.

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
