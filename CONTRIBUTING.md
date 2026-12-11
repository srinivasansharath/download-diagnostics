# Contributing

Bug reports, documentation improvements and pull requests are welcome.
Contributions are provided under the project's MIT license.

The [user guide](docs/user-guide.md) covers installation and everyday use.
For a new authenticated file source, start with the
[provider integration guide](docs/source-providers.md). Keep service-specific
login and file selection in an adapter using the existing URL-file handoff.

## Report a problem

Include the operating system, shell, tool/AzCopy versions, command options and
what you expected to happen. A redacted report or synthetic reproduction helps.
Do not attach live SAS URLs, credentials, raw private logs or unreviewed network
metadata to a public issue. Use reserved example hosts and clearly fake tokens
when creating fixtures.

## Validate a change

Use Python 3.10+, PowerShell 7 (`pwsh`) and Node.js on macOS or Linux.
The HTML checks execute the report script without npm packages or network access:

```sh
python3 -m unittest discover -s tests -v
bash run.sh --self-test --plain
pwsh -NoLogo -NoProfile -File run.ps1 -SelfTest -Plain
```

Keep Bash 3.2/POSIX awk and Windows PowerShell 5.1 compatibility. Preserve
unknown measurements as unknown, keep SAS credentials out of reports, and keep
request-error percentages distinct from packet loss. Validate Ctrl-C, narrow
terminals and plain/redirected output when changing the console presentation.

PowerShell self-tests on Windows validate parsing and reporting, not a complete
native network path. Describe the platforms and checks actually exercised.

## Release packages

The release builder uses pinned upstream archives and license hashes. Preserve
required notices, verify checksums, and avoid modifying an executable that an
active test could be using. Publish only the current version's six packages and
`dist/SHA256SUMS.txt`; local results, input URLs, previous builds and development
runtimes are not release inputs.
