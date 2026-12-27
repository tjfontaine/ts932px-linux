"""Exercise the actual remote shell in an isolated registry; never call Docker or SSH."""
from pathlib import Path
import subprocess
import hashlib
import tempfile

root = Path(__file__).resolve().parents[1]
app = root / 'nas/apps/seafile'
script = (root / 'tools/ts-app').read_text().split('remote_switch() {', 1)[1].split("<<'EOF'\n", 1)[1].split('\nEOF', 1)[0]
script = script.replace('ts-apps start', ': start')
script = 'docker() { case "$4" in *Id*) case "$5" in *:writer) echo sha256:$(printf "%064d" 1);; *) echo sha256:$(printf "%064d" 2);; esac; return;; esac; printf "%s\\n" "$LABEL"; }\n' + script
label = 'c1d32fc24ef7b2a4f558bbc3b3a092b626276aedb2d2ecef4918bbfc3972c755'
with tempfile.TemporaryDirectory() as tmp:
    d = Path(tmp) / 'seafile'
    (d / 'state').mkdir(parents=True)
    for name in ('old', 'reader', 'writer'):
        path = d / 'releases' / name
        (path / 'delta').mkdir(parents=True)
        config = (app / 'compose.yaml').read_bytes().replace(b'SEAF_DIRECT_BLOCKS=1', b'SEAF_DIRECT_BLOCKS=0')
        if name == 'writer':
            config = config.replace(b'SEAF_DIRECT_BLOCKS=0', b'SEAF_DIRECT_BLOCKS=1')
        if name == 'old':
            config = b'services: {}\n'
        (path / 'compose.yaml').write_bytes(config)
        (path / 'datasets.conf').write_bytes((app / 'datasets.conf').read_bytes())
        (path / 'delta/MANIFEST').write_bytes(b'old' if name == 'old' else (app / 'delta/MANIFEST').read_bytes())
    (d / 'current').symlink_to('releases/old')

    def switch(target, expected, image=label, pair=()):
        before = [(d / x).readlink() if (d / x).is_symlink() else None for x in ('current', 'previous')]
        result = subprocess.run(['sh', '-s', '--', tmp, 'seafile', target, *pair], input=script, text=True,
                                capture_output=True, env={'PATH': '/usr/bin:/bin', 'LABEL': image})
        if expected is None:
            assert result.returncode != 0, ('unsafe switch', target)
            assert before == [(d / x).readlink() if (d / x).is_symlink() else None for x in ('current', 'previous')]
        else:
            assert result.returncode == 0 and (d / 'current').resolve().name == expected, result.stderr

    switch('writer', None)
    switch('reader', 'reader')
    switch('--rollback', 'old')
    switch('reader', 'reader')
    switch('writer', None, 'wrong')
    switch('writer', 'writer')
    switch('--rollback', 'reader')
    switch('old', None)
    switch('--rollback', None, 'wrong')
    switch('--rollback', 'writer')
    print('PASS: activation, reader rollback, downgrade fence and mismatched image')
    candidate = d/'releases/cd-test'
    (candidate/'delta').mkdir(parents=True)
    compose = (app/'compose.yaml').read_bytes()
    compose = compose[:compose.index(b'    build:')] + b'    pull_policy: never\n' + compose[compose.index(b'    image: ts932px/seafile:'):]
    compose = compose.replace(b'SEAF_DIRECT_BLOCKS=1', b'SEAF_DIRECT_BLOCKS=1\n      - SEAF_STREAM_VERIFY=1')
    (candidate/'compose.yaml').write_bytes(compose)
    (candidate/'datasets.conf').write_bytes((app/'datasets.conf').read_bytes())
    (candidate/'delta/MANIFEST').write_bytes((app/'delta/MANIFEST').read_bytes())
    old = ['writer', 'sha256:'+str(1).zfill(64), hashlib.sha256((app/'compose.yaml').read_bytes()).hexdigest(), label]
    new = ['cd-test', 'sha256:'+str(2).zfill(64), hashlib.sha256(compose).hexdigest(), label]
    switch('cd-test', None)
    switch('cd-test', None, pair=old+new, image='bad')
    for index in range(8):
        bad = old+new
        bad[index] += '0'
        switch('cd-test', None, pair=bad)
    for source, target in ((old, new), (new, old)):
        for member in (target, source):
            layout = d/'releases'/member[0]/'datasets.conf'
            layout.unlink()
            switch(target[0], None, pair=source+target)
            layout.write_bytes(b'changed')
            switch(target[0], None, pair=source+target)
            layout.unlink()
            layout.symlink_to(app/'datasets.conf')
            switch(target[0], None, pair=source+target)
            layout.unlink()
            layout.write_bytes((app/'datasets.conf').read_bytes())
        switch(target[0], target[0], pair=source+target)
    (d/'state/direct-v1-required').unlink()
    switch('cd-test', None, pair=old+new)
    print('PASS: exact pair, rollback and mandatory existing fence')
