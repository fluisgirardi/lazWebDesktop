#!/usr/bin/env python3
"""Regenera src/wd_clientfiles.inc a partir de client/ (Windows e Linux).

Uso:
  python tools/gen_client_inc.py                  # regenera o arquivo
  python tools/gen_client_inc.py --check          # só verifica; sai com 1 se estiver desatualizado
  python tools/gen_client_inc.py --data2inc CAMINHO

Localização do data2inc (primeiro que existir):
  1. --data2inc CAMINHO
  2. variável de ambiente DATA2INC
  3. PATH (data2inc ou data2inc.exe)
  4. pasta bin do FPC comum (/usr/bin, /usr/local/bin, C:\\FPC\\*\\bin\\*)

Não usa shell: os argumentos são passados direto ao data2inc, então funciona
no cmd/PowerShell do Windows e no bash do Linux.
"""

import argparse
import glob
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, 'src', 'wd_clientfiles.inc')
CLIENT = os.path.join(ROOT, 'client')

# (arquivo em client/, constante gerada)
FILES = [
    ('index.html', 'WDC_INDEX_HTML'),
    ('webdesktop.js', 'WDC_WEBDESKTOP_JS'),
    ('fzstd.js', 'WDC_FZSTD_JS'),
]

HEADER = '{ GERADO por tools/gen_client_inc.py - nao editar. Fonte: client/ }\n'


def find_data2inc(explicit):
    if explicit:
        if not os.path.isfile(explicit):
            sys.exit('--data2inc não existe: ' + explicit)
        return explicit
    candidates = []
    env = os.environ.get('DATA2INC')
    if env:
        candidates.append(env)
    for name in ('data2inc', 'data2inc.exe'):
        found = shutil.which(name)
        if found:
            candidates.append(found)
    for pattern in ('/usr/bin/data2inc', '/usr/local/bin/data2inc',
                    '/usr/lib/fpc/*/data2inc', 'C:\\FPC\\*\\bin\\*\\data2inc.exe'):
        candidates.extend(sorted(glob.glob(pattern), reverse=True))
    for c in candidates:
        if c and os.path.isfile(c):
            return c
    sys.exit('data2inc não encontrado. Use --data2inc CAMINHO ou a variável DATA2INC.')


def convert(d2i, src, const, tmpdir):
    """Gera o trecho .inc de um arquivo binário e devolve o texto com LF."""
    dst = os.path.join(tmpdir, const + '.inc')
    subprocess.run([d2i, '-b', '-a', src, dst, const],
                   check=True, stdout=subprocess.DEVNULL)
    with open(dst, 'rb') as f:
        data = f.read()
    # data2inc grava CRLF no Windows; o arquivo versionado usa LF
    return data.replace(b'\r\n', b'\n').replace(b'\r', b'\n')


def build(d2i):
    parts = [HEADER.encode('ascii')]
    with tempfile.TemporaryDirectory() as tmp:
        for name, const in FILES:
            src = os.path.join(CLIENT, name)
            if not os.path.isfile(src):
                sys.exit('arquivo ausente: ' + src)
            parts.append(convert(d2i, src, const, tmp))
    return b''.join(parts)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--data2inc', help='caminho do executável data2inc')
    ap.add_argument('--check', action='store_true',
                    help='não grava; sai com 1 se o .inc estiver desatualizado')
    args = ap.parse_args()

    d2i = find_data2inc(args.data2inc)
    new = build(d2i)

    old = b''
    if os.path.isfile(OUT):
        with open(OUT, 'rb') as f:
            old = f.read()

    if args.check:
        if new == old:
            print('atualizado:', OUT)
            return 0
        print('DESATUALIZADO:', OUT, '- rode tools/gen_client_inc.py')
        return 1

    if new == old:
        print('já está atualizado:', OUT)
        return 0
    with open(OUT, 'wb') as f:
        f.write(new)
    print('gerado', OUT)
    return 0


if __name__ == '__main__':
    sys.exit(main())
