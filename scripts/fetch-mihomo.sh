#!/bin/zsh
# Downloads the pinned mihomo core into vendor/ and checks it against GitHub's published digest.
set -euo pipefail
cd "${0:A:h}/.."
v=v1.19.34; sha=1a7a20eca63fbbaec90137717465bfde488d0db2a3a79b8fadebf9b2545b6e4c
mkdir -p vendor
curl -fsSL -o vendor/mihomo.gz "https://github.com/MetaCubeX/mihomo/releases/download/$v/mihomo-darwin-arm64-$v.gz"
echo "$sha  vendor/mihomo.gz" | shasum -a 256 -c -
gunzip -f vendor/mihomo.gz && chmod +x vendor/mihomo && vendor/mihomo -v
