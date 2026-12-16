#!/usr/bin/env bash
set -euo pipefail

# Prevent MSYS2/Git Bash on Windows from rewriting POSIX paths like /openmrs/spa in env vars.
export MSYS2_ENV_CONV_EXCL="${MSYS2_ENV_CONV_EXCL:-SPA_PATH;API_URL;IMPORTMAP_URL;SPA_CONFIG_URLS}"

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
STARTUP_SRC="$REPO_ROOT/frontend/startup.sh"
VERIFY_SCRIPT="$REPO_ROOT/tests/e2e/verify-manifest.sh"

tmp_dir="$(mktemp -d)"
server_pid=""
server_port=""
proxy_pid=""
cleanup() {
  for pid in "$proxy_pid" "$server_pid"; do
    if [ -n "$pid" ]; then
      kill "$pid" >/dev/null 2>&1 || true
      wait "$pid" >/dev/null 2>&1 || true
    fi
  done
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

startup_lf="$tmp_dir/startup.sh"
tr -d '\015' < "$STARTUP_SRC" > "$startup_lf"
chmod +x "$startup_lf"

verify_lf="$tmp_dir/verify-manifest.sh"
tr -d '\015' < "$VERIFY_SCRIPT" > "$verify_lf"
chmod +x "$verify_lf"

shim_bin="$tmp_dir/bin"
mkdir -p "$shim_bin"

cat > "$shim_bin/nginx" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$shim_bin/nginx"

if ! command -v sponge >/dev/null 2>&1; then
  cat > "$shim_bin/sponge" <<'EOF'
#!/bin/sh
set -e
target="$1"
tmp="${target}.sponge.$$"
cat > "$tmp"
mv "$tmp" "$target"
EOF
  chmod +x "$shim_bin/sponge"
fi

compress_br() {
  local src="$1"
  local dest="$2"
  if command -v brotli >/dev/null 2>&1; then
    brotli -c "$src" > "$dest"
    return
  fi
  local node_src="$src"
  local node_dest="$dest"
  if command -v cygpath >/dev/null 2>&1; then
    node_src="$(cygpath -m "$src")"
    node_dest="$(cygpath -m "$dest")"
  fi
  MSYS2_ARG_CONV_EXCL="*" node -e 'const fs = require("fs"), zlib = require("zlib"); fs.writeFileSync(process.argv[2], zlib.brotliCompressSync(fs.readFileSync(process.argv[1])));' "$node_src" "$node_dest"
}

seed_fixtures() {
  local html_dir="$1"
  rm -rf "$html_dir"
  mkdir -p "$html_dir"

  cat > "$html_dir/index.html" <<'EOF'
<!doctype html>
<html>
<head>
  <link rel="manifest" href="$SPA_PATH/manifest.abc123.json">
  <script>
    initializeSpa({
      apiUrl: "$API_URL",
      spaPath: "$SPA_PATH",
      configUrls: ["$SPA_CONFIG_URLS"],
      defaultLocale: "$SPA_DEFAULT_LOCALE",
      importmapUrl: "$SPA_PATH/importmap.json"
    });
  </script>
</head>
</html>
EOF

  cat > "$html_dir/service-worker.js" <<'EOF'
const MANIFEST_PATH = "$SPA_PATH/importmap.json";
const API_BASE = "$API_URL";
EOF

  cat > "$html_dir/manifest.abc123.json" <<'EOF'
{
  "icons": [
    {
      "src": "$SPA_PATH/icon_144x144.deadbeef.png",
      "sizes": "144x144",
      "type": "image/png"
    }
  ],
  "name": "OpenMRS",
  "start_url": "."
}
EOF

  printf 'PNG' > "$html_dir/icon_144x144.deadbeef.png"

  for f in "$html_dir/index.html" "$html_dir/service-worker.js" "$html_dir/manifest.abc123.json"; do
    gzip -c "$f" > "${f}.gz"
    compress_br "$f" "${f}.br"
  done
}

start_nginx_sim() {
  local html_dir="$1"
  local spa_mount="$2"
  local port_file="$tmp_dir/server.port"
  local node_html_dir="$html_dir"
  local node_port_file="$port_file"
  if command -v cygpath >/dev/null 2>&1; then
    node_html_dir="$(cygpath -m "$html_dir")"
    node_port_file="$(cygpath -m "$port_file")"
  fi
  rm -f "$port_file"

  MSYS2_ARG_CONV_EXCL="*" node - "$node_html_dir" "$spa_mount" "$node_port_file" > "$tmp_dir/server.log" 2>&1 <<'EOF' &
const http = require("http");
const fs = require("fs");
const path = require("path");

const htmlDir = process.argv[2];
const spaMount = process.argv[3];
const portFile = process.argv[4];

function acceptEncodings(header) {
  const value = String(header || "");
  return {
    br: /\bbr\b(?!\s*;\s*q=0(\.0+)?(\s*[,;]|\s*$))/i.test(value),
    gzip: /\bgzip\b(?!\s*;\s*q=0(\.0+)?(\s*[,;]|\s*$))/i.test(value),
  };
}

const server = http.createServer((req, res) => {
  let reqPath = (req.url || "/").split("?")[0];
  if (spaMount && reqPath.startsWith(spaMount)) {
    reqPath = reqPath.slice(spaMount.length) || "/";
  }
  if (reqPath === "/") {
    reqPath = "/index.html";
  }

  const cleanPath = path.normalize(reqPath).replace(/^(\.\.[/\\])+/, "");
  const plainFile = path.join(htmlDir, cleanPath);

  if (cleanPath.endsWith(".json")) {
    const enc = acceptEncodings(req.headers["accept-encoding"]);
    if (enc.br && fs.existsSync(plainFile + ".br")) {
      res.writeHead(200, { "Content-Type": "application/json", "Content-Encoding": "br" });
      fs.createReadStream(plainFile + ".br").pipe(res);
      return;
    }
    if (enc.gzip && fs.existsSync(plainFile + ".gz")) {
      res.writeHead(200, { "Content-Type": "application/json", "Content-Encoding": "gzip" });
      fs.createReadStream(plainFile + ".gz").pipe(res);
      return;
    }
  }

  if (fs.existsSync(plainFile) && fs.statSync(plainFile).isFile()) {
    res.writeHead(200);
    fs.createReadStream(plainFile).pipe(res);
    return;
  }
  res.writeHead(404);
  res.end("Not found");
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portFile, String(server.address().port));
});
EOF
  server_pid=$!

  local retries=0
  while [ ! -s "$port_file" ]; do
    retries=$((retries + 1))
    if [ "$retries" -gt 50 ]; then
      echo "ERROR: Local test HTTP server failed to start" >&2
      cat "$tmp_dir/server.log" >&2 || true
      exit 1
    fi
    sleep 0.1
  done
  server_port="$(cat "$port_file")"
}

stop_server() {
  if [ -n "$server_pid" ]; then
    kill "$server_pid" >/dev/null 2>&1 || true
    wait "$server_pid" >/dev/null 2>&1 || true
    server_pid=""
    server_port=""
  fi
}

echo "=== Case 0: Negative control verifies verify-manifest.sh catches stale .gz/.br ==="
case0_dir="$tmp_dir/case0"
seed_fixtures "$case0_dir"
SPA_PATH="/openmrs/spa" API_URL="/openmrs" envsubst '${SPA_PATH} ${API_URL}' < "$case0_dir/index.html" > "$case0_dir/index.tmp"
mv "$case0_dir/index.tmp" "$case0_dir/index.html"
SPA_PATH="/openmrs/spa" API_URL="/openmrs" envsubst '${SPA_PATH} ${API_URL}' < "$case0_dir/manifest.abc123.json" > "$case0_dir/manifest.tmp"
mv "$case0_dir/manifest.tmp" "$case0_dir/manifest.abc123.json"

start_nginx_sim "$case0_dir" "/openmrs/spa"
port="$server_port"
if neg_out="$(bash "$verify_lf" "http://127.0.0.1:${port}/openmrs/spa" 2>&1)"; then
  echo "ERROR: Expected verify-manifest.sh to fail on stale precompressed manifests" >&2
  exit 1
fi
if ! printf '%s\n' "$neg_out" | grep -q 'Unsubstituted SPA_PATH placeholder found'; then
  echo "ERROR: Negative control failed for an unexpected reason:" >&2
  printf '%s\n' "$neg_out" >&2
  exit 1
fi
stop_server
echo "PASS: Negative control rejected stale .gz manifest."

# Also verify stale .br alone (with .gz removed) is caught via Accept-Encoding: br
rm -f "$case0_dir/manifest.abc123.json.gz"
start_nginx_sim "$case0_dir" "/openmrs/spa"
port="$server_port"
if neg_out="$(bash "$verify_lf" "http://127.0.0.1:${port}/openmrs/spa" 2>&1)"; then
  echo "ERROR: Expected verify-manifest.sh to fail on stale .br manifest" >&2
  exit 1
fi
if ! printf '%s\n' "$neg_out" | grep -q 'Accept-Encoding: br'; then
  echo "ERROR: Negative control failed for an unexpected reason on stale .br:" >&2
  printf '%s\n' "$neg_out" >&2
  exit 1
fi
stop_server
echo "PASS: Negative control rejected stale .br manifest."

echo "=== Case 1: With SPA_PATH, IMPORTMAP_URL, API_URL, and multiple manifests ==="
case1_dir="$tmp_dir/case1"
seed_fixtures "$case1_dir"
cp "$case1_dir/manifest.abc123.json" "$case1_dir/manifest.def456.json"
gzip -c "$case1_dir/manifest.def456.json" > "$case1_dir/manifest.def456.json.gz"
compress_br "$case1_dir/manifest.def456.json" "$case1_dir/manifest.def456.json.br"

PATH="$shim_bin:$PATH" \
  HTML_DIR="$case1_dir" \
  SPA_PATH="/openmrs/spa" \
  API_URL="/openmrs" \
  IMPORTMAP_URL="https://cdn.example.org/importmap.json" \
  SPA_CONFIG_URLS="/openmrs/spa/config.json" \
  SPA_DEFAULT_LOCALE="en" \
  sh "$startup_lf"

for f in index.html service-worker.js manifest.abc123.json manifest.def456.json; do
  if [ -e "${case1_dir}/${f}.gz" ] || [ -e "${case1_dir}/${f}.br" ]; then
    echo "ERROR: Stale precompressed sibling remains for $f" >&2
    exit 1
  fi
  if grep -Eq '\$\{?SPA_PATH\}?' "${case1_dir}/${f}"; then
    echo "ERROR: Unsubstituted SPA_PATH remains in $f" >&2
    exit 1
  fi
done
grep -q '"/openmrs/spa/icon_144x144.deadbeef.png"' "$case1_dir/manifest.abc123.json"
grep -q '/openmrs/spa/icon_144x144.deadbeef.png' "$case1_dir/manifest.def456.json"

start_nginx_sim "$case1_dir" "/openmrs/spa"
port="$server_port"
bash "$verify_lf" "http://127.0.0.1:${port}/openmrs/spa"
stop_server
echo "PASS: Case 1 passed."

echo "=== Case 2: Without SPA_PATH or IMPORTMAP_URL set ==="
case2_dir="$tmp_dir/case2"
seed_fixtures "$case2_dir"

(
  unset SPA_PATH IMPORTMAP_URL API_URL SPA_CONFIG_URLS SPA_DEFAULT_LOCALE
  PATH="$shim_bin:$PATH" HTML_DIR="$case2_dir" sh "$startup_lf"
)

for f in index.html service-worker.js manifest.abc123.json; do
  if [ -e "${case2_dir}/${f}.gz" ] || [ -e "${case2_dir}/${f}.br" ]; then
    echo "ERROR: Stale precompressed sibling remains for $f in unset mode" >&2
    exit 1
  fi
  if grep -Eq '\$\{?SPA_PATH\}?' "${case2_dir}/${f}"; then
    echo "ERROR: Unsubstituted SPA_PATH remains in $f in unset mode" >&2
    exit 1
  fi
done
grep -q '"/icon_144x144.deadbeef.png"' "$case2_dir/manifest.abc123.json"

start_nginx_sim "$case2_dir" ""
port="$server_port"
bash "$verify_lf" "http://127.0.0.1:${port}"
stop_server
echo "PASS: Case 2 passed."

echo "=== Case 3: Redirect from /openmrs/spa to /openmrs/spa/home ==="
start_nginx_sim "$case1_dir" "/openmrs/spa"
upstream_port="$server_port"
proxy_port_file="$tmp_dir/proxy.port"
rm -f "$proxy_port_file"
node -e '
const http = require("http");
const fs = require("fs");
const upstreamPort = Number(process.argv[1]);
const portFile = process.argv[2];

const server = http.createServer((req, res) => {
  const path = (req.url || "/").split("?")[0];
  if (path === "/openmrs/spa" || path === "/openmrs/spa/") {
    res.writeHead(302, { Location: "/openmrs/spa/home" });
    res.end();
    return;
  }
  const targetPath = path === "/openmrs/spa/home" ? "/openmrs/spa/" : req.url;
  const proxyReq = http.request(
    { hostname: "127.0.0.1", port: upstreamPort, path: targetPath, method: req.method, headers: req.headers },
    (proxyRes) => {
      res.writeHead(proxyRes.statusCode, proxyRes.headers);
      proxyRes.pipe(res);
    }
  );
  proxyReq.on("error", (err) => {
    res.writeHead(502);
    res.end(String(err));
  });
  req.pipe(proxyReq);
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portFile, String(server.address().port));
});
' "$upstream_port" "$proxy_port_file" >"$tmp_dir/proxy.log" 2>&1 &
proxy_pid=$!

proxy_retries=0
while [ ! -s "$proxy_port_file" ]; do
  proxy_retries=$((proxy_retries + 1))
  if [ "$proxy_retries" -gt 50 ]; then
    echo "ERROR: Local redirect proxy failed to start" >&2
    cat "$tmp_dir/proxy.log" >&2 || true
    exit 1
  fi
  sleep 0.1
done
proxy_port="$(cat "$proxy_port_file")"
bash "$verify_lf" "http://127.0.0.1:${proxy_port}/openmrs/spa"
kill "$proxy_pid" >/dev/null 2>&1 || true
wait "$proxy_pid" >/dev/null 2>&1 || true
proxy_pid=""
stop_server
echo "PASS: Case 3 passed."

echo "All startup and manifest verification checks passed!"
