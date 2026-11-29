"""Protocol smoke test (platform independent: works against a Linux or Windows server).

Needs: pip install websocket-client
Run the console demo first, then:
    WD_HTTP=8080 WD_WSPORT=8081 python3 tests/smoke.py
(Windows PowerShell: $env:WD_HTTP=8080; $env:WD_WSPORT=8081; py tests\\smoke.py)

Checks: the embedded client is served, /api/login returns a token for user
"ana"/"ana" (console demo default users), the WebSocket handshake + auth
("a <token> w h") yields a hello and a keyframe at the requested size, and a
"z w h" resize yields a new keyframe (only in the dynamic resolution mode).
"""
import json, struct, time, os, urllib.request, urllib.parse, websocket

B = 'http://127.0.0.1:' + os.environ['WD_HTTP']
idx = urllib.request.urlopen(B + '/').read()
js = urllib.request.urlopen(B + '/webdesktop.js').read()
print('index+js served:', b'webdesktop.js' in idx and b'resolution' in js)
tok = json.loads(urllib.request.urlopen(urllib.request.Request(B + '/api/login',
      data=urllib.parse.urlencode({'user': 'ana', 'password': 'ana'}).encode())).read())['token']
ws = websocket.create_connection('ws://127.0.0.1:' + os.environ['WD_WSPORT'] + '/', timeout=15)
ws.send(f'a {tok} 1100 650')


def frames(sec):
    """Collects messages for `sec` seconds: JSON dicts, and ('key', w, h) for keyframes."""
    out = []
    end = time.time() + sec
    while time.time() < end:
        ws.settimeout(max(0.05, end - time.time()))
        try:
            op, d = ws.recv_data()
        except websocket.WebSocketTimeoutException:
            break
        if op == 1:
            out.append(json.loads(d))
        elif d[0] == 1:
            out.append(('key',) + struct.unpack('<HH', d[4:8]))
    return out


f = frames(6)
print('hello:', [x for x in f if isinstance(x, dict)][0])
print('keyframes:', [x for x in f if isinstance(x, tuple)])
ws.send('z 1500 800')
print('after z 1500 800:', [x for x in frames(2) if isinstance(x, tuple)])
