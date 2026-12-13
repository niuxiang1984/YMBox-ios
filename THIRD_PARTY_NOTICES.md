# Third-party notices

TVBox-Swift uses third-party components that keep their own licenses:

- **AetherEngine / FFmpeg** — AetherEngine 7.82.0 (LGPL-3.0 with an
  App Store exception) is the playback kernel on this branch, replacing
  KSPlayer 2.3.4. FFmpeg is embedded as a dynamic framework. Source and
  license: <https://github.com/superuser404notfound/AetherEngine/tree/7.82.0>.
  Distributors of an App/IPA are responsible for meeting the LGPL
  requirements.
- **Node.js** — the macOS packaging step embeds an official Node.js runtime.
  Its upstream `LICENSE` file is copied into the App next to the runtime by
  `scripts/prepare_embedded_gateway.sh`.
- **Node.js Mobile / polywasm** — iOS embeds the pinned 24.21.0-0 mobile
  runtime from <https://github.com/fogtape/nodejs-mobile/releases/tag/v24.21.0-0>.
  Its complete Node.js and polywasm notices are preserved in
  `Vendor/MobileNodeRuntime/LICENSE.node.txt` and copied into the App by
  `scripts/prepare_mobile_gateway.sh`. The public Node-API headers keep the
  same license; the binary download is pinned by SHA-256 in the local package.
- **MPVKit / mpv / FFmpeg** — macOS uses the LGPL product of MPVKit 1.0.0,
  including mpv 0.41.0 and FFmpeg n8.1.2. Package sources and component build
  scripts: <https://github.com/mpvkit/MPVKit/tree/1.0.0>. License notices and
  rebuilding instructions are bundled in `tvbox/Resources/Licenses/`.
  The modified CoreAudio driver and required original headers are included in
  `Vendor/MPVCoreAudio/`, with upstream provenance and LGPL license notices;
  see its README before upgrading or replacing MPVKit.

This file is informational and does not replace the complete license texts
shipped by those projects.
