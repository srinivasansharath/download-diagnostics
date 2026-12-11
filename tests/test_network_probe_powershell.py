"""PowerShell preflight tests: fixture curl only, no external network requests."""
import json
import os
from pathlib import Path
import shutil
import shlex
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
PWSH = Path(shutil.which('pwsh') or ROOT / '.tools/powershell/pwsh')
TOKEN = 'SECRET_NEVER_EXPORT'


@unittest.skipUnless(PWSH.exists(), 'Portable PowerShell development runtime unavailable')
class PowerShellProbeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='probe ps spaces ')
        self.addCleanup(self.tmp.cleanup)
        self.folder = Path(self.tmp.name)
        self.scratch = self.folder / 'private'
        self.scratch.mkdir()
        self.curl = self.folder / 'curl'
        fixture = self.folder / 'curl_fixture.py'
        fixture.write_text('''
import json,os,pathlib,sys,time
args=sys.argv[1:]
if '--version' in args:
 print('curl 8.7.1 development fixture');sys.exit(0)
assert '-q' in args and '--proto' in args and '--config' in args and '--globoff' in args
assert '--location' not in args and '-L' not in args and '--insecure' not in args
url=sys.stdin.read()
assert 'SECRET_NEVER_EXPORT' in url and 'https://storage.example.invalid' in url
mode=os.environ.get('PROBE_FIXTURE','valid')
if mode=='cancel':
 pathlib.Path(os.environ['PID_FILE']).write_text(str(os.getpid()))
 time.sleep(60)
head='--head' in args
if not head: assert args[args.index('--range')+1]=='0-0' and args[args.index('--max-filesize')+1]=='65536'
headers=pathlib.Path(args[args.index('--dump-header')+1])
body=pathlib.Path(args[args.index('--output')+1])
status=200 if head else 206
exit_code=0
if mode=='dns': status=0;exit_code=6
if mode=='tls': status=0;exit_code=60
if mode=='proxy': status=0;exit_code=56
if mode=='auth': status=403
if mode=='redirect': status=302
if mode=='html': status=200
if mode=='ignored_range' and not head: status=200;exit_code=63
lines=['HTTP/1.1 '+str(status)+' Test','Content-Length: '+('104857600' if head else '1'),
 'Content-Type: '+('text/html' if mode=='html' else 'application/octet-stream'),
 'Content-Range: bytes 0-0/104857600',
 'x-ms-request-id: 00112233-4455-6677-8899-aabbccddeeff',
 'Location: https://other.example.invalid/?sig=SECRET_NEVER_EXPORT',
 'x-ms-error-code: '+('AuthenticationFailed' if mode=='auth' else 'SECRET_NEVER_EXPORT')]
if mode=='malicious': lines+=['x-ms-request-id: SECRET_NEVER_EXPORT','Content-Length: SECRET_NEVER_EXPORT']
headers.write_text('\\r\\n'.join(lines)+'\\r\\n\\r\\n')
payload=b'' if head else b'x'
if mode=='auth' and not head: payload=b'<Error><Code>AuthenticationFailed</Code><Message>SECRET_NEVER_EXPORT</Message></Error>'
body.write_bytes(payload)
values={'http_status':status,'proxy_http_status':407 if mode=='proxy' else 0,
 'remote_ip':'2001:db8::1','remote_port':8443,'local_ip':'192.0.2.2',
 'time_namelookup_seconds':0.01,'time_connect_seconds':0.02,'time_appconnect_seconds':0.04,
 'time_starttransfer_seconds':0.06,'time_total_seconds':0.07,'downloaded_bytes':len(payload),
 'tls_verify_result':20 if mode=='tls' else 0}
if mode=='malicious': values.update(remote_ip='SECRET_NEVER_EXPORT',local_ip='SECRET_NEVER_EXPORT',time_connect_seconds='SECRET_NEVER_EXPORT',remote_port='SECRET_NEVER_EXPORT')
for k,v in values.items(): print(str(k)+'='+str(v))
sys.exit(exit_code)
''')
        # The native curl version check has a short deadline. Keep Python
        # startup out of that check on loaded runners and use this test's
        # interpreter for request fixtures instead of resolving one via PATH.
        self.curl.write_text(
            '#!/bin/sh\n'
            'if [ "$1" = "-q" ] && [ "$2" = "--version" ]; then\n'
            "  printf '%s\\n' 'curl 8.7.1 development fixture'\n  exit 0\nfi\n"
            + 'exec ' + shlex.quote(sys.executable) + ' ' + shlex.quote(str(fixture)) + ' "$@"\n')
        self.curl.chmod(0o755)

    def run_probe(self, mode='valid', prelude='', callback='$null', url=None, hostname='storage.example.invalid:8443'):
        quote = lambda s: "'" + str(s).replace("'", "''") + "'"
        target = url or 'https://storage.example.invalid:8443/container/file?sp=r&sig='+TOKEN
        wrapper = self.folder / 'test.ps1'
        wrapper.write_text("$ErrorActionPreference='Stop'; . "+quote(ROOT/'assets/network-probe.ps1')+"\n"+
            # Never let a failed fixture selection make real network requests.
            "function Initialize-DotNetProbe { throw 'The curl fixture must be selected.' }\n"+prelude+"\n"+
            '$r=Invoke-NetworkProbe '+quote(target)+' '+quote(hostname)+' '+quote(self.scratch)+' '+callback+"\n$r | ConvertTo-Json -Depth 10 -Compress\n")
        env = {k:v for k,v in os.environ.items() if k.lower() not in ('http_proxy','https_proxy','all_proxy','no_proxy')}
        env.update(PATH=str(self.folder)+os.pathsep+env['PATH'], PROBE_FIXTURE=mode, PID_FILE=str(self.folder/'child.pid'))
        result = subprocess.run([str(PWSH),'-NoLogo','-NoProfile','-File',str(wrapper)], text=True,capture_output=True,env=env,timeout=25)
        self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        self.assertNotIn(TOKEN,result.stdout+result.stderr)
        self.assertEqual(list(self.scratch.iterdir()),[])
        return json.loads(result.stdout)

    def test_valid_head_and_one_byte_range(self):
        r=self.run_probe()
        self.assertEqual(r['status'],'complete')
        self.assertEqual(r['client'],'curl')
        self.assertEqual(r['client_version'],'8.7.1')
        self.assertEqual([p['method'] for p in r['requests']],['HEAD','GET'])
        head,get=r['requests']
        self.assertEqual(head['content_length'],104857600)
        self.assertEqual(head['exit_code'],0)  # Large HEAD length is not a body-cap failure.
        self.assertTrue(get['range_valid'])
        self.assertEqual(get['remote_ip'],'2001:db8::1')
        self.assertEqual(get['remote_port'],8443)
        self.assertEqual(get['time_connect_seconds'],0.02)
        self.assertEqual(get['request_id'],'00112233-4455-6677-8899-aabbccddeeff')
        self.assertIsNone(get['azure_error_code'])

    def test_failures_and_proxy_connect_status(self):
        for mode,code,http in [('dns',6,0),('tls',60,0),('proxy',56,0),('auth',0,403),('ignored_range',63,200),('redirect',0,302),('html',0,200)]:
            with self.subTest(mode=mode):
                r=self.run_probe(mode)
                self.assertEqual(r['client'],'curl',r)
                self.assertEqual(len(r['requests']),2,r)
                get=r['requests'][-1]
                self.assertEqual(get['exit_code'],code,r)
                self.assertEqual(get['http_status'],http)
                self.assertFalse(get['range_valid'])
                if mode=='proxy':self.assertEqual(get['proxy_http_status'],407)
                if mode=='auth':self.assertEqual(get['azure_error_code'],'AuthenticationFailed')
                if mode=='html':self.assertEqual(get['content_type_class'],'html')

    def test_untrusted_metadata_does_not_reach_report(self):
        r=self.run_probe('malicious')
        p=r['requests'][-1]
        for field in ('remote_ip','local_ip','remote_port','time_connect_seconds','content_length','request_id','azure_error_code'):
            self.assertIsNone(p[field],field)

    def test_cancellation_kills_probe_child(self):
        start=time.monotonic()
        r=self.run_probe('cancel',callback='{ Test-Path -LiteralPath $env:PID_FILE }')
        self.assertEqual(r['status'],'interrupted')
        self.assertLess(time.monotonic()-start,5)
        self.assertEqual(r['requests'][0]['exit_code'],42)
        pid=int((self.folder/'child.pid').read_text())
        with self.assertRaises(ProcessLookupError):os.kill(pid,0)

    def run_process_with_delayed_pipes(self, delay, deadline, cancel_after=None):
        # A short-lived parent exits while its helper still owns the pipes.
        # This deterministically separates process exit from async read EOF.
        fixture=self.folder/'delayed_pipes.py'
        pid_file=self.folder/'pipe_helper.pid'
        fixture.write_text('''import os,pathlib,subprocess,sys,time
if sys.argv[1]=='worker':
 time.sleep(float(sys.argv[2]))
 print('late stdout',flush=True)
 print('SECRET_NEVER_EXPORT',file=sys.stderr,flush=True)
else:
 print('early stdout',flush=True)
 worker=subprocess.Popen([sys.executable,__file__,'worker',sys.argv[2]],stdin=subprocess.DEVNULL)
 pathlib.Path(sys.argv[3]).write_text(str(worker.pid))
''')
        quote=lambda s:"'"+str(s).replace("'","''")+"'"
        callback='$null' if cancel_after is None else '{ $elapsed.ElapsedMilliseconds -ge '+str(cancel_after)+' }'
        wrapper=self.folder/'process.ps1'
        wrapper.write_text("$ErrorActionPreference='Stop'; . "+quote(ROOT/'assets/network-probe.ps1')+"\n"+
            '$elapsed=[Diagnostics.Stopwatch]::StartNew()\n'+
            '$r=Invoke-ProbeProcess '+quote(sys.executable)+' @('+','.join(map(quote,[fixture,'parent',delay,pid_file]))+") '' "+str(deadline)+' '+callback+'\n'+
            '$r.elapsed_ms=$elapsed.ElapsedMilliseconds; $r | ConvertTo-Json -Compress\n')
        try:
            p=subprocess.run([str(PWSH),'-NoLogo','-NoProfile','-File',str(wrapper)],text=True,capture_output=True,timeout=10)
        finally:
            if pid_file.exists():
                try:os.kill(int(pid_file.read_text()),9)
                except ProcessLookupError:pass
        self.assertEqual(p.returncode,0,p.stdout+p.stderr)
        self.assertNotIn(TOKEN,p.stdout+p.stderr)
        return json.loads(p.stdout)

    def test_short_lived_process_drains_output_after_exit(self):
        r=self.run_process_with_delayed_pipes(delay=0.2,deadline=3000)
        self.assertEqual(r['code'],0,r)
        self.assertEqual(r['stdout'],'early stdout\nlate stdout\n')
        self.assertFalse(r['interrupted'])
        self.assertFalse(r['timed_out'])

    def test_process_pipe_drain_keeps_deadline_and_cancellation(self):
        for cancel_after,code,flag in [(None,28,'timed_out'),(300,42,'interrupted')]:
            with self.subTest(cancel_after=cancel_after):
                r=self.run_process_with_delayed_pipes(delay=5,deadline=300 if cancel_after is None else 3000,cancel_after=cancel_after)
                self.assertEqual(r['code'],code,r)
                self.assertTrue(r[flag],r)
                self.assertLess(r['elapsed_ms'],1500,r)

    def test_invalid_url_is_not_probed(self):
        r=self.run_probe(url='https://user:SECRET_NEVER_EXPORT@storage.example.invalid/file')
        self.assertEqual(r['status'],'unavailable')
        self.assertEqual(r['requests'],[])
        r=self.run_probe(hostname='storage.example.invalid:99999')
        self.assertEqual(r['status'],'unavailable')
        self.assertEqual(r['requests'],[])

    def test_missing_curl_with_environment_proxy_is_unavailable(self):
        r=self.run_probe(prelude="function Get-Command { param($Name,$CommandType,$ErrorAction) return @() }; $env:HTTPS_PROXY='http://user:SECRET_NEVER_EXPORT@proxy.example.invalid:8080'")
        self.assertEqual(r['status'],'unavailable')
        self.assertEqual(r['proxy']['mode'],'environment')
        self.assertEqual(r['proxy']['hostname'],'proxy.example.invalid:8080')
        self.assertEqual(r['requests'],[])

    def test_dotnet_body_cap_and_error_mapping(self):
        quote=lambda s:"'"+str(s).replace("'","''")+"'"
        wrapper=self.folder/'dotnet.ps1'
        wrapper.write_text("$ErrorActionPreference='Stop'; . "+quote(ROOT/'assets/network-probe.ps1')+"; Initialize-DotNetProbe; "+
            "$stream=New-Object IO.MemoryStream (,(New-Object byte[] 100000)); $body=[DownloadDiagnostics.BoundedHttp]::ReadBounded($stream,65536); "+
            "@{length=$body.Length;position=$stream.Position;dns=[DownloadDiagnostics.BoundedHttp]::ErrorCode([Net.WebExceptionStatus]::NameResolutionFailure);tls=[DownloadDiagnostics.BoundedHttp]::ErrorCode([Net.WebExceptionStatus]::TrustFailure);timeout=[DownloadDiagnostics.BoundedHttp]::ErrorCode([Net.WebExceptionStatus]::Timeout)} | ConvertTo-Json -Compress")
        p=subprocess.run([str(PWSH),'-NoLogo','-NoProfile','-File',str(wrapper)],text=True,capture_output=True,timeout=10)
        self.assertEqual(p.returncode,0,p.stdout+p.stderr)
        r=json.loads(p.stdout)
        self.assertEqual(r,dict(length=65536,position=65536,dns=6,tls=60,timeout=28))


if __name__=='__main__':unittest.main()
