#!/usr/bin/env python3
"""Opens every Mayhem page in headless Chromium with the real LuCI client code
and reports JavaScript errors.

    tests/luci/harness.py LUCI_SRC FIXTURE_DIR

LUCI_SRC     a checkout of github.com/openwrt/luci (modules/luci-base and
             themes/luci-theme-bootstrap are enough)
FIXTURE_DIR  prepared by tests/luci/run.sh: uci/ (mayhem, network, firewall),
             run/ (generated state), geo/, subs/

Requests to /ubus/ are answered by a small fake ubus: uci and network calls
from the fixture, luci.mayhem calls by the real rpcd plugin run with ucode.
Needs python3-playwright with Chromium.

For screenshots (SHOTS=DIR saves one per page):
  MAYHEM_LANG=ru  pages in Russian, from luci-app-mayhem/po/ru/mayhem.po
  MAYHEM_DARK=1   the dark variant of the bootstrap theme
  SHOTS_WIDTH, SHOTS_HEIGHT  the window size (1280x720)
  MAYHEM_DEMO=1   xray looks running: a fake metrics endpoint answers with
                  delays and growing traffic for the servers in run/nodes.json
"""

import http.server
import importlib.util
import json
import os
import random
import subprocess
import sys
import threading
import urllib.parse

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..'))
LUCI = os.path.abspath(sys.argv[1])
FIX = os.path.abspath(sys.argv[2])
UCODE = os.environ.get('UCODE', 'ucode')
UCODE_LIB = os.environ.get('UCODE_LIB')
PLUGIN = os.path.join(ROOT, 'luci-app-mayhem/root/usr/share/rpcd/ucode/luci.mayhem')

STATIC = [
    ('/luci-static/resources/', os.path.join(ROOT, 'luci-app-mayhem/htdocs/luci-static/resources')),
    ('/luci-static/resources/', os.path.join(LUCI, 'modules/luci-base/htdocs/luci-static/resources')),
    ('/luci-static/resources/', os.path.join(LUCI, 'themes/luci-theme-bootstrap/htdocs/luci-static/resources')),
    ('/luci-static/bootstrap/', os.path.join(LUCI, 'themes/luci-theme-bootstrap/htdocs/luci-static/bootstrap')),
]

# Methods the pages may call that would change the system: never run them.
SIDE_EFFECTS = {'action', 'system_install', 'data_update', 'awg_import', 'geo_import', 'set_log_level', 'sub_update', 'select_node',
                'set_ping_method', 'backup_import', 'reset_config', 'rename_section', 'rename_subscription', 'refresh_servers'}

calls = []
installs = []
imports = []
uci_writes = []
unknown = []
DEMO = bool(os.environ.get('MAYHEM_DEMO'))
METRICS_PORT = 12781
TRANSLATIONS = {}


def translations():
    lang = os.environ.get('MAYHEM_LANG')
    if not lang:
        return {}
    spec = importlib.util.spec_from_file_location('i18n', os.path.join(ROOT, 'tools/i18n.py'))
    i18n = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(i18n)
    po = i18n.read_po(os.path.join(ROOT, 'luci-app-mayhem/po', lang, 'mayhem.po'))
    return {k: v for k, v in po.items() if k and v}


def fake_netifd():
    """AmneziaWG is installed, but netifd started before it: awg0 runs as
    "none" and the Tunnels tab offers to restart the network."""
    shim = os.path.join(FIX, 'netifd-bin')
    proto = os.path.join(FIX, 'netifd-proto')
    os.makedirs(shim, exist_ok=True)
    os.makedirs(proto, exist_ok=True)
    open(os.path.join(proto, 'amneziawg.sh'), 'w').close()
    os.environ['MAYHEM_NETIFD_PROTO_DIR'] = proto
    os.environ['PATH'] = shim + ':' + os.environ['PATH']
    with open(os.path.join(shim, 'ubus'), 'w') as f:
        f.write('#!/bin/sh\n'
                'case "$2 $3" in\n'
                '"network get_proto_handlers") echo \'{"static":{},"dhcp":{},"wireguard":{}}\' ;;\n'
                '"network.interface dump") echo \'{"interface":[{"interface":"awg0","proto":"none","up":false}]}\' ;;\n'
                '*) exit 1 ;;\n'
                'esac\n')
    os.chmod(os.path.join(shim, 'ubus'), 0o755)


def start_demo():
    """xray seems to run: a pid, the active flag, and /debug/vars with numbers."""
    run = os.path.join(FIX, 'run')
    open(os.path.join(run, 'xray.pid'), 'w').write('%d\n' % os.getpid())
    open(os.path.join(run, 'active'), 'w').close()
    open(os.path.join(run, 'xray.version'), 'w').write('26.9.30\n')
    shim = os.path.join(FIX, 'demo-bin')
    os.makedirs(shim, exist_ok=True)
    with open(os.path.join(shim, 'pidof'), 'w') as f:
        f.write('#!/bin/sh\necho 1234\n')
    os.chmod(os.path.join(shim, 'pidof'), 0o755)
    os.environ['PATH'] = shim + ':' + os.environ['PATH']

    state = json.load(open(os.path.join(run, 'nodes.json')))
    tags = [n['tag'] for s in state.get('sections', {}).values() for n in s.get('nodes', [])]
    rnd = random.Random(7)
    delay = {t: rnd.choice([None, 48, 63, 95, 142, 210, 380]) for t in tags}
    total = {t: [rnd.randint(1, 900) << 20, rnd.randint(1, 9000) << 20] for t in tags}
    total['direct'] = [700 << 20, 21000 << 20]

    class Vars(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            for t in total:
                total[t][0] += rnd.randint(20, 200) << 10
                total[t][1] += rnd.randint(200, 3000) << 10
            body = json.dumps({
                'stats': {'outbound': {t: {'uplink': v[0], 'downlink': v[1]} for t, v in total.items()}},
                'observatory': {t: {'alive': d is not None, 'delay': d or 0} for t, d in delay.items()},
            }).encode()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    srv = http.server.ThreadingHTTPServer(('127.0.0.1', METRICS_PORT), Vars)
    threading.Thread(target=srv.serve_forever, daemon=True).start()


def ucode_env():
    env = dict(os.environ)
    env.update({
        'MAYHEM_UCI_DIR': os.path.join(FIX, 'uci'),
        # deltas of the plugin's own commits: /tmp/.uci may belong to root
        # after the netns test in CI
        'MAYHEM_UCI_SAVE_DIR': os.path.join(FIX, 'uci-save'),
        'MAYHEM_RUN_DIR': os.path.join(FIX, 'run'),
        'MAYHEM_GEO_DIR': os.path.join(FIX, 'geo'),
        'MAYHEM_LISTS_DIR': os.path.join(FIX, 'lists'),
        'MAYHEM_SUBS_DIR': os.path.join(FIX, 'subs'),
        'MAYHEM_LIB_DIR': os.path.join(ROOT, 'mayhem/files/usr/share/mayhem'),
    })
    return env


def ucode(script, *args):
    cmd = [UCODE, '-L', os.path.join(ROOT, 'mayhem/files/usr/share/ucode/*.uc')]
    if UCODE_LIB:
        cmd += ['-L', UCODE_LIB]
    out = subprocess.run(cmd + [script] + list(args), env=ucode_env(), capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip() or 'ucode failed')
    return json.loads(out.stdout)


# Set by a test to show the router as one without subscriptions, with one
# server of a subscription in the server list, or with a second subscription.
HIDE = {'subscription': False, 'one_server': False, 'two_subs': False, 'ks': None}


# Subscriptions added (and deleted again) in this session, as rpcd keeps the
# session's changes: a page that loads again after a save sees them.
STAGED = {}


def uci_get(config):
    values = ucode(os.path.join(os.path.dirname(__file__), 'uci_get.uc'), os.path.join(FIX, 'uci'), config)
    if config == 'mayhem':
        for name, sec in STAGED.items():
            values[name] = dict(sec, **{'.index': 1000 + len(values)})
    if config == 'mayhem' and HIDE['subscription']:
        values = {k: v for k, v in values.items() if v.get('.type') != 'subscription'}
        for v in values.values():
            v.pop('subscription', None)
    return values


NETWORK_DUMP = {'interface': [
    {'interface': 'lan', 'up': True, 'proto': 'static', 'device': 'br-lan', 'l3_device': 'br-lan'},
    {'interface': 'wan', 'up': True, 'proto': 'dhcp', 'device': 'eth1', 'l3_device': 'eth1'},
    {'interface': 'awg0', 'up': True, 'proto': 'amneziawg', 'device': 'awg0', 'l3_device': 'awg0'},
]}


def call(obj, method, args):
    calls.append('%s.%s' % (obj, method))

    if obj == 'luci.mayhem':
        # In the demo the checks through a server answer like a real one would.
        if DEMO and method == 'exit_info':
            return {'section': 'main', 'ip': '185.132.132.192', 'country_code': 'NL', 'country': 'Netherlands', 'city': 'Amsterdam'}
        if DEMO and method == 'probe':
            return {'ms': random.choice([48, 63, 95, 142])}
        # The latest releases come from GitHub: no network in tests.
        if method == 'components' and (args or {}).get('check'):
            return {'mayhem': '0.11.0', 'xray': '26.9.30', 'xray_latest': '26.9.30', 'mayhem_latest': '0.12.0'}
        if method == 'system_install':
            # rpcd turns down an argument of the wrong type (a click event)
            if not isinstance((args or {}).get('version', ''), str):
                return {'error': 'invalid argument: version'}
            installs.append((args or {}).get('what'))
        if method == 'awg_import':
            imports.append(args or {})
        if method in SIDE_EFFECTS:
            return {'started': True} if method in ('system_install', 'data_update') else {'ok': True}
        out = ucode(os.path.join(os.path.dirname(__file__), 'rpc.uc'), PLUGIN, method, json.dumps(args or {}))
        if method == 'dashboard' and HIDE['one_server']:
            for s in out.get('sections') or []:
                if s.get('name') == 'pool':
                    s['nodes'] = [n for n in s.get('nodes') or [] if n.get('source') not in (None, 'link', 'json', 'interface')][:1]
        if method == 'dashboard' and HIDE['ks']:
            # the kill switch on, Mayhem running, the main section's server
            # failed a check ('flaky') or its traffic waits for it ('waiting')
            out.update(killswitch=True, enabled=True, running=True, held=False)
            for x in out.get('sections') or []:
                if x.get('name') == 'pool':
                    x.update(reachable=False, down=False, waiting=HIDE['ks'] == 'waiting')
                if x.get('tunnel'):
                    x['tunnel']['state'] = 'up'
        if method == 'dashboard' and HIDE['two_subs']:
            first = next((x for x in out.get('subscriptions') or [] if x.get('enabled')), None)
            if first:
                out['subscriptions'].append(dict(first, name='othersub', nodes=0))
        return out

    if obj == 'uci':
        if method == 'get':
            return {'values': uci_get(args['config'])}
        if method in ('set', 'add', 'delete'):
            uci_writes.append((method, args))
        if method == 'add' and args.get('config') == 'mayhem' and args.get('type') == 'subscription' and args.get('name'):
            STAGED[args['name']] = dict(args.get('values') or {}, **{'.type': 'subscription', '.name': args['name'], '.anonymous': False})
        if method == 'delete' and args.get('config') == 'mayhem' and not args.get('option') and not args.get('options'):
            STAGED.pop(args.get('section'), None)
        if method == 'changes':
            return {'changes': {}}
        return {}

    if obj == 'session' and method == 'access':
        return {'access': True}
    if obj == 'luci' and method == 'getFeatures':
        return {}
    if obj == 'file' and method == 'list':
        return {'entries': []}
    if obj == 'network.interface' and method == 'dump':
        return NETWORK_DUMP
    if obj == 'network' and method == 'get_proto_handlers':
        return {'static': {}, 'dhcp': {}}
    if obj == 'luci-rpc' and method in ('getNetworkDevices', 'getWirelessDevices', 'getHostHints'):
        return {}
    if obj == 'luci-rpc' and method == 'getBoardJSON':
        return {}

    unknown.append('%s.%s' % (obj, method))
    return None


def page(view):
    env = {
        'media': '/luci-static/bootstrap', 'resource': '/luci-static/resources',
        'scriptname': '/cgi-bin/luci', 'pathinfo': '/admin/services/mayhem/' + view.split('/')[-1],
        'documentroot': '/www', 'requestpath': ['admin', 'services', 'mayhem', view.split('/')[-1]],
        'dispatchpath': ['admin', 'services', 'mayhem', view.split('/')[-1]], 'pollinterval': 5,
        'ubuspath': '/ubus/', 'sessionid': '0' * 32, 'token': '0' * 32,
        'nodespec': {'action': {'type': 'view', 'path': view}},
        'apply_rollback': 90, 'apply_holdoff': 4, 'apply_timeout': 5, 'apply_display': 1.5, 'rollback_token': None,
    }
    html = ('<!DOCTYPE html><html><head><meta charset="utf-8">'
            '<link rel="stylesheet" href="/luci-static/bootstrap/cascade.css">'
            # as the header of the theme: tables in a column on a phone
            '<link rel="stylesheet" media="only screen and (max-device-width: 854px)" href="/luci-static/bootstrap/mobile.css">'
            '<script src="/luci-static/resources/cbi.js"></script></head>'
            '<body><header><ul class="nav" id="topmenu"></ul><div id="indicators"></div></header>'
            '<div id="maincontent" class="container"><div id="view"><div class="spinning">Loading view…</div></div></div>'
            '<script src="/luci-static/resources/luci.js"></script>'
            '<script>L = new LuCI(%s);</script>'
            '<script>L.require("ui").then(function(ui) { ui.instantiateView("%s"); });</script>'
            '</body></html>') % (json.dumps(env), view)

    # Added after the % formatting: the translations contain "%d" and "%s".
    if os.environ.get('MAYHEM_DARK'):
        html = html.replace('<html>', '<html data-darkmode="true">', 1)
    if os.environ.get('MAYHEM_LANG'):
        html = html.replace('<html', '<html lang="%s"' % os.environ['MAYHEM_LANG'], 1)
    if TRANSLATIONS:
        script = '<script>(function(t){window.TR={};for(var k in t)TR[sfh(trimws(k))]=t[k];})(%s);</script>' % json.dumps(TRANSLATIONS)
        html = html.replace('</head>', script + '</head>', 1)
    return html


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def send(self, code, body, ctype):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path

        if path.startswith('/page/'):
            return self.send(200, page(path[6:]), 'text/html; charset=utf-8')

        if path.startswith('/cgi-bin/luci/admin/translations'):
            return self.send(200, '', 'application/javascript')

        for prefix, base in STATIC:
            if path.startswith(prefix):
                f = os.path.join(base, path[len(prefix):])
                if os.path.isfile(f):
                    ctype = 'application/javascript' if f.endswith('.js') else ('text/css' if f.endswith('.css') else 'application/octet-stream')
                    return self.send(200, open(f, 'rb').read(), ctype)

        self.send(404, 'not found', 'text/plain')

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        batch = req if isinstance(req, list) else [req]
        res = []

        for r in batch:
            if r.get('method') == 'list':
                res.append({'jsonrpc': '2.0', 'id': r.get('id'), 'result': {}})
                continue
            sid, obj, method, args = r['params']
            try:
                data = call(obj, method, args)
                result = [0, data] if data is not None else [3]
            except Exception as e:
                print('backend error in %s.%s: %s' % (obj, method, e))
                result = [9]
            res.append({'jsonrpc': '2.0', 'id': r.get('id'), 'result': result})

        self.send(200, json.dumps(res if isinstance(req, list) else res[0]), 'application/json')


def main():
    from playwright.sync_api import sync_playwright

    global TRANSLATIONS
    TRANSLATIONS = translations()

    fake_netifd()
    if DEMO:
        start_demo()

    srv = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = 'http://127.0.0.1:%d' % srv.server_address[1]
    failures = []

    with sync_playwright() as p:
        browser = p.chromium.launch(executable_path=os.environ.get('CHROMIUM') or None)

        def open_view(view, actions=None):
            ctx = browser.new_context(viewport={'width': int(os.environ.get('SHOTS_WIDTH', '1280')), 'height': int(os.environ.get('SHOTS_HEIGHT', '720'))})
            pg = ctx.new_page()
            errors = []
            pg.on('pageerror', lambda e: errors.append('page error: %s' % e))
            pg.on('console', lambda m: errors.append('console: %s' % m.text) if m.type == 'error' and 'Failed to load resource' not in m.text else None)
            pg.on('response', lambda r: errors.append('HTTP %d for %s' % (r.status, r.url)) if r.status >= 400 else None)
            # Pages other than the dashboard open in a window over it (#name).
            path, _sep, frag = view.partition('#')
            pg.goto('%s/page/%s%s' % (base, path, '#' + frag if frag else ''))
            pg.wait_for_selector('.mh-sheet-body .cbi-map' if frag else '#view .cbi-map', timeout=15000)
            pg.wait_for_timeout(500)
            for name, act in (actions or []):
                try:
                    act(pg)
                    pg.wait_for_timeout(700)
                except Exception as e:
                    errors.append('%s: %s' % (name, e))
                    try:
                        pg.reload()
                        pg.wait_for_selector(
                            '.mh-sheet-body .cbi-map' if frag else '#view .cbi-map',
                            timeout=15000)
                    except Exception as recovery:
                        errors.append('%s: recovery failed: %s' % (name, recovery))
                        break
            if os.environ.get('SHOTS'):
                pg.screenshot(path=os.path.join(os.environ['SHOTS'], view.replace('/', '_').replace('#', '_') + '.png'), full_page=True)
            # A server named like markup (from the subscription of the
            # fixture) must stay text on every page.
            if pg.evaluate('window.__mhxss') is not None:
                errors.append('the markup in a server name ran as HTML: window.__mhxss = %s' % pg.evaluate('window.__mhxss'))
            body = pg.inner_text('body')
            for marker in ('TypeError', 'ReferenceError', 'SyntaxError', 'is not defined', 'Unable to'):
                if marker in body:
                    errors.append('page text shows "%s"' % marker)
            ctx.close()
            return errors

        def shot(pg, name):
            if os.environ.get('SHOTS'):
                pg.wait_for_timeout(600)  # modals fade in
                pg.screenshot(path=os.path.join(os.environ['SHOTS'], name + '.png'), full_page=True)

        def close_modal(pg):
            # Shared by the menu/submenu scenarios: never inject a second
            # way to dismiss a dialog that already has a native button.
            labels = [TRANSLATIONS.get(k, k) for k in ('Back', 'Close', 'Cancel', 'Dismiss')]
            duplicate = pg.evaluate("""labels => {
                const modal = document.querySelector('#modal_overlay .modal');
                return !!(modal && modal.querySelector('.mh-modal-close') &&
                    Array.from(modal.querySelectorAll('button')).filter(b =>
                        labels.includes(b.textContent.trim()) || labels.includes(b.title)).length > 1);
            }""", labels)
            if duplicate:
                raise RuntimeError('injected Back duplicates a native dialog dismissal button')
            pg.evaluate('L.ui.hideModal()')
            pg.wait_for_timeout(300)

        def open_modals(pg, scope=''):
            # edit every section of the grid and close the modal again
            btns = pg.query_selector_all(scope + ' .cbi-section-table-row .cbi-button-edit')
            if not btns:
                raise RuntimeError('no rows to edit')
            for btn in btns:
                btn.click()
                pg.wait_for_selector('.modal', timeout=5000)
                pg.wait_for_timeout(300)
                close_modal(pg)

        def section_text(pg):
            # own domains and addresses as text: added lines go to the
            # domain and ip lists, geo categories stay where they were
            # dialogs closed with hideModal leave the grid's stack behind: start clean
            pg.reload()
            pg.wait_for_selector('.mh-sheet-body .cbi-map', timeout=15000)
            pg.wait_for_timeout(500)
            pg.query_selector_all('#mh-settings-routing .cbi-section-table-row .cbi-button-edit')[0].click()
            pg.wait_for_selector('.modal [data-name="_text"] textarea', timeout=5000)
            area = pg.query_selector('.modal [data-name="_text"] textarea')
            if not area or 'youtube.test' not in area.input_value():
                raise RuntimeError('own domains are not shown as text')
            shot(pg, 'section_modal')
            js = pg.query_selector('.modal [data-name="outbound_json"]')
            if js and js.is_visible():
                raise RuntimeError('the outbound JSON field is shown for a section with keys')
            # a section without servers of its own uses the server list
            if pg.eval_on_selector('.modal select[id$=".servers"]', 'e => e.value') != 'pool':
                raise RuntimeError('the main section does not use the server list')
            keys = pg.query_selector('.modal [data-name="_links"]')
            if keys and keys.is_visible():
                raise RuntimeError('server keys are shown for a section that uses the server list')
            area.fill(area.input_value() + '\nexample.org # comment')
            pg.fill('.modal [data-name="_text_ip"] textarea', '91.108.4.0/22')
            # the dialog's Save already sends the changes to the router
            n = len(uci_writes)
            pg.click('.modal .cbi-button-positive')
            pg.wait_for_timeout(1500)
            got = {}
            for method, args in uci_writes[n:]:
                if method == 'set' and args.get('section') == 'main':
                    got.update(args.get('values', {}))
            if got.get('domain') != ['geosite:youtube', 'youtube.test', 'example.org'] or got.get('ip') != ['geoip:telegram', '91.108.4.0/22']:
                raise RuntimeError('text rules were saved as %s' % got)

        def section_who_dns(pg):
            # devices of a section and its own DNS servers: empty means the
            # whole network and the global DNS; both saved with the dialog
            pg.reload()
            pg.wait_for_selector('.mh-sheet-body .cbi-map', timeout=15000)
            pg.wait_for_timeout(500)
            pg.query_selector_all('#mh-settings-routing .cbi-section-table-row .cbi-button-edit')[0].click()
            pg.wait_for_selector('.modal [data-name="devices"]', state='visible', timeout=5000)
            shot(pg, 'section_who_dns_empty')
            pg.evaluate("""() => {
                const q = (n) => L.dom.findClassInstance(document.querySelector('.modal [data-name="' + n + '"] .cbi-dynlist'));
                q('devices').setValue(['aa:bb:cc:dd:ee:01', '192.168.1.50']);
                q('dns').setValue(['quad9', '9.9.9.10']);
            }""")
            pg.select_option('.modal select[id$="._dns_type"]', 'tcp')
            pg.wait_for_timeout(300)
            pg.locator('.modal [data-name="dns"]').scroll_into_view_if_needed()
            shot(pg, 'section_who_dns')
            n = len(uci_writes)
            pg.click('.modal .cbi-button-positive')
            pg.wait_for_timeout(1500)
            got = {}
            for method, args in uci_writes[n:]:
                if method == 'set' and args.get('section') == 'main':
                    got.update(args.get('values', {}))
            if got.get('devices') != ['aa:bb:cc:dd:ee:01', '192.168.1.50'] or got.get('dns') != ['tcp://9.9.9.9', 'tcp://9.9.9.10']:
                raise RuntimeError('devices and section DNS were saved as %s' % got)
            # a direct section has bypass ports
            for i in range(len(pg.query_selector_all('#mh-settings-routing .cbi-section-table-row .cbi-button-edit'))):
                pg.query_selector_all('#mh-settings-routing .cbi-section-table-row .cbi-button-edit')[i].click()
                pg.wait_for_selector('.modal select[id$=".type"]', timeout=5000)
                if pg.eval_on_selector('.modal select[id$=".type"]', 'e => e.value') == 'exclusion':
                    if not pg.is_visible('.modal [data-name="ports"]'):
                        raise RuntimeError('no bypass ports in a direct section')
                    shot(pg, 'section_ports')
                    close_modal(pg)
                    break
                close_modal(pg)

        def main_section(pg):
            # the main section is chosen on the dashboard, not here; the switch
            # for the rest of the traffic names the active server
            if pg.query_selector('select[id$=".default_section"]'):
                raise RuntimeError('the main section is still chosen on the Routing page')
            if 'DE' not in pg.inner_text('[data-name="mode"]'):
                raise RuntimeError('the active server is not shown at the rest of the traffic')

        def type_tunnel(pg):
            # switch the first section to a tunnel to render its options
            pg.query_selector_all('#mh-settings-routing .cbi-section-table-row .cbi-button-edit')[0].click()
            pg.wait_for_selector('.modal', timeout=5000)
            pg.select_option('.modal select[id$=".type"]', 'interface')
            pg.wait_for_timeout(300)
            if not pg.query_selector('.modal [data-name="route_mode"]'):
                raise RuntimeError('tunnel options did not appear')
            shot(pg, 'sections_tunnel')
            close_modal(pg)

        def add_vpn_key(pg):
            # A vpn:// key on the Add server tab becomes a tunnel, named after
            # the key, with a message under the field (not a hang).
            key = open(os.path.join(ROOT, 'tests/awg/key.txt')).read().strip()
            pg.click('#mh-servers-tab-geo')
            pg.wait_for_timeout(300)
            n = len(imports)
            pg.fill('div[data-tab="geo"] textarea', key)
            pg.click('.mh-sheet-foot .cbi-button-apply')
            pg.wait_for_timeout(1500)
            got = imports[n:]
            if not got or '[Interface]' not in (got[0].get('conf') or '') or got[0].get('label') != 'Test':
                raise RuntimeError('a vpn:// key is not imported as a tunnel: %s' % got)
            shot(pg, 'servers_add_vpn')

        def import_modal(pg):
            pg.click('#mh-servers-tab-device')
            pg.wait_for_timeout(300)
            shot(pg, 'servers_tunnels')
            text = pg.inner_text('.mh-sheet-body div[data-tab="device"]')
            if 'awg0' not in text or 'AmneziaWG' not in text:
                raise RuntimeError('awg0 running as "none" is not listed as an AmneziaWG tunnel')
            # installations live on the components page now
            if pg.locator('.mh-sheet-body div[data-tab="device"] button', has_text=TRANSLATIONS.get('Restart the network', 'Restart the network')).count():
                raise RuntimeError('the tunnels tab still offers to restart the network')
            if not pg.locator('.mh-sheet-body div[data-tab="device"] input[placeholder="awg0"]').count():
                raise RuntimeError('no field for the name of the tunnel')
            pg.click('.mh-sheet-body div[data-tab="device"] .mh-actions button[title]')
            pg.wait_for_selector('.modal input[maxlength="15"]', timeout=5000)
            shot(pg, 'servers_tunnel_rename')
            close_modal(pg)
            pg.click('.mh-sheet-body [data-tab="device"] .cbi-button-add')
            pg.wait_for_selector('.modal textarea', timeout=5000)
            shot(pg, 'sections_import')
            close_modal(pg)
            # the tunnel's dialog: its .conf
            edit = pg.locator('.mh-sheet-body div[data-tab="device"] button:has-text("Edit"), .mh-sheet-body div[data-tab="device"] button:has-text("Изменить")')
            if edit.count():
                edit.first.click()
                pg.wait_for_selector('.modal textarea', timeout=5000)
                shot(pg, 'tunnel_edit')
                close_modal(pg)

        def diag_window(pg):
            # the dashboard's button under Settings opens the diagnostics
            if pg.locator('.mh-settings-tabs #mh-settings-tab-diagnostics').count():
                raise RuntimeError('the diagnostics are still a tab of the settings')
            pg.click('#mayhem-body .mh-diagbtn')
            pg.wait_for_selector('.modal .mh-drow', timeout=5000)

        def diag_back(pg):
            # Back of a dialog opened from the diagnostics goes back to them
            pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Back', 'Back'), exact=True).click()
            pg.wait_for_selector('.modal .mh-drow', timeout=5000)

        def diag_close(pg):
            pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Back', 'Back'), exact=True).click()
            pg.wait_for_function("!document.body.classList.contains('modal-overlay-active')")

        # The diagnostics, its logs and its report: the size of the server
        # list (Add connection): 1100 x 720 at most, 24px from the top.
        def diag_size(pg, what):
            pg.wait_for_timeout(300)
            got = pg.evaluate("""() => { const r = document.querySelector('#modal_overlay > .modal').getBoundingClientRect();
                return { w: Math.round(r.width), h: Math.round(r.height), top: Math.round(r.top), W: innerWidth, H: innerHeight }; }""")
            if got['W'] > 600 and (abs(got['w'] - min(1100, got['W'] - 32)) > 2 or got['h'] > min(720, got['H'] - 48) + 1 or abs(got['top'] - 24) > 2):
                raise RuntimeError('%s is not the size of the server list: %s' % (what, got))

        def run_diag(pg):
            diag_window(pg)
            pg.wait_for_function("!document.querySelector('.modal .mh-busy')", timeout=90000)
            if not pg.query_selector('.modal .mh-drow-items .mh-item'):
                raise RuntimeError('no check results')
            if TRANSLATIONS:
                # the router's English is translated: no check of the
                # fixture is left in English
                english = ['Routing', 'Other proxy clients', 'Configuration', 'Version', 'Memory', 'Ports', 'Policy routing',
                    'Queries through xray', 'Clock', 'traffic is redirected to xray', 'xray is not running', 'none running',
                    'no errors or warnings', 'installed', 'no Mayhem table', 'no rule', 'running', 'not running', 'set', 'no answer']
                left = pg.eval_on_selector_all('.modal .mh-item > b, .modal .mh-item > div',
                    '(es, words) => es.map(e => e.textContent.trim()).filter(t => words.includes(t))', english)
                if left:
                    raise RuntimeError('diagnostics not translated: %s' % left)
            tunnels = pg.locator('.modal [data-group="tunnels"]')
            if tunnels.count() != 1 or 'awg0' not in tunnels.inner_text() or not tunnels.locator('.mh-item').count():
                raise RuntimeError('configured tunnel has no diagnostic details')
            checks = call('luci.mayhem', 'diagnose', {'part': 'local'}).get('checks', [])
            if any(x.get('name') == 'DNS policy' for x in checks):
                raise RuntimeError('removed DNS Policy diagnostic is still present')
            if pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Logs', 'Logs'), exact=True).count() != 1:
                raise RuntimeError('Logs button is missing from Diagnostics')
            shot(pg, 'dashboard_diag')
            diag_size(pg, 'the diagnostics')
            pg.click('.modal button:has-text("%s")' % TRANSLATIONS.get('Copy report', 'Copy report'))
            pg.wait_for_selector('.modal textarea', timeout=5000)
            diag_size(pg, 'the report')
            diag_back(pg)
            diag_close(pg)

        def logs_dialog(pg):
            diag_window(pg)
            button = pg.locator('.modal').get_by_role(
                'button', name=TRANSLATIONS.get('Logs', 'Logs'), exact=True)

            button.click()
            pg.wait_for_selector('.modal .mh-log', timeout=5000)
            diag_size(pg, 'the logs')
            pg.wait_for_function(
                "!document.querySelector('.modal .mh-log').textContent.includes(%s)"
                % json.dumps(TRANSLATIONS.get('Loading…', 'Loading…')),
                timeout=10000)

            if pg.locator('.modal select').count() != 3:
                raise RuntimeError('logs must have exactly three filters')
            if pg.locator('.modal option[value="none"]').count():
                raise RuntimeError('Xray recording level mixed with display filter')

            def severity_request(req):
                if req.method != 'POST' or '/ubus/' not in req.url:
                    return False
                body = req.post_data_json
                batch = body if isinstance(body, list) else [body]
                return any(
                    r.get('method') == 'call'
                    and len(r.get('params', [])) > 3
                    and r['params'][2] == 'logs'
                    and r['params'][3].get('level') == 'warning'
                    for r in batch)

            n = len(calls)
            with pg.expect_request(severity_request, timeout=10000):
                pg.select_option('.modal .mh-log-tools label select', 'warning')

            if 'luci.mayhem.set_log_level' in calls[n:]:
                raise RuntimeError('display filter changed Xray logging')

            shot(pg, 'dashboard_logs')
            back = lambda: pg.locator('.modal').get_by_role(
                'button', name=TRANSLATIONS.get('Back', 'Back'), exact=True)

            diag_back(pg)

            with pg.expect_request(severity_request, timeout=10000):
                button.click()
            pg.wait_for_selector('.modal .mh-log', timeout=5000)

            if pg.input_value('.modal .mh-log-tools label select') != 'warning':
                raise RuntimeError('saved log filter was not restored')

            diag_back(pg)
            diag_close(pg)

        def backup_modal(pg):
            # the backup is in the settings, next to the reset
            pg.click('[data-name="_backup"] button')
            pg.wait_for_selector('.modal .mh-backup', timeout=5000)
            pg.wait_for_timeout(300)
            shot(pg, 'dashboard_backup')
            close_modal(pg)

        def servers_tabs(pg):
            # tabs like those of Settings: a button with an icon each, LuCI's menu hidden
            names = ['geo', 'subscription', 'device']
            ids = pg.eval_on_selector_all('.mh-sheet-body .mh-settings-tabs [role="tab"]', 'es => es.map(e => e.id)')
            if ids != ['mh-servers-tab-' + x for x in names]:
                raise RuntimeError('tabs of the server pages: %s' % ids)
            if pg.locator('.mh-sheet-body .mh-settings-tabs svg.mh-icon').count() != len(names):
                raise RuntimeError('a tab of the server pages has no icon')
            if pg.eval_on_selector('.mh-sheet-body .cbi-map > .cbi-tabmenu', 'e => e.offsetParent !== null'):
                raise RuntimeError('the menu of LuCI is still shown')
            # the window takes the widest tab and its height up to a limit
            for x in names:
                pg.click('#mh-servers-tab-' + x)
                pg.wait_for_timeout(300)
                box = pg.eval_on_selector('.mh-sheet', 'e => { const b = e.querySelector(".mh-sheet-body"); return { side: b.scrollWidth - b.clientWidth, h: e.getBoundingClientRect().height }; }')
                if box['side'] > 1 or box['h'] > 721:
                    raise RuntimeError('the window does not fit the tab %s: %s' % (x, box))
            pg.click('#mh-servers-tab-geo')
            pg.wait_for_timeout(300)
            if not pg.query_selector('[data-tab="geo"] .mh-keys'):
                raise RuntimeError('no table of servers added by key')
            shot(pg, 'servers_add')
            # a key into a new section: checked by the backend, then saved
            pg.fill('[data-tab="geo"] textarea', 'ss://YWVzLTI1Ni1nY206cHc@1.2.3.6:8388#FI 3')
            if pg.query_selector('[data-tab="geo"] select'):
                raise RuntimeError('keys are added to a section, not to the server list')
            # applying needs the router: only note that it was asked for
            pg.evaluate('L.ui.changes.apply = function() { window.mhApplied = true; return Promise.resolve(); }')
            n = len(calls)
            w = len(uci_writes)
            pg.click('.mh-sheet-foot .cbi-button-apply')
            pg.wait_for_timeout(1500)
            if 'luci.mayhem.parse_link' not in calls[n:] or not pg.evaluate('window.mhApplied === true'):
                raise RuntimeError('adding a key did not save and apply it: %s' % calls[n:])
            links = [a.get('values', {}).get('link') for m, a in uci_writes[w:] if m == 'set' and a.get('section') == 'pool']
            if not links or not any('1.2.3.6' in ' '.join(x or []) for x in links):
                raise RuntimeError('the key did not go into the server list: %s' % uci_writes[w:])
            pg.click('#mh-servers-tab-subscription')
            pg.wait_for_timeout(300)
            shot(pg, 'servers_subscriptions')
            open_modals(pg, '[data-tab="subscription"]')
            # a saved subscription is renamed with its pencil, not in its window
            pg.query_selector_all('[data-tab="subscription"] .cbi-section-table-row .cbi-button-edit')[0].click()
            pg.wait_for_selector('.modal', timeout=5000)
            if pg.query_selector('.modal [data-name="_name"] input'):
                raise RuntimeError('a saved subscription offers a name in its window')
            close_modal(pg)
            # a new one: its window has the name, which can be changed
            pg.fill('.cbi-section-create-name', 'https://sub.example.org/abc')
            pg.click('.cbi-section-create .cbi-button-add')
            pg.wait_for_selector('.modal [data-name="_name"] input', timeout=5000)
            name = pg.query_selector('.modal [data-name="_name"] input')
            if not name.input_value().startswith('sub_'):
                raise RuntimeError('a new subscription has no name to edit: %r' % name.input_value())
            name.fill('mysub2')
            w = len(uci_writes)
            pg.click('.modal .cbi-button-positive')
            pg.wait_for_timeout(1500)
            added = [a for m, a in uci_writes[w:] if m == 'add' and a.get('type') == 'subscription']
            gone = [a for m, a in uci_writes[w:] if m == 'delete' and str(a.get('section', '')).startswith('sub_')]
            if not any(a.get('name') == 'mysub2' and 'sub.example.org' in str(a.get('values', {}).get('url')) for a in added):
                raise RuntimeError('the name typed for a new subscription was not taken: %s' % uci_writes[w:])
            if any(str(a.get('name', '')).startswith('sub_') for a in added) and not gone:
                raise RuntimeError('the subscription stays under its old name too: %s' % uci_writes[w:])
            if pg.query_selector('[data-name="mux"]'):
                raise RuntimeError('multiplexing is still in the server list')

        def geo_tab(pg):
            pg.click('#mh-settings-tab-geo')
            pg.wait_for_selector('#mh-settings-geo .cbi-map', timeout=15000)
            pg.wait_for_timeout(300)
            shot(pg, 'routing_geo')
            open_modals(pg, '#mh-settings-geo')
            pg.click('#mh-settings-tab-routing')

        def dns_tab(pg):
            pg.click('#mh-settings-tab-dns')
            pg.wait_for_selector('#mh-settings-dns [data-name="remote"]', state='visible', timeout=5000)
            shot(pg, 'routing_dns')
            # the domestic DNS has no protocol to choose: plain UDP, the
            # resolvers in the order of the list, the one dragged up first
            if pg.query_selector('#mh-settings-dns select[id$="._domestic_type"]'):
                raise RuntimeError('the domestic DNS still offers a protocol')
            dyn = '#mh-settings-dns [data-name="domestic"] .cbi-dynlist'
            pg.evaluate("""(sel) => L.dom.findClassInstance(document.querySelector(sel)).setValue(['google', 'quad9'])""", dyn)
            items = dyn + ' > .item'
            if len(pg.query_selector_all(items)) != 2:
                raise RuntimeError('domestic DNS list does not show two servers')
            pg.drag_and_drop(items + ':nth-child(2)', items + ':nth-child(1)')
            order = pg.eval_on_selector_all(items + ' > input[type="hidden"]', 'l => l.map((i) => i.value)')
            if order != ['quad9', 'google']:
                raise RuntimeError('dragging did not move the server: %s' % order)
            shot(pg, 'routing_dns_order')
            # a resolver that only answers over DoH, and a name instead of an
            # address, stop the save
            check = """([sel, v]) => {
                const w = L.dom.findClassInstance(document.querySelector(sel));
                w.setValue(v);
                const map = L.dom.findClassInstance(document.querySelector(sel).closest('.cbi-map'));
                const o = map.lookupOption('domestic', 'dns')[0];
                return o.isValid('dns') ? null : o.getValidationError('dns');
            }"""
            err = pg.evaluate(check, [dyn, ['quad9', 'comss']])
            if not err or 'DoH' not in err:
                raise RuntimeError('a DoH-only server as domestic DNS is not an error: %s' % err)
            # in the words of the page (MAYHEM_LANG=ru: in Russian)
            UDP_ONLY = 'The domestic DNS is plain UDP: enter an IP address, or choose a provider that has one'
            err = pg.evaluate(check, [dyn, ['quad9', 'dns.example.com']])
            if not err or err != TRANSLATIONS.get(UDP_ONLY, UDP_ONLY):
                raise RuntimeError('a name as domestic DNS is not an error: %s' % err)
            pg.evaluate("""([sel, v]) => L.dom.findClassInstance(document.querySelector(sel)).setValue(v)""", [dyn, ['quad9', 'google']])
            n = len(uci_writes)
            pg.click('.mh-sheet-foot .cbi-button-save')
            pg.wait_for_timeout(1000)
            got = [a.get('values', {}).get('domestic') for m, a in uci_writes[n:] if m == 'set' and a.get('section') == 'dns']
            if ['9.9.9.9', '8.8.8.8'] not in got:
                raise RuntimeError('domestic DNS saved as %s' % uci_writes[n:])
            pg.click('#mh-settings-tab-routing')

        def upload_modal(pg):
            pg.click('#mh-settings-tab-geo')
            pg.wait_for_selector('#mh-settings-geo .cbi-map', timeout=15000)
            pg.click('#mh-settings-geo [data-name="_upload_geo"] button')
            pg.wait_for_selector('.modal input', timeout=5000)
            close_modal(pg)
            pg.click('#mh-settings-tab-routing')

        def components_page(pg):
            pg.wait_for_timeout(1500)
            if not pg.query_selector('.mh-sheet table') or not pg.query_selector('[data-name="auto_update"]'):
                raise RuntimeError('no component table or automatic update')
            shot(pg, 'components')
            text = pg.inner_text('.mh-sheet table')
            if 'obfuscator' in text.lower() or 'WireGuard' in text:
                raise RuntimeError('removed components are still offered: %s' % text)
            # Rule lists are the sections' remote lists: the fixture has one
            # (its row, a button to update it); with none there is no row;
            # a list that failed says so.
            lists_name = TRANSLATIONS.get('Rule lists', 'Rule lists')
            rows = pg.evaluate("""(name) => L.require('mayhem.page.components').then((p) => {
                const row = (geo) => {
                    const t = Array.from(p.renderComponents({}, geo).querySelectorAll('tr'))
                        .filter((r) => r.textContent.startsWith(name))[0];
                    return t ? { text: t.textContent, buttons: t.querySelectorAll('button').length } : null;
                };
                return {
                    none: row({ lists: [] }),
                    failed: row({ lists: [ { url: 'http://a.test/l.lst', updated: 1790000000 },
                        { url: 'http://b.test/l.lst', error: 'HTTP 404' } ] })
                };
            })""", lists_name)
            listed = pg.locator('.mh-sheet table tr', has_text=lists_name)
            if listed.count() != 1 or listed.locator('button').count() != 1:
                raise RuntimeError('the rule lists of the sections have no row with a button to update them')
            if rows['none'] is not None:
                raise RuntimeError('without remote lists the row of rule lists is still there: %s' % rows['none'])
            if not rows['failed'] or TRANSLATIONS.get('Download failed: %d of %d', 'Download failed: %d of %d').replace('%d', '1', 1).replace('%d', '2', 1) not in rows['failed']['text']:
                raise RuntimeError('a list that failed to download is not told: %s' % rows['failed'])

        def settings_tabs(pg):
            ids = pg.eval_on_selector_all('.mh-settings-tabs [role="tab"]', 'es => es.map(e => e.id)')
            expected = ['routing', 'dns', 'geo', 'mux', 'components', 'main']
            if ids != ['mh-settings-tab-' + name for name in expected]:
                raise RuntimeError('settings tabs have the wrong order: %s' % ids)
            rows = pg.eval_on_selector_all('.mh-settings-tabs [role="tab"]',
                'es => es.map(e => Math.round(e.getBoundingClientRect().top))')
            if len(set(rows)) != 1:
                raise RuntimeError('settings tabs are not in one row: %s' % rows)
            if pg.locator('#mh-settings-routing').get_by_role(
                    'button', name=TRANSLATIONS.get(
                        'Download the category list', 'Download the category list'),
                    exact=True).count():
                raise RuntimeError('obsolete Geo download banner in Routing')
            if pg.locator('#mh-settings-routing .cbi-tabmenu').count():
                raise RuntimeError('routing still has nested tabs')
            if pg.locator('#mh-settings-routing [data-name="remote"], #mh-settings-routing [data-name="_sources"]').count():
                raise RuntimeError('DNS or geo data are still inside routing')
            if pg.get_by_role('button', name=TRANSLATIONS.get('Back', 'Back'), exact=True).count():
                raise RuntimeError('settings still have a Back button')
            if pg.locator('.mh-settings-tabs svg.mh-icon').count() != len(expected):
                raise RuntimeError('a settings tab has no icon')
            layout = pg.evaluate("""() => {
                const dialog = document.querySelector('.mh-sheet--settings');
                const tabs = Array.from(document.querySelectorAll(
                    '.mh-settings-tabrow [role=tab]'));
                const first = tabs[0].getBoundingClientRect();
                const last = tabs[tabs.length - 1].getBoundingClientRect();
                // as wide as the server list (1100px), wider for a longer row of tabs
                const width = Math.max(Math.ceil(last.right - first.left + 34), 1100);
                return {
                    actual: dialog.getBoundingClientRect().width,
                    expected: Math.min(width, innerWidth - 32),
                    fitted: dialog.style.getPropertyValue('--mh-settings-fit'),
                    viewport: innerWidth
                };
            }""")
            if layout['viewport'] > 600 and (
                not layout['fitted'] or
                abs(layout['actual'] - layout['expected']) > 3
            ):
                raise RuntimeError('settings width mismatch: %s' % layout)

            for tab in ('routing', 'dns', 'geo'):
                pg.click('#mh-settings-tab-' + tab)
                pg.wait_for_selector(
                    '#mh-settings-%s .cbi-map' % tab, timeout=15000)
                titles = pg.locator(
                    '#mh-settings-%s .cbi-map > .cbi-section > '
                    '.cbi-section-title' % tab)
                if any(titles.nth(i).is_visible()
                       for i in range(titles.count())):
                    raise RuntimeError('duplicate heading: ' + tab)

            # Choosing a tab moves no other one: the chosen tab's bold label
            # took more room, the row moved, and in a window as wide as the
            # row (or a narrower one) the last tab went onto a second line
            # and everything under the row jumped down.
            def tab_boxes():
                return pg.eval_on_selector_all('.mh-settings-tabs [role="tab"]', """es => es.map(e => {
                    const r = e.getBoundingClientRect();
                    return [Math.round(r.left), Math.round(r.top), Math.round(r.width)];
                }).concat([Math.round(document.querySelector('.mh-settings-tabs').getBoundingClientRect().height)])""")
            size = pg.viewport_size
            try:
                for width in (size['width'], 1000, 860, 700):
                    pg.set_viewport_size({'width': width, 'height': size['height']})
                    pg.click('#mh-settings-tab-routing')
                    pg.wait_for_timeout(200)
                    first = tab_boxes()
                    for tab in expected[1:] + expected[::-1]:
                        pg.click('#mh-settings-tab-' + tab)
                        pg.wait_for_timeout(150)
                        got = tab_boxes()
                        if got != first:
                            raise RuntimeError('at %d px choosing the settings tab %s moves the tabs: %s, before %s' % (width, tab, got, first))
            finally:
                pg.set_viewport_size(size)
                pg.wait_for_timeout(300)

            # No tab of the settings is wider than its window (a scroll bar
            # sideways: the geo sources with long URLs), on a phone neither
            # (the screen is as wide, mobile.css applies): there the tabs are
            # one line that scrolls by itself.
            def sideways(tab):
                pg.click('#mh-settings-tab-' + tab)
                pg.wait_for_function("""t => { const p = document.querySelector('#mh-settings-' + t);
                    return p && !p.hidden && !p.querySelector('.spinning'); }""", arg=tab, timeout=15000)
                pg.wait_for_timeout(300)
                return pg.eval_on_selector('.mh-sheet--settings .mh-sheet-body', """b => {
                    const r = b.getBoundingClientRect().right;
                    const out = Array.from(b.querySelectorAll('*')).filter(e => e.offsetParent !== null &&
                        e.getBoundingClientRect().right > r + 1);
                    return { side: b.scrollWidth - b.clientWidth, out: out.slice(-6).map(e => e.tagName.toLowerCase() +
                        (typeof e.className === 'string' && e.className.trim() ? '.' + e.className.trim().split(/\\s+/).join('.') : '') +
                        ' +' + Math.round(e.getBoundingClientRect().right - r)) };
                }""")
            for tab in expected:
                got = sideways(tab)
                if got['side'] > 1:
                    raise RuntimeError('settings tab %s is wider than its window: %s' % (tab, got))
            try:
                for width in (375, 320):
                    pg.set_viewport_size({'width': width, 'height': size['height']})
                    for tab in expected:
                        got = sideways(tab)
                        if got['side'] > 1:
                            raise RuntimeError('at %d px settings tab %s is wider than the screen: %s' % (width, tab, got))
                        if pg.evaluate('document.documentElement.scrollWidth - document.documentElement.clientWidth') > 1:
                            raise RuntimeError('at %d px with the settings tab %s the page scrolls sideways' % (width, tab))
                        bar = pg.eval_on_selector('.mh-settings-tabs', 'b => [b.getBoundingClientRect().height, b.querySelector("[aria-selected=true]").getBoundingClientRect().right - b.getBoundingClientRect().right]')
                        if bar[0] > 50 or bar[1] > 1:
                            raise RuntimeError('at %d px the tabs of the settings are not one line with the chosen one in view: %s' % (width, bar))
            finally:
                pg.set_viewport_size(size)
                pg.wait_for_timeout(300)

            pg.click('#mh-settings-tab-routing')

            spacing = pg.eval_on_selector_all('.mh-settings-tabrow', """rows => rows.map(row => {
                const buttons = Array.from(row.querySelectorAll('[role=tab]'));
                return { gaps: buttons.slice(1).map((b, i) =>
                        b.getBoundingClientRect().left - buttons[i].getBoundingClientRect().right),
                    extra: buttons.map(b => {
                        const icon = b.querySelector('svg').getBoundingClientRect();
                        const text = b.querySelector('span').getBoundingClientRect();
                        return b.getBoundingClientRect().width - icon.width - text.width;
                    }) };
            })""")
            if any(any(abs(gap - 4) > 1 for gap in row['gaps']) or any(extra > 28 for extra in row['extra']) for row in spacing):
                raise RuntimeError('settings tabs have excess empty space: %s' % spacing)
            pg.click('#mh-settings-tab-main')
            pg.wait_for_selector('#mh-settings-main [data-name="memlimit"] input', timeout=10000)
            mem = '#mh-settings-main [data-name="memlimit"] input'
            if pg.locator('#mh-settings-main [data-name="log_level"]').count():
                raise RuntimeError('general settings still contain a logging-level field')
            original = pg.input_value(mem)
            pg.fill(mem, '128')
            pg.click('#mh-settings-tab-mux')
            pg.wait_for_selector('#mh-settings-mux [data-name="mux"]', timeout=10000)
            pg.click('#mh-settings-tab-routing')
            pg.wait_for_selector('#mh-settings-routing .cbi-map', timeout=15000)
            pg.click('#mh-settings-routing .cbi-button-edit >> nth=0')
            pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Dismiss', 'Dismiss'), exact=True).wait_for(state='visible', timeout=5000)
            if pg.locator('.modal .mh-modal-close').count():
                raise RuntimeError('an extra Back button duplicates form dismissal')
            pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Dismiss', 'Dismiss'), exact=True).click()
            pg.wait_for_function("!document.body.classList.contains('modal-overlay-active')")
            pg.wait_for_selector('#mh-settings-routing', state='visible')
            pg.click('#mh-settings-tab-main')
            if pg.input_value(mem) != '128':
                raise RuntimeError('switching settings tabs lost an unsaved value')
            pg.fill(mem, original)
            pg.click('[data-name="_reset"] button')
            pg.wait_for_selector('.modal input[type="checkbox"]', timeout=5000)
            shot(pg, 'settings_reset')
            if pg.locator('.modal .mh-modal-close').count():
                raise RuntimeError('an extra Back button duplicates Cancel')
            pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Cancel', 'Cancel'), exact=True).click()
            pg.wait_for_function("!document.body.classList.contains('modal-overlay-active')")

        def dashboard_buttons(pg):
            if not pg.query_selector('#mayhem-body .mh-tile'):
                raise RuntimeError('no servers on the dashboard')
            # the URL test asks for the kept-alive connections when the page opens
            if pg.evaluate("document.querySelector('#mayhem-body .mh-list .mh-ghead .mh-ping select').value") == 'url' and 'luci.mayhem.warm' not in calls:
                raise RuntimeError('the dashboard did not ask for the kept-alive URL test: %s' % calls)
            # like Happ: servers by link in one box, every subscription in its own
            titles = pg.eval_on_selector_all('#mayhem-body .mh-section .mh-ghead > .mh-title', 'es => es.map(e => e.textContent)')
            if not any(x in ('Server list', 'Список серверов') for x in titles) or len(titles) < 2:
                raise RuntimeError('server boxes: %s' % titles)
            # the main section is always the server list: no choice of it
            if pg.query_selector('#mayhem-body .mh-whead select'):
                raise RuntimeError('the main section can still be chosen on the dashboard')
            if not pg.query_selector('#mayhem-body .mh-ghead .mh-bar'):
                raise RuntimeError('no subscription traffic on the dashboard')
            # one box of information above the buttons, as wide as they are
            if pg.query_selector('#mayhem-body .mh-a-conn, #mayhem-body .mh-a-sys'):
                raise RuntimeError('the connection or system box is still on the dashboard')
            info = pg.eval_on_selector('#mayhem-body .mh-a-info', 'e => e.getBoundingClientRect().toJSON()')
            side = pg.eval_on_selector('#mayhem-body .mh-a-side', 'e => e.getBoundingClientRect().toJSON()')
            if side['top'] < info['bottom'] or abs(info['width'] - side['width']) > 1:
                raise RuntimeError('the information is not above the buttons with their width: %s %s' % (info, side))
            title = pg.inner_text('#mayhem-body .mh-a-info .mh-whead .mh-title').strip()
            if title != TRANSLATIONS.get('Information', 'Information'):
                raise RuntimeError('the title of the information box: %r' % title)
            labels = [x.rstrip(': ') for x in pg.eval_on_selector_all('#mayhem-body .mh-a-info .mh-widget-row > .mh-muted', 'es => es.map(e => e.textContent)')]
            want = [TRANSLATIONS.get(x, x) for x in ('Server', 'Ping time', 'External IP', 'Location', 'Mayhem version', 'Xray version', 'Memory use')]
            if [x for x in labels if x != TRANSLATIONS.get('DNS', 'DNS')] != want:
                raise RuntimeError('the rows of the information box: %s' % labels)
            # the speed in the head of the list, down in and up out
            speed = pg.inner_text('#mayhem-body .mh-list .mh-ghead .mh-speed')
            if '↓' not in speed or '↑' not in speed:
                raise RuntimeError('no speed in the head of the server list: %r' % speed)
            # the check method and its button right after the speed, not at the side
            order = pg.eval_on_selector('#mayhem-body .mh-list .mh-ghead .mh-gextra',
                'e => Array.from(e.children).map(c => c.classList.contains("mh-speed") ? "speed" : c.className)')
            if order[:2] != ['speed', 'mh-ping']:
                raise RuntimeError('the check is not right after the speed: %s' % order)
            if pg.query_selector('#mayhem-body .mh-a-side select'):
                raise RuntimeError('the check method is still at the side')
            # no hints next to the choice of the list: they broke the line
            if pg.query_selector('#mayhem-body .mh-list > .mh-ghead > .mh-muted:not(.mh-chain-line)'):
                raise RuntimeError('a hint next to the choice of the server list')
            ping = pg.inner_text('#mayhem-body .mh-ping button').strip()
            if ping != TRANSLATIONS.get('Test latency', 'Test latency'):
                raise RuntimeError('the button of the check: %r' % ping)
            # one subscription: its update is the button of the list, not of its group
            if pg.locator('#mayhem-body .mh-list .mh-ghead .mh-subs-all').count() != 1:
                raise RuntimeError('no button that updates all subscriptions in the head of the list')
            upd = pg.inner_text('#mayhem-body .mh-subs-all').strip()
            if upd != TRANSLATIONS.get('Update subscriptions', 'Update subscriptions'):
                raise RuntimeError('the button that updates all subscriptions: %r' % upd)
            if pg.locator('#mayhem-body .mh-group .mh-ghead > .btn').count():
                raise RuntimeError('a subscription has its own update button while it is the only one')
            n = len(calls)
            pg.click('#mayhem-body .mh-subs-all')
            pg.wait_for_timeout(1500)
            if 'luci.mayhem.sub_update' not in calls[n:]:
                raise RuntimeError('the button of the list did not update the subscription: %s' % calls[n:])
            # the button of the server pages adds a connection, whatever there is
            nav = pg.inner_text('#mayhem-body .mh-navbtn >> nth=0').strip()
            if nav != TRANSLATIONS.get('Add connection', 'Add connection'):
                raise RuntimeError('the button of the server pages: %r' % nav)
            if not DEMO:  # a screenshot shows the demo delays, not failed checks
                pg.click('#mayhem-body .mh-ping button')
                pg.wait_for_timeout(1500)
                # ICMP asks for the servers of a section in one call
                pg.select_option('#mayhem-body .mh-ping select', 'icmp')
                n = len(calls)
                pg.click('#mayhem-body .mh-ping button')
                pg.wait_for_timeout(2500)
                got = calls[n:]
                if 'luci.mayhem.probe_icmp' not in got or got.count('luci.mayhem.probe') > 1:
                    raise RuntimeError('ICMP did not go as one call per section: %s' % got)
            else:
                pg.wait_for_timeout(4500)  # two polls: the speed widget has numbers

        def one_server(pg):
            # One server of a subscription in the list: nothing to choose,
            # but the list keeps its title above the subscription.
            HIDE['one_server'] = True
            try:
                pg.reload()
                pg.wait_for_selector('#mayhem-body .mh-list .mh-tile', timeout=15000)
                if pg.locator('#mayhem-body .mh-list .mh-tile').count() != 1:
                    raise RuntimeError('more than one server in the list of one')
                first = pg.eval_on_selector('#mayhem-body .mh-list', 'e => e.firstElementChild.className')
                titles = pg.eval_on_selector_all('#mayhem-body .mh-list .mh-title', 'es => es.map(e => e.textContent)')
                title = TRANSLATIONS.get('Server list', 'Server list')
                if first != 'mh-ghead' or titles[:1] != [title] or titles.count(title) != 1:
                    raise RuntimeError('no title above the one server of the list: %s %s' % (first, titles))
                if pg.query_selector('#mayhem-body .mh-list > .mh-ghead > .mh-sel > select'):
                    raise RuntimeError('a choice of the server with one server')
                shot(pg, 'dashboard_one_server')
            finally:
                HIDE['one_server'] = False
                pg.reload()
                pg.wait_for_selector('#mayhem-body .mh-tile', timeout=15000)

        def two_subs(pg):
            # Several subscriptions: each has its own update button, and the
            # one of the list updates them all.
            HIDE['two_subs'] = True
            try:
                pg.reload()
                pg.wait_for_selector('#mayhem-body .mh-subs-all', timeout=15000)
                own = pg.locator('#mayhem-body .mh-group .mh-ghead > .btn').count()
                if own != 2:
                    raise RuntimeError('subscriptions with their own update button: %d of 2' % own)
                n = len(calls)
                pg.click('#mayhem-body .mh-subs-all')
                pg.wait_for_timeout(2500)
                if calls[n:].count('luci.mayhem.sub_update') != 2:
                    raise RuntimeError('the button of the list did not update every subscription: %s' % calls[n:])
            finally:
                HIDE['two_subs'] = False
                pg.reload()
                pg.wait_for_selector('#mayhem-body .mh-tile', timeout=15000)

        def ks_banner(pg):
            # The kill switch line only when the router holds the traffic:
            # not for one failed check of the server.
            try:
                seen = {}
                for mode in ('flaky', 'waiting'):
                    HIDE['ks'] = mode
                    pg.reload()
                    pg.wait_for_selector('#mayhem-body .mh-tile', timeout=15000)
                    seen[mode] = pg.locator('#mayhem-body .mh-alert.mh-box--warn').count()
                if seen != {'flaky': 0, 'waiting': 1}:
                    raise RuntimeError('the kill switch line: %s' % seen)
            finally:
                HIDE['ks'] = None
                pg.reload()
                pg.wait_for_selector('#mayhem-body .mh-tile', timeout=15000)

        def conns_modal(pg):
            # the connections of the fixture (run.sh): names, servers, counts,
            # from the dashboard's button under Diagnostics
            if pg.locator('.mh-settings-tabs #mh-settings-tab-connections').count():
                raise RuntimeError('the connections are still a tab of the settings')
            pg.click('#mayhem-body .mh-connsbtn')
            pg.wait_for_selector('#mh-conns table', timeout=8000)
            heads = pg.eval_on_selector_all('#mh-conns th', 'es => es.map(e => e.textContent)')
            if len(heads) != 6:
                raise RuntimeError('connection columns: %s' % heads)
            # The list of devices, the filter and the buttons: one height (the
            # search field stood 10px taller, its padding outside its height).
            heights = pg.eval_on_selector_all('.mh-conns-bar > select, .mh-conns-bar > input, .mh-conns-bar > .btn',
                'es => es.map(e => Math.round(e.getBoundingClientRect().height))')
            if len(heights) != 4 or max(heights) - min(heights) > 1:
                raise RuntimeError('the controls above the connections differ in height: %s' % heights)
            text = pg.inner_text('#mh-conns')
            tag = open(os.path.join(FIX, 'run', 'conn.names')).read().split('\n')[3].split(' ')[-1]
            nodes = json.load(open(os.path.join(FIX, 'run', 'nodes.json')))['sections']
            name = next((n['name'] for x in nodes.values() for n in x.get('nodes', []) if n.get('tag') == tag), None)
            if 'www.youtube.com:443' not in text or not name or name not in text:
                raise RuntimeError('no name or server of a connection: %s' % text)
            if '51413' not in text:
                raise RuntimeError('no connection in through a forwarded port: %s' % text)
            count = pg.inner_text('#mh-conns-count')
            if not count.startswith('TCP: ') or 'UDP: ' not in count or not count.rstrip().endswith('1'):
                raise RuntimeError('no TCP and UDP counts: %r' % count)
            shot(pg, 'connections')
            # A hidden tab does not ask the router every 3 s.
            pg.evaluate("""() => { Object.defineProperty(document, 'hidden', { configurable: true, get: () => true });
                document.dispatchEvent(new Event('visibilitychange')); }""")
            pg.wait_for_timeout(3500)
            n = calls.count('luci.mayhem.connections')
            pg.wait_for_timeout(6500)
            hidden_calls = calls.count('luci.mayhem.connections') - n
            pg.evaluate("() => { delete document.hidden; }")
            if hidden_calls:
                raise RuntimeError('a hidden tab asked for the connections %d times' % hidden_calls)
            pg.wait_for_timeout(3500)
            if calls.count('luci.mayhem.connections') == n:
                raise RuntimeError('the connections are not asked again once the tab is visible')
            # closing the window tells the router to stop the log at once
            n = calls.count('luci.mayhem.connections')
            pg.locator('.modal').get_by_role('button', name=TRANSLATIONS.get('Back', 'Back'), exact=True).click()
            pg.wait_for_function("!document.body.classList.contains('modal-overlay-active')")
            pg.wait_for_timeout(500)
            if calls.count('luci.mayhem.connections') == n:
                raise RuntimeError('closing the connections did not stop the log')

        def add_section(pg, no_subs=False):
            # the dialog of a new section opens, also on a router without
            # subscriptions (an empty dropdown used to throw in LuCI)
            HIDE['subscription'] = no_subs
            try:
                pg.reload()
                pg.wait_for_selector('.mh-sheet-body .cbi-map', timeout=15000)
                pg.wait_for_timeout(500)
                pg.click('#mh-settings-tab-routing')  # earlier actions leave another tab open
                inp = pg.locator('#mh-settings-routing .cbi-section-create input[type=text]').first
                inp.click()
                inp.press_sequentially('newsec')
                pg.locator('#mh-settings-routing .cbi-section-create .cbi-button-add').first.click()
                pg.wait_for_selector('.modal', timeout=5000)
                pg.wait_for_timeout(500)
                n = len(uci_writes)
                pg.click('.modal .cbi-button-positive')
                pg.wait_for_timeout(1500)
                if not any(m == 'add' and a.get('name') == 'newsec' for m, a in uci_writes[n:]):
                    raise RuntimeError('the new section was not saved: %s' % uci_writes[n:])
            finally:
                HIDE['subscription'] = False

        def edit_server(pg):
            # the pencil of a server added by key: its Xray JSON, nothing else
            n = len(calls)
            pg.click('#mayhem-body .mh-section .mh-tile .mh-ren >> nth=0')
            pg.wait_for_selector('.modal textarea', timeout=5000)
            if pg.query_selector('.modal .cbi-tabmenu'):
                raise RuntimeError('the server dialog still has tabs')
            if 'luci.mayhem.parse_link' not in calls[n:]:
                raise RuntimeError('the dialog did not ask the router for the JSON: %s' % calls[n:])
            text = pg.input_value('.modal textarea')
            if '"protocol"' not in text:
                raise RuntimeError('no outbound JSON in the dialog: %s' % text[:200])
            shot(pg, 'dashboard_edit')
            close_modal(pg)

        def delete_server(pg):
            # the bin of a server added by key: a question, then it is gone
            # from the page at once and its key from the server list
            conf = os.path.join(FIX, 'uci', 'mayhem')
            saved = open(conf).read()
            try:
                delete_checks(pg, conf)
            finally:
                open(conf, 'w').write(saved)  # the other pages want the server back

        def delete_checks(pg, conf):
            names = pg.eval_on_selector_all('#mayhem-body .mh-tile b', 'es => es.map(e => e.textContent)')
            pg.click('#mayhem-body .mh-section .mh-tile .mh-del >> nth=0')
            pg.wait_for_selector('.modal .cbi-button-negative', timeout=5000)
            shot(pg, 'dashboard_delete')
            pg.click('.modal .cbi-button-negative')
            pg.wait_for_timeout(1000)
            if 'luci.mayhem.server_delete' not in calls:
                raise RuntimeError('deleting did not reach the router')
            after = pg.eval_on_selector_all('#mayhem-body .mh-tile b', 'es => es.map(e => e.textContent)')
            if len(after) != len(names) - 1 or after.count(names[0]) >= names.count(names[0]):
                raise RuntimeError('the server is still on the page: %s -> %s' % (names, after))
            pg.wait_for_timeout(3500)  # a poll with the old data does not bring it back
            again = pg.eval_on_selector_all('#mayhem-body .mh-tile b', 'es => es.map(e => e.textContent)')
            if again != after:
                raise RuntimeError('the server came back with the next poll: %s' % again)
            if ('#%s\'' % names[0]) in open(conf).read():
                raise RuntimeError('the key of %s is still in the config' % names[0])

        def restoring(*names):
            # runs a step that changes the fixture config, then puts it back
            def wrap(step):
                def run(pg):
                    paths = [os.path.join(FIX, 'uci', n) for n in names]
                    saved = [open(x).read() for x in paths]
                    try:
                        step(pg)
                    finally:
                        for x, t in zip(paths, saved):
                            open(x, 'w').write(t)
                return run
            return wrap

        @restoring('mayhem')
        def choose_mode(pg):
            # The way a section picks its server changes at once on the page,
            # and a poll with the router's old data does not put it back
            # (the router takes a few seconds to reload).
            sel = '#mayhem-body .mh-section:has-text("video") .mh-chain select'
            n = len(calls)
            conf = os.path.join(FIX, 'uci', 'mayhem')
            pg.select_option(sel, 'manual')
            for _ in range(40):
                pg.wait_for_timeout(250)
                if "option select 'manual'" in open(conf).read():
                    break
            pg.wait_for_timeout(3500)  # a poll with the router's old data comes in between
            if 'luci.mayhem.set_select' not in calls[n:]:
                raise RuntimeError('the choice did not reach the router: %s' % calls[n:])
            if pg.eval_on_selector(sel, 'e => e.value') != 'manual':
                raise RuntimeError('the old way of choosing came back after a poll')
            if "option select 'manual'" not in open(conf).read():
                raise RuntimeError('the choice is not in the config')

        @restoring('mayhem')
        def list_chain(pg):
            # The server list as a chain: a tunnel, then a subscription as a
            # whole by its rule, saved in one call with the rule. (The key
            # DE was deleted by an earlier step and is hidden on the page.)
            conf = os.path.join(FIX, 'uci', 'mayhem')
            pg.select_option('#mayhem-body .mh-list > .mh-ghead > .mh-sel > select', 'fallback')
            pg.wait_for_selector('.modal .mh-chain-list', timeout=5000)
            add = '.modal .mh-add >> nth=-1'
            pg.select_option(add, 'awg0')
            pg.select_option(add, '@mysub')
            pg.select_option('.modal .mh-rule > select', 'manual')
            pg.click('.modal .mh-pick-list label >> nth=1')
            shot(pg, 'dashboard_list_chain')
            n = len(calls)
            pg.click('.modal .cbi-button-action')
            for _ in range(40):
                pg.wait_for_timeout(250)
                if "list chain '@mysub'" in open(conf).read():
                    break
            text = open(conf).read()
            if 'luci.mayhem.set_select' not in calls[n:]:
                raise RuntimeError('the chain did not reach the router: %s' % calls[n:])
            if "list chain 'awg0'" not in text or "list chain '@mysub'" not in text or "option selected 'DE 2'" not in text:
                raise RuntimeError('the chain or the rule of the subscription is not in the config')

        @restoring('mayhem', 'network', 'firewall')
        def delete_tunnel(pg):
            # The bin of a tunnel asks what to do: out of the server list, or
            # delete the tunnel with its interface, as under Tunnels.
            tile = pg.locator('#mayhem-body .mh-tile', has_text='awg0').first
            tile.locator('.mh-del').click()
            pg.wait_for_selector('.modal .cbi-button-negative', timeout=5000)
            if not pg.query_selector('.modal .cbi-button-action'):
                raise RuntimeError('no choice between out of the list and deleting the tunnel')
            shot(pg, 'dashboard_delete_tunnel')
            n = len(calls)
            net = os.path.join(FIX, 'uci', 'network')
            pg.click('.modal .cbi-button-negative')
            # The call runs the real backend: on a slow machine it takes a
            # while, so wait for its result instead of a fixed time.
            for _ in range(40):
                pg.wait_for_timeout(250)
                if "config interface 'awg0'" not in open(net).read() and \
                        not pg.locator('#mayhem-body .mh-tile', has_text='awg0').count():
                    break
            if 'luci.mayhem.tunnel_delete' not in calls[n:]:
                raise RuntimeError('deleting the tunnel did not reach the router: %s' % calls[n:])
            if "config interface 'awg0'" in open(net).read():
                raise RuntimeError('the network interface of the tunnel is still there')
            if pg.locator('#mayhem-body .mh-tile', has_text='awg0').count():
                raise RuntimeError('the tunnel is still on the dashboard')

        def markup_name(pg):
            # A subscription may name a server <img onerror=...>: the
            # dashboard, the chain window, its lists and the notifications
            # show it as text.
            name = '<img src=x onerror="window.__mhxss=1">'
            if name not in pg.inner_text('#mayhem-body'):
                raise RuntimeError('the server with a markup name is not shown as text')
            pg.select_option('#mayhem-body .mh-list > .mh-ghead > .mh-sel > select', 'fallback')
            pg.wait_for_selector('.modal .mh-chain-list', timeout=5000)
            pg.wait_for_timeout(300)
            if name not in pg.eval_on_selector('.modal', 'e => e.innerText + Array.from(e.querySelectorAll("option")).map((o) => o.text).join(" ")'):
                raise RuntimeError('the chain window does not show the markup name as text')
            close_modal(pg)
            pg.evaluate("""() => L.require('mayhem.common').then((mh) =>
                L.require('ui').then((ui) => ui.addNotification(null, mh.E('p', '<img src=x onerror="window.__mhxss=3">'), 'error')))""")
            pg.wait_for_timeout(300)
            if '<img src=x onerror="window.__mhxss=3">' not in pg.inner_text('body'):
                raise RuntimeError('an error with markup is not shown as text')
            if pg.evaluate('window.__mhxss') is not None:
                raise RuntimeError('markup ran: window.__mhxss = %s' % pg.evaluate('window.__mhxss'))

        def services_badge(pg):
            # the badge at the top opens the state of each service
            pg.click('#mayhem-body .mh-pill')
            pg.wait_for_selector('#mayhem-body .mh-svc', timeout=3000)
            text = pg.inner_text('#mayhem-body .mh-svc')
            if 'Xray' not in text or 'Dnsmasq' not in text:
                raise RuntimeError('no service states under the badge: %s' % text)
            shot(pg, 'dashboard_services')
            pg.click('#mayhem-body .mh-pill')

        # What sticks out of the open dialog (LuCI's or a window of Mayhem)
        # or makes the page scroll sideways; the tabs of a window are one
        # line that scrolls on a phone, and scroll by themselves.
        FITS = """() => {
            const W = document.documentElement.clientWidth, out = [];
            const name = e => e.tagName.toLowerCase() + (typeof e.className === 'string' && e.className.trim() ?
                '.' + e.className.trim().split(/\\s+/).join('.') : '');
            if (document.documentElement.scrollWidth > W + 1)
                out.push('the page scrolls sideways +' + (document.documentElement.scrollWidth - W));
            const d = document.body.classList.contains('modal-overlay-active') ?
                document.querySelector('#modal_overlay > .modal') : document.querySelector('.mh-sheet');
            if (!d)
                return out;
            const r = d.getBoundingClientRect();
            if (r.left < -1 || r.right > W + 1)
                out.push('the dialog is wider than the screen');
            for (const e of d.querySelectorAll('*')) {
                if (e.offsetParent === null || e.closest('.mh-settings-tabs'))
                    continue;
                const b = e.getBoundingClientRect(), s = getComputedStyle(e);
                if (b.width && (b.right > r.right + 1 || b.left < r.left - 1) && e.parentElement.getBoundingClientRect().right <= r.right + 1)
                    out.push(name(e) + ' sticks out ' + Math.round(b.right - r.right));
                if (/auto|scroll/.test(s.overflowX) && e.scrollWidth > e.clientWidth + 1)
                    out.push(name(e) + ' scrolls sideways +' + (e.scrollWidth - e.clientWidth));
            }
            return out.slice(0, 6);
        }"""

        def fits(pg, what, width):
            pg.wait_for_timeout(400)
            got = pg.evaluate(FITS)
            if got:
                raise RuntimeError('at %d px %s does not fit: %s' % (width, what, got))

        def on_phone(steps, width=360):
            # the dialogs of a page at the width of a phone
            def run(pg):
                size = pg.viewport_size
                pg.set_viewport_size({'width': width, 'height': size['height']})
                try:
                    for what, opened in steps:
                        opened(pg)
                        fits(pg, what, width)
                        if pg.evaluate("document.body.classList.contains('modal-overlay-active')"):
                            close_modal(pg)
                finally:
                    pg.set_viewport_size(size)
                    pg.wait_for_timeout(300)
            return run

        def chain_dialog(pg):
            pg.select_option('#mayhem-body .mh-list > .mh-ghead > .mh-sel > select', 'fallback')
            pg.wait_for_selector('.modal .mh-chain-list', timeout=5000)
            pg.select_option('.modal .mh-add >> nth=-1', '@mysub')

        def diag_done(pg):
            diag_window(pg)
            pg.wait_for_function("!document.querySelector('.modal .mh-busy')", timeout=90000)
            pg.evaluate("document.querySelectorAll('.modal details').forEach(d => d.open = true)")

        phone_dashboard = on_phone([
            ('the dashboard', lambda pg: None),
            ('the services', lambda pg: (pg.click('#mayhem-body .mh-pill'), pg.wait_for_selector('#mayhem-body .mh-svc', timeout=3000))),
            ('editing a server', lambda pg: (pg.click('#mayhem-body .mh-pill'), pg.click('#mayhem-body .mh-section .mh-tile .mh-ren >> nth=0'),
                pg.wait_for_selector('.modal textarea', timeout=5000))),
            ('the active connections', lambda pg: (pg.click('#mayhem-body .mh-connsbtn'), pg.wait_for_selector('#mh-conns table', timeout=8000))),
            ('the diagnostics', diag_done),
            ('the fallback chain', chain_dialog),
        ])

        phone_servers = on_phone([
            ('the tab ' + t, (lambda t: lambda pg: pg.click('#mh-servers-tab-' + t))(t)) for t in ('geo', 'subscription', 'device')
        ] + [
            ('a subscription', lambda pg: (pg.click('#mh-servers-tab-subscription'),
                pg.query_selector_all('[data-tab="subscription"] .cbi-section-table-row .cbi-button-edit')[0].click(),
                pg.wait_for_selector('.modal', timeout=5000))),
            ('importing a tunnel', lambda pg: (pg.click('#mh-servers-tab-device'), pg.click('.mh-sheet-body [data-tab="device"] .cbi-button-add'),
                pg.wait_for_selector('.modal textarea', timeout=5000))),
        ])

        phone_settings = on_phone([
            ('a section', lambda pg: (pg.click('#mh-settings-tab-routing'),
                pg.query_selector_all('#mh-settings-routing .cbi-section-table-row .cbi-button-edit')[0].click(),
                pg.wait_for_selector('.modal', timeout=5000))),
            ('a geo source', lambda pg: (pg.click('#mh-settings-tab-geo'), pg.wait_for_selector('#mh-settings-geo .cbi-map', timeout=15000),
                pg.query_selector_all('#mh-settings-geo .cbi-section-table-row .cbi-button-edit')[0].click(),
                pg.wait_for_selector('.modal', timeout=5000))),
            ('the backup', lambda pg: (pg.click('#mh-settings-tab-main'), pg.click('[data-name="_backup"] button'),
                pg.wait_for_selector('.modal .mh-backup', timeout=5000))),
        ])

        def lucis_size(pg):
            # LuCI's own dialogs keep LuCI's width: the banner of Save &
            # Apply (its countdown) and a dialog of the dashboard (it had
            # 90% of the screen); the diagnostics' size does not stay on them.
            diag_window(pg)
            pg.evaluate("""() => L.ui.changes.displayStatus('notice spinning',
                E('p', 'Applying configuration changes… 9s'))""")
            pg.wait_for_timeout(300)
            shot(pg, 'apply_banner')
            got = pg.eval_on_selector('#modal_overlay > .modal', 'd => [Math.round(d.getBoundingClientRect().width), d.className]')
            pg.evaluate('L.ui.changes.displayStatus(false)')
            if got[0] > 601 or 'mh-diag-modal' in got[1]:
                raise RuntimeError('the banner of applying is wider than LuCI makes it: %s' % got)
            pg.click('#mayhem-body .mh-section .mh-tile .mh-del >> nth=0')
            pg.wait_for_selector('.modal .cbi-button-negative', timeout=5000)
            w = pg.eval_on_selector('#modal_overlay > .modal', 'd => Math.round(d.getBoundingClientRect().width)')
            close_modal(pg)
            if w > 601:
                raise RuntimeError('a dialog of the dashboard is wider than LuCI makes it: %s' % w)

        def nav_pages(pg):
            # every page opens in the window from its button and closes again,
            # twice: a page opened again must find what LuCI loaded before
            for i in list(range(2)) * 2:
                pg.click('#mayhem-body .mh-navbtn >> nth=%d' % i)
                if i == 1:
                    # Size must already be reserved while the page is loading.
                    pg.wait_for_selector('.mh-sheet--settings')
                    box = pg.locator('.mh-sheet--settings').bounding_box()
                    viewport = pg.viewport_size
                    inset = 0 if viewport['width'] <= 600 else 32
                    fit = pg.locator('.mh-sheet--settings').evaluate(
                        "el => parseFloat(getComputedStyle(el).getPropertyValue('--mh-settings-fit')) || 1100")
                    expected = viewport['width'] if inset == 0 else min(
                        fit, viewport['width'] - inset)
                    if abs(box['width'] - expected) > 3:
                        raise RuntimeError('settings loading width: %s, expected %s' % (box, expected))
                    # the height of the server list at its tallest, on a phone the screen
                    tall = viewport['height'] if inset == 0 else min(720, viewport['height'] - 48)
                    if abs(box['height'] - tall) > 2:
                        raise RuntimeError('settings loading window: %s, expected the height %s' % (box, tall))
                pg.wait_for_selector('.mh-sheet-body .cbi-map', timeout=15000)
                if i == 0:
                    shot(pg, 'dashboard_sheet')
                err = pg.query_selector('.mh-sheet-body .alert-message.error, .mh-sheet-notes .alert-message.error')
                if err:
                    raise RuntimeError('page %d opened again: %s' % (i, err.inner_text()))
                pg.keyboard.press('Escape')
                pg.wait_for_selector('.mh-sheet-overlay', state='detached', timeout=5000)
            if '#' in pg.url:
                raise RuntimeError('the address keeps a page after closing: %s' % pg.url)

        pages = [
            ('mayhem/dashboard', [('buttons', dashboard_buttons), ('a server named like markup', markup_name), ('one server in the list', one_server), ('several subscriptions', two_subs), ('kill switch line', ks_banner), ('active connections', conns_modal), ('logs dialog', logs_dialog), ('run diagnostics', run_diag),
                                  ('edit a server', edit_server), ('delete a server', delete_server), ('choose how', choose_mode), ('chain of the list', list_chain),
                                  ('delete a tunnel', delete_tunnel), ('services', services_badge), ('pages in a window', nav_pages),
                                  ('dialogs on a phone', phone_dashboard), ('LuCI\'s dialogs', lucis_size)]),
            ('mayhem/dashboard#settings', [('sections tab', lambda pg: shot(pg, 'routing_sections')), ('main section', main_section),
                                 ('edit sections', lambda pg: open_modals(pg, '#mh-settings-routing')), ('domains as text', section_text), ('who and DNS of a section', section_who_dns),
                                 ('tunnel options', type_tunnel), ('DNS tab', dns_tab), ('edit geo sources', geo_tab), ('upload dialog', upload_modal),
                                 ('add a section', add_section), ('add a section without subscriptions', lambda pg: add_section(pg, True)),
                                 ('dialogs on a phone', phone_settings)]),
            ('mayhem/dashboard#servers', [('server list tabs', servers_tabs), ('import dialog', import_modal), ('vpn key as a server', add_vpn_key), ('dialogs on a phone', phone_servers)]),
            ('mayhem/dashboard#components', [('components', components_page)]),
            ('mayhem/dashboard#settings', [('reset dialog', settings_tabs), ('backup dialog', backup_modal)]),
        ]

        only = os.environ.get('MAYHEM_ONLY')

        for view, actions in pages:
            if only and only not in view:
                continue

            try:
                errs = open_view(view, actions)
            except Exception as e:
                errs = ['did not render: %s' % e]
            for e in errs:
                failures.append('%s: %s' % (view, e))
                if os.environ.get('GITHUB_ACTIONS'):
                    print('::error title=luci::%s: %s' % (view, e.replace('%', '%25').replace('\n', '%0A')))
            print('%s %s' % ('FAIL' if errs else 'ok  ', view))
            for e in errs:
                print('     ' + e)

        browser.close()

    if unknown:
        print('unanswered ubus calls: %s' % ', '.join(sorted(set(unknown))))

    print('luci: %s' % ('some pages failed' if failures else 'all pages render'))
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
