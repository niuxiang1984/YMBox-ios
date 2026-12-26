# Third-party notices

TVBox-Swift uses third-party components that keep their own licenses:

- **AetherEngine / FFmpeg** — AetherEngine 7.86.0 (LGPL-3.0 with an
  App Store exception) is the playback kernel on this branch, replacing
  KSPlayer 2.3.4. FFmpeg is embedded as a dynamic framework. Source and
  license: <https://github.com/superuser404notfound/AetherEngine/tree/7.86.0>.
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

This file is informational and does not replace the complete license texts
shipped by those projects.
