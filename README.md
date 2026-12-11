# Download Diagnostics

A portable command-line tool for measuring Azure Blob download performance and
troubleshooting connectivity on **Windows, macOS and Linux**.

Download through a supplied SAS URL, use an anonymous public Azure blob, or
choose a regional AzureSpeed test endpoint. The payload is discarded; the tool
keeps a readable HTML report, structured JSON and a CSV timeline.

[Download a release](https://github.com/srinivasansharath/download-diagnostics/releases)
· [Installation and user guide](docs/user-guide.md)
· [Report an issue](https://github.com/srinivasansharath/download-diagnostics/issues)
· [MIT license](LICENSE)

## Quick start

Download and extract the package for your operating system and processor.
`amd64` means Intel/AMD x64; `arm64` means Apple Silicon or ARM64.
Packages bundle Microsoft AzCopy **10.34.2**. End users do not need Python,
Node.js, Azure CLI, an Azure SDK or an Azure account for the regional test.

**macOS / Linux**

```sh
bash run.sh --azure-test --region southindia
```

**Windows PowerShell**

```powershell
.\run.ps1 -AzureTest -Region southindia
```

You can also open `Run-macOS.command` or `Run-Windows.cmd` and follow the prompts.
Run `--list-regions` / `-ListRegions` to see the available regions. With
`--azure-test` / `-AzureTest` and no region, an interactive menu is shown.

The regional test transfers the whole **104.86 MB** file. AzureSpeed is an
independent public service; its availability, regions and short-lived links can
change. For your own storage path or larger files, supply a read-enabled SAS URL.

Press **Ctrl-C** to stop early and save partial statistics and reports. Keep the
terminal open until the report path appears. Each invocation starts a new test.

## What you get

- One live progress line with received MB, average/minimum/peak Mbps and elapsed
  time. Colors and emoji are used when the terminal supports them.
- A grouped result table with throughput, DNS/TCP/TLS stage durations, request
  latency, error/busy percentages, progress pauses and transfer settings.
- Short, actionable findings for DNS, TLS, proxy, access, timeout and other
  supported failure cases.
- A standalone `report.html` with connection evidence and a speed chart, plus
  `report.json` and `timeline.csv` for further analysis.

The HTML report shows every terminal statistic in visible **Transfer**,
**Connection**, **Requests** and **Test details** tables, including both average
speeds and individual DNS/TCP/TLS durations. Detailed connection evidence remains
expandable. These tables stay visible for interrupted and failed runs; missing
measurements show `Not reported`, and transfers that were not run show `Not run`.
Existing saved HTML reports are snapshots; template updates apply to new runs.

```text
~42% | 210/500 MB rx | Avg 84.0 | Min 31.5 | Max 102.8 Mbps | 20s
```

Healthy completions show the table directly. Findings that need attention include
a next step and a suggested network or storage administrator. Unknown causes
remain unknown; a timeout alone does not prove a firewall block.

## Use your own URL

Put the full URL in a local UTF-8 file such as `sas-url.txt`, or run the launcher
without arguments and paste it into the hidden prompt. Keep URL files out of Git.

```sh
bash run.sh --url-file sas-url.txt
bash run.sh --url-file sas-url.txt --size-mb 1000 --max-seconds 7200
bash run.sh --url-file sas-url.txt --concurrency 4
```

```powershell
.\run.ps1 -UrlFile .\sas-url.txt
.\run.ps1 -UrlFile .\sas-url.txt -SizeMB 1000 -MaxSeconds 7200
.\run.ps1 -UrlFile .\sas-url.txt -Concurrency 4
```

Use a single HTTPS blob URL with read access and an expiry long enough for the
run. Container URLs, wildcard downloads and recursive transfers are unsupported.
The tool makes no uploads or storage configuration changes.

For an anonymous public Azure blob, save its URL in a local file and explicitly
choose public access:

```sh
bash run.sh --public-blob --url-file public-url.txt
```

```powershell
.\run.ps1 -PublicBlob -UrlFile .\public-url.txt
```

Public mode accepts only HTTPS `*.blob.core.windows.net` URLs without a query.
Local test URLs and credentials are not distributed with the project.

## Options

| Bash option | PowerShell option | Default / purpose |
| --- | --- | --- |
| `--url-file PATH` | `-UrlFile PATH` | Read a URL from a local file |
| `--azure-test` | `-AzureTest` | Obtain a fresh regional AzureSpeed link |
| `--region NAME` | `-Region NAME` | Select a region; implies regional test mode |
| `--list-regions` | `-ListRegions` | List regions without downloading |
| `--public-blob` | `-PublicBlob` | Explicit anonymous Azure Blob access |
| `--size-mb N` | `-SizeMB N` | Optional expected size, 1–5000 decimal MB |
| `--expected-bytes N` | `-ExpectedBytes N` | Exact expected size instead of MB |
| `--concurrency N` | `-Concurrency N` | 1 concurrent request; range 1–32 |
| `--block-size-mib N` | `-BlockSizeMiB N` | 4 MiB chunks (4.19 MB); range 1–64 MiB |
| `--max-seconds N` | `-MaxSeconds N` | 1800-second transfer limit; range 1–86400 |
| `--output-dir PATH` | `-OutputDir PATH` | Parent directory for a new report folder |
| `--azcopy-path PATH` | `-AzCopyPath PATH` | Use an existing AzCopy 10.34.2 executable |
| `--diagnostics-only` | `-DiagnosticsOnly` | Probe connectivity without the full transfer |
| `--skip-diagnostics` | `-SkipDiagnostics` | Run only the AzCopy transfer |
| `--plain` | `-Plain` | Disable colors and emoji |
| `--self-test` | `-SelfTest` | Generate an offline synthetic report |

Sizes on screen use **decimal MB**. `--size-mb 100` means 100,000,000 bytes;
100 MiB is 104,857,600 bytes and displays as 104.86 MB. Expected size is optional,
checked after completion, and is not a traffic cap. Omit size overrides for a
regional test: its exact expected size is selected automatically.

A source checkout does not include AzCopy. Build a release or supply
`--azcopy-path` / `-AzCopyPath`. Connectivity-only mode and the offline self-test
do not require AzCopy.

## Connection checks

Before a normal download, the tool sends a HEAD request and a GET requesting
byte 0 from the same URL. Each request has an 8-second limit; allow roughly
20 seconds for the checks and local context collection. Redirects are not
followed, and certificate verification stays enabled. The GET captures at most
64 KiB if an error page is returned or the server ignores the range; socket
buffering may receive extra bytes before cancellation.

```sh
bash run.sh --url-file sas-url.txt --diagnostics-only
```

Probe time and traffic are excluded from the full-transfer statistics. A small
read establishes access at that moment; it does not establish sustained speed or
full-file completion. Actual AzCopy completion takes precedence if the probe
client behaves differently.

The report includes safe HTTP/Azure error codes, request IDs, UTC times,
connection IPs, and best-effort proxy/interface/route context. The probe and
AzCopy may use different proxy discovery and certificate stores. An observed
proxy configuration does not establish that every request used that proxy.

The displayed stage durations are derived before rounding:

- **DNS lookup:** time until name resolution completes.
- **TCP connection:** TCP completion time minus DNS completion time.
- **TLS setup:** secure-connection completion time minus TCP completion time.

Missing, incomplete or reversed timing boundaries show `Not reported`. Valid
equal boundaries can show `0.00 ms` at the timing resolution. TLS setup can
include proxy negotiation. JSON retains the original cumulative timestamps.

macOS/Linux use curl where available. PowerShell uses compatible curl or a
bounded .NET fallback; the fallback cannot provide all phase timings or connected
IP details and declines environment proxy settings it cannot safely reproduce.
Unavailable checks do not prevent a normal AzCopy download.

## Interpret the measurements

| Measurement | Meaning |
| --- | --- |
| Live `Avg` / average to last update | Received payload divided by observed job time; includes retried payload |
| Completed-file speed | Verified logical file size divided by observed job time; reported only after completion |
| Minimum / peak speed | Extrema across coarse AzCopy progress intervals, not instantaneous measurements |
| Received `rx` / approximate `~%` | Payload progress including retries; it can reach source size before completion |
| Wall time | AzCopy startup, enumeration, transfer and shutdown; excludes preflight checks |
| Request latency | AzCopy's request-level end-to-end timing, not ping RTT |
| Network errors / server busy | AzCopy request statistics; not packet loss or an exact retry count |
| Zero-progress intervals | Regular samples with no additional payload; can include backoff or processing |
| Missing update gaps | More than 10 seconds between samples; not proof of network loss or computer sleep |

There is no universal good/bad speed threshold. Compare the same file and profile
across networks, or define a target using the file size and acceptable download
window. A test measures this computer's path to the selected endpoint, which can
differ from another application or computer's path and access policy.

The default profile uses one request, 4 MiB chunks, a 0.25 GB AzCopy buffer setting
and a one-minute per-request try timeout. Actual memory use includes overhead.
AzCopy handles its own retries; the launcher does not restart or resume jobs.
File content, disk-write speed and downloaded-file MD5 are not tested. Completion
still requires a final summary, one completed file, matching source/transfer byte
counts, no failures or skips, and a successful exit.

## Terminal behavior and interruptions

Preparation, connection checks and transfer progress share one live line in an
interactive terminal. Redirected output uses plain lines. Colors are automatic;
emoji require UTF-8 output and a recognized modern terminal. Font support cannot
be perfectly detected, so `--plain` / `-Plain` is available as an override.
`DOWNLOAD_DIAGNOSTICS_PLAIN=1` disables decoration and `NO_COLOR` disables colors.

On macOS, `caffeinate` prevents idle sleep during a real run and is released on
exit. It does not prevent manual sleep or lid-close sleep. Keep other systems
awake with their normal power controls. Ctrl-C saves partial results; closing
the terminal, forcibly killing the process or an OS crash can prevent that.

Each run snapshots its parsing/report assets. Package rebuilds preserve unchanged
executables and atomically replace changed files so active transfers stay intact.

| Exit code | Meaning |
| --- | --- |
| 0 | Verified completed transfer or passed connectivity check |
| 1 | Failed, timed-out, mismatched or inconclusive test |
| 2 | Setup or reporting error |
| 130 | Interrupted by the operator |

## Privacy

Reports contain hostnames, selected network metadata and validated error codes.
They omit full URLs, SAS signatures, raw error messages and raw AzCopy logs.
Review report contents before sharing them publicly.

Private logs/plans are held in a temporary directory and deleted after normal
completion or handled shutdown. A forced kill or crash can leave that directory
behind. Input URL files remain your responsibility. AzCopy receives its URL as a
native process argument, which can be visible to local process inspection.
Telemetry and system logging are disabled for these test runs.

## Development

### Authenticated API sources

To add a source that requires sign-in, use a separate provider adapter to
authenticate, list available test files, let the user choose a size and obtain a
fresh SAS URL. It can then launch this tool through the existing URL-file input,
keeping the normal live statistics and reports.

The [provider integration guide](docs/source-providers.md) includes an example
API contract, credential handling, and Bash/PowerShell handoff examples. Custom
API authentication is not built into the current launcher; the adapter maps to
your service's actual contract. The base tool's dependencies remain unchanged.

### Build and test

Python 3.10+, PowerShell (`pwsh`) and Node.js (for HTML report checks) are
development dependencies, not end-user requirements. The full fixture suite runs
on macOS/Linux and uses local test
servers, shell fixtures and PTYs. Windows CI runs native PowerShell self-tests.

```sh
python3 -m unittest discover -s tests -v
python3 tools/build_release.py
```

The builder downloads pinned AzCopy archives, verifies SHA-256 hashes, and creates
six OS/architecture bundles plus `dist/SHA256SUMS.txt`. Build a single package with:

```sh
python3 tools/build_release.py darwin-arm64
```

The test suite uses a system `pwsh` or an optional local
`.tools/powershell/pwsh`. Building a package also makes native AzCopy available
for the local-server integration test. Network-specific native Windows behavior
still needs validation beyond its offline self-test.

See [CONTRIBUTING.md](CONTRIBUTING.md) for contribution and reporting guidance.

## License and acknowledgments

Copyright (c) 2026 **Sharath Srinivasan**. Project code is released under the
[MIT license](LICENSE), permitting free personal and commercial use, modification
and redistribution subject to its notice requirements.

The implementation was generated with **OpenAI Codex under Sharath Srinivasan's
direction**. Copyright and license notices apply to rights held by their named
owners; AI generation does not itself establish copyright protection.

Microsoft AzCopy and other third-party materials retain their own licenses and
copyright notices. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). AzureSpeed
provides the optional regional public test service. This is an independent
project and is not endorsed by Microsoft or AzureSpeed.

References: [AzCopy documentation](https://learn.microsoft.com/en-us/azure/storage/common/storage-use-azcopy-v10),
[curl timing definitions](https://curl.se/docs/manpage.html#-w),
[AzureSpeed](https://www.azurespeed.com/Azure/DownloadTestFile).
