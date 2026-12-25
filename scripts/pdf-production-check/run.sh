#!/usr/bin/env bash
# Render the real documents with production's PDF engine: the puppeteer-core version in
# package-lock.json and the Chromium pack pinned in api/_lib/pdf.ts, on Amazon Linux 2023
# (AWS's Lambda Node image, the base of Vercel's runtime), as x64. Local Chrome uses the
# operating system's fonts and versions and cannot stand in for it.
#
#   scripts/pdf-production-check/run.sh
#   PDF_CHECK_ARCH=arm64 scripts/pdf-production-check/run.sh    quick loop on an ARM laptop: the
#       same release built for arm64, not emulated. The last run before a push is x64.
#
# Needs Docker. Writes PDFs and screenshots of the statements to
# scripts/pdf-production-check/out/ (gitignored); look at the screenshots, a passing run
# only proves the engine renders, not that every name is legible. The pack is downloaded once to
# scripts/pdf-production-check/pack/ (gitignored). Everything is copied into the container before
# it runs: on a busy Windows laptop, loading modules over the shared folder took minutes.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HERE="$ROOT/scripts/pdf-production-check"
PUPPETEER=$(cd "$ROOT/apps/web" && node -p "require('puppeteer-core/package.json').version")
CHROMIUM=$(grep -oE "CHROMIUM_VERSION = '[0-9.]+'" "$ROOT/apps/web/api/_lib/pdf.ts" | grep -oE "[0-9.]+")
ARCH="${PDF_CHECK_ARCH:-x64}"
case "$ARCH" in x64) PLATFORM=linux/amd64 ;; arm64) PLATFORM=linux/arm64 ;; *) echo "PDF_CHECK_ARCH: x64 or arm64" >&2; exit 2 ;; esac
PACK="$HERE/pack/$CHROMIUM-$ARCH"
if [ ! -d "$PACK" ]; then
  echo "── Chromium $CHROMIUM pack ($ARCH), once"
  mkdir -p "$HERE/pack"; rm -rf "$PACK.part"; mkdir "$PACK.part"
  curl -fsSL "https://github.com/Sparticuz/chromium/releases/download/v$CHROMIUM/chromium-v$CHROMIUM-pack.$ARCH.tar" | tar -x -C "$PACK.part"
  mv "$PACK.part" "$PACK"
fi
rm -rf "$HERE/html" "$HERE/out" && mkdir -p "$HERE/html"

echo "── documents → HTML (stress names, invented)"
(cd "$ROOT/apps/web" && PDF_HTML_OUT="$HERE/html" npx vitest run test/pdf-html-export.test.ts >/dev/null)

echo "── puppeteer-core $PUPPETEER + Chromium $CHROMIUM on Amazon Linux 2023 ($ARCH)"
cat > "$HERE/html/../package.json" <<JSON
{ "type": "module", "private": true, "dependencies": { "puppeteer-core": "$PUPPETEER", "@sparticuz/chromium-min": "$CHROMIUM" } }
JSON
MSYS_NO_PATHCONV=1 docker run --rm --platform "$PLATFORM" --entrypoint /bin/sh \
  -e AWS_LAMBDA_JS_RUNTIME=nodejs22.x -e HOME=/tmp -e CHROMIUM_PACK=/tmp/pack \
  -v "$HERE:/work" public.ecr.aws/lambda/nodejs:22 \
  -c "mkdir /tmp/run && cd /tmp/run && cp /work/render.mjs /work/package.json . && cp -r /work/pack/$CHROMIUM-$ARCH /tmp/pack && npm install --silent --no-audit --no-fund >/dev/null 2>&1 && node render.mjs"
rm -f "$HERE/package.json"
