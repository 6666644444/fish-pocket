"""One bounded diagnostic experiment. Its status is not release evidence."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import sys
from uuid import UUID

BASE = 'abfca31292ef552c1cbcac00da37bdef1d1c9621'
BRANCH = 'diagnostics/firefly-webkit-order-reverse'
HERE = Path(__file__).resolve().parent
FIXTURE = 'WebKitOrderDiagnostics.swift'
ARMS = ('bare-first', 'app-first')
MODEL = 'iPhone 18 Pro'
OS = '27.0'


def require(value, message):
    if not value:
        raise RuntimeError(message)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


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
    browser.write_text(source)
    shutil.copyfile(HERE / FIXTURE, tests / FIXTURE)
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
    expected = ['app', 'bare'] if arm == 'app-first' else ['bare', 'app']
    gates = [line for line in entries if ' event=gate ' in line]
    require(len(gates) == 2, 'Missing or duplicate gate snapshot')
    for slot, (gate, kind) in enumerate(zip(gates, expected)):
        require('slot=' + str(slot) + ' kind=' + kind + ' ' in gate, 'Wrong arm order')
    return all(' titleAtGate=true' in gate for gate in gates)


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
    require((Path('DshIOSTests') / FIXTURE).read_bytes() == (HERE / FIXTURE).read_bytes(), 'Fixture missing')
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
                    'CODE_SIGNING_ALLOWED=YES', 'CODE_SIGN_IDENTITY=-', 'build-for-testing', '-quiet'], check=True)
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
    require(os.getenv('GITHUB_REF') == 'refs/heads/' + BRANCH and output('git', 'rev-parse', 'HEAD^') == BASE,
            'Unexpected branch or parent')
    {'prepare': prepare, 'measure': measure}[sys.argv[1]]()
