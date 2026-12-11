"""Launcher-level diagnostics checks with private fixture clients; no network."""
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
PWSH = Path(shutil.which('pwsh') or ROOT / '.tools/powershell/pwsh')
TOKEN = 'INTEGRATION_SAS_SECRET_NEVER_EXPORT'
URL = 'https://storage.example.invalid/container/file?sp=r&sig=' + TOKEN


class NetworkLauncherTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='network launcher with spaces ')
        self.addCleanup(self.tmp.cleanup)
        self.folder = Path(self.tmp.name)
        self.package = self.folder / 'package'
        self.package.mkdir()
        for script in ('run.sh', 'run.ps1'):
            shutil.copy2(ROOT / script, self.package / script)
        shutil.copytree(ROOT / 'assets', self.package / 'assets')
        self.bin = self.folder / 'fixture clients'
        self.bin.mkdir()
        self.url_file = self.folder / 'url.txt'
        self.url_file.write_text(URL + '\n')
        self.calls = self.folder / 'curl.calls'
        self.azcopy_calls = self.folder / 'azcopy.calls'
        self.ready = self.folder / 'probe.ready'
        self.output = self.folder / 'reports'
        self.environment = {k: v for k, v in os.environ.items()
                            if k.lower() not in ('http_proxy', 'https_proxy', 'all_proxy', 'no_proxy')}
        self.environment.update(PATH=str(self.bin) + os.pathsep + self.environment['PATH'],
                                FIXTURE_CURL_CALLS=str(self.calls), FIXTURE_READY=str(self.ready),
                                FIXTURE_AZCOPY_CALLS=str(self.azcopy_calls), FIXTURE_TOKEN=TOKEN,
                                FIXTURE_TRANSFER=str(ROOT / 'assets/self-test.ndjson'))
        self.fake_azcopy = self.bin / 'fake azcopy'
        self.write_client(self.fake_azcopy, r'''
import os,pathlib,sys
if '--version' in sys.argv:
    print('azcopy version 10.34.2');sys.exit(0)
assert sys.argv[1]=='copy' and os.environ['FIXTURE_TOKEN'] in sys.argv[2]
assert sys.argv[3] in ('/dev/null','NUL')
assert pathlib.Path(os.environ['FIXTURE_CURL_CALLS']).read_text().splitlines()==['HEAD','GET']
pathlib.Path(os.environ['FIXTURE_AZCOPY_CALLS']).write_text('copy')
print(pathlib.Path(os.environ['FIXTURE_TRANSFER']).read_text(),flush=True)
print('private client detail https://storage.example.invalid/?sig='+os.environ['FIXTURE_TOKEN'],file=sys.stderr)
''')
        self.write_client(self.bin / 'curl', r'''
import os,pathlib,sys,time
a=sys.argv[1:]
if '--version' in a:
    print('curl 8.7.1 fixture');sys.exit(0)
assert '--config' in a and os.environ['FIXTURE_TOKEN'] not in ' '.join(a)
config=a[a.index('--config')+1]
text=sys.stdin.read() if config=='-' else pathlib.Path(config).read_text()
assert os.environ['FIXTURE_TOKEN'] in text
assert '--insecure' not in a and '--location' not in a and '-L' not in a
assert a[a.index('--proto')+1]=='=https'
head='--head' in a
with pathlib.Path(os.environ['FIXTURE_CURL_CALLS']).open('a') as f:f.write(('HEAD' if head else 'GET')+'\n')
mode=os.environ.get('FIXTURE_PROBE','valid')
if mode=='wait':
    pathlib.Path(os.environ['FIXTURE_READY']).write_text(str(os.getpid()))
    time.sleep(60)
status=0 if mode=='dns' else (200 if head else 206)
code=6 if mode=='dns' else 0
token=os.environ['FIXTURE_TOKEN']
headers=['HTTP/1.1 '+str(status)+' Test','Content-Length: '+('100000000' if head else '1'),
         'Content-Range: bytes 0-0/100000000','Content-Type: application/octet-stream',
         'x-ms-request-id: '+token,'x-ms-error-code: '+token,
         'Location: https://other.invalid/?sig='+token]
pathlib.Path(a[a.index('--dump-header')+1]).write_text('\r\n'.join(headers)+'\r\n\r\n')
if not head:
    assert a[a.index('--range')+1]=='0-0'
    pathlib.Path(a[a.index('--output')+1]).write_bytes(b'x')
metrics={'http_status':status,'proxy_http_status':0,'remote_ip':'203.0.113.20',
         'remote_port':443,'local_ip':'192.0.2.20','time_namelookup_seconds':0.01,
         'time_connect_seconds':0 if code else 0.02,'time_appconnect_seconds':0 if code else 0.04,
         'time_starttransfer_seconds':0 if code else 0.08,'time_total_seconds':0.1,
         'downloaded_bytes':0 if head or code else 1,'tls_verify_result':0}
for k,v in metrics.items():print(str(k)+'='+str(v))
print('private curl detail https://storage.example.invalid/?sig='+token,file=sys.stderr)
sys.exit(code)
''')

    @staticmethod
    def write_client(path, body):
        path.write_text('#!' + sys.executable + '\n' + body)
        path.chmod(0o755)

    def command(self, powershell=False, diagnostics_only=False):
        azcopy = self.folder / 'deliberately missing azcopy' if diagnostics_only else self.fake_azcopy
        if powershell:
            command = [str(PWSH), '-NoLogo', '-NoProfile', '-File', str(self.package / 'run.ps1'),
                       '-UrlFile', str(self.url_file), '-AzCopyPath', str(azcopy),
                       '-OutputDir', str(self.output)]
            if diagnostics_only:command += ['-DiagnosticsOnly']
        else:
            command = ['/bin/bash', str(self.package / 'run.sh'), '--url-file', str(self.url_file),
                       '--azcopy-path', str(azcopy), '--output-dir', str(self.output)]
            if diagnostics_only:command += ['--diagnostics-only']
        return command

    def report(self, result):
        text = result.stdout + result.stderr
        reports = list(self.output.glob('*/report.json'))
        self.assertEqual(len(reports), 1, text)
        for private in (TOKEN, 'SECRET_DO_NOT_EXPORT', URL):
            self.assertNotIn(private, text)
            for path in reports[0].parent.iterdir():
                self.assertNotIn(private, path.read_text(), path.name)
        self.assertTrue((reports[0].parent / 'report.html').is_file())
        self.assertIn('Report:', text)
        return json.loads(reports[0].read_text())

    def launch(self, powershell=False, diagnostics_only=False, scenario='valid'):
        result = subprocess.run(self.command(powershell, diagnostics_only), text=True,
                                capture_output=True, env=dict(self.environment, FIXTURE_PROBE=scenario),
                                timeout=25)
        return result, self.report(result)

    def assert_automatic(self, powershell):
        result, report = self.launch(powershell)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(report['outcome'], 'completed')
        self.assertEqual(self.calls.read_text().splitlines(), ['HEAD', 'GET'])
        self.assertEqual(self.azcopy_calls.read_text(), 'copy')
        diagnostics = report['diagnostics']
        self.assertFalse(diagnostics['diagnostics_only'])
        self.assertEqual(diagnostics['preflight']['client'], 'curl', diagnostics['preflight'])
        self.assertEqual(diagnostics['preflight']['status'], 'complete', diagnostics['preflight'])
        self.assertEqual(diagnostics['preflight_assessment']['code'], 'accessible', diagnostics['preflight'])
        self.assertTrue(diagnostics['preflight']['requests'][1]['range_valid'])

    def test_bash_diagnostics_run_automatically_before_transfer(self):
        self.assert_automatic(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell runtime unavailable')
    def test_powershell_diagnostics_run_automatically_before_transfer(self):
        self.assert_automatic(True)

    def assert_transfer_overrides_probe_failure(self, powershell):
        result, report = self.launch(powershell, scenario='dns')
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(report['outcome'], 'completed')
        self.assertEqual(self.azcopy_calls.read_text(), 'copy')
        diagnostics = report['diagnostics']
        self.assertEqual(diagnostics['preflight_assessment']['code'], 'dns_error')
        self.assertEqual(diagnostics['assessment']['code'], 'probe_mismatch')

    def test_bash_successful_transfer_remains_authoritative(self):
        self.assert_transfer_overrides_probe_failure(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell runtime unavailable')
    def test_powershell_successful_transfer_remains_authoritative(self):
        self.assert_transfer_overrides_probe_failure(True)

    def assert_only_success(self, powershell):
        result, report = self.launch(powershell, diagnostics_only=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(report['outcome'], 'diagnostics_passed')
        self.assertEqual(report['azcopy_version'], 'not run')
        self.assertTrue(report['diagnostics']['diagnostics_only'])
        self.assertEqual(report['diagnostics']['assessment']['code'], 'accessible')
        self.assertEqual(self.calls.read_text().splitlines(), ['HEAD', 'GET'])
        self.assertFalse(self.azcopy_calls.exists())

    def test_bash_diagnostics_only_needs_no_azcopy(self):
        self.assert_only_success(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell runtime unavailable')
    def test_powershell_diagnostics_only_needs_no_azcopy(self):
        self.assert_only_success(True)

    def assert_only_dns_failure(self, powershell):
        result, report = self.launch(powershell, diagnostics_only=True, scenario='dns')
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(report['outcome'], 'diagnostics_failed')
        self.assertEqual(report['diagnostics']['assessment']['code'], 'dns_error')
        self.assertFalse(self.azcopy_calls.exists())
        self.assertIn('DNS', result.stdout)

    def test_bash_diagnostics_only_dns_failure_has_failure_exit(self):
        self.assert_only_dns_failure(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell runtime unavailable')
    def test_powershell_diagnostics_only_dns_failure_has_failure_exit(self):
        self.assert_only_dns_failure(True)

    def test_bash_interrupted_preflight_retains_report(self):
        process = subprocess.Popen(self.command(), text=True, stdout=subprocess.PIPE,
                                   stderr=subprocess.PIPE, start_new_session=True,
                                   env=dict(self.environment, FIXTURE_PROBE='wait'))
        try:
            deadline = time.monotonic() + 5
            while not self.ready.exists() and time.monotonic() < deadline:time.sleep(0.02)
            self.assertTrue(self.ready.exists(), 'Fixture curl did not start')
            os.killpg(process.pid, signal.SIGINT)
            stdout, stderr = process.communicate(timeout=10)
            result = subprocess.CompletedProcess(process.args, process.returncode, stdout, stderr)
            report = self.report(result)
            self.assertEqual(result.returncode, 130, stdout + stderr)
            self.assertEqual(report['outcome'], 'interrupted')
            self.assertEqual(report['diagnostics']['preflight']['status'], 'interrupted')
            self.assertFalse(self.azcopy_calls.exists())
        finally:
            try:os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:pass
            if process.poll() is None:process.wait()

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell runtime unavailable')
    def test_powershell_interrupted_preflight_retains_report(self):
        # Redirected test input has no console Ctrl-C key. Substitute only that
        # callback; the real probe, child cancellation and report path still run.
        probe = self.package / 'assets/network-probe.ps1'
        with probe.open('a') as stream:
            stream.write('\nfunction Test-InterruptKey { Test-Path -LiteralPath $env:FIXTURE_READY }\n')
        result, report = self.launch(True, scenario='wait')
        self.assertEqual(result.returncode, 130, result.stdout + result.stderr)
        self.assertEqual(report['outcome'], 'interrupted')
        self.assertEqual(report['diagnostics']['preflight']['status'], 'interrupted')
        self.assertFalse(self.azcopy_calls.exists())
        self.assertTrue(self.ready.exists())
        with self.assertRaises(ProcessLookupError):os.kill(int(self.ready.read_text()), 0)


if __name__ == '__main__':unittest.main()
