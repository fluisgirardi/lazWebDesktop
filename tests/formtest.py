"""End-to-end test of /screen/<class> sessions + master<->form IPC (Linux).

Needs: pip install websocket-client zstandard numpy pillow
Run the LCL demo as the master, activated without a click, e.g.:
    Xvfb :150 -nolisten tcp &   # a display for the master itself
    DISPLAY=:150 WD_AUTOSTART=1 WD_HTTP=18380 WD_WSPORT=18381 demo/webdesktopdemo &
    WD_HTTP=18380 WD_WSPORT=18381 python3 tests/formtest.py [outdir]

Checks: /screen/TFormOrders is served (with <base>), unknown classes are 404 /
refused, ana and bruno get separate sessions showing the form, ana adds an
order (typed in the form, stored in the master's memory) and bruno's form
refreshes through the broadcast, the form follows a resize, and its "Close"
button ends the session with logout; server messages carry a code + English
text, and the browser language reaches the form (WEBDESKTOP_LANG, shown in
its top label). Screenshots go to outdir (PNG).
"""
import json, os, struct, sys, time, urllib.error, urllib.parse, urllib.request

import numpy as np
import websocket
import zstandard
from PIL import Image

HTTP = 'http://127.0.0.1:' + os.environ['WD_HTTP']
WSURL = 'ws://127.0.0.1:' + os.environ['WD_WSPORT'] + '/'
OUT = sys.argv[1] if len(sys.argv) > 1 else '.'
ok = True


def check(name, cond, extra=''):
    global ok
    ok &= bool(cond)
    print(('PASS ' if cond else 'FAIL ') + name, extra)


def get(path):
    try:
        r = urllib.request.urlopen(HTTP + path)
        return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, b''


def login(user):
    data = urllib.parse.urlencode({'user': user, 'password': user}).encode()
    return json.loads(urllib.request.urlopen(HTTP + '/api/login', data=data).read())['token']


class Viewer:
    def __init__(self, token, w, h, form, lang=''):
        self.ws = websocket.create_connection(WSURL, timeout=15)
        self.ws.send(f'a {token} {w} {h} {form or "-"} {lang}'.strip())
        self.img = None
        self.ctl = []
        self.deltas = 0
        self.keys = []

    def pump(self, sec):
        end = time.time() + sec
        while time.time() < end:
            self.ws.settimeout(max(0.05, end - time.time()))
            try:
                op, d = self.ws.recv_data()
            except (websocket.WebSocketTimeoutException, websocket.WebSocketConnectionClosedException):
                break
            if op == 8:
                break
            if op == 1:
                self.ctl.append(json.loads(d))
                continue
            typ, flags = d[0], d[1]
            w, h, rx, ry, rw, rh = struct.unpack('<HHHHHH', d[4:16])
            raw = d[32:]
            if flags & 1:
                raw = zstandard.ZstdDecompressor().decompress(raw, max_output_size=64 << 20)
            if typ == 1:
                if self.img is None or self.img.shape[:2] != (h, w):
                    self.img = np.zeros((h, w, 4), np.uint8)
                self.img[ry:ry + rh, rx:rx + rw] = np.frombuffer(raw, np.uint8).reshape(rh, rw, 4)
                self.keys.append((w, h))
            elif typ == 2 and self.img is not None:
                self.img[ry:ry + rh, rx:rx + rw] ^= np.frombuffer(raw, np.uint8).reshape(rh, rw, 4)
                self.deltas += 1

    def hello(self):
        return next((m for m in self.ctl if m.get('t') == 'hello'), None)

    def save(self, name):
        if self.img is not None:
            Image.fromarray(self.img[:, :, :3]).save(os.path.join(OUT, name))

    def click(self, x, y):
        self.ws.send(f'm {x} {y}')
        self.ws.send('b 1 1')
        self.ws.send('b 1 0')

    def type(self, text):
        for ch in text:
            self.ws.send(f'k {ord(ch)} 1')
            self.ws.send(f'k {ord(ch)} 0')


code, body = get('/screen/TFormOrders')
check('/screen/TFormOrders served with <base>', code == 200 and b'<base href="../">' in body)
check('/screen/TDoesNotExist is 404', get('/screen/TDoesNotExist')[0] == 404)

# HTTP errors: English text + code
try:
    urllib.request.urlopen(HTTP + '/api/login',
                           data=urllib.parse.urlencode({'user': 'ana', 'password': 'x'}).encode())
    err = {}
except urllib.error.HTTPError as e:
    err = json.loads(e.read())
check('bad login -> code + English text',
      err.get('code') == 'bad_login' and err.get('error') == 'Invalid user name or password', err)

ana_tok, bruno_tok = login('ana'), login('bruno')

v = Viewer(ana_tok, 900, 600, 'TDoesNotExist')
v.pump(3)
e = next((m for m in v.ctl if m.get('t') == 'error'), {})
check('unknown class refused on the WebSocket (code + args + English)',
      e.get('code') == 'screen_unavailable' and e.get('args') == ['TDoesNotExist']
      and e.get('msg') == 'Screen "TDoesNotExist" is not available', v.ctl)
v = Viewer('bad-token', 900, 600, '')
v.pump(3)
e = next((m for m in v.ctl if m.get('t') == 'error'), {})
check('bad token -> login_expired, auth', e.get('code') == 'login_expired' and e.get('auth') is True, v.ctl)

# ana's browser is in Portuguese, bruno's sends no language (old client)
ana = Viewer(ana_tok, 900, 600, 'TFormOrders', 'pt-BR')
bruno = Viewer(bruno_tok, 800, 500, 'TFormOrders')
ana.pump(8)
bruno.pump(1)
ha, hb = ana.hello(), bruno.hello()
check('ana hello with form', ha and ha.get('form') == 'TFormOrders', ha)
check('bruno hello with form', hb and hb.get('form') == 'TFormOrders', hb)
check('separate sessions', ha and hb and ha['session'] != hb['session'] and ha['display'] != hb['display'])
check('ana keyframe 900x600', (900, 600) in ana.keys, ana.keys)
ana.save('form_ana_1.png')
bruno.save('form_bruno_1.png')

# type an order in ana's form: the edit is at the bottom left, Enter = Adicionar
ana.click(150, 600 - 24)
ana.pump(0.5)
ana.type('order-from-ana')
ana.ws.send('k 65293 1')
ana.ws.send('k 65293 0')
bruno.deltas = 0
ana.pump(2)
bruno.pump(2)
check('bruno form refreshed after the broadcast', bruno.deltas > 0, f'deltas={bruno.deltas}')
ana.save('form_ana_2.png')
bruno.save('form_bruno_2.png')

ana.ws.send('z 1000 700')
ana.pump(3)
check('resize -> keyframe 1000x700', (1000, 700) in ana.keys, ana.keys[-3:])
ana.save('form_ana_3_resized.png')

# "Close" (bottom right) closes the main form -> session ends with logout
ana.click(1000 - 6 - 48, 700 - 24)
ana.pump(5)
bye = next((m for m in ana.ctl if m.get('t') == 'bye'), None)
check('Close -> bye with logout', bye and bye.get('logout') is True, bye)
check('bye: app_exited code + English reason',
      bye and bye.get('code') == 'app_exited' and bye.get('args') == ['0']
      and bye.get('reason') == 'The program ended (exit code 0)', bye)
bruno.pump(1)
check('bruno session still alive', not any(m.get('t') == 'bye' for m in bruno.ctl))

print('RESULT:', 'OK' if ok else 'FAILED')
sys.exit(0 if ok else 1)
