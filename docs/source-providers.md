# Add an authenticated download source

An organization can connect its own API to Download Diagnostics using a small
**provider adapter**: a separate launcher that authenticates the user, offers a
file menu and obtains a short-lived Azure Blob SAS URL. The adapter then hands
the selected URL to the existing diagnostic runner.

The runner already supports this handoff through `--url-file` / `-UrlFile` and
optional `--expected-bytes` / `-ExpectedBytes`. No changes to its download,
progress or reporting code are required. **Custom API login and file selection
are not built in today**; this guide describes how to implement an adapter once
the API contract is available. There is no `--provider` option or automatic API
configuration loader.

For installing and using the tool, see the [user guide](user-guide.md).

## User experience

1. Start the provider's launcher and enter a username and masked password, or
   use the authentication flow required by the service.
2. The adapter authenticates over HTTPS and keeps the returned bearer token in
   memory.
3. It requests the available files and shows their names and sizes in MB.
4. The user selects one file. The adapter requests a fresh SAS URL for that file.
5. Download Diagnostics runs with its normal live progress, connection checks,
   Ctrl-C handling and reports.

```mermaid
sequenceDiagram
    actor User
    participant Adapter as Provider adapter
    participant API as Authenticated API
    participant Runner as Download Diagnostics
    participant Blob as Azure Blob Storage
    User->>Adapter: Sign in
    Adapter->>API: Authenticate over HTTPS
    API-->>Adapter: Bearer token and expiry
    Adapter->>API: List files (bearer token)
    API-->>Adapter: File IDs, labels and exact sizes
    Adapter-->>User: File selection menu
    User->>Adapter: Select a file
    Adapter->>API: Request URL for selected ID (bearer token)
    API-->>Adapter: Short-lived read-only SAS URL
    Adapter->>Runner: Private URL file + expected bytes
    Runner->>Blob: Connection probes and download
    Runner-->>User: Live statistics and saved reports
```

Authentication, catalog lookup and user selection happen **before** the runner
starts. They are not included in transfer throughput or connection-stage
measurements. The runner receives neither the password nor the bearer token.

## Example API contract to adapt

The paths, field names and responses below are **illustrative**, not an existing
service or a required standard. Replace them with the real contract. All example
hosts use the reserved `.invalid` domain; the tokens are placeholders.

| Adapter operation | Illustrative request | Authentication |
| --- | --- | --- |
| `authenticate` | `POST https://api.example.invalid/v1/session` | Username/password JSON, if supported by this API |
| `list_files` | `GET https://api.example.invalid/v1/downloads` | `Authorization: Bearer <access_token>` |
| `sign_selected_file` | `POST https://api.example.invalid/v1/downloads/file-100/download-url` | `Authorization: Bearer <access_token>` |

For the illustrative session endpoint, serialize credentials with a JSON library:

```json
{"username": "<entered username>", "password": "<entered password>"}
```

An example authentication response:

```json
{"access_token": "<secret token>", "token_type": "Bearer", "expires_in": 900}
```

An example catalog response:

```json
{
  "files": [
    {"id": "file-100", "name": "100 MB test", "size_bytes": 100000000},
    {"id": "file-1000", "name": "1000 MB test", "size_bytes": 1000000000}
  ]
}
```

An example response after choosing `file-100`:

```json
{
  "file_id": "file-100",
  "size_bytes": 100000000,
  "url": "https://storage.example.invalid/tests/100mb.bin?sp=r&se=<UTC-expiry>&sig=<signature>",
  "expires_at": "<UTC timestamp>"
}
```

The URL above is deliberately nonfunctional. Pass the service's actual signed
URL unchanged; do not decode/re-encode its query, append parameters or construct
a signature on the client. Use the authoritative selected-file byte count for
`ExpectedBytes`; if catalog and signing responses disagree, refresh the catalog
or report the mismatch before launching.

This custom session example does not prescribe an OAuth password grant. If the
backend uses OAuth, use its approved browser sign-in flow with PKCE
instead of implementing the resource owner password credentials grant, which
current OAuth security guidance prohibits. The sign-in step can change without
changing the catalog or download handoff. See [RFC 9700, section 2.4](https://www.rfc-editor.org/rfc/rfc9700.html#section-2.4).

## Adapter responsibilities

Keep these operations separate so a different service can replace them:

```text
authenticate(service_config) -> in-memory session with token and expiry
list_files(session) -> list of {id, display_name, size_bytes}
choose_file(files) -> selected file or cancellation
sign_selected_file(session, selected.id) -> {url, size_bytes, expires_at}
validate_selection_and_url(selected, signed_response)
run_diagnostic(private_url_file, signed_response.size_bytes)
```

The catalog controls which sizes are available; the runner needs no hard-coded
menu of sizes. Display decimal MB (`size_bytes / 1,000,000`), but retain the exact
integer byte count. The current runner accepts expected sizes from 1 through
5,368,709,120 bytes. Do not infer an exact count from a rounded display label.
Expected size verifies completion; it does not limit traffic or select a range.
Run one selected file per invocation; each invocation gets a separate report.

Request the SAS URL after selection so menu time does not consume its lifetime.
If the API returns URLs with the catalog, refresh the selected URL when needed
before launching. Allow time for connection probes, the planned transfer and
retries. A bearer token and a SAS URL have separate lifetimes: bearer expiry does
not itself end an already-authorized blob transfer.

The service should issue a read-only SAS scoped to the selected blob with an
appropriate short lifetime. Storage signing credentials remain on the server;
the adapter must never need an account key. See Microsoft's
[SAS overview](https://learn.microsoft.com/en-us/azure/storage/common/storage-sas-overview).

## Credential handling and failures

- Prompt without echoing the password. Turn off shell tracing before collecting
  credentials; do not include secrets in command arguments, environment
  variables, transcripts, exception dumps or reports. Keep the access token in
  memory and avoid persisting refresh tokens unless the integration explicitly
  requires a secure credential store.
- Send the bearer token only in the `Authorization` header to the configured API
  origin. Never put it in a URL or send it to the blob host. See
  [RFC 6750, section 2.1](https://www.rfc-editor.org/rfc/rfc6750.html#section-2.1).
- Require HTTPS and normal certificate verification. Do not follow authentication
  redirects or forward credentials to another origin. An authentication flow
  with browser redirects must use its protocol's validated redirect handling.
- Validate the returned file ID, size, expiry and HTTPS blob URL against the
  integration's approved storage hosts. Reject user-info, fragments and
  unexpected hosts. Never execute server-provided commands. Sanitize catalog
  labels before printing them to a terminal.
- Bound request timeouts, response sizes and retries. Show short setup errors
  such as `Sign-in failed`, `File catalog unavailable` or `Download link expired`;
  do not display raw response bodies that might contain tokens.

An API authentication or catalog failure is a **provider setup failure**, not a
blob connectivity finding. Stop before launching the runner and identify which
setup stage failed. For a 401, discard the token and offer reauthentication;
avoid repeatedly submitting a password. A 403 may be an authorization policy
failure and should not automatically trigger another password attempt.

Cancellation before launch starts no transfer. During transfer, keep the runner
attached to the terminal and let it finish its Ctrl-C report handling. Do not
automatically relaunch or resume after interruption or failure. If a link expires,
obtain a fresh one for a new run, preserving the first report.

## Handoff on macOS and Linux

This is the final block of a Bash adapter, **after** it has authenticated,
validated the selected response and assigned `tool_root`, `selected_sas_url`
and `selected_size_bytes`. These are shell variables, not exported environment
variables. Disable tracing before the earlier login steps as well.

```bash
run_selected_download() (
    set +x
    set +v
    umask 077
    private_dir=$(mktemp -d "${TMPDIR:-/tmp}/download-provider-XXXXXX") || exit 2
    trap 'rm -rf -- "$private_dir"' EXIT
    printf '%s\n' "$selected_sas_url" > "$private_dir/blob-url.txt" || exit 2
    bash "$tool_root/run.sh" \
        --url-file "$private_dir/blob-url.txt" \
        --expected-bytes "$selected_size_bytes"
)
run_selected_download
exit "$?"
```

The subshell keeps the restrictive permissions and cleanup trap local to the
handoff. The runner's exit status is preserved, including 130 for interruption.
Do not pipe the runner's output into command substitution, redirect its input
or replace the adapter with `exec`: retain the console and cleanup step.

## Handoff on Windows

This is a top-level block for a Windows PowerShell 5.1+ adapter after it has
assigned validated `$ToolRoot`, `$SelectedSasUrl` and `$SelectedSizeBytes` values.
It restricts the temporary directory's ACL **before** writing the URL. If that
restriction fails, no URL is written and the runner is not started.

```powershell
$privateDir = $null
$exitCode = 2
try {
    $candidate = Join-Path ([IO.Path]::GetTempPath()) ('download-provider-' + [Guid]::NewGuid().ToString('N'))
    $created = New-Item -ItemType Directory -Path $candidate -ErrorAction Stop
    $privateDir = $created.FullName
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $inheritance = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', $inheritance, 'None', 'Allow')
    $acl.AddAccessRule($rule)
    Set-Acl -LiteralPath $privateDir -AclObject $acl -ErrorAction Stop

    $urlFile = Join-Path $privateDir 'blob-url.txt'
    [IO.File]::WriteAllText($urlFile, $SelectedSasUrl, [Text.UTF8Encoding]::new($false))
    $hostName = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh.exe' } else { 'powershell.exe' }
    $runnerHost = Join-Path $PSHOME $hostName
    & $runnerHost -NoLogo -NoProfile -File (Join-Path $ToolRoot 'run.ps1') `
        -UrlFile $urlFile -ExpectedBytes $SelectedSizeBytes
    $exitCode = $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine('Could not prepare or launch the download test.')
} finally {
    if ($privateDir) { Remove-Item -LiteralPath $privateDir -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $exitCode
```

Launch `run.ps1` directly in the native PowerShell host as shown; the double-click
wrapper pauses when it finishes. Do not send a SAS URL through a PowerShell
pipeline or redirect the runner's stdin: its graceful Ctrl-C handling needs the
interactive console. Follow the computer's existing script execution policy.

Both examples use a UTF-8 file containing only the complete URL and pass its
path, not the URL, to the diagnostic launcher. Remove temporary files after the
runner exits. A forced termination can leave a file behind; the adapter should
have a documented cleanup policy. The file handoff does not eliminate all local
exposure: AzCopy itself receives the SAS URL as a process argument. Do not promise
protection against privileged process inspection or secure erasure of strings.

## Adding a provider to a distribution

Keep provider-specific authentication and configuration separate from the core
runner. A service configuration may contain the API base URL, endpoint mappings
and permitted storage hosts; it must not contain passwords, tokens or signing
keys. Ship only reviewed, non-secret configuration examples. Core releases use an
explicit file allowlist in [the release builder on GitHub](https://github.com/srinivasansharath/download-diagnostics/blob/main/tools/build_release.py).

PowerShell supplies HTTP and JSON support on Windows. A macOS/Linux adapter may
need a JSON parser or another runtime depending on the API; package and document
that optional dependency for the provider rather than making it a prerequisite
for the base tool. Do not parse authentication JSON with regular expressions.

Before implementing a live provider, establish its actual authentication flow
(including MFA/SSO), request methods and paths, token fields and expiry, catalog
pagination and file IDs, exact sizes, signing response, approved hosts and error
handling. Those details cannot be inferred from a SAS URL alone.

Validate the adapter with fake responses before using a real service: cancelled
sign-in, invalid credentials, expired token, empty catalog, invalid selection,
unexpected storage host, expired SAS, setup timeout, and normal/interrupted
runner exits. Check that no credentials appear in output or reports, temporary
files have restricted access and are removed, and the runner's exit status
reaches the caller. Reuse the core report tests for changes to core behavior.
