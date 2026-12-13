"""One bounded diagnostic experiment. Its status is not release evidence."""
import base64
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from uuid import UUID

BASE = 'abfca31292ef552c1cbcac00da37bdef1d1c9621'
BRANCH = 'diagnostics/firefly-webkit-mask'
HERE = Path(__file__).resolve().parent
FIXTURE = 'WebKitOrderDiagnostics.swift'
ARMS = ('lazy-first', 'eager-first')
MODEL = 'iPhone 18 Pro'
OS = '27.0'


def require(value, message):
    if not value:
        raise RuntimeError(message)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def fixture():
    # The pinned build of the two-line source experiment also swaps two
    # minified local names. Reproduce its exact bytes; never modify the app
    # resource or accept a different compiled script.
    eager = (HERE.parents[2] / 'app/DshIOS/Browser/PageController.js').read_text()
    lazy = re.sub(r'\b(?:nt|ot)\b', lambda m: 'nt' if m[0] == 'ot' else 'ot', eager)
    lazy = lazy.replace('nt=new St({enableMask:!0})', 'nt=new St({enableMask:!1})')
    lazy = lazy.replace('Et.show(),await nt.showMask()', 'Et.show(),nt.initMask(),await nt.showMask()')
    source = (HERE / FIXTURE).read_text()
    for label, js, digest in [
        ('EAGER', eager, '46ed8383047f0c062a4b06dc2a36c0e028211a5b46580917bc376e17d351e6ee'),
        ('LAZY', lazy, 'f0b3dfe2e58ce9858ca2b3fd917088e9a09d2e69bafd86500b692164e0373852'),
    ]:
        require(hashlib.sha256(js.encode()).hexdigest() == digest, 'Unexpected pinned bundle: ' + label)
        print('WKJS', label, digest, flush=True)
        # Passive numerical counters only, inside the isolated agent world.
        # No WebKit JS evaluation requests or native callbacks during either gate.
        mark = 'this.setupGL(),this.options.skipGreeting'
        ctor = 'this.mask=new n'
        require(js.count(mark) == 1 and js.count(ctor) == 1, 'Unexpected mask implementation')
        js = js.replace(mark, '''(()=>{
            const q=globalThis.__fireflyMaskProbe, start=performance.now(); ++q.gl;
            try { this.setupGL(); q.glOK=1; }
            finally { q.glMs=Math.round(performance.now()-start); }
        })(),this.options.skipGreeting''')
        js = js.replace(ctor, '''{
            const q=globalThis.__fireflyMaskProbe, start=performance.now(); ++q.masks;
            try { this.mask=new n; }
            finally { q.ctorMs=Math.round(performance.now()-start); }
        }''')
        js = ('globalThis.__fireflyMaskProbe={start:performance.now(),gl:0,masks:0,glMs:0,glOK:0,ctorMs:0};\n'
              + js + '\n;globalThis.__fireflyMaskProbe.scriptMs='
              'Math.round(performance.now()-globalThis.__fireflyMaskProbe.start);')
        placeholder = label + '_PROBE_B64'
        require(source.count(placeholder) == 1, 'Expected one placeholder per variant')
        signature = label + '_PROBE_SHA256'
        require(source.count(signature) == 1, 'Missing instrumented bundle signature')
        source = source.replace(signature, hashlib.sha256(js.encode()).hexdigest())
        source = source.replace(placeholder, base64.b64encode(js.encode()).decode())
    return source.encode()


def prepare():
    changed = set(output('git', 'diff', '--name-only', BASE, 'HEAD').splitlines())
    require(changed == {'.github/workflows/firefly-webkit-order.yml',
                        'scripts/test/webkit-order/diagnose.py',
                        'scripts/test/webkit-order/' + FIXTURE}, 'Unexpected diagnostic diff')
    for path, expected in [
        ('app/DshIOS/Browser/BrowserAgent.swift', '2ef4d11d2049ef77213c90a2d467c9170ab149ab'),
        ('app/DshIOS/Browser/BrowserAbilities.swift', '69fc8d0f268fe68a62d22372bf503a3f092f8df4'),
    ]:
        require(output('git', 'hash-object', path) == expected, 'Unexpected world/script bindings')
    browser = Path('app/DshIOS/Views/BrowserView.swift')
    tests = Path('app/DshIOSTests')
    require(output('git', 'hash-object', browser) == '31b445360262704a0e3478ab80712d65dbab38a7', 'Browser drift')
    require(output('git', 'hash-object', tests / 'FireflyStabilityTests.swift')
            == '698ebf8b87c791e958ff293640e06fc6d78798fa', 'Original test drift')
    require(not (tests / FIXTURE).exists(), 'Diagnostic already installed')
    source = browser.read_text()

    def replace(old, new):
        nonlocal source
        require(source.count(old) == 1, 'Unexpected source around ' + old)
        source = source.replace(old, new)

    # Instrument only the ephemeral checkout. No change to the delegate,
    # navigation policy, data store, timers, or existing tests.
    mark = '    @ObservationIgnored let webView: WKWebView'
    replace(mark, mark + '\n    @ObservationIgnored var orderFixtureEvent: ((String) -> Void)?')
    for old, name in [
        ('self?.loading = view.isLoading', 'loading'),
        ('self?.navigated(to: view.url)', 'url'),
    ]:
        replace(old, old + '; self?.orderFixtureEvent?("appKVO.' + name + '")')
    old = 'self.title = title.isEmpty ? nil : title'
    replace(old, old + '\n                    self.orderFixtureEvent?("appKVO.title")')
    for old, name in [
        ('func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {', 'start'),
        ('func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {', 'commit'),
        ('func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {', 'finish'),
        ('func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {', 'terminated'),
        ('fileprivate func failed(_ error: Error) {', 'failure'),
    ]:
        replace(old, old + '\n        orderFixtureEvent?("delegate.' + name + '")')
    for policy, label in [
        ('decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow, preferences)', 'action'),
        ('decisionHandler(navigationResponse.isForMainFrame && (attachment || !navigationResponse.canShowMIMEType) ? .download : .allow)', 'response'),
    ]:
        replace(policy, 'orderFixtureEvent?("policy.' + label + '")\n        ' + policy)
    start = 'if navigationAction.targetFrame?.isMainFrame ?? true, let url = navigationAction.request.url {'
    replace(start, 'orderFixtureEvent?("policy.enter")\n        ' + start)
    browser.write_text(source)
    (tests / FIXTURE).write_bytes(fixture())
    print('WKSETUP base=' + BASE, 'diagnostic=' + output('git', 'rev-parse', 'HEAD'),
          'fixture=' + output('git', 'hash-object', tests / FIXTURE),
          'instrumentedBrowser=' + output('git', 'hash-object', browser), flush=True)


def test_target(tree):
    targets = [target for item in tree.get('TestConfigurations', [])
               for target in item.get('TestTargets', [])]
    if not targets:
        targets = [t for t in tree.values() if isinstance(t, dict) and 'TestBundlePath' in t]
    chosen = [t for t in targets if t.get('BlueprintName') == 'DshIOSTests'
              or 'DshIOSTests.xctest' in str(t.get('TestBundlePath', ''))]
    require(len(chosen) == 1, 'Expected a single application-hosted test bundle')
    return chosen[0]


def configuration(src, arm):
    tree = plistlib.loads(src.read_bytes())
    selected = test_target(tree)
    keys = ('EnvironmentVariables', 'TestingEnvironmentVariables')
    for key in keys:
        selected.setdefault(key, {})['FIREFLY_WEBKIT_ORDER'] = arm
    dst = src.with_name(arm + '.xctestrun')  # same __TESTROOT__ as the original
    dst.write_bytes(plistlib.dumps(tree))
    restored = test_target(plistlib.loads(dst.read_bytes()))
    require(all(restored[key]['FIREFLY_WEBKIT_ORDER'] == arm for key in keys), 'Arm not persisted')
    print('WKCONFIG', arm, 'target=DshIOSTests bothEnvironmentKeys=true', flush=True)
    return dst


def pick_device(listing):
    runtimes = [r for r in listing['runtimes']
                if r['name'] == 'iOS ' + OS and r.get('isAvailable') and r['version'] in (OS, OS + '.0')]
    require(len(runtimes) == 1, 'No unique matching iOS runtime')
    runtime = runtimes[0]
    types = [d['identifier'] for d in listing['devicetypes'] if d['name'] == MODEL]
    require(len(types) == 1, 'No unique matching simulator device type')
    devices = [d for d in listing['devices'].get(runtime['identifier'], [])
               if d['name'] == MODEL and d.get('isAvailable') and d.get('deviceTypeIdentifier') == types[0]]
    require(devices, 'No matching destination for build-for-testing')
    return types[0], runtime, devices[0]['udid']


def save(path, value):
    path.write_text(json.dumps(value, sort_keys=True, indent=2) + '\n')


def failure_records(tree):
    # Keep result metadata, not unbounded app messages, URLs, filesystem paths
    # or environment variables. Only these synthetic fixture failures are public.
    reasons = (
        'WKFIX invalid test arm', 'WKFIX missing controller', 'WKFIX script encoding',
        'WKFIX script decoding', 'WKFIX content worlds', 'WKFIX script clear',
        'WKFIX missing parked window', 'WKFIX script count', 'WKFIX script binding',
        'Mount points differ', 'native title not observed', 'full native predicate not observed',
        'not foreground parked', 'overlay construction or activation unexpected',
        'XCTAssertEqual failed', 'XCTUnwrap failed', 'XCTAssertTrue failed',
        'Index out of range', 'NSRangeException', 'EXC_BREAKPOINT', 'EXC_BAD_ACCESS',
        'SIGTRAP', 'SIGABRT', 'SIGILL', 'SIGKILL', 'signal', 'crash', 'timeout',
        'timed out', 'unexpected exit', 'exited prematurely', 'uncaught exception',
        'Fatal error', 'termination', 'threw error', 'restart', 'memory pressure')
    found = []
    def visit(value):
        if isinstance(value, list):
            for item in value:
                visit(item)
        elif isinstance(value, dict):
            payload = value.get('failureText') or value.get('failureMessage')
            if not payload and str(value.get('nodeType', '')).lower() == 'failure message':
                payload = value.get('name')
            if payload:
                message = str(payload)
                tags = [key for key in reasons if key.lower() in message.lower()]
                # Known, bounded tokens only. A digest distinguishes unknowns.
                tokens = re.findall(r'WebKitOrderDiagnostics\.swift:\d+|slot=[01]|kind=(?:lazy|eager)'
                                    r'|(?:signal|code|line)[: ]+\d+|(?:original|installed) index [012]'
                                    r'|[A-Z_]{3,40}Exception|\b(?:EXC|SIG)[A-Z_]{2,32}\b', message)
                row = dict(tags=tags or ['unclassified'], tokens=tokens[:10],
                           sha256=hashlib.sha256(message.encode()).hexdigest())
                if row not in found:
                    found.append(row)
            for child in value.values():
                visit(child)
    visit(tree)
    return found[:30]


def markers(text):
    return [m[0] for line in text.splitlines()
            if (m := re.search(r'WKPHASE [A-Za-z0-9=_. -]{1,280}$', line))]


def collect(arm, sim, out, bundle, result):
    # Three independent channels. Missing or malformed attachments must not
    # prevent reporting an XCTest crash or the last completed setup operation.
    target = out / 'evidence' / arm
    target.mkdir(parents=True, exist_ok=True)
    report = {'arm': arm, 'exit': result.returncode, 'counts': None, 'errors': {}}
    save(target / 'summary.json', report)
    for part in ('summary', 'tests'):
        try:
            data = json.loads(output('xcrun', 'xcresulttool', 'get', 'test-results', part,
                                     '--path', bundle, '--compact'))
            failures = failure_records(data)
            report[part + 'Failures'] = failures
            if failures:
                print('WKFAIL', arm, part, json.dumps(failures), flush=True)
            if part == 'summary':
                keys = ('totalTestCount', 'passedTests', 'failedTests', 'skippedTests')
                counts = [data[k] for k in keys]
                require(all(type(n) is int and n >= 0 for n in counts), 'Invalid test counts')
                report['counts'] = counts
        except (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.CalledProcessError) as error:
            report['errors'][part] = type(error).__name__
        save(target / 'summary.json', report)
    print('WKRESULT', arm, 'exit=' + str(result.returncode), 'total/pass/fail/skip=', report['counts'],
          'errors=', report['errors'], flush=True)
    console = result.stdout or ''
    phases = {'console': markers(console)}
    # Only the synthetic marker file in this fresh simulator's app sandbox.
    # This can survive a fatal XCTest failure that did not execute defer.
    try:
        root = Path(output('xcrun', 'simctl', 'get_app_container', sim, 'com.wsw.dsh-ios', 'data'))
        f = root / 'tmp/firefly-wk-setup.txt'
        if root.is_absolute() and f.is_file() and not f.is_symlink() and f.stat().st_size <= 65536:
            phases['sandbox'] = markers(f.read_text())
    except (OSError, ValueError, subprocess.CalledProcessError):
        pass
    report['consoleFailures'] = failure_records([{'failureText': line} for line in console.splitlines()
        if re.search(r'WKFIX|Fatal error:|EXC_|SIG(?:TRAP|ABRT|ILL|KILL)|NSRangeException|'
                     r'WebKitOrderDiagnostics\.swift:\d+.*error:', line)])
    print('WKPHASES', arm, json.dumps(phases), 'errors=', report['consoleFailures'], flush=True)
    save(target / 'setup.json', phases)
    save(target / 'summary.json', report)
    folder = out / (arm + '-attachments')
    try:
        subprocess.run(['xcrun', 'xcresulttool', 'export', 'attachments', '--path', bundle,
                        '--output-path', folder], check=True, stdout=subprocess.DEVNULL)
        report['exported'] = True
    except (OSError, subprocess.CalledProcessError) as error:
        report['errors']['export'] = type(error).__name__
    # Index even a partial export. Console messages are not a fallback pass.
    green = False
    try:
        green = read_trace(folder, arm, target)
    except (OSError, ValueError, RuntimeError) as error:
        report['errors']['trace'] = str(error) if isinstance(error, RuntimeError) else type(error).__name__
        print('WKTRACEFAIL', arm, report['errors']['trace'], flush=True)
    report['validTrace'] = green
    save(target / 'summary.json', report)
    return (result.returncode == 0 and report['counts'] == [1, 1, 0, 0] and green
            and not report['errors'] and not report['summaryFailures'] and not report['testsFailures'])


def read_trace(folder, arm, target=None):
    entries, inventory, synthetic = [], [], []
    for path in sorted(folder.rglob('*')):
        if not path.is_file() or path.is_symlink():
            continue
        size = path.stat().st_size
        info = {'size': size, 'lines': 0}
        inventory.append(info)
        if size > 512_000:
            continue
        raw = path.read_bytes()
        info['sha256'] = hashlib.sha256(raw).hexdigest()
        encoding = 'utf-16' if raw[:2] in (b'\xff\xfe', b'\xfe\xff') else 'utf-8-sig'
        for line in raw.decode(encoding, errors='replace').splitlines():
            if not re.fullmatch(r'WKORDER arm=(?:lazy-first|eager-first|unknown) ms=\d+ [A-Za-z0-9=_. -]{1,512}', line):
                continue
            info['lines'] += 1
            synthetic.append(line)
            if line.startswith('WKORDER arm=' + arm + ' '):
                print(line, flush=True)
                entries.append(line)
    print('WKATTACH', arm, 'files=', len(inventory), 'synthetic=', len(synthetic),
          'matchingArm=', len(entries), 'gates=', sum(' event=gate ' in l for l in entries), flush=True)
    if target is not None:
        save(target / 'attachment-index.json', inventory)
        (target / 'fixture-attachments.txt').write_text('\n'.join(synthetic) + '\n')
    expected = ['eager', 'lazy'] if arm == 'eager-first' else ['lazy', 'eager']
    gates = [line for line in entries if ' event=gate ' in line]
    require(len(gates) == 2, 'Missing or duplicate gate snapshot: ' + str(len(gates)))
    for slot, (gate, kind) in enumerate(zip(gates, expected)):
        require('slot=' + str(slot) + ' kind=' + kind + ' ' in gate, 'Wrong arm order')
    masks = [line for line in entries if ' event=mask ' in line]
    require(len(masks) == 2, 'Missing mask setup/activation record')
    for slot, (record, kind) in enumerate(zip(masks, expected)):
        require('slot=' + str(slot) + ' kind=' + kind + ' ' in record, 'Mask order mismatch')
    legacy = all(' titleAtGate=true' in gate for gate in gates)
    strict = all(' titleUnder8=true readyUnder8=true' in gate for gate in gates)
    activated = all(' overlayOK=true' in line for line in masks)
    print('WKVERDICT', arm, 'legacy=', legacy, 'strict=', strict, 'overlay=', activated, flush=True)
    return legacy and strict and activated


def device_arm(arm, kind, runtime, config, out, seen):
    # Only create fresh simulators. The destination used for building is never erased or launched.
    name = 'WKOrder-' + arm
    sim = output('xcrun', 'simctl', 'create', name, kind, runtime['identifier'])
    require(str(UUID(sim)).upper() == sim.upper() and sim not in seen, 'Invalid or reused device')
    seen.add(sim)
    try:
        inventory = json.loads(output('xcrun', 'simctl', 'list', 'devices', '--json'))
        device = [d for d in inventory['devices'][runtime['identifier']] if d['udid'] == sim]
        require(len(device) == 1 and device[0]['name'] == name and device[0].get('isAvailable')
                and device[0]['deviceTypeIdentifier'] == kind and device[0]['state'] == 'Shutdown',
                'Expected a new, matching, still-shut-down simulator')
        print('WKDEVICE', arm, sim, kind, runtime['identifier'], runtime.get('buildversion'), flush=True)
        subprocess.run(['xcrun', 'simctl', 'boot', sim], check=True)
        subprocess.run(['xcrun', 'simctl', 'bootstatus', sim, '-b'], check=True)
        bundle = out / (arm + '.xcresult')
        cmd = ['xcodebuild', '-xctestrun', config, '-destination', 'platform=iOS Simulator,id=' + sim,
               '-only-testing:DshIOSTests/FireflyWebKitOrderDiagnostics/testCounterbalancedStartup',
               '-resultBundlePath', bundle, '-parallel-testing-enabled', 'NO', 'test-without-building']
        # Filter before publishing. Never echo the app console or host environment.
        result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
        return collect(arm, sim, out, bundle, result)
    finally:
        subprocess.run(['xcrun', 'simctl', 'shutdown', sim], check=True)


def measure():
    os.chdir('app')
    require((Path('DshIOSTests') / FIXTURE).read_bytes() == fixture(), 'Fixture missing')
    require(FIXTURE in Path('DshIOS.xcodeproj/project.pbxproj').read_text(), 'XcodeGen did not include the fixture')
    require(output('xcodebuild', '-version').splitlines() == ['Xcode 27.2', 'Build version 27B52'], 'Wrong toolchain')
    require(output('uname', '-m') == 'arm64', 'Expected arm64 host')
    print('WKHOST', 'xcode-27', os.getenv('ImageOS'), os.getenv('ImageVersion'),
          output('sw_vers', '-productVersion'), output('sw_vers', '-buildVersion'), flush=True)
    inventory = json.loads(output('xcrun', 'simctl', 'list', '--json'))
    kind, runtime, build_device = pick_device(inventory)
    for entry in ('Add :application-identifier string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)',
                  'Add :keychain-access-groups array',
                  'Add :keychain-access-groups:0 string FIREFLYCI.$(PRODUCT_BUNDLE_IDENTIFIER)'):
        subprocess.run(['/usr/libexec/PlistBuddy', '-c', entry, 'DshIOS/DshIOS.entitlements'], check=True)
    derived = Path.cwd() / 'build/DerivedData'
    out = Path.cwd() / 'build/webkit-order'
    out.mkdir(parents=True, exist_ok=False)
    (out / 'evidence').mkdir()
    save(out / 'evidence' / 'run.json', {'base': BASE, 'commit': os.getenv('GITHUB_SHA'), 'order': ARMS})
    subprocess.run(['xcodebuild', '-project', 'DshIOS.xcodeproj', '-scheme', 'DshIOS',
                    '-destination', 'platform=iOS Simulator,id=' + build_device,
                    '-derivedDataPath', derived, '-skipPackagePluginValidation',
                    '-parallel-testing-enabled', 'NO', 'ARCHS=arm64', 'ONLY_ACTIVE_ARCH=YES',
                    'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-',
                    'COMPILATION_CACHE_ENABLE_CACHING=NO', 'build-for-testing', '-quiet'], check=True)
    products = derived / 'Build/Products'
    configs = list(products.glob('*.xctestrun'))
    require(len(configs) == 1, 'Expected a single xctestrun')
    configs_by_arm = {arm: configuration(configs[0], arm) for arm in ARMS}
    print('WKBUILD one-xctestrun-sha256=' + hashlib.sha256(configs[0].read_bytes()).hexdigest(), flush=True)
    seen = {d['udid'] for group in inventory['devices'].values() for d in group}
    outcomes = []
    for arm in ARMS:
        try:
            outcomes.append(device_arm(arm, kind, runtime, configs_by_arm[arm], out, seen))
        except (RuntimeError, OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            print('WKERROR', arm, type(error).__name__, str(error)[:280], flush=True)
            outcomes.append(False)
    # Two predeclared arms, no repeats and no best-of selection.
    require(outcomes == [True, True], 'A diagnostic gate or a setup check failed')


if __name__ == '__main__':
    require(os.getenv('GITHUB_ACTIONS') == 'true' and os.getenv('CI_RUNNER_ENVIRONMENT') == 'github-hosted',
            'Use only disposable GitHub-hosted runners')
    require(os.getenv('GITHUB_REF') == 'refs/heads/' + BRANCH
            and output('git', 'rev-parse', 'HEAD^') == '14a30df61d4c178f82bf599e563b9fc422fb7596'
            and output('git', 'rev-parse', 'HEAD~2') == 'fb5c083ef6bb7c996e724595d9de9366d3c3d60c'
            and output('git', 'rev-parse', 'HEAD~3') == 'e035ba64442c03a850076cca2bad9be64b458170'
            and output('git', 'rev-parse', 'HEAD~4') == BASE, 'Unexpected branch or diagnostic ancestry')
    {'prepare': prepare, 'measure': measure}[sys.argv[1]]()
