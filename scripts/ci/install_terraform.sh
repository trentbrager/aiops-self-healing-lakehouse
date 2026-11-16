#!/usr/bin/env bash
# Install a pinned Terraform version in CodeBuild and verify its checksum.
set -euo pipefail

VERSION="${1:?usage: install_terraform.sh <version>}"
ARCH="linux_amd64"
BASE="https://releases.hashicorp.com/terraform/${VERSION}"
WORKDIR="$(mktemp -d)"
cd "${WORKDIR}"

curl -sSfLO "${BASE}/terraform_${VERSION}_${ARCH}.zip"
curl -sSfLO "${BASE}/terraform_${VERSION}_SHA256SUMS"
grep "terraform_${VERSION}_${ARCH}.zip" "terraform_${VERSION}_SHA256SUMS" | sha256sum --check --strict
unzip -q "terraform_${VERSION}_${ARCH}.zip"
install -m 0755 terraform /usr/local/bin/terraform
terraform version
