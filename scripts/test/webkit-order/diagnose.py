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
        source = source.replace(placeholder, base64.b64encode(js.encode()).decode())
    return source.encode()


def prepare():
    changed = set(output('git', 'diff', '--name-only', BASE, 'HEAD').splitlines())
    require(changed == {'.github/workflows/firefly-webkit-order.yml',
                        'scripts/test/webkit-order/diagnose.py',
                        'scripts/test/webkit-order/' + FIXTURE}, 'Unexpected diagnostic diff')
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


def configuration(src, arm):
    tree = plistlib.loads(src.read_bytes())
    targets = [target for item in tree.get('TestConfigurations', [])
               for target in item.get('TestTargets', [])]
    if not targets:
        targets = [t for t in tree.values() if isinstance(t, dict) and 'TestBundlePath' in t]
    chosen = [t for t in targets if t.get('BlueprintName') == 'DshIOSTests'
              or 'DshIOSTests.xctest' in str(t.get('TestBundlePath', ''))]
    require(len(chosen) == 1, 'Expected a single application-hosted test bundle')
    for key in ('EnvironmentVariables', 'TestingEnvironmentVariables'):
        chosen[0].setdefault(key, {})['FIREFLY_WEBKIT_ORDER'] = arm
    dst = src.with_name(arm + '.xctestrun')  # same __TESTROOT__ as the original
    dst.write_bytes(plistlib.dumps(tree))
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


def read_trace(folder, arm):
    entries = []
    for path in folder.rglob('*'):
        if not path.is_file() or path.stat().st_size > 512_000:
            continue
        for line in path.read_bytes().decode('utf-8-sig', errors='replace').splitlines():
            if line.startswith('WKORDER arm=' + arm + ' ') and re.fullmatch(r'[A-Za-z0-9=_. -]+', line):
                print(line, flush=True)
                entries.append(line)
    expected = ['eager', 'lazy'] if arm == 'eager-first' else ['lazy', 'eager']
    gates = [line for line in entries if ' event=gate ' in line]
    require(len(gates) == 2, 'Missing or duplicate gate snapshot')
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
               '-resultBundlePath', bundle, '-parallel-testing-enabled', 'NO', 'test-without-building', '-quiet']
        result = subprocess.run(cmd)
        # Export even on failed assertions, before enforcing the exit status.
        folder = out / (arm + '-attachments')
        subprocess.run(['xcrun', 'xcresulttool', 'export', 'attachments', '--path', bundle,
                        '--output-path', folder], check=True, stdout=subprocess.DEVNULL)
        snapshots_green = read_trace(folder, arm)
        summary = json.loads(output('xcrun', 'xcresulttool', 'get', 'test-results', 'summary',
                                    '--path', bundle, '--compact'))
        counts = [summary[key] for key in ('totalTestCount', 'passedTests', 'failedTests', 'skippedTests')]
        print('WKRESULT', arm, 'exit=' + str(result.returncode), 'total/pass/fail/skip=', counts, flush=True)
        return result.returncode == 0 and counts == [1, 1, 0, 0] and snapshots_green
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
            and output('git', 'rev-parse', 'HEAD^') == 'fb5c083ef6bb7c996e724595d9de9366d3c3d60c'
            and output('git', 'rev-parse', 'HEAD~2') == 'e035ba64442c03a850076cca2bad9be64b458170'
            and output('git', 'rev-parse', 'HEAD~3') == BASE, 'Unexpected branch or diagnostic ancestry')
    {'prepare': prepare, 'measure': measure}[sys.argv[1]]()
