#!/usr/bin/env python3
"""Compile production sources, run disposable child/pipe E2Es, retain evidence."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import re
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser()
parser.add_argument('--output', type=Path, help='Evidence directory (default: a temporary directory)')
parser.add_argument('--expect-bugs', action='store_true')
parser.add_argument('--defer-first-reap', action='store_true', help='Inject one not-yet-reapable exit notification')
parser.add_argument('--source-ref', help='Compile unchanged production sources from this Git revision')
parser.add_argument('--contracts', action='store_true', help='Run the existing, unmodified fake-transport suite in a standalone package')
parser.add_argument('--cases', nargs='+', default=['close', 'timeout', 'cancel', 'echo', 'silent', 'closed-send', 'exit', 'deinit', 'descendant'])
args = parser.parse_args()
root = Path(__file__).resolve().parents[2]
out = args.output.resolve() if args.output else Path(tempfile.mkdtemp(prefix='codex-transport-evidence-'))
out.mkdir(parents=True, exist_ok=True)
print(f'Evidence: {out}', flush=True)
build = Path(tempfile.mkdtemp(prefix='codex-transport-e2e-'))
services = root / 'Sources/awesoMux/Services'
names = ['ProcessCodexAppServerTransport', 'ProcessCodexAppServerClient', 'CodexAppServerClient', 'CodexHookEntry', 'JSONValue', 'OneShotFlag', 'ProcessCommandRunner', 'CommandRunner']
sources = [services / (name + '.swift') for name in names]
bridge = root / 'Sources/AwesoMuxBridgeProtocol/MonotonicClock.swift'
source_ref = subprocess.check_output(['git', 'rev-parse', args.source_ref + '^{commit}'], cwd=root, text=True).strip() if args.source_ref else None

def materialize(source):
    if not source_ref:
        return source
    destination = build / 'revision' / source.relative_to(root)
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(subprocess.check_output(['git', 'show', source_ref + ':' + str(source.relative_to(root))], cwd=root))
    return destination

def swift_files(directory):
    if source_ref:
        paths = subprocess.check_output(
            ['git', 'ls-tree', '-r', '--name-only', source_ref, '--', str(directory.relative_to(root))],
            cwd=root, text=True
        ).splitlines()
        return [root / path for path in paths if path.endswith('.swift')]
    return sorted(directory.glob('*.swift'))


sources.extend(path for path in swift_files(services)
               if path.name in ('ProcessExecution.swift', 'ProcessCodexAppServerChild.swift')
               or path.name.startswith('ProcessCommandRunner+'))
source_paths = list(sources)
sources = [materialize(source) for source in sources]
modules = {'AwesoMuxBridgeProtocol': [bridge]}
if any('import UnicodeHygiene' in path.read_text() for path in sources):
    modules['UnicodeHygiene'] = swift_files(root / 'Sources/UnicodeHygiene')
for module, paths in modules.items():
    source_paths.extend(paths)
    modules[module] = [materialize(path) for path in paths]
module_sources = [path for paths in modules.values() for path in paths]

if args.defer_first_reap:
    needle = 'result = waitpid(pid, &status, WNOHANG)'
    candidates = {index: path.read_text() for index, path in enumerate(sources)
                  if path.name in ('ProcessCodexAppServerTransport.swift', 'ProcessCodexAppServerChild.swift')}
    if sum(text.count(needle) for text in candidates.values()) != 1:
        raise RuntimeError('Expected exactly one production reap syscall')
    index = next(index for index, text in candidates.items() if needle in text)
    transport = candidates[index].replace(needle, 'result = E2EDeferredReap.shared.waitpid(pid, &status, WNOHANG)')
    transport += """
private final class E2EDeferredReap: @unchecked Sendable {
    static let shared = E2EDeferredReap()
    private let lock = NSLock()
    private var shouldDefer = true
    func waitpid(_ pid: pid_t, _ status: UnsafeMutablePointer<Int32>?, _ options: Int32) -> pid_t {
        lock.lock()
        defer { lock.unlock() }
        if shouldDefer {
            shouldDefer = false
            return 0
        }
        return Darwin.waitpid(pid, status, options)
    }
}
"""
    sources[index] = build / sources[index].name
    sources[index].write_text(transport)

def redact(text):
    return text.replace(str(root), '<checkout>').replace(str(build), '<build>')

swiftc = ['swiftc', '-swift-version', '6', '-package-name', 'awesomux', '-parse-as-library']
commands = [
    [*swiftc, '-emit-library', '-emit-module', '-module-name', module, *map(str, paths),
     '-o', str(build / f'lib{module}.dylib'), '-emit-module-path', str(build / f'{module}.swiftmodule')]
    for module, paths in modules.items()
]
commands.append([*swiftc, '-I', str(build), '-L', str(build), *[f'-l{module}' for module in modules],
                 '-Xlinker', '-rpath', '-Xlinker', str(build), *map(str, sources),
                 str(root / 'script/codex-transport-e2e/Driver.swift'), '-o', str(build / 'driver')])
with (out / 'build.log').open('w') as log:
    for command in commands:
        log.write(redact(repr(command)) + '\n'); log.flush()
        compiled = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        log.write(redact(compiled.stdout)); log.flush()
        compiled.check_returncode()
results = []
for mode in args.cases:
    home = build / ('case-' + mode)
    home.mkdir()
    command = [str(build / 'driver'), mode, sys.executable, str(root / 'script/codex-transport-e2e/fixture.py'), str(home)]
    with (out / (mode + '.log')).open('w') as log:
        driver = subprocess.Popen(command, stdout=log, stderr=log, start_new_session=True)
        try:
            code = driver.wait(timeout=6)
        except subprocess.TimeoutExpired:
            log.write('WATCHDOG: driver exceeded 6 seconds\n'); log.flush()
            # Popen owns/reaps the driver; the fixture has its own alarm.
            driver.kill()
            driver.wait()
            code = 124
    expected = {'close': 1, 'timeout': 124, 'cancel': 124}.get(mode, 0) if args.expect_bugs else 0
    results.append({'mode': mode, 'exit': code, 'expected': expected, 'passed': code == expected})
if args.contracts:
    package = build / 'contracts'
    app = package / 'Sources/awesoMux'
    tests = package / 'Tests/awesoMuxTests'
    for directory in [app, tests]:
        directory.mkdir(parents=True)
    for source in sources:
        shutil.copy2(source, app)
    targets = []
    for module, paths in modules.items():
        directory = package / 'Sources' / module
        directory.mkdir()
        for path in paths:
            shutil.copy2(path, directory)
        targets.append(f'    .target(name: "{module}"),')
    targets.append(f'    .target(name: "awesoMux", dependencies: {json.dumps(list(modules))}),')
    for name in ['CodexAppServerClientTests.swift', 'FakeCodexAppServerTransport.swift']:
        shutil.copy2(materialize(root / 'Tests/awesoMuxTests' / name), tests)
    module_targets = '\n'.join(targets)
    (package / 'Package.swift').write_text(f'''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "CodexTransportContracts", platforms: [.macOS(.v15)], targets: [
{module_targets}
    .testTarget(name: "awesoMuxTests", dependencies: ["awesoMux"])
])
''')
    with (out / 'contracts.log').open('w') as log:
        result = subprocess.run(['swift', 'test', '--package-path', str(package), '--filter', 'ProcessCodexAppServerClientTests'], stdout=log, stderr=log, timeout=120)
    text = (out / 'contracts.log').read_text()
    match = re.search(r'Test run with (\d+) tests? .*passed', text)
    results.append({'mode': 'existing-contracts', 'exit': result.returncode, 'count': int(match[1]) if match else 0, 'passed': result.returncode == 0 and bool(match) and int(match[1]) > 0})
report = {'head': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=root, text=True).strip(), 'swift_version': subprocess.check_output(['swift', '--version'], text=True, stderr=subprocess.STDOUT).strip(), 'source_ref': source_ref, 'fault_injection': 'first waitpid returns zero' if args.defer_first_reap else None, 'source_sha256': {str(original.relative_to(root)): hashlib.sha256(actual.read_bytes()).hexdigest() for original, actual in zip(source_paths, sources + module_sources)}, 'harness_sha256': {name: hashlib.sha256((root / 'script/codex-transport-e2e' / name).read_bytes()).hexdigest() for name in ['run.py', 'fixture.py', 'Driver.swift']}, 'build': str(build), 'results': results}
(out / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
print(json.dumps(results, indent=2))
sys.exit(0 if all(r['passed'] for r in results) else 1)
