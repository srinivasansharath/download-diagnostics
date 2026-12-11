"""Bounded Unix preflight fixtures; no external network requests."""
import json
import os
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
SECRET = "SAS_SECRET_DO_NOT_EXPORT"
URL = f"https://example.invalid/container/file?sp=r&sig={SECRET}"


class UnixNetworkProbeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="probe test ")
        self.addCleanup(self.tmp.cleanup)
        self.directory = Path(self.tmp.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.scratch = self.directory / "scratch"
        self.scratch.mkdir()
        curl = self.bin / "curl"
        curl.write_text(f"#!{sys.executable}\n" + r'''
import os,sys,pathlib,time,json
a=sys.argv[1:]
if '--version' in a:
    print('curl 8.7.1 example');sys.exit(0)
assert '--config' in a and 'SAS_SECRET_DO_NOT_EXPORT' not in ' '.join(a)
assert 'SAS_SECRET_DO_NOT_EXPORT' in pathlib.Path(a[a.index('--config')+1]).read_text()
assert '--proto' in a and a[a.index('--proto')+1]=='=https'
assert '--max-time' in a and int(a[a.index('--max-time')+1])<=8
assert '--location' not in a and '-L' not in a and '--insecure' not in a
head='--head' in a
assert ('--max-filesize' not in a) if head else (a[a.index('--range')+1]=='0-0')
mode=os.environ.get('PROBE_FIXTURE','valid')
if mode=='wait':
    pathlib.Path(os.environ['PROBE_READY']).write_text(str(os.getpid()))
    time.sleep(30)
status=200 if head else 206
exitcode=0
if mode=='auth':status=403
if mode=='redirect':status=302
if mode=='html':status=200
if mode in ('dns','tls','proxy407','timeout'):
    status=0;exitcode={'dns':6,'tls':60,'proxy407':56,'timeout':28}[mode]
headers='HTTP/1.1 '+str(status)+' Test\r\nContent-Length: '+('104857600' if head else '1')+'\r\n'
headers+='Content-Type: '+('text/html' if mode=='html' else 'application/octet-stream')+'\r\n'
headers+='Content-Range: '+('bytes 0-1/104857600' if mode=='bad_range' else 'bytes 0-0/104857600')+'\r\n'
headers+='x-ms-request-id: 01234567-89ab-cdef-0123-456789abcdef\r\n'
if mode=='auth':headers+='x-ms-error-code: AuthenticationFailed\r\n'
if mode=='injection':
    headers+='x-ms-request-id: https://secret.invalid/?sig=SAS_SECRET_DO_NOT_EXPORT\r\n'
    headers+='x-ms-error-code: SAS_SECRET_DO_NOT_EXPORT\r\n'
    headers+='Content-Range: bytes 0-0/1?sig=SAS_SECRET_DO_NOT_EXPORT\r\n'
pathlib.Path(a[a.index('--dump-header')+1]).write_text(headers)
if not head:
    body=b'x'
    if mode=='body_auth':status=403;body=b'<Error><Code>AuthorizationPermissionMismatch</Code><Message>SAS_SECRET_DO_NOT_EXPORT</Message></Error>'
    if mode=='injection':body=b'<Error><Code>SAS_SECRET_DO_NOT_EXPORT</Code></Error>'
    if mode=='oversize':body=b'x'*131072
    pathlib.Path(a[a.index('--output')+1]).write_bytes(body)
metrics={'http_status':status,'proxy_http_status':407 if mode=='proxy407' else 0,'remote_ip':'203.0.113.10','remote_port':443,'local_ip':'192.0.2.4','time_namelookup_seconds':0.01,'time_connect_seconds':0.03,'time_appconnect_seconds':0.1,'time_starttransfer_seconds':0.2,'time_total_seconds':0.21,'downloaded_bytes':0 if head else len(body),'tls_verify_result':1 if mode=='tls' else 0}
if mode=='injection':metrics.update(remote_ip='SAS_SECRET_DO_NOT_EXPORT',local_ip='https://secret.invalid/?sig=SAS_SECRET_DO_NOT_EXPORT',remote_port='SAS_SECRET_DO_NOT_EXPORT',time_total_seconds='SAS_SECRET_DO_NOT_EXPORT')
if mode in ('dns','tls','proxy407','timeout'):metrics.update(time_appconnect_seconds=0,time_starttransfer_seconds=0,downloaded_bytes=0)
if mode=='ipv6':metrics.update(remote_ip='2001:db8::1',local_ip='::ffff:192.0.2.4')
if mode=='bad_ipv6':metrics.update(remote_ip=':1::',local_ip='::1:')
for k,v in metrics.items():print(str(k)+'='+str(v))
print('raw private error https://secret.invalid/?sig=SAS_SECRET_DO_NOT_EXPORT',file=sys.stderr)
sys.exit(exitcode)
''')
        curl.chmod(0o755)
        self.environment = dict(os.environ)
        for key in list(self.environment):
            if key.lower().endswith('_proxy'): del self.environment[key]
        self.environment['PATH'] = str(self.bin) + os.pathsep + self.environment['PATH']

    def command(self, url=URL, host="example.invalid"):
        return ['bash', '-c', '. "$1"; run_network_probe "$2" "$3" "$4" "$5"', 'probe',
                str(ROOT/'assets/network-probe.sh'), url, str(self.scratch), str(ROOT/'assets'), host]

    def run_probe(self, mode='valid', url=URL, host='example.invalid'):
        result = subprocess.run(self.command(url, host), text=True, capture_output=True,
                                env=dict(self.environment, PROBE_FIXTURE=mode), timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout+result.stderr)
        self.assertEqual(result.stdout, '')
        self.assertNotIn(SECRET, result.stderr)
        raw = (self.scratch/'network-probe.json').read_text()
        self.assertNotIn(SECRET, raw)
        self.assertNotIn('https://', raw)
        self.assertFalse((self.scratch/'network-probe-private').exists())
        return json.loads(raw)

    def test_valid_head_and_tiny_get(self):
        report = self.run_probe()
        self.assertEqual(report['status'], 'complete')
        self.assertEqual(report['client_version'], '8.7.1')
        head, get = report['requests']
        self.assertEqual(head['content_length'], 104857600)
        self.assertEqual(get['http_status'], 206)
        self.assertTrue(get['range_valid'])
        self.assertEqual(get['downloaded_bytes'], 1)
        self.assertEqual(get['time_connect_seconds'], 0.03)
        self.assertEqual(get['request_id'], '01234567-89ab-cdef-0123-456789abcdef')

    def test_proxy_auth_failure_preserves_connect_status(self):
        self.environment['HTTPS_PROXY']='http://user:PROXY_SECRET@proxy.example.invalid:3128'
        report = self.run_probe('proxy407')
        self.assertEqual(report['proxy']['mode'], 'environment')
        self.assertEqual(report['proxy']['hostname'], 'proxy.example.invalid')
        self.assertNotIn('PROXY_SECRET', json.dumps(report))
        self.assertEqual(report['requests'][1]['proxy_http_status'], 407)
        self.assertEqual(report['requests'][1]['http_status'], 0)

    def test_failure_evidence_and_method_specific_outcomes(self):
        for mode in ('auth','body_auth','dns','tls','timeout','redirect','bad_range','html'):
            with self.subTest(mode=mode):
                report = self.run_probe(mode)
                request = report['requests'][1]
                self.assertFalse(request['range_valid'])
                if mode=='auth':self.assertEqual(request['azure_error_code'],'AuthenticationFailed')
                if mode=='body_auth':self.assertEqual(request['azure_error_code'],'AuthorizationPermissionMismatch')
                if mode=='dns':self.assertEqual(request['exit_code'],6)
                if mode=='tls':self.assertEqual(request['exit_code'],60)
                if mode=='timeout':self.assertEqual(request['exit_code'],28)
                if mode=='html':self.assertEqual(request['content_type_class'],'html')

    def test_untrusted_headers_and_metrics_never_become_report_text(self):
        request = self.run_probe('injection')['requests'][1]
        for field in ('request_id','azure_error_code','remote_ip','local_ip','remote_port','time_total_seconds'):
            self.assertIsNone(request[field], field)
        self.assertFalse(request['range_valid'])

    def test_unknown_length_body_is_hard_capped(self):
        request = self.run_probe('oversize')['requests'][1]
        self.assertNotEqual(request['exit_code'],0)
        self.assertFalse(request['range_valid'])
        self.assertIsNone(request['downloaded_bytes'])

    def test_invalid_url_is_not_probed(self):
        for suffix in ('\nheader="secret"', '\\nexample'):
            with self.subTest(suffix=suffix):
                report = self.run_probe(url=URL+suffix)
                self.assertEqual(report['status'],'unavailable')
                self.assertEqual(report['requests'],[])

    def test_missing_curl_is_unavailable_not_a_network_failure(self):
        tools=self.directory/'minimal-tools';tools.mkdir()
        for name in ('mkdir','date','awk','rm'):
            (tools/name).symlink_to(shutil.which(name))
        self.environment['PATH']=str(tools)
        command=self.command();command[0]='/bin/bash'
        result=subprocess.run(command,text=True,capture_output=True,env=self.environment,timeout=5)
        self.assertEqual(result.returncode,0,result.stdout+result.stderr)
        report=json.loads((self.scratch/'network-probe.json').read_text())
        self.assertEqual(report['status'],'unavailable')
        self.assertEqual(report['requests'],[])
        self.assertIsNone(report['client_version'])

    def test_custom_https_port_is_preserved(self):
        report=self.run_probe(url=URL.replace('example.invalid','example.invalid:8443'),host='example.invalid:8443')
        self.assertEqual(report['hostname'],'example.invalid:8443')
        self.assertTrue(report['requests'][1]['range_valid'])

    def test_ipv6_addresses_are_validated(self):
        request=self.run_probe('ipv6')['requests'][1]
        self.assertEqual(request['remote_ip'],'2001:db8::1')
        self.assertEqual(request['local_ip'],'::ffff:192.0.2.4')
        request=self.run_probe('bad_ipv6')['requests'][1]
        self.assertIsNone(request['remote_ip'])
        self.assertIsNone(request['local_ip'])

    def test_interruption_retains_safe_partial_json(self):
        ready=self.directory/'ready'
        parent_trap=self.directory/'parent-trap'
        command=self.command()+[str(parent_trap)]
        command[2]='trap \'printf "parent" > "$6"\' TERM; . "$1"; run_network_probe "$2" "$3" "$4" "$5"'
        process=subprocess.Popen(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE,
                                 start_new_session=True,
                                 env=dict(self.environment,PROBE_FIXTURE='wait',PROBE_READY=str(ready)))
        try:
            deadline=time.monotonic()+3
            while not ready.exists() and time.monotonic()<deadline:time.sleep(0.02)
            self.assertTrue(ready.exists())
            # A terminal interrupt reaches the full foreground process group.
            os.killpg(process.pid,signal.SIGTERM)
            stdout,stderr=process.communicate(timeout=5)
            self.assertNotIn(SECRET.encode(),stdout+stderr)
            report=json.loads((self.scratch/'network-probe.json').read_text())
            self.assertEqual(report['status'],'interrupted')
            self.assertEqual(parent_trap.read_text(),'parent')
        finally:
            try:os.killpg(process.pid,signal.SIGKILL)
            except ProcessLookupError:pass
            if process.poll() is None:process.wait()


if __name__=='__main__':unittest.main()
