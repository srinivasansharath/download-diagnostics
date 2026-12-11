# Download Diagnostics user guide

Use Download Diagnostics to measure an Azure Blob download and investigate slow
or failed connections. It runs on Windows, macOS and Ubuntu, discards the file
payload, and saves the measurements locally. It does not upload files or change
network or storage settings.

[Install](#1-download-the-right-package) · [Run a test](#3-run-a-download) ·
[Live progress](#4-read-live-progress-and-stop-early) ·
[Reports](#5-find-and-interpret-the-results) · [Troubleshooting](#7-troubleshooting)

## 1. Download the right package

Open the [releases page](https://github.com/srinivasansharath/download-diagnostics/releases)
and download the archive for your operating system and processor. Choose a
named release asset, **not** GitHub's automatic “Source code” archive: source
archives do not contain the bundled AzCopy executable.

These are the package names for version **0.2.2**; use the corresponding version
number when downloading a later release.

| Computer | Package |
| --- | --- |
| Windows, Intel or AMD x64 | `download-diagnostics-0.2.2-windows-amd64.zip` |
| Windows, ARM64 | `download-diagnostics-0.2.2-windows-arm64.zip` |
| Mac, Apple Silicon | `download-diagnostics-0.2.2-darwin-arm64.zip` |
| Mac, Intel | `download-diagnostics-0.2.2-darwin-amd64.zip` |
| Ubuntu, Intel or AMD x64 | `download-diagnostics-0.2.2-linux-amd64.tar.gz` |
| Ubuntu, ARM64 | `download-diagnostics-0.2.2-linux-arm64.tar.gz` |

On a Mac, **About This Mac** identifies the chip or processor. On Windows,
**Settings → System → About** shows the system type. On Ubuntu, `uname -m`
reports `x86_64` for `amd64`, or `aarch64` for `arm64`.

Packages include Microsoft AzCopy **10.34.2**. You do not need Python, Node.js,
Azure CLI, an Azure SDK or a separate AzCopy installation. The regional public
test does not require an Azure account.

- Windows uses Windows PowerShell 5.1 or later, including PowerShell 7.
- macOS uses its included Bash and command-line utilities.
- Ubuntu uses Bash and standard command-line utilities. `curl` is needed for
  regional link generation and connection probes. If `curl --version` reports
  it is missing, install it through your normal package-management process.
  A supplied-URL AzCopy transfer can still run without those probes.

### Optional: check the archive's SHA-256

Download `SHA256SUMS.txt` from the **same release**. Before extraction, calculate
the archive's hash and compare it with the entry for that exact filename. The
values must match; letter case does not matter.

Windows PowerShell example:

```powershell
Get-FileHash .\download-diagnostics-0.2.2-windows-amd64.zip -Algorithm SHA256
```

macOS example:

```sh
shasum -a 256 download-diagnostics-0.2.2-darwin-arm64.zip
```

Ubuntu example:

```sh
sha256sum download-diagnostics-0.2.2-linux-amd64.tar.gz
```

Substitute your downloaded filename. A checksum match checks consistency with
the published archive; it is not a code signature.

## 2. Extract and open a terminal

Extract the whole archive into a writable folder. Keep `run.sh`, `run.ps1`,
`assets`, `vendor` and the other package files together. Do not run directly
inside a ZIP viewer or move only the launcher out of the extracted folder.

### Windows

Use **Extract All** on the ZIP. Open PowerShell and change to the extracted
folder that contains `run.ps1`. For example, adjust this path to your extraction
location:

```powershell
Set-Location "$env:USERPROFILE\Downloads\download-diagnostics"
.\run.ps1 -SelfTest
```

`Run-Windows.cmd` is an alternative double-click launcher for interactive use.
If Windows blocks a downloaded script or executable, verify its origin and
follow your organization's approved process for allowing that specific file.
A script-policy error may require help from your administrator; changing a
machine-wide execution policy is not part of installation.

### macOS

Double-click the ZIP to extract it. In Terminal, change to the folder containing
`run.sh`:

```sh
cd "$HOME/Downloads/download-diagnostics"
bash run.sh --self-test
```

`Run-macOS.command` is an alternative double-click launcher. If macOS blocks
the bundled executable, verify the release and use the approved process for
allowing that specific application, or contact your administrator.

### Ubuntu

In Terminal, extract the archive and enter the resulting folder. Use the ARM64
filename instead if appropriate:

```sh
cd "$HOME/Downloads"
tar -xzf download-diagnostics-0.2.2-linux-amd64.tar.gz
cd download-diagnostics
bash run.sh --self-test
```

The **self-test is offline and synthetic**. A completed result and report path
confirm that parsing and reporting work; they do not measure your connection
or verify that a real download will succeed. You can open the HTML report to
see the layout before starting a network test.

## 3. Run a download

Run commands below from the extracted package folder. Keep the computer awake
and use the network connection you want to measure. The default transfer limit
is **30 minutes**, plus preparation and connection checks.

### Try a regional public test

macOS / Ubuntu:

```sh
bash run.sh --azure-test --region southindia
```

Windows PowerShell:

```powershell
.\run.ps1 -AzureTest -Region southindia
```

This obtains a fresh short-lived link from AzureSpeed and downloads the whole
**104.86 MB** file. Preparation may take several seconds. Availability depends
on the public service. This tests a reference storage endpoint; use your own
URL to measure the path to a particular storage account.

To list the supported region names:

```sh
bash run.sh --list-regions
```

```powershell
.\run.ps1 -ListRegions
```

Run `bash run.sh --azure-test` or `.\run.ps1 -AzureTest` without a region to
select one from an interactive menu. Regional mode has a fixed file size; it
does not offer a size menu. Do not combine it with a URL file or size override.

### Use a supplied SAS URL

A SAS URL is a temporary access link. Obtain a read-enabled HTTPS link for a
single blob, with enough time remaining for the test. Do not paste it into a
public issue, chat transcript or command line.

For the simplest entry, run without options and choose **Paste a SAS URL**:

```sh
bash run.sh
```

```powershell
.\run.ps1
```

Paste at the hidden prompt and press Enter. Nothing is echoed while you paste.
Alternatively, save the complete URL on one line in a private UTF-8 text file,
without quotes, and pass its path:

```sh
bash run.sh --url-file sas-url.txt
```

```powershell
.\run.ps1 -UrlFile .\sas-url.txt
```

Keep this file out of shared folders and source control; delete it when it is
no longer needed. The tool does not delete your input URL file. Container
links, wildcard paths and recursive downloads are unsupported.

You usually **do not need an expected size**: AzCopy reports the source size.
If you know the exact file size, the optional setting adds a completion check:

```sh
bash run.sh --url-file sas-url.txt --expected-bytes 104857600
```

```powershell
.\run.ps1 -UrlFile .\sas-url.txt -ExpectedBytes 104857600
```

That value displays as **104.86 MB**. Alternatively, `--size-mb 1000` /
`-SizeMB 1000` means exactly **1,000.00 MB** (1,000,000,000 bytes). Use only one
size option and match the actual source file. These options neither select a
different file nor limit traffic. To test another size, obtain a URL for that
file and start a new run.

### Use an anonymous public blob

Save its URL in a local text file and explicitly select public access:

```sh
bash run.sh --public-blob --url-file public-url.txt
```

```powershell
.\run.ps1 -PublicBlob -UrlFile .\public-url.txt
```

Public mode requires an HTTPS `*.blob.core.windows.net` URL without a query
string. A SAS URL should use the normal supplied-URL mode instead.

## 4. Read live progress and stop early

In an interactive terminal, progress updates on one line:

```text
~42% | 210/500 MB rx | Avg 84.0 | Min 31.5 | Max 102.8 Mbps | 20s
```

| Value | Meaning |
| --- | --- |
| `~42%` | Approximate progress; retries can make payload progress differ from file completion |
| `210/500 MB rx` | Received payload, including retries, compared with the reported source size |
| `Avg` | Cumulative payload speed over observed job time |
| `Min` / `Max` | Lowest / highest observed interval speeds during this run |
| `Mbps` | Megabits per second, not megabytes per second |
| `20s` | Elapsed transfer wall time |

Missing measurements show `--`; a short transfer may provide few interval
samples. `Min` can be zero during a sampled pause. `Max` retains the highest
valid sample. A narrow terminal uses a shorter line. Use `--plain` / `-Plain`
if colors or emoji display incorrectly.

**Press Ctrl-C to interrupt the file download.** Leave the terminal open until
the result table and report path appear. The tool saves available partial
statistics; some values may be unavailable if it stopped very early. A later
run starts again from the beginning, rather than resuming the previous transfer.
Closing the terminal or forcibly killing the process can prevent a report.

## 5. Find and interpret the results

The terminal prints the result and a table of measurements, followed by the
HTML report's full path. Each run creates a new folder under `results` beside
the launchers:

```text
results/download-diagnostics-<UTC timestamp>-<unique suffix>/
  report.html
  report.json
  timeline.csv
```

Open `report.html` in a browser. It contains all terminal statistics in visible
tables, a speed chart and expandable connection evidence. `report.json` is for
structured analysis; `timeline.csv` contains progress samples. Saved reports
are snapshots: installing a newer version does not update older HTML files.

| Result or measurement | How to read it |
| --- | --- |
| Completed | The final transfer summary and byte counts passed validation |
| Interrupted / timed out / failed | Available counters are partial; do not treat them as a completed download |
| Average completed-file speed | Logical file size divided by observed job time; available only after completion |
| Average to last update | Received payload divided by observed job time, including retries |
| DNS / TCP / TLS | Individual stage durations from a separate access probe, not cumulative totals |
| Request latency | Request-level timing; not ping latency |
| Error / server-busy percentages | Request statistics; not packet loss |
| Not reported / Not run | The measurement was unavailable / the transfer was not attempted |

The tool runs connection probes before the transfer. Allow roughly 20 seconds
for these checks; their time and traffic are excluded from the transfer
statistics. Proxy behavior and available timing details depend on the probe
client. Missing timings do not establish a network failure.

For a slow or failed run, start with the on-screen **Finding** and **Next step**.
The detailed report gives a network or storage administrator more evidence.
Review it before sharing: full SAS URLs and raw logs are omitted, but hostnames,
IP addresses and other network metadata can still be sensitive. AzCopy receives
the URL as a process argument, which can be visible to local process inspection.

## 6. Useful variations

Check connectivity without the full download:

```sh
bash run.sh --url-file sas-url.txt --diagnostics-only
```

```powershell
.\run.ps1 -UrlFile .\sas-url.txt -DiagnosticsOnly
```

This still sends a HEAD request and a small GET probe. It is not a zero-traffic
test and does not establish sustained throughput.

Allow up to two hours and choose a report location:

```sh
bash run.sh --url-file sas-url.txt --max-seconds 7200 --output-dir "$HOME/Downloads/network-results"
```

```powershell
.\run.ps1 -UrlFile .\sas-url.txt -MaxSeconds 7200 -OutputDir "$env:USERPROFILE\Downloads\network-results"
```

Compare a four-request profile with the default single-request profile:

```sh
bash run.sh --url-file sas-url.txt --concurrency 4
```

```powershell
.\run.ps1 -UrlFile .\sas-url.txt -Concurrency 4
```

Keep the file, endpoint and other settings the same when comparing runs.
Higher concurrency can change throughput and load; record which profile was
used. See the [full option reference](../README.md#options) for ranges and
advanced settings.

## 7. Troubleshooting

| What you see | Next step |
| --- | --- |
| AzCopy missing, wrong version, or cannot start | Check that you extracted the correct OS/processor release with its `vendor` folder; automatic source archives do not include AzCopy |
| Script or executable blocked | Verify the downloaded release and follow the approved per-file allowance process; ask your administrator if policy prevents it |
| Cannot create output folder | Extract to a writable location or use `--output-dir` / `-OutputDir` |
| Regional test link cannot be created | Retry, select another region, or use your own fresh SAS URL; failure may be in the public link service rather than the blob transfer |
| DNS lookup failure | Share the destination hostname and report with the network administrator; check the required DNS/VPN configuration |
| TCP timeout or unreachable host | Ask the network administrator to check routing, proxy and outbound HTTPS access to the reported host; a timeout alone does not prove a firewall rule |
| TLS or certificate error | Check the computer clock and ask the administrator about certificate trust or HTTPS inspection; keep certificate verification enabled |
| Access denied or expired link | Obtain a fresh read-enabled URL; ask the storage administrator to check permissions, expiry and storage access rules |
| Slow transfer or repeated pauses | Compare the same endpoint/file/profile on an approved alternate connection, and share both reports; inspect request errors and busy responses |
| DNS/TCP/TLS says Not reported | Read the connection details for probe availability, fallback-client or incomplete-stage explanations |

A successful regional test does not establish that another storage account is
reachable. This measures the current computer's path to the chosen endpoint;
other applications can use different proxies, certificates or access rules.
The tool does not measure disk-write speed, validate downloaded content or
pinpoint every bottleneck. An unknown cause stays unknown.

## Update or remove

For an update, download and extract a new release into a separate folder, then
use its launchers. Keep any reports you need from the previous folder. No
background service is installed. To remove the tool, delete its extracted
folder after saving wanted reports and removing private URL files.

For help, use the [issue tracker](https://github.com/srinivasansharath/download-diagnostics/issues)
and include your OS, tool version, command options and a reviewed/redacted
report. Do not include credentials or live SAS URLs.

To connect a sign-in API that supplies a choice of files and fresh SAS URLs, see
the [provider integration guide](source-providers.md).
