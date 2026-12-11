# Third-party notices

The project's root `LICENSE` covers the original Download Diagnostics source
and documentation. It does not replace the licenses of bundled software or its
dependencies.

## Microsoft AzCopy

Portable packages include the unmodified Microsoft AzCopy **10.34.2** executable
for the selected operating system and processor. AzCopy is licensed under the
MIT License, copyright © 2017 Microsoft.

- [Source repository](https://github.com/Azure/azure-storage-azcopy)
- [Upstream release](https://github.com/Azure/azure-storage-azcopy/releases/tag/v10.34.2)
- [License at the release commit](https://raw.githubusercontent.com/Azure/azure-storage-azcopy/c3ca337678889b4c58b1e588eda4d15db0ddaf72/LICENSE)
- [Local copy of the AzCopy license](licenses/AZCOPY-LICENSE.txt)

Each portable package includes `vendor/<platform>/LICENSE.txt` for AzCopy and
the unmodified `vendor/<platform>/NOTICE.txt` supplied with the upstream binary.
The notice file contains copyright and license information for AzCopy's
third-party dependencies. Preserve these files when redistributing a package.
Upstream author names, organization names and license text remain unchanged.

`AZCOPY-PROVENANCE.json` in each package records the upstream archive URL and
SHA-256 hashes of the archive, executable, notice and license. The packager
checks pinned archive hashes and verifies the local license against this hash:

```text
AzCopy LICENSE SHA-256
 e9ca6f8518c969a4d3bb98030581771975a90730a27d294123855c90a31eddcc
```

The upstream license is pinned to commit
`c3ca337678889b4c58b1e588eda4d15db0ddaf72`, the commit associated with `v10.34.2`.
The executable and notice are extracted from the checksum-verified release
archive, rather than built from modified source.

## AzureSpeed region catalog

The region identifiers and display names in `assets/azure-regions.tsv` were
selected from the [AzureSpeed region catalog](https://github.com/blrchen/azure-speed-test/blob/master/ui/src/assets/data/regions.json).
The `azure-speed-test` project is MIT licensed, copyright (c) 2014 blrchen.
The region list is a subset of factual region identifiers and names; this project
does not bundle the AzureSpeed web application or server.

A [local copy of its license](licenses/AZURESPEED-LICENSE.txt) is included in
source and portable packages. It was retrieved from
[commit 1a6a7d2792cbb0184e3f4d88ac018e78395341b1](https://raw.githubusercontent.com/blrchen/azure-speed-test/1a6a7d2792cbb0184e3f4d88ac018e78395341b1/LICENSE)
on 2026-12-11. Its SHA-256 is
`6031f185880bb760492d86187de183d706b9c1182a0363e52274c0fd5cb61389`.

The optional regional test feature calls AzureSpeed, an external public service.
Access to that service is separate from this project's license.

## Runtime components

Bash, PowerShell, curl, .NET and other operating-system utilities are used from
the user's computer and are not included in the portable packages. Their own
licenses apply.

Microsoft Azure and AzureSpeed names are used to identify integrations; this
project does not claim their endorsement or ownership.
