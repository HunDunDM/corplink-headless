#!/usr/bin/env bash
# Check real HTTP forwarding through Privoxy with an echo origin on the host.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PRIVOXY_TEST_REPO_ROOT="$repo_root"
python3 - <<'PY'
import http.client
import http.server
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time

root = Path(os.environ['PRIVOXY_TEST_REPO_ROOT'])
origin_host = os.environ.get('PRIVOXY_TEST_ORIGIN', '127.0.0.1')
external_proxy = os.environ.get('PRIVOXY_TEST_PROXY')
report_only = os.environ.get('PRIVOXY_TEST_REPORT_ONLY') == '1'
blocked = ['Forwarded', 'X-Forwarded-For', 'X-Forwarded-Host',
           'X-Forwarded-Proto', 'X-Forwarded-Port', 'X-Forwarded-Server',
           'X-Forwarded-Custom', 'X-Real-IP', 'Via', 'Client-IP',
           'True-Client-IP', 'X-Client-IP', 'X-Cluster-Client-IP',
           'X-Proxy-ID', 'X-BlueCoat-Via', 'Proxy-Connection',
           'X-Forwarded-For-Note']
preserved = {'Authorization': 'Bearer synthetic-test-token',
             'Cookie': 'session=synthetic-test-cookie',
             'User-Agent': 'normal-client/1.0',
             'X-Business-Trace': 'trace-123',
             'X-Note': 'Forwarded: is text inside a normal header value'}

class Echo(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps(list(self.headers.items())).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass

server = http.server.ThreadingHTTPServer((origin_host, 0), Echo)
threading.Thread(target=server.serve_forever, daemon=True).start()
container = None
try:
    with tempfile.TemporaryDirectory(prefix='privoxy-header-test-') as tmp:
        if external_proxy:
            proxy_host, proxy_port = external_proxy.rsplit(':', 1)
            proxy_port = int(proxy_port)
        else:
            config_dir = Path(tmp) / 'config'
            base_image = os.environ.get('PRIVATE_TEST_BASE_IMAGE', 'overvenus/corplink:latest')
            fixture = subprocess.check_output(['docker', 'create', base_image], text=True).strip()
            try:
                subprocess.run(['docker', 'cp', f'{fixture}:/etc/privoxy', str(config_dir)], check=True)
            finally:
                subprocess.run(['docker', 'rm', fixture], check=True, stdout=subprocess.DEVNULL)
            previous_config = None
            for _ in range(2):
                subprocess.run(['sh', str(root / 'scripts/configure_privoxy.sh'), str(config_dir)], check=True)
                generated_config = (config_dir / 'config').read_text()
                if previous_config is not None:
                    assert generated_config == previous_config, 'Configuration changed on repeated application'
                previous_config = generated_config
            config = (config_dir / 'config').read_text()
            assert config.count('actionsfile proxy-privacy.action') == 1
            assert config.count('filterfile proxy-privacy.filter') == 1
            with socket.socket() as reservation:
                reservation.bind(('127.0.0.1', 0))
                proxy_port = reservation.getsockname()[1]
            proxy_host = '127.0.0.1'
            connection_directives = {'confdir', 'logdir', 'listen-address', 'forward', 'logfile'}
            rules = '\n'.join(line for line in config.splitlines()
                              if not line.split() or line.split()[0] not in connection_directives)
            (config_dir / 'verification.conf').write_text(
                f'confdir /test/config\nlogdir /tmp\n'
                f'listen-address 127.0.0.1:{proxy_port}\n'
                'forward / .\n' + rules + '\n')
            container = subprocess.check_output([
                'docker', 'run', '-d', '--network', 'host',
                '--mount', f'type=bind,src={tmp},dst=/test,readonly',
                '--entrypoint', '/usr/sbin/privoxy',
                os.environ.get('PRIVATE_TEST_BASE_IMAGE', 'overvenus/corplink:latest'),
                '--no-daemon', '/test/config/verification.conf'], text=True).strip()
            for attempt in range(100):
                try:
                    with socket.create_connection((proxy_host, proxy_port), timeout=.2):
                        break
                except OSError:
                    time.sleep(.05)
            else:
                raise RuntimeError('Disposable Privoxy failed to start')
        results = []
        for path in ('/headers', '/api/business'):
            conn = http.client.HTTPConnection(proxy_host, proxy_port, timeout=10)
            conn.putrequest('GET', f'http://{origin_host}:{server.server_port}{path}')
            for index, header in enumerate(blocked):
                conn.putheader(header.lower() if index % 2 else header, 'synthetic-proxy-marker')
            conn.putheader('x-FoRwArDeD-fOr', 'synthetic-duplicate')
            conn.putheader('fOrWaRdEd', 'for=192.0.2.23')
            for name, value in preserved.items():
                conn.putheader(name, value)
            conn.endheaders()
            response = conn.getresponse()
            body = response.read()
            assert response.status == 200, f'Unexpected HTTP status: {response.status}'
            headers = {name.lower(): value for name, value in json.loads(body)}
            found = sorted(set(headers) & {name.lower() for name in blocked})
            if not report_only:
                assert not found, f'Proxy identity headers reached origin: {found}'
                for name, value in preserved.items():
                    assert headers.get(name.lower()) == value, f'Normal header changed: {name}'
            results.append({'path': path, 'proxy_headers_received': found,
                            'normal_headers_preserved': all(headers.get(n.lower()) == v for n, v in preserved.items())})
            conn.close()
        print(json.dumps({'mode': 'live' if external_proxy else 'disposable', 'results': results}, indent=2))
finally:
    if container:
        subprocess.run(['docker', 'rm', '-f', container], check=True, stdout=subprocess.DEVNULL)
    server.shutdown()
    server.server_close()
PY
