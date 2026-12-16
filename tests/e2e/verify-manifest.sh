#!/usr/bin/env bash
set -euo pipefail

BASE_URL="${1:-http://localhost/openmrs/spa}"
BASE_URL="${BASE_URL%/}"
ORIGIN="$(printf '%s\n' "$BASE_URL" | sed -E 's#^(https?://[^/]+).*#\1#')"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

resolve_url() {
  local target="$1"
  case "$target" in
    http://*|https://*)
      printf '%s\n' "$target"
      ;;
    /*)
      printf '%s%s\n' "$ORIGIN" "$target"
      ;;
    *)
      printf '%s/%s\n' "$BASE_URL" "$target"
      ;;
  esac
}

fetch_decoded() {
  local url="$1"
  local encoding="$2"
  local out_file="$3"
  local hdr_file="$tmp_dir/headers"
  local raw_file="$tmp_dir/raw"

  curl -fsS --location --retry 3 --retry-delay 2 -D "$hdr_file" -o "$raw_file" -H "Accept-Encoding: $encoding" "$url"

  local content_encoding
  content_encoding="$(
    tr -d '\015' < "$hdr_file" | awk -F': *' '
      /^HTTP\// { enc="" }
      tolower($1) == "content-encoding" { enc = tolower($2) }
      END { print enc }
    '
  )"

  case "$content_encoding" in
    "")
      cp "$raw_file" "$out_file"
      ;;
    gzip)
      gzip -dc "$raw_file" > "$out_file"
      ;;
    br)
      if command -v brotli >/dev/null 2>&1; then
        brotli -dc "$raw_file" > "$out_file"
      elif command -v node >/dev/null 2>&1; then
        node -e 'const fs = require("fs"), zlib = require("zlib"); process.stdout.write(zlib.brotliDecompressSync(fs.readFileSync(process.argv[1])));' "$raw_file" > "$out_file"
      else
        curl -fsS --location --compressed --retry 3 --retry-delay 2 -H "Accept-Encoding: br" -o "$out_file" "$url"
      fi
      ;;
    *)
      echo "ERROR: Unexpected Content-Encoding '$content_encoding' for $url" >&2
      return 1
      ;;
  esac
}

extract_manifest_href() {
  local html_file="$1"
  local link_tag
  link_tag="$(tr '\n' ' ' < "$html_file" | grep -oiE '<link[^>]*rel=["'\'']manifest["'\''][^>]*>' | head -n 1 || true)"
  if [ -z "$link_tag" ]; then
    return 0
  fi
  printf '%s\n' "$link_tag" | sed -nE 's/.*href=["'\'']([^"'\'']+)["'\''].*/\1/p'
}

extract_icon_srcs() {
  local manifest_file="$1"
  if command -v python3 >/dev/null 2>&1 && python3 -c "import json" >/dev/null 2>&1; then
    python3 -c 'import json, sys; data = json.load(open(sys.argv[1], encoding="utf-8")); [print(i["src"]) for i in data.get("icons", []) if isinstance(i, dict) and i.get("src")]' "$manifest_file"
  elif command -v node >/dev/null 2>&1; then
    node -e 'const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); for (const i of d.icons || []) if (i && i.src) console.log(i.src);' "$manifest_file"
  else
    grep -oE '"src"[[:space:]]*:[[:space:]]*"[^"]+"' "$manifest_file" | sed -E 's/.*"([^"]+)"$/\1/'
  fi
}

fetch_decoded "${BASE_URL}/" "identity" "$tmp_dir/index.html"
if grep -Eq '\$\{?SPA_PATH\}?' "$tmp_dir/index.html"; then
  echo "ERROR: Unsubstituted SPA_PATH placeholder found in ${BASE_URL}/" >&2
  exit 1
fi

manifest_href="$(extract_manifest_href "$tmp_dir/index.html")"
if [ -z "$manifest_href" ]; then
  echo "ERROR: Could not find <link rel=\"manifest\"> in ${BASE_URL}/" >&2
  exit 1
fi

manifest_url="$(resolve_url "$manifest_href")"
echo "Verifying manifest at $manifest_url"

icon_srcs=""
for enc in "identity" "gzip" "br"; do
  manifest_file="$tmp_dir/manifest.${enc}.json"
  fetch_decoded "$manifest_url" "$enc" "$manifest_file"

  if grep -Eq '\$\{?SPA_PATH\}?' "$manifest_file"; then
    echo "ERROR: Unsubstituted SPA_PATH placeholder found in $manifest_url (Accept-Encoding: $enc)" >&2
    exit 1
  fi

  if [ -z "$icon_srcs" ]; then
    icon_srcs="$(extract_icon_srcs "$manifest_file")"
  fi
done

if [ -z "$icon_srcs" ]; then
  echo "ERROR: No icon sources found in $manifest_url" >&2
  exit 1
fi

while IFS= read -r src; do
  [ -z "$src" ] && continue
  icon_url="$(resolve_url "$src")"
  status="$(curl -sS -o /dev/null -w '%{http_code}' "$icon_url")"
  if [ "$status" != "200" ]; then
    echo "ERROR: Manifest icon $icon_url returned HTTP $status (expected 200)" >&2
    exit 1
  fi
  echo "OK: $icon_url -> HTTP $status"
done <<EOF
$icon_srcs
EOF

echo "Manifest and icons verified successfully across identity, gzip, and br encodings."
