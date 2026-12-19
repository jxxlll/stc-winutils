# Third-party notices

STC WinUtils is an orchestration layer.  It does not redistribute Windows
installers, Office media, or container images.  The following projects and data
sources are used at runtime or as inputs.

## Runtime components

| Component | Use | License / terms |
|---|---|---|
| nginx (`nginx:alpine`) | Static web roots | BSD-2-Clause |
| Docker / Docker Compose | Container runtime | Apache-2.0 |
| Samba | Optional SMB shares | GPL-3.0-or-later |
| Caddy / ZimaOS gateway | Optional port-80 routing | Apache-2.0 (Caddy) / vendor terms (ZimaOS) |
| iVentoy (`szabis/iventoy`) | Optional PXE server | See the upstream image and iVentoy terms |
| `stc-osslsigncode` image | Local Authenticode verification | Built from osslsigncode (GPL-3.0) and distribution CA roots |

The `stc-osslsigncode` image is built locally from `docker/`; it is not pulled
from this repository.  Review the image build files before publishing it.

## Catalog and metadata sources

| Source | Use | License / terms |
|---|---|---|
| [ChrisTitusTech/winutil](https://github.com/ChrisTitusTech/winutil) | Initial application catalog and package IDs | MIT |
| [microsoft/winget-pkgs](https://github.com/microsoft/winget-pkgs) | Installer URL, hash, and silent-switch metadata | MIT for the manifests; packages keep their own licenses |
| Microsoft Office Deployment Tool / Office CDN | Optional Office LTSC source and ISO | Microsoft terms; built locally, not redistributed |
| Vendor download endpoints | Installer downloads | Each vendor's license and redistribution terms |

Application names, logos, and trademarks belong to their respective owners.
The catalog includes proprietary applications for convenience; downloading and
installing them is governed by each vendor's license.

## Fonts and assets

The UI uses Windows system fonts and stock WPF controls.  No third-party font
files or icon sets are bundled.

## Reporting

If a notice is missing or a source should not be referenced, open an issue in
the repository and it will be corrected.
