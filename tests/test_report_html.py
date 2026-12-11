"""Offline report rendering checks against terminal statistics; no npm/browser needed."""
import copy
from html.parser import HTMLParser
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
NODE = shutil.which('node')
GROUPS = ('transfer-measurements', 'connection-measurements', 'request-measurements', 'test-details')
STAGES = ('DNS lookup (probe)', 'TCP connection (probe)', 'TLS setup (probe)')


class ReportHTML(HTMLParser):
    """Keep actual nesting so closed details cannot masquerade as visible rows."""
    def __init__(self, html):
        super().__init__()
        self.tree = dict(tag='document', attrs={}, children=[])
        self.stack = [self.tree]
        self.scripts = []
        self.feed(html)

    def handle_starttag(self, tag, attrs):
        node = dict(tag=tag, attrs=dict(attrs), children=[])
        self.stack[-1]['children'].append(node)
        if tag not in ('area', 'base', 'br', 'col', 'embed', 'hr', 'img', 'input', 'link', 'meta', 'param', 'source', 'track', 'wbr'):
            self.stack.append(node)

    def handle_endtag(self, tag):
        if tag == 'script' and self.stack[-1]['attrs'].get('type') != 'application/json':
            self.scripts.append(''.join(self.stack[-1]['children']))
        for index in range(len(self.stack) - 1, 0, -1):
            if self.stack[index]['tag'] == tag:
                del self.stack[index:]
                break

    def handle_data(self, data):
        self.stack[-1]['children'].append(data)


@unittest.skipUnless(NODE, 'Node is required to execute the report JavaScript')
class ReportHTMLTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix='html report tests ')
        cls.addClassCleanup(cls.tmp.cleanup)
        cls.folder = Path(cls.tmp.name)
        result = subprocess.run(['bash', str(ROOT / 'run.sh'), '--self-test', '--output-dir', str(cls.folder)],
                                text=True, capture_output=True, timeout=15)
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)
        cls.terminal = result.stdout
        report_file = next(cls.folder.glob('*/report.json'))
        cls.base = json.loads(report_file.read_text())
        cls.html = ReportHTML(report_file.with_suffix('.html').read_text())

    def render(self, report=None):
        result = subprocess.run([NODE, str(ROOT / 'tests/report_dom.cjs')],
                                input=json.dumps(dict(tree=self.html.tree, scripts=self.html.scripts, report=report)),
                                text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        output = json.loads(result.stdout)
        rows = {}
        for group in GROUPS:
            self.assertIn(group, output['tables'], 'Missing terminal statistics group')
            table = output['tables'][group]
            self.assertTrue(table['visible'], group + ' is hidden or inside closed details')
            self.assertTrue(table['rows'], group + ' is empty')
            for label, value in table['rows']:
                self.assertNotIn(label, rows, 'Duplicate summary measurement: ' + label)
                rows[label] = value
        return rows, output

    @staticmethod
    def terminal_rows(text):
        return dict(match.groups() for line in text.splitlines()
                    if (match := re.match(r'^  (.+?)\s{2,}(\S.*)$', line)))

    def enrich(self, report, requests, status='complete'):
        probe = dict(status=status, client='curl', client_version='8.7.1', requests=requests, limitations=[])
        base = self.folder / 'base.json'
        probe_file = self.folder / 'probe.json'
        summary = self.folder / 'summary.txt'
        base.write_text(json.dumps(report))
        probe_file.write_text(json.dumps(probe))
        result = subprocess.run(['awk', '-v', 'probe_file=' + str(probe_file),
                                 '-v', 'catalog=' + str(ROOT / 'assets/network-findings.tsv'),
                                 '-v', 'summary_file=' + str(summary),
                                 '-v', 'outcome_file=' + str(self.folder / 'outcome.txt'),
                                 '-f', str(ROOT / 'assets/network-findings.awk'), str(base)],
                                text=True, capture_output=True, check=True)
        return json.loads(result.stdout), self.terminal_rows(summary.read_text())

    @staticmethod
    def request(method='GET', dns=.01, tcp=.04, tls=.09):
        return dict(method=method, exit_code=0, http_status=206 if method == 'GET' else 200,
                    range_valid=method == 'GET', downloaded_bytes=1, time_namelookup_seconds=dns,
                    time_connect_seconds=tcp, time_appconnect_seconds=tls)

    def test_generated_self_test_contains_every_terminal_statistic(self):
        rows, output = self.render()
        expected = self.terminal_rows(self.terminal)
        self.assertEqual(len(expected), 21)
        for label, value in expected.items():
            self.assertEqual(rows.get(label), value, label)
        self.assertEqual(rows['Minimum interval speed'], '0.00 Mbps')
        self.assertNotEqual(rows['Average completed-file speed'], rows['Average speed to last update'])
        self.assertEqual(output['elements']['cards']['children'], 4)
        self.assertGreater(output['elements']['chart']['children'], 0)

    def test_completed_and_interrupted_match_terminal_with_connection_evidence(self):
        for outcome in ('completed', 'interrupted'):
            with self.subTest(outcome=outcome):
                report = copy.deepcopy(self.base)
                report.update(outcome=outcome, source_mode='azure_speed_test', region_name='South India',
                              has_final_summary=outcome == 'completed', network_error_percent=1.25,
                              server_busy_percent=2.5, transfers_failed=2, transfers_skipped=3)
                report, expected = self.enrich(report, [self.request('HEAD', .1, .2, .3), self.request()])
                rows, output = self.render(report)
                for label, value in expected.items():
                    self.assertEqual(rows.get(label), value, label)
                self.assertEqual([rows[key] for key in STAGES], ['10.00 ms', '30.00 ms', '50.00 ms'])
                self.assertIn('request-0', output['tables'])
                self.assertIn('request-1', output['tables'])
                for index, values in [(0, [100, 100, 100]), (1, [10, 30, 50])]:
                    evidence = dict(output['tables']['request-' + str(index)]['rows'])
                    for label, value in zip(('DNS lookup duration (ms)', 'TCP connection duration (ms)', 'TLS setup duration (ms)'), values):
                        self.assertEqual(float(evidence[label]), value)
                if outcome == 'interrupted':
                    self.assertEqual(rows['Average completed-file speed'], 'Not reported')

    def test_failure_preserves_unknown_measurements(self):
        report = copy.deepcopy(self.base)
        report.update(outcome='failed', samples=[], has_final_summary=False)
        for key in ('bytes_transferred', 'bytes_enumerated', 'payload_bytes_including_retries', 'goodput_mbps',
                    'average_observed_mbps', 'min_interval_mbps', 'peak_interval_mbps', 'job_observed_seconds',
                    'average_request_ms', 'network_error_percent', 'server_busy_percent', 'zero_progress_intervals',
                    'transfers_completed', 'transfers_failed', 'transfers_skipped'):
            report[key] = None
        rows, _ = self.render(report)
        for label in ('Payload including retries', 'Average completed-file speed', 'Average speed to last update',
                      'Minimum interval speed', 'Peak interval speed', 'Observed job time', 'Average request latency',
                      'Network request errors', 'Server-busy responses', 'Zero-progress intervals', *STAGES):
            self.assertEqual(rows[label], 'Not reported', label)
        self.assertEqual(rows['Logical data / source size'], 'Not reported / Not reported')
        self.assertEqual(rows['Completed / failed / skipped'], 'Not reported / Not reported / Not reported')

    def test_diagnostics_only_does_not_present_transfer_statistics(self):
        report = copy.deepcopy(self.base)
        report, _ = self.enrich(report, [self.request()])
        report['outcome'] = 'diagnostics_passed'
        report['diagnostics']['diagnostics_only'] = True
        rows, output = self.render(report)
        for label in ('Logical data / source size', 'Payload including retries', 'Average completed-file speed',
                      'Average speed to last update', 'Minimum interval speed', 'Peak interval speed',
                      'Wall elapsed time', 'Observed job time', 'Average request latency', 'Network request errors',
                      'Server-busy responses', 'Zero-progress intervals', 'Completed / failed / skipped', 'Final summary received'):
            self.assertEqual(rows[label], 'Not run', label)
        self.assertEqual(rows[STAGES[0]], '10.00 ms')
        self.assertFalse(output['elements']['cards']['visible'])
        self.assertFalse(output['elements']['speed-section']['visible'])

    def test_probe_stage_boundaries_and_get_only_selection_match_terminal(self):
        cases = [([], 'complete'), ([self.request('HEAD')], 'complete'),
                 ([self.request()], 'skipped'), ([self.request()], 'interrupted'),
                 ([self.request(dns=None, tcp=None, tls=None)], 'complete'),
                 ([self.request(dns=0, tcp=0, tls=0)], 'complete'),
                 ([self.request(dns=0, tcp=.02, tls=.02)], 'complete'),
                 ([self.request(dns=.03, tcp=.02, tls=.01)], 'complete')]
        for requests, status in cases:
            with self.subTest(requests=requests, status=status):
                report, expected = self.enrich(copy.deepcopy(self.base), requests, status)
                rows, _ = self.render(report)
                for label in STAGES:
                    self.assertEqual(rows[label], expected[label], label)


if __name__ == '__main__':
    unittest.main()
