#!/usr/bin/env python3
"""Offline classification and telemetry parity tests; no network or SAS URLs."""
import copy
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
PWSH = shutil.which('pwsh') or str(ROOT / '.tools/powershell/pwsh')


def base_report(**overrides):
    report = dict(outcome='failed', failure=None, test_mode=False, samples=[], wall_seconds=1,
                  job_observed_seconds=None, goodput_mbps=None, average_observed_mbps=None,
                  bytes_transferred=None, bytes_enumerated=None, payload_bytes_including_retries=None,
                  min_interval_mbps=None, peak_interval_mbps=None)
    report.update(overrides)
    return report


def probe(**request_overrides):
    request = dict(method='GET', exit_code=0, http_status=206, proxy_http_status=0,
                   range_valid=True, downloaded_bytes=1, tls_verify_result=0,
                   time_namelookup_seconds=0.01, time_connect_seconds=0.02,
                   time_appconnect_seconds=0.03, time_starttransfer_seconds=0.04,
                   time_total_seconds=0.05, content_type_class='other', azure_error_code=None)
    request.update(request_overrides)
    return dict(schema_version=1, status='complete', client='curl', client_version='8.0',
                hostname='example.blob.core.windows.net', requests=[request], limitations=[])


class NetworkFindingsTests(unittest.TestCase):
    def run_engines(self, cases):
        """cases is (base report, sanitized probe, diagnostics-only) tuples."""
        with tempfile.TemporaryDirectory() as folder:
            temp = Path(folder)
            awk_results = []
            payload = []
            for index, (report, preflight, only) in enumerate(cases):
                base = temp / f'base-{index}.json'
                probe_file = temp / f'probe-{index}.json'
                summary = temp / f'summary-{index}.txt'
                outcome = temp / f'outcome-{index}.txt'
                base.write_text(json.dumps(report))
                probe_file.write_text(json.dumps(preflight))
                output = subprocess.check_output([
                    'awk', '-v', f'probe_file={probe_file}', '-v', f'catalog={ROOT / "assets/network-findings.tsv"}',
                    '-v', f'diagnostics_only={int(only)}', '-v', f'summary_file={summary}',
                    '-v', f'outcome_file={outcome}', '-f', str(ROOT / 'assets/network-findings.awk'), str(base)
                ], text=True)
                result = json.loads(output)
                self.assertEqual(outcome.read_text().strip(), result['outcome'])
                self.assertNotIn('<', output)
                self.assertNotIn('>', output)
                self.assertNotIn('&', output)
                awk_results.append((result, summary.read_text()))
                payload.append(dict(report=report, probe=preflight, only=only))
            if not Path(PWSH).exists():
                self.fail('PowerShell development runtime is required for cross-platform parity tests')
            inputs = temp / 'cases.json'
            results = temp / 'results.json'
            inputs.write_text(json.dumps(payload))
            script = temp / 'check.ps1'
            # These paths are passed as arguments, never interpolated into PowerShell source.
            script.write_text('''param($Assets,$Inputs,$Results)
$ErrorActionPreference='Stop'
. (Join-Path $Assets 'network-findings.ps1')
$all=Get-Content -Raw -LiteralPath $Inputs | ConvertFrom-Json
$output=@(foreach($case in $all) {
  $report=Add-NetworkFindings -Report $case.report -Probe $case.probe -CatalogPath (Join-Path $Assets 'network-findings.tsv') -DiagnosticsOnly:([bool]$case.only)
  [ordered]@{report=$report;summary=(Get-DownloadSummary -Report $report)}
})
[IO.File]::WriteAllText($Results,(ConvertTo-Json -InputObject $output -Depth 40))
''')
            subprocess.run([PWSH, '-NoLogo', '-NoProfile', '-File', str(script),
                            str(ROOT / 'assets'), str(inputs), str(results)], check=True, capture_output=True, text=True)
            ps_results = json.loads(results.read_text(encoding='utf-8-sig'))
            for index, ((awk_report, awk_summary), ps_result) in enumerate(zip(awk_results, ps_results)):
                self.assertEqual(awk_report, ps_result['report'], f'Engine mismatch for case {index}')
                self.assertEqual(awk_summary.strip(), ps_result['summary'].strip(), f'Summary mismatch for case {index}')
                if not cases[index][2] and awk_report['outcome'] in ('completed','interrupted'):
                    self.assertIn('Average request latency',awk_summary)
                    self.assertIn('Network request errors',awk_summary)
                    self.assertIn('Diagnostic / AzCopy version',awk_summary)
                    self.assertNotIn('Speed: Avg',awk_summary)
                else:
                    self.assertLessEqual(len(awk_summary.splitlines()),12)
                    self.assertNotIn('Average request latency',awk_summary)
            return awk_results

    def test_probe_classifications_and_failure_outcomes(self):
        scenarios = [
            ('accessible', {}, 'diagnostics_passed'),
            ('proxy_auth', dict(exit_code=56, http_status=0, proxy_http_status=407), 'diagnostics_failed'),
            ('proxy_dns', dict(exit_code=5, http_status=0), 'diagnostics_failed'),
            ('dns_error', dict(exit_code=6, http_status=0), 'diagnostics_failed'),
            ('connection_error', dict(exit_code=7, http_status=0), 'diagnostics_failed'),
            ('tls_error', dict(exit_code=60, http_status=0), 'diagnostics_failed'),
            ('tls_error', dict(exit_code=51, http_status=0), 'diagnostics_failed'),
            ('tls_error', dict(exit_code=56, http_status=0, tls_verify_result=20), 'diagnostics_failed'),
            ('tls_handshake', dict(exit_code=35, http_status=0), 'diagnostics_failed'),
            ('authentication_failed', dict(http_status=403, azure_error_code='AuthenticationFailed'), 'diagnostics_failed'),
            ('permission_denied', dict(http_status=403, azure_error_code='AuthorizationPermissionMismatch'), 'diagnostics_failed'),
            ('source_ip_denied', dict(http_status=403, azure_error_code='AuthorizationSourceIPMismatch'), 'diagnostics_failed'),
            ('protocol_denied', dict(http_status=403, azure_error_code='AuthorizationProtocolMismatch'), 'diagnostics_failed'),
            ('access_denied', dict(http_status=403, azure_error_code='AuthorizationFailure'), 'diagnostics_failed'),
            ('not_found', dict(http_status=404), 'diagnostics_failed'),
            ('server_busy', dict(http_status=429), 'diagnostics_failed'),
            ('server_busy', dict(http_status=503), 'diagnostics_failed'),
            ('unexpected_response', dict(http_status=302), 'diagnostics_failed'),
            ('unexpected_response', dict(http_status=200, content_type_class='html'), 'diagnostics_failed'),
            ('range_not_supported', dict(http_status=200, range_valid=False), 'diagnostics_inconclusive'),
            ('range_not_supported', dict(range_valid=False), 'diagnostics_inconclusive'),
            ('read_error', dict(downloaded_bytes=2), 'diagnostics_failed'),
            ('read_error', dict(exit_code=18), 'diagnostics_failed'),
        ]
        results = self.run_engines([(base_report(), probe(**changes), True) for _, changes, _ in scenarios])
        for (expected, _, outcome), (report, summary) in zip(scenarios, results):
            self.assertEqual(expected, report['diagnostics']['assessment']['code'])
            self.assertEqual(outcome, report['outcome'])
            self.assertIn('CONNECTIVITY CHECK', summary)
            self.assertIn('Probe finding', summary)

    def test_connectivity_only_has_no_azcopy_failure_or_exit(self):
        original=base_report(failure={'category':'unknown'},exit_code=1,azcopy_job_status='Failed')
        results=self.run_engines([(original,probe(),True),(original,probe(),False)])
        self.assertIsNone(results[0][0]['failure'])
        self.assertIsNone(results[0][0]['exit_code'])
        self.assertEqual(results[0][0]['azcopy_job_status'],'NotRun')
        self.assertEqual(results[1][0]['failure'],original['failure'])
        self.assertEqual(results[1][0]['exit_code'],1)
        self.assertEqual(results[1][0]['azcopy_job_status'],'Failed')
        self.assertIn('No download statistics; speed was not assessed.',results[1][1])

    def test_timeout_stage_requires_timing_evidence(self):
        scenarios = [
            ('connection_timeout', 0, 0, 0),
            ('tls_timeout', .1, 0, 0),
            ('response_timeout', .1, .2, 0),
            ('read_timeout', .1, .2, .3),
            ('probe_timeout', None, None, None),
            ('probe_timeout', .1, None, None),
        ]
        results=self.run_engines([(base_report(), probe(exit_code=28,http_status=0,
                  time_connect_seconds=tcp,time_appconnect_seconds=tls,time_starttransfer_seconds=ttfb), True)
                 for _,tcp,tls,ttfb in scenarios])
        for (expected, *_), (report, _) in zip(scenarios, results):
            finding=report['diagnostics']['assessment']
            self.assertEqual(expected,finding['code'])
            self.assertEqual('inconclusive',finding['confidence'])

    def test_head_is_not_proof_and_status_gates_requests(self):
        head=probe(method='HEAD',http_status=200)
        head_and_get=probe()
        head_and_get['requests'].insert(0,probe(method='HEAD',http_status=403)['requests'][0])
        cases=[(base_report(),head,True), (base_report(),head_and_get,True)]
        for status in ('unavailable','skipped','interrupted'):
            preflight=probe();preflight['status']=status
            cases.append((base_report(),preflight,True))
        results=self.run_engines(cases)
        self.assertEqual([r[0]['outcome'] for r in results], ['diagnostics_inconclusive','diagnostics_passed','diagnostics_inconclusive','diagnostics_inconclusive','interrupted'])
        self.assertEqual(results[0][0]['diagnostics']['assessment']['code'],'incomplete_probe')

    def test_real_transfer_remains_authoritative(self):
        cases=[
            (base_report(outcome='completed'),probe(exit_code=6,http_status=0),False),
            (base_report(outcome='failed'),probe(),False),
            (base_report(outcome='failed',failure={'category':'sas_expired','reason':'SAS URL expired'}),probe(),False),
            (base_report(outcome='failed'),probe(exit_code=7,http_status=0),False),
            (base_report(outcome='interrupted'),probe(),True),
            (base_report(outcome='self_test',test_mode=True),dict(status='skipped',requests=[]),False),
            (base_report(outcome='failed',failure={'category':'tls_error'}),probe(),False),
        ]
        results=self.run_engines(cases)
        self.assertEqual([r[0]['outcome'] for r in results],['completed','failed','failed','failed','interrupted','self_test','failed'])
        self.assertEqual([r[0]['diagnostics']['assessment']['code'] for r in results],['probe_mismatch','failed_unknown','sas_expired','connection_error','interrupted','synthetic','tls_handshake'])
        self.assertIn('Probe finding',results[3][1])
        self.assertNotIn('Not reported',results[1][1])
        self.assertIn('DOWNLOAD RESULTS',results[0][1])
        self.assertIn('DOWNLOAD FAILED',results[1][1])
        self.assertIn('CONNECTIVITY CHECK',results[4][1])

    def test_stall_and_gap_math_and_original_statistics_preserved(self):
        report=base_report(outcome='completed',wall_seconds=26,job_observed_seconds=26,
                           goodput_mbps=12.4,average_observed_mbps=13,bytes_transferred=200,
                           bytes_enumerated=200,payload_bytes_including_retries=200,
                           min_interval_mbps=0,peak_interval_mbps=33.5,network_error_percent=0,
                           samples=[dict(elapsed_seconds=t,payload_bytes=b,interval_mbps=0)
                                    for t,b in [(2,100),(4,100),(6,100),(20,100),(22,100),(24,200),(26,200)]])
        no_gap=copy.deepcopy(report)
        no_gap['samples']=[dict(elapsed_seconds=t,payload_bytes=100,interval_mbps=0) for t in range(2,18,2)]
        initial_zero=base_report(samples=[dict(elapsed_seconds=2,payload_bytes=0),dict(elapsed_seconds=4,payload_bytes=0)])
        results=self.run_engines([(report,probe(),False),(no_gap,probe(),False),(initial_zero,probe(),False)])
        for key,value in report.items():
            self.assertEqual(value,results[0][0][key],f'Original field changed: {key}')
        analysis=results[0][0]['diagnostics']['transfer_analysis']
        self.assertEqual(analysis,dict(regular_no_progress_seconds=8,longest_no_progress_seconds=4,no_progress_percent=66.667,
                                     missing_update_gap_count=1,missing_update_gap_seconds=14,longest_missing_update_gap_seconds=14,
                                     observed_seconds=26,regular_observed_seconds=12,gap_threshold_seconds=10))
        self.assertEqual(results[0][0]['diagnostics']['assessment']['code'],'telemetry_gaps')
        self.assertEqual(results[1][0]['diagnostics']['assessment']['code'],'transfer_stalls')
        self.assertEqual(results[2][0]['diagnostics']['transfer_analysis']['regular_no_progress_seconds'],4)
        self.assertRegex(results[0][1],r'Average speed to last update\s+13.00 Mbps')
        self.assertRegex(results[0][1],r'Minimum interval speed\s+0.00 Mbps')
        self.assertRegex(results[0][1],r'Peak interval speed\s+33.50 Mbps')

    def test_successful_transfer_reports_nonzero_request_counters(self):
        cases=[
            (base_report(outcome='completed',server_busy_percent=1.2,network_error_percent=0),probe(),False),
            (base_report(outcome='completed',server_busy_percent=0,network_error_percent=3.4),probe(),False),
            (base_report(outcome='completed',server_busy_percent=1.2,network_error_percent=3.4),probe(),False),
            (base_report(outcome='completed',server_busy_percent=0,network_error_percent=0),probe(),False),
            (base_report(outcome='completed',server_busy_percent=None,network_error_percent=None),probe(),False),
            (base_report(outcome='completed',server_busy_percent=1.2),probe(exit_code=6,http_status=0),False),
            (base_report(outcome='completed',server_busy_percent=1.2,
                         samples=[dict(elapsed_seconds=20,payload_bytes=10)]),probe(),False),
        ]
        results=self.run_engines(cases)
        expected=['transfer_busy_responses','transfer_request_errors','transfer_busy_responses',
                  'completed','completed','probe_mismatch','telemetry_gaps']
        for (report,summary),code in zip(results,expected):
            self.assertEqual(report['outcome'],'completed')
            self.assertEqual(report['diagnostics']['assessment']['code'],code)
            self.assertIn('DOWNLOAD RESULTS',summary)
        for report,summary in results[:3]:
            self.assertEqual(report['diagnostics']['assessment']['basis'],'azcopy_statistics')
            self.assertIn('may contribute to slowness',summary)
            self.assertIn('Repeat the same profile',summary)
        self.assertEqual(results[1][0]['network_error_percent'],3.4)

    def test_json_is_safe_for_inline_html(self):
        preflight=probe()
        preflight['limitations']=['A safe input can still contain </script> & "quotes"\nnewlines.']
        report=base_report(note='</script><script> & field')
        results=self.run_engines([(report,preflight,False)])
        self.assertEqual(report['note'],results[0][0]['note'])
        self.assertEqual(preflight,results[0][0]['diagnostics']['preflight'])


if __name__ == '__main__':
    unittest.main()
