"""Development tests: no Azure account, live SAS token or cloud storage required."""
import contextlib
import csv
import io
import importlib.util
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = (ROOT / "assets/self-test.ndjson").read_text()
PWSH = Path(shutil.which("pwsh") or ROOT / ".tools/powershell/pwsh")
SYSTEM = "darwin" if platform.system() == "Darwin" else "linux"
ARCH = "arm64" if platform.machine() in ("arm64", "aarch64") else "amd64"
AZCOPY = ROOT / "vendor" / f"{SYSTEM}-{ARCH}" / "azcopy"


def parse_awk(raw, directory, **overrides):
    options = dict(timeline=str(directory / "timeline.csv"), status_file=str(directory / "status"),
                   diagnostic_catalog=str(ROOT / 'assets/failure-messages.tsv'),
                   exit_code="0", stop_reason="", expected="0", started="2026-01-01T00:00:00Z",
                   platform="test", source_host="example.invalid", azcopy_version="10.34.2",
                   concurrency="1", block_size="4", max_seconds="30", wall_seconds="10", test_mode="0")
    options.update({k: str(v) for k, v in overrides.items()})
    command = ["awk"]
    for key, value in options.items():
        command += ["-v", f"{key}={value}"]
    command += ["-f", str(ROOT / "assets/parse-azcopy.awk")]
    result = subprocess.run(command, input=raw, text=True, capture_output=True, check=True)
    return json.loads(result.stdout)


class ParserTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.directory = Path(self.tmp.name)

    def test_rates_and_privacy(self):
        data = parse_awk(FIXTURE, self.directory)
        self.assertEqual(data["outcome"], "completed")
        self.assertEqual(data["goodput_mbps"], 80)
        self.assertEqual(data["peak_interval_mbps"], 160)
        self.assertEqual(data["min_interval_mbps"], 0)
        self.assertEqual(data["zero_progress_intervals"], 1)
        self.assertEqual(data["payload_bytes_including_retries"], 104000000)
        self.assertNotIn("SECRET_DO_NOT_EXPORT", json.dumps(data))
        rows = list(csv.DictReader(io.StringIO((self.directory / "timeline.csv").read_text())))
        self.assertEqual(len(rows), 4)
        self.assertEqual(float(rows[-1]["interval_mbps"]), 88)

    def test_nonzero_exit_or_size_mismatch_cannot_pass(self):
        failed = parse_awk(FIXTURE, self.directory, exit_code=1)
        self.assertEqual(failed["outcome"], "failed")
        self.assertIsNone(failed["goodput_mbps"])
        mismatch = parse_awk(FIXTURE, self.directory, expected=104857600)
        self.assertEqual(mismatch["outcome"], "size_mismatch")

    def test_missing_summary_and_counters_stay_unknown(self):
        data = parse_awk('{"MessageType":"Error","MessageContent":"secret"}\n', self.directory)
        self.assertEqual(data["outcome"], "failed")
        self.assertIsNone(data["bytes_transferred"])
        self.assertIsNone(data["network_error_percent"])
        self.assertFalse(data["has_final_summary"])
        self.assertIsNone(data["min_interval_mbps"])
        self.assertIsNone(data["peak_interval_mbps"])

    def test_live_average_and_extrema_survive_the_recent_message_window(self):
        state = self.directory / 'live-speeds'

        def live(raw):
            result = subprocess.run(['awk', '-v', 'live=1', '-v', f'live_state={state}',
                '-v', 'columns=79', '-f', str(ROOT/'assets/parse-azcopy.awk')],
                input=raw, text=True, capture_output=True, check=True)
            self.assertEqual(len(result.stdout.splitlines()), 1)
            return result.stdout

        first = live(FIXTURE)
        # Includes retries, and weights elapsed time rather than averaging interval rates.
        self.assertIn('Avg 83.2 | Min 0.0 | Max 160.0 Mbps', first)
        # After early extrema have left the 100-message tail, recent rates are 8 Mbps.
        recent = []
        for second in (11, 12, 13):
            recent.append(json.dumps({'TimeStamp': f'2026-01-01T00:00:{second}Z',
                'MessageType': 'Progress', 'MessageContent': json.dumps({
                    'JobStatus': 'InProgress', 'BytesOverWire': str(104000000+(second-10)*1000000)})}))
        self.assertIn('Avg 65.8 | Min 0.0 | Max 160.0 Mbps', live('\n'.join(recent)))
        self.assertNotIn('SECRET_DO_NOT_EXPORT', first)

    def test_timeout_retains_partial_counters(self):
        partial = "\n".join(FIXTURE.splitlines()[:3])
        data = parse_awk(partial, self.directory, stop_reason="timeout", exit_code=137)
        self.assertEqual(data["outcome"], "timeout")
        self.assertEqual(data["bytes_transferred"], 20000000)
        self.assertIsNone(data["goodput_mbps"])

    def test_large_file_and_midnight_timing(self):
        lines = [json.loads(line) for line in FIXTURE.splitlines()]
        lines[0]["TimeStamp"] = "2025-12-31T23:59:55+05:30"
        lines[-1]["TimeStamp"] = "2026-01-01T00:00:05+05:30"
        stats = json.loads(lines[-1]["MessageContent"])
        stats.update(TotalBytesTransferred="5000000000", TotalBytesEnumerated="5000000000", BytesOverWire="5000000000")
        lines[-1]["MessageContent"] = json.dumps(stats)
        data = parse_awk("\n".join(json.dumps(x) for x in (lines[0], lines[-1])), self.directory)
        self.assertEqual(data["job_observed_seconds"], 10)
        self.assertEqual(data["bytes_transferred"], 5000000000)
        self.assertEqual(data["goodput_mbps"], 4000)


class LauncherTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="Download test with spaces ")
        self.addCleanup(self.tmp.cleanup)
        self.directory = Path(self.tmp.name)
        self.url = self.directory / "url.txt"
        self.url.write_text("https://example.invalid/container/blob?sv=2025-01-01&sig=SECRET_DO_NOT_EXPORT%2B%2F%3D\n")
        self.fake = self.directory / "fake azcopy"
        self.fake.write_text("#!/usr/bin/env python3\n" +
            "import os,sys,time,json\n" +
            "if '--version' in sys.argv: print('azcopy version 10.34.2');sys.exit(0)\n" +
            "assert sys.argv[1]=='copy' and sys.argv[3] in ('/dev/null','NUL')\n" +
            "assert '--recursive=false' in sys.argv and '--disable-telemetry=true' in sys.argv\n" +
            "assert os.environ['AZCOPY_CONCURRENCY_VALUE']=='1'\n" +
            "assert os.environ.get('AZCOPY_TUNING_TEST') is None\n" +
            f"fixture={FIXTURE!r}\n" +
            "mode=os.environ.get('DOWNLOAD_TEST_SCENARIO','success')\n" +
            "errors={'auth':'RESPONSE 403: Forbidden\\nERROR CODE: AuthenticationFailed','permission':'RESPONSE 403: Forbidden\\nERROR CODE: AuthorizationPermissionMismatch','forbidden':'RESPONSE 403: Forbidden','dns':'dial tcp: lookup example.invalid: no such host','tls':'x509: certificate signed by unknown authority','missing':'RESPONSE 404: Not Found\\nERROR CODE: BlobNotFound'}\n" +
            "if mode=='url_only': print(json.dumps({'MessageType':'Error','MessageContent':'https://example.invalid/AuthenticationFailed?sig=SECRET_DO_NOT_EXPORT'}));sys.exit(1)\n" +
            "if mode=='log_auth':\n" +
            " with open(os.path.join(os.environ['AZCOPY_LOG_LOCATION'],'error.log'),'w') as f: f.write(errors['auth']+' https://example.invalid/file?sig=SECRET_DO_NOT_EXPORT')\n" +
            " sys.exit(1)\n" +
            "if mode in errors:\n" +
            " message=errors[mode]+' https://example.invalid/file?sig=SECRET_DO_NOT_EXPORT'\n" +
            " if mode=='tls': print(message,file=sys.stderr)\n" +
            " else: print(json.dumps({'MessageType':'Error','MessageContent':message}))\n" +
            " sys.exit(1)\n" +
            "if mode=='timeout':\n print('\\n'.join(fixture.splitlines()[:3]),flush=True);time.sleep(60)\n" +
            "elif mode=='killed':\n print('\\n'.join(fixture.splitlines()[:3]),flush=True);os.kill(os.getpid(),9)\n" +
            "elif mode=='partial_payload':\n" +
            " for line in fixture.splitlines()[:3]:\n" +
            "  envelope=json.loads(line);content=json.loads(envelope['MessageContent'])\n" +
            "  if envelope['MessageType']=='Progress': content.update(TotalBytesTransferred='0',TotalBytesEnumerated='100000000')\n" +
            "  envelope['MessageContent']=json.dumps(content);print(json.dumps(envelope),flush=True)\n" +
            " time.sleep(60)\n" +
            "elif mode=='live':\n print('\\n'.join(fixture.splitlines()[:3]),flush=True);time.sleep(4);print('\\n'.join(fixture.splitlines()[3:]),flush=True)\n" +
            "elif mode=='empty': pass\n" +
            "else: print(fixture,flush=True)\n" +
            "sys.exit(1 if mode=='failed' else 0)\n")
        self.fake.chmod(0o755)

    def launch(self, powershell=False, scenario="success", extra=None):
        output = self.directory / ("ps-reports" if powershell else "sh-reports")
        if powershell:
            command = [str(PWSH), "-NoLogo", "-NoProfile", "-File", str(ROOT / "run.ps1"), "-SkipDiagnostics",
                       "-UrlFile", str(self.url), "-AzCopyPath", str(self.fake), "-OutputDir", str(output)]
            if scenario == "timeout": command += ["-MaxSeconds", "1"]
        else:
            command = ["bash", str(ROOT / "run.sh"), "--skip-diagnostics", "--url-file", str(self.url), "--azcopy-path", str(self.fake), "--output-dir", str(output)]
            # Bash uses whole-second time samples. Give the Python fixture time
            # to emit its partial progress before testing deadline termination.
            if scenario == "timeout": command += ["--max-seconds", "3"]
        command += extra or []
        environment = dict(os.environ, DOWNLOAD_TEST_SCENARIO=scenario, AZCOPY_TUNING_TEST="must-be-cleared")
        result = subprocess.run(command, text=True, capture_output=True, env=environment, timeout=25)
        files = list(output.glob("*/report.json"))
        self.assertEqual(len(files), 1, result.stdout + result.stderr)
        data = json.loads(files[0].read_text())
        for path in files[0].parent.iterdir():
            self.assertNotIn("SECRET_DO_NOT_EXPORT", path.read_text())
        self.assertNotIn("SECRET_DO_NOT_EXPORT", result.stdout + result.stderr)
        return result, data, files[0].parent

    def regional_command(self, powershell, mode='valid', region='southindia', extra=None):
        # Model the exact source size, including the decimal MB/MiB distinction.
        fixture=[]
        for line in FIXTURE.splitlines():
            envelope=json.loads(line)
            if envelope['MessageType']=='EndOfJob':
                c=json.loads(envelope['MessageContent'])
                c.update(TotalBytesTransferred='104857600',TotalBytesEnumerated='104857600',BytesOverWire='108857600')
                envelope['MessageContent']=json.dumps(c)
            fixture.append(json.dumps(envelope))
        replacement='\n'.join(fixture)+'\n'
        self.fake.write_text(self.fake.read_text().replace(repr(FIXTURE),repr(replacement)))
        url='https://testsouthindia.blob.core.windows.net/private/100MB.bin?sp=r&sr=b&se=2099-01-01T00%3A00%3A00Z&sig=SECRET_DO_NOT_EXPORT'
        body=json.dumps({'url':url.replace('testsouthindia.blob.core.windows.net','example.invalid') if mode=='bad_host' else url}).replace('&',r'\u0026')
        if mode=='bad_json': body='{"url": "broken SECRET_DO_NOT_EXPORT'
        output=self.directory/'regional-reports'
        environment=dict(os.environ)
        if powershell:
            quote=lambda v:"'"+str(v).replace("'","''")+"'"
            wrapper=self.directory/'regional-wrapper.ps1'
            wrapper.write_text("function Invoke-WebRequest {\nparam([switch]$UseBasicParsing,[string]$Uri,[string]$Method,[int]$TimeoutSec,[int]$MaximumRedirection)\n"+
                "if($Method -eq 'Head'){return [pscustomobject]@{StatusCode=200;Headers=@{'Content-Length'='"+('1' if mode=='wrong_size' else '104857600')+"'}}}\n"+
                "return [pscustomobject]@{StatusCode="+('429' if mode=='unavailable' else '200')+";Content="+quote(body)+"}\n}\n"+
                "& "+quote(ROOT/'run.ps1')+" -SkipDiagnostics -AzureTest -Region "+quote(region)+" -AzCopyPath "+quote(self.fake)+" -OutputDir "+quote(output)+(' -SizeMB 10' if extra else '')+"\nexit $LASTEXITCODE\n")
            command=[str(PWSH),'-NoLogo','-NoProfile','-File',str(wrapper)]
        else:
            curl=self.directory/'curl'
            curl.write_text('#!/usr/bin/env python3\nimport sys,pathlib\na=sys.argv[1:]\n'+
                "if '--head' in a:\n assert '--config' in a and 'SECRET_DO_NOT_EXPORT' in sys.stdin.read()\n pathlib.Path(a[a.index('--dump-header')+1]).write_text('HTTP/1.1 200 OK\\r\\nContent-Length: "+('1' if mode=='wrong_size' else '104857600')+"\\r\\n')\n print('200',end='')\nelse:\n"+
                " assert 'blobName=100MB.bin' in a[-1] and 'operation=download' in a[-1]\n pathlib.Path(a[a.index('--output')+1]).write_text("+repr(body)+")\n print('"+('429' if mode=='unavailable' else '200')+"',end='')\n")
            curl.chmod(0o755)
            environment['PATH']=str(self.directory)+os.pathsep+environment['PATH']
            command=['bash',str(ROOT/'run.sh'),'--skip-diagnostics','--azure-test','--region',region,'--azcopy-path',str(self.fake),'--output-dir',str(output)]
            command+=extra or []
        result=subprocess.run(command,text=True,capture_output=True,env=environment,timeout=20)
        self.assertNotIn('SECRET_DO_NOT_EXPORT',result.stdout+result.stderr)
        return result,output

    def check_regional_link(self,powershell):
        result,output=self.regional_command(powershell)
        self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        self.assertIn('South India | 104.86 MB',result.stdout)
        report=next(output.glob('*/report.json'))
        data=json.loads(report.read_text())
        self.assertEqual(data['outcome'],'completed')
        self.assertEqual(data['region'],'southindia')
        self.assertEqual(data['region_name'],'South India')
        self.assertEqual(data['source_mode'],'azure_speed_test')
        self.assertEqual(data['configuration']['expected_bytes'],104857600)
        for file in report.parent.iterdir(): self.assertNotIn('SECRET_DO_NOT_EXPORT',file.read_text())

    def test_unix_creates_regional_link_privately(self):
        self.check_regional_link(False)

    @unittest.skipUnless(PWSH.exists(),'Portable PowerShell runtime is not installed')
    def test_powershell_creates_regional_link_privately(self):
        self.check_regional_link(True)

    def check_bad_regional_link(self,powershell):
        for mode in ('unavailable','bad_host','bad_json','wrong_size'):
            with self.subTest(mode=mode):
                result,output=self.regional_command(powershell,mode)
                self.assertEqual(result.returncode,2,result.stdout+result.stderr)
                self.assertIn('Error:',result.stdout+result.stderr)
                self.assertFalse(list(output.glob('*/report.json')))
        for region,extra in [('not-a-region',None),('southindia',['--size-mb','10'])]:
            with self.subTest(region=region,extra=extra):
                result,output=self.regional_command(powershell,region=region,extra=extra)
                self.assertEqual(result.returncode,2,result.stdout+result.stderr)
                self.assertFalse(list(output.glob('*/report.json')))

    def test_unix_regional_service_and_input_failures(self):
        self.check_bad_regional_link(False)

    @unittest.skipUnless(PWSH.exists(),'Portable PowerShell runtime is not installed')
    def test_powershell_regional_service_and_input_failures(self):
        self.check_bad_regional_link(True)

    def test_region_list_needs_no_azcopy_or_network(self):
        commands=[['bash',str(ROOT/'run.sh'),'--skip-diagnostics','--list-regions']]
        if PWSH.exists(): commands.append([str(PWSH),'-NoLogo','-NoProfile','-File',str(ROOT/'run.ps1'),'-SkipDiagnostics','-ListRegions'])
        for command in commands:
            result=subprocess.run(command,text=True,capture_output=True,timeout=10)
            self.assertEqual(result.returncode,0,result.stdout+result.stderr)
            self.assertIn('southindia',result.stdout)
            self.assertIn('eastus',result.stdout)
            self.assertNotIn('Expected file size',result.stdout)

    @unittest.skipUnless(platform.system()=='Darwin', 'macOS idle-sleep assertion')
    def test_macos_idle_sleep_assertion_ends_with_test(self):
        capture=self.directory/'awake-screen.txt'
        output=self.directory/'awake-reports'
        command=['bash',str(ROOT/'run.sh'),'--skip-diagnostics','--url-file',str(self.url),'--azcopy-path',str(self.fake),'--output-dir',str(output)]
        with capture.open('w') as stream:
            process=subprocess.Popen(command,stdout=stream,stderr=stream,env=dict(os.environ,DOWNLOAD_TEST_SCENARIO='live'))
            try:
                deadline=time.monotonic()+3.8
                while time.monotonic()<deadline and 'Avg 40.0' not in capture.read_text():time.sleep(0.05)
                self.assertIn('Avg 40.0',capture.read_text())
                child=subprocess.check_output(['/usr/bin/pgrep','-P',str(process.pid),'-x','caffeinate'],text=True).strip()
                self.assertTrue(child.isdigit())
                assertions=subprocess.check_output(['/usr/bin/pmset','-g','assertions'],text=True)
                self.assertRegex(assertions,rf'pid {child}\(caffeinate\):[^\n]*PreventUserIdleSystemSleep')
                self.assertEqual(process.wait(timeout=15),0,capture.read_text())
                with self.assertRaises(ProcessLookupError):os.kill(int(child),0)
            finally:
                if process.poll() is None:process.kill();process.wait()

    def test_unix_success_spaced_paths_and_no_saved_payload(self):
        result, data, folder = self.launch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(data["outcome"], "completed")
        self.assertIn("DOWNLOAD RESULTS", result.stdout)
        self.assertRegex(result.stdout,r'Average completed-file speed\s+80.00 Mbps')
        self.assertRegex(result.stdout,r'Average speed to last update\s+83.20 Mbps')
        self.assertRegex(result.stdout,r'Minimum interval speed\s+0.00 Mbps')
        self.assertRegex(result.stdout,r'Peak interval speed\s+160.00 Mbps')
        self.assertRegex(result.stdout,r'Average request latency\s+120.00 ms')
        self.assertRegex(result.stdout,r'Network request errors\s+1.50%')
        self.assertEqual(data["goodput_mbps"],80)
        self.assertEqual(data["average_request_ms"],120)
        self.assertEqual(data["network_error_percent"],1.5)
        self.assertIn("Average request latency",(folder/"report.html").read_text())
        self.assertEqual(set(p.name for p in folder.iterdir()), {"report.json", "report.html", "timeline.csv"})

    def test_unix_failure_and_empty_output(self):
        for mode in ("failed", "empty"):
            with self.subTest(mode=mode):
                result, data, folder = self.launch(scenario=mode)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(data["outcome"], "failed")
                # Leave only one invocation in the output root for the next iteration.
                import shutil
                shutil.rmtree(folder)

    def test_unix_timeout(self):
        started = time.monotonic()
        result, data, _ = self.launch(scenario="timeout")
        self.assertLess(time.monotonic() - started, 10)  # Fixture otherwise sleeps 60 seconds.
        self.assertEqual(result.returncode, 1)
        self.assertEqual(data["outcome"], "timeout")
        self.assertEqual(data["bytes_transferred"], 20000000)
        self.assertIn(data['diagnostics']['assessment']['finding'], result.stdout)
        self.assertIn('Payload rx:', result.stdout)
        self.assertNotIn('Not reported', result.stdout)

    def check_killed_transfer(self, powershell):
        result, data, folder = self.launch(powershell=powershell, scenario='killed')
        self.assertEqual(result.returncode, 1, result.stdout+result.stderr)
        self.assertEqual(data['failure']['category'], 'process_terminated')
        self.assertEqual(data['payload_bytes_including_retries'], 20000000)
        self.assertEqual(data['average_observed_mbps'], 40)
        self.assertFalse(data['has_final_summary'])
        self.assertIn(data['diagnostics']['assessment']['finding'], result.stdout)
        self.assertEqual(data['diagnostics']['assessment']['code'],'process_terminated')
        self.assertIn('Payload rx: 20.00 / -- MB', result.stdout)
        self.assertNotIn('Killed:', result.stdout+result.stderr)
        self.assertEqual({p.name for p in folder.iterdir()}, {'report.json','report.html','timeline.csv'})

    @unittest.skipIf(os.name == 'nt', 'Uses Unix SIGKILL')
    def test_unix_killed_transfer_saves_report(self):
        self.check_killed_transfer(False)

    @unittest.skipUnless(os.name != 'nt' and PWSH.exists(), 'Requires Unix and portable PowerShell')
    def test_powershell_killed_transfer_saves_report(self):
        self.check_killed_transfer(True)

    def check_update_during_transfer(self, powershell):
        import shutil
        package=self.directory/'package'
        package.mkdir()
        script=package/('run.ps1' if powershell else 'run.sh')
        shutil.copy2(ROOT/script.name, script)
        shutil.copytree(ROOT/'assets', package/'assets')
        output=self.directory/'update-reports'
        command=([str(PWSH),'-NoLogo','-NoProfile','-File',str(script),'-SkipDiagnostics','-UrlFile',str(self.url),
            '-AzCopyPath',str(self.fake),'-OutputDir',str(output)] if powershell else
            ['bash',str(script),'--skip-diagnostics','--url-file',str(self.url),'--azcopy-path',str(self.fake),'--output-dir',str(output)])
        capture=self.directory/'update-screen.txt'
        with capture.open('w') as stream:
            process=subprocess.Popen(command, stdout=stream, stderr=stream,
                env=dict(os.environ, DOWNLOAD_TEST_SCENARIO='live'))
            try:
                deadline=time.monotonic()+3.8
                while time.monotonic()<deadline and 'Avg 40.0' not in capture.read_text():
                    time.sleep(0.05)
                self.assertIn('Avg 40.0', capture.read_text())
                self.assertIsNone(process.poll())
                # Simulate an in-place edit after the transfer has started.
                script.write_text("'broken replacement\n")
                for asset in (package/'assets').iterdir():
                    asset.write_text("'broken replacement\n")
                self.assertEqual(process.wait(timeout=15), 0, capture.read_text())
            finally:
                if process.poll() is None: process.kill();process.wait()
        reports=list(output.glob('*/report.json'))
        self.assertEqual(len(reports), 1, capture.read_text())
        report=json.loads(reports[0].read_text())
        self.assertEqual(report['outcome'], 'completed')
        self.assertEqual(report['average_observed_mbps'], 83.2)
        self.assertIn('Avg 83.2 | Min 0.0 | Max 160.0 Mbps', capture.read_text())
        self.assertIn('<!doctype html>', (reports[0].parent/'report.html').read_text().lower())

    def test_unix_updates_do_not_change_active_run(self):
        self.check_update_during_transfer(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell development runtime is not installed')
    def test_powershell_updates_do_not_change_active_run(self):
        self.check_update_during_transfer(True)

    def check_failure_reports(self, powershell):
        import shutil
        for scenario, category in [('auth','authentication_failed'),('permission','permission_denied'),
                ('forbidden','access_denied'),('dns','dns_error'),('tls','tls_error'),('missing','not_found'),
                ('log_auth','authentication_failed'),('url_only','unknown'),('empty','unknown')]:
            with self.subTest(scenario=scenario):
                result,data,folder=self.launch(powershell=powershell,scenario=scenario)
                self.assertEqual(result.returncode,1)
                self.assertEqual(data['failure']['category'],category)
                self.assertIn('DOWNLOAD FAILED',result.stdout)
                self.assertIn(data['diagnostics']['assessment']['finding'],result.stdout)
                self.assertIn(data['diagnostics']['assessment']['next_step'],result.stdout)
                self.assertEqual(data['diagnostics']['assessment']['code'],{'unknown':'failed_unknown','tls_error':'tls_handshake'}.get(category,category))
                self.assertIn('speed was not assessed',result.stdout)
                self.assertNotIn('Not reported',result.stdout)
                self.assertLessEqual(len(result.stdout.split('DOWNLOAD FAILED')[1].splitlines()),11)
                shutil.rmtree(folder)

    def test_unix_failure_reason_and_compact_output(self):
        self.check_failure_reports(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell development runtime is not installed')
    def test_powershell_failure_reason_and_compact_output(self):
        self.check_failure_reports(True)

    def check_sas_time_diagnostics(self,powershell):
        import shutil
        cases=[('se=2000-01-01T00%3A00%3A00Z','sas_expired'),
               ('st=2099-01-01T00%3A00%3A00Z','sas_not_yet_valid'),
               ('se=2000-99-99T00%3A00%3A00Z','authentication_failed'),
               ('se=2099-01-01T00%3A00%3A00Z','authentication_failed')]
        for query,category in cases:
            with self.subTest(query=query):
                self.url.write_text('https://example.invalid/container/blob?'+query+'&sig=SECRET_DO_NOT_EXPORT\n')
                result,data,folder=self.launch(powershell=powershell,scenario='auth')
                self.assertEqual(data['failure']['category'],category)
                self.assertNotIn('Not reported',result.stdout)
                shutil.rmtree(folder)

    def test_unix_sas_expiry_and_validity(self):
        self.check_sas_time_diagnostics(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell development runtime is not installed')
    def test_powershell_sas_expiry_and_validity(self):
        self.check_sas_time_diagnostics(True)

    def check_live_before_completion(self, powershell):
        output = self.directory / 'live-reports'
        if powershell:
            command = [str(PWSH), '-NoLogo', '-NoProfile', '-File', str(ROOT/'run.ps1'),'-SkipDiagnostics',
                       '-UrlFile', str(self.url), '-AzCopyPath', str(self.fake), '-OutputDir', str(output)]
        else:
            command = ['bash', str(ROOT/'run.sh'),'--skip-diagnostics', '--url-file', str(self.url),
                       '--azcopy-path', str(self.fake), '--output-dir', str(output)]
        capture = self.directory / 'live-screen.txt'
        with capture.open('w') as stream:
            process = subprocess.Popen(command, stdout=stream, stderr=stream,
                env=dict(os.environ, DOWNLOAD_TEST_SCENARIO='live'))
            try:
                deadline = time.monotonic()+3.8
                while time.monotonic()<deadline and 'Min 0.0 | Max 80.0 Mbps' not in capture.read_text():
                    time.sleep(0.05)
                text = capture.read_text()
                self.assertIn('Avg 40.0 | Min 0.0 | Max 80.0 Mbps', text)
                self.assertIn('20/-- MB', text)
                self.assertIn('Err --% | Busy --%', text)
                self.assertIsNone(process.poll(), 'Progress must appear before the download process finishes')
                self.assertNotIn('SECRET_DO_NOT_EXPORT', text)
                self.assertEqual(process.wait(timeout=15), 0)
            finally:
                if process.poll() is None: process.kill();process.wait()
        self.assertIn('DOWNLOAD RESULTS', capture.read_text())
        self.assertIn('Avg 83.2 | Min 0.0 | Max 160.0 Mbps', capture.read_text())

    def check_single_terminal_line(self, powershell, interrupt=False):
        import fcntl
        import pty
        import select
        import struct
        import termios
        import signal
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
        output = self.directory / 'terminal-reports'
        if powershell:
            command = [str(PWSH), '-NoLogo', '-NoProfile', '-File', str(ROOT/'run.ps1'),'-Plain','-SkipDiagnostics',
                       '-UrlFile', str(self.url), '-AzCopyPath', str(self.fake), '-OutputDir', str(output)]
        else:
            command = ['bash', str(ROOT/'run.sh'),'--plain','--skip-diagnostics', '--url-file', str(self.url),
                       '--azcopy-path', str(self.fake), '--output-dir', str(output)]
        def claim_terminal():
            os.setsid()
            fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

        process = subprocess.Popen(command, stdin=slave if interrupt else subprocess.DEVNULL, stdout=slave, stderr=slave,
            preexec_fn=claim_terminal if interrupt else None,
            env=dict(os.environ, DOWNLOAD_TEST_SCENARIO='partial_payload' if interrupt else 'live', TERM='xterm', COLUMNS='80'))
        os.close(slave)
        raw = b''
        stop_sent = False
        try:
            deadline = time.monotonic()+20
            while time.monotonic()<deadline:
                if select.select([master], [], [], 0.1)[0]:
                    try: chunk = os.read(master, 65536)
                    except OSError: break
                    if not chunk: break
                    raw += chunk
                    if interrupt and not stop_sent and b'Avg 40.0 | Min 0.0 | Max 80.0 Mbps' in raw:
                        os.write(master, b'\x03')
                        stop_sent = True
                elif process.poll() is not None: break
            self.assertEqual(process.wait(timeout=2), 130 if interrupt else 0, raw.decode(errors='replace'))
        finally:
            if process.poll() is None: process.kill();process.wait()
            if interrupt:
                try: os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError: pass
            os.close(master)
        if interrupt:
            self.assertTrue(stop_sent)
            self.assertIn(b'Press Ctrl-C to interrupt the file download', raw)
            self.assertIn(b'DOWNLOAD RESULTS', raw)
            self.assertRegex(raw,rb'Average speed to last update\s+40.00 Mbps')
            self.assertRegex(raw,rb'Average completed-file speed\s+Not reported')
            reports = list(output.glob('*/report.json'))
            self.assertEqual(len(reports), 1)
            data = json.loads(reports[0].read_text())
            self.assertEqual(data['outcome'], 'interrupted')
            self.assertEqual(data['bytes_transferred'], 0)
            self.assertEqual(data['payload_bytes_including_retries'], 20000000)
            self.assertIn(b'~20% | 20/100 MB rx', raw)
            self.assertEqual(data['average_observed_mbps'], 40)
            self.assertEqual(data['min_interval_mbps'], 0)
            self.assertEqual(data['peak_interval_mbps'], 80)
            self.assertIsNone(data['goodput_mbps'])
            self.assertEqual({p.name for p in reports[0].parent.iterdir()}, {'report.json', 'report.html', 'timeline.csv'})
            for p in reports[0].parent.iterdir(): self.assertNotIn('SECRET_DO_NOT_EXPORT', p.read_text())
            self.assertNotIn(b'SECRET_DO_NOT_EXPORT', raw)
            return
        frames = re.findall(rb'\r([^\r\n]*\bAvg [^\r\n]*)', raw)
        self.assertGreaterEqual(len(frames), 2, raw.decode(errors='replace'))
        for frame in frames:
            self.assertLessEqual(len(frame), 79, frame)
            self.assertIn(b'Min ', frame)
            self.assertIn(b'Max ', frame)
        live_region = raw[raw.index(frames[0]):raw.index(b'DOWNLOAD RESULTS')]
        self.assertEqual(live_region.count(b'\n'), 2, 'Updates must repaint, with newlines only before the summary')
        self.assertIn(b'Min 0.0 | Max 160.0 Mbps', raw)
        self.assertNotIn(b'SECRET_DO_NOT_EXPORT', raw)

    @unittest.skipIf(os.name == 'nt', 'PTY harness requires Unix')
    def test_unix_terminal_repaints_one_line(self):
        self.check_single_terminal_line(False)

    @unittest.skipUnless(os.name != 'nt' and PWSH.exists(), 'Requires Unix PTY and portable PowerShell')
    def test_powershell_terminal_repaints_one_line(self):
        self.check_single_terminal_line(True)

    @unittest.skipIf(os.name == 'nt', 'PTY harness requires Unix')
    def test_unix_ctrl_c_saves_partial_reports(self):
        self.check_single_terminal_line(False, interrupt=True)

    @unittest.skipUnless(os.name != 'nt' and PWSH.exists(), 'Requires Unix PTY and portable PowerShell')
    def test_powershell_ctrl_c_saves_partial_reports(self):
        self.check_single_terminal_line(True, interrupt=True)

    def check_public_blob(self, powershell):
        self.url.write_text('https://example.blob.core.windows.net/container/file.csv\n')
        result, data, _ = self.launch(powershell=powershell,
            extra=['-PublicBlob'] if powershell else ['--public-blob'])
        self.assertEqual(result.returncode, 0, result.stdout+result.stderr)
        self.assertEqual(data['outcome'], 'completed')
        self.assertEqual(data['source_host'], 'example.blob.core.windows.net')
        command = ([str(PWSH), '-NoLogo', '-NoProfile', '-File', str(ROOT/'run.ps1'),'-SkipDiagnostics',
            '-UrlFile', str(self.url), '-AzCopyPath', str(self.fake)] if powershell else
            ['bash', str(ROOT/'run.sh'),'--skip-diagnostics', '--url-file', str(self.url), '--azcopy-path', str(self.fake)])
        # Anonymous access must be explicitly selected; never silently downgrade SAS mode.
        rejected = subprocess.run(command, capture_output=True, text=True, timeout=10)
        self.assertEqual(rejected.returncode, 2)

    def test_unix_public_blob_opt_in(self):
        self.check_public_blob(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell development runtime is not installed')
    def test_powershell_public_blob_opt_in(self):
        self.check_public_blob(True)

    def test_unix_progress_is_live(self):
        self.check_live_before_completion(False)

    @unittest.skipUnless(PWSH.exists(), 'Portable PowerShell development runtime is not installed')
    def test_powershell_progress_is_live(self):
        self.check_live_before_completion(True)

    @unittest.skipUnless(PWSH.exists(), "Portable PowerShell development runtime is not installed")
    def test_powershell_matches_unix_report(self):
        sh, a, _ = self.launch()
        ps, b, _ = self.launch(powershell=True)
        self.assertEqual(ps.returncode, 0, ps.stdout + ps.stderr)
        self.assertRegex(ps.stdout,r'Average speed to last update\s+83.20 Mbps')
        self.assertRegex(ps.stdout,r'Average request latency\s+120.00 ms')
        self.assertEqual(b["goodput_mbps"],80)
        self.assertEqual(b["average_request_ms"],120)
        self.assertEqual(a['configuration'].pop('idle_sleep_inhibited'), SYSTEM=='darwin')
        self.assertFalse(b['configuration'].pop('idle_sleep_inhibited'))
        for key in a:
            if key not in ("started_utc", "platform", "wall_seconds"):
                self.assertEqual(a[key], b[key], key)

    @unittest.skipUnless(PWSH.exists(), "Portable PowerShell development runtime is not installed")
    def test_powershell_timeout(self):
        result, data, _ = self.launch(powershell=True, scenario="timeout")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(data["outcome"], "timeout")
        self.assertEqual(data["bytes_transferred"], 20000000)


class PackagerTests(unittest.TestCase):
    def setUp(self):
        spec=importlib.util.spec_from_file_location('build_release', ROOT/'tools/build_release.py')
        self.builder=importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.builder)
        self.tmp=tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.target=Path(self.tmp.name)/'azcopy'
        self.target.write_bytes(b'old executable')
        self.target.chmod(0o755)

    def test_unchanged_binary_is_not_rewritten(self):
        before=self.target.stat()
        self.builder.install_file(io.BytesIO(b'old executable'), self.target, 0o755)
        after=self.target.stat()
        self.assertEqual((before.st_ino,before.st_mtime_ns),(after.st_ino,after.st_mtime_ns))
        self.assertEqual(len(list(self.target.parent.iterdir())), 1)

    @unittest.skipIf(os.name == 'nt', 'Open-file replacement behavior is Unix-specific')
    def test_replacement_does_not_modify_open_binary(self):
        with self.target.open('rb') as running:
            self.builder.install_file(io.BytesIO(b'new executable'), self.target, 0o755)
            self.assertEqual(running.read(), b'old executable')
            self.assertNotEqual(os.fstat(running.fileno()).st_ino, self.target.stat().st_ino)
        self.assertEqual(self.target.read_bytes(), b'new executable')
        self.assertEqual(self.target.stat().st_mode & 0o777, 0o755)


class LocalBlobHandler(BaseHTTPRequestHandler):
    size = 5 * 1024 * 1024

    def log_message(self, *args):
        pass

    def serve_blob(self, body):
        start, end = 0, self.size - 1
        requested = self.headers.get("Range") or self.headers.get("x-ms-range")
        if requested:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", requested)
            if not match:
                self.send_error(400)
                return
            start = int(match[1]);end = min(int(match[2]) if match[2] else end, end)
        self.send_response(206 if requested else 200)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("ETag", '"fixed-test-etag"')
        self.send_header("Last-Modified", "Thu, 01 Jan 2026 00:00:00 GMT")
        self.send_header("x-ms-blob-type", "BlockBlob")
        self.send_header("x-ms-request-id", "test-request")
        self.send_header("x-ms-version", "2023-11-03")
        if requested: self.send_header("Content-Range", f"bytes {start}-{end}/{self.size}")
        self.end_headers()
        if body:
            try:
                remaining = end-start+1
                while remaining:
                    chunk = b"x" * min(65536, remaining)
                    self.wfile.write(chunk);self.wfile.flush();remaining -= len(chunk)
                    time.sleep(0.015)
            except (BrokenPipeError, ConnectionResetError):
                pass

    def do_HEAD(self): self.serve_blob(False)
    def do_GET(self): self.serve_blob(True)


@unittest.skipUnless(AZCOPY.exists(), "Native AzCopy release is not present")
class ActualAzCopyTests(unittest.TestCase):
    def test_local_range_download_and_real_json_schema(self):
        # Direct engine fixture uses local HTTP. The launcher only accepts HTTPS.
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            server = ThreadingHTTPServer(("127.0.0.1", 0), LocalBlobHandler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                environment = {k:v for k,v in os.environ.items() if not k.startswith("AZCOPY_")}
                environment.update(AZCOPY_CONCURRENCY_VALUE="1", AZCOPY_CONCURRENT_FILES="1", AZCOPY_BUFFER_GB="0.25",
                    AZCOPY_LOG_LOCATION=str(directory / "logs"), AZCOPY_JOB_PLAN_LOCATION=str(directory / "plans"), AZCOPY_DISABLE_SYSLOG="true")
                # Azure's IP-address endpoint format has an account path segment.
                url = f"http://127.0.0.1:{server.server_port}/account/container/blob?sv=2023-11-03&sp=r&sr=b&sig=fixture"
                command = [str(AZCOPY), "copy", url, os.devnull, "--from-to=BlobLocal", "--recursive=false", "--overwrite=true",
                           "--check-md5=NoCheck", "--check-length=false", "--block-size-mb=4", "--output-type=json", "--log-level=ERROR", "--disable-telemetry=true"]
                result = subprocess.run(command, capture_output=True, text=True, env=environment, timeout=30)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                data = parse_awk(result.stdout, directory, expected=LocalBlobHandler.size)
                self.assertEqual(data["outcome"], "completed", json.dumps(data))
                self.assertEqual(data["bytes_transferred"], LocalBlobHandler.size)
                self.assertGreater(data["goodput_mbps"], 0)
                self.assertGreaterEqual(len(data["samples"]), 1)
                self.assertEqual(data["sample_basis"], "BytesOverWire")
            finally:
                server.shutdown();server.server_close();thread.join(timeout=3)


if __name__ == "__main__":
    unittest.main()
