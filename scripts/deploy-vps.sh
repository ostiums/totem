#!/usr/bin/env bash
# Build only committed files locally; deploy immutable releases without copying credentials.
set -euo pipefail

usage() {
  cat <<'HELP'
Usage: scripts/deploy-vps.sh --ref COMMIT --host SSH_TARGET [--source CHECKOUT]
  --source PATH     Local checkout (default: script checkout; dirty files excluded)
  --ref REF         Local commit or fetched ref to deploy (required)
  --host TARGET     SSH alias/user@host; alternatively set TOTEM_VPS
  --health-url URL  Loopback health URL (default http://127.0.0.1:3000/health)
  --help            Show this help

Requires local Node >=24, npm, Git, tar and SSH. The remote SSH user needs root
or passwordless sudo. Target: Debian, totem.service (User=totem), /opt/node/bin,
with the existing /opt/totem/.env and /opt/totem/.config/totem/tokens.json.
No credentials leave the VPS. No nginx configuration is changed.

Example: scripts/deploy-vps.sh --source /path/to/totem --ref origin/main --host my-vps
Fetch the desired ref in the source checkout first. This command never fetches.
HELP
}
source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ref= host=${TOTEM_VPS:-} health=http://127.0.0.1:3000/health
while (($#)); do
  case $1 in
    --help|-h) usage; exit 0 ;;
    --source|--ref|--host|--health-url)
      (($# >= 2)) || { echo "Missing value for $1" >&2; exit 2; }
      case $1 in
        --source) source_dir=$2 ;; --ref) ref=$2 ;; --host) host=$2 ;; --health-url) health=$2 ;;
      esac
      shift 2 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done
[[ -n $source_dir && -n $ref && -n $host ]] || { usage >&2; exit 2; }
[[ $host =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.@:-]*$ ]] || { echo 'Invalid SSH target' >&2; exit 2; }
[[ $health =~ ^http://(127\.0\.0\.1|localhost):[0-9]+/health$ ]] || { echo 'Use a loopback http://HOST:PORT/health URL' >&2; exit 2; }
node -e 'if (+process.versions.node.split(".")[0] < 24) process.exit(1)' || { echo 'Node >=24 required' >&2; exit 2; }
commit=$(git -C "$source_dir" rev-parse --verify --end-of-options "$ref^{commit}")
build=$(mktemp -d "${TMPDIR:-/tmp}/totem-deploy.XXXXXXXX")
trap 'rm -rf "$build"' EXIT
mkdir "$build/source" "$build/runtime"
git -C "$source_dir" archive "$commit" | tar -xf - -C "$build/source"
(
  cd "$build/source"
  npm ci --include=dev --cache "$build/npm-cache"
  rm -rf dist
  ./node_modules/.bin/tsc
  cp -R dist package.json package-lock.json "$build/runtime/"
  if [[ -d assets ]]; then cp -R assets "$build/runtime/"; fi
  if [[ -f LICENSE ]]; then cp LICENSE "$build/runtime/"; fi
)
# A reusable release must still contain the exact committed runtime bytes.
node --input-type=module - "$build/runtime" > "$build/runtime/SHA256SUMS" <<'JS'
import { readdirSync, readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";
const root = process.argv[2];
function walk(dir = "") {
  for (const entry of readdirSync(join(root, dir), { withFileTypes: true }).sort((a, b) => a.name < b.name ? -1 : 1)) {
    const path = dir ? `${dir}/${entry.name}` : entry.name;
    if (path === "SHA256SUMS") continue;
    if (entry.isDirectory()) walk(path);
    else if (entry.isFile()) console.log(`${createHash("sha256").update(readFileSync(join(root, path))).digest("hex")}  ${path}`);
    else throw new Error(`Unexpected runtime entry: ${path}`);
  }
}
walk();
JS
cat > "$build/deploy.sh" <<'REMOTE'
#!/usr/bin/env bash
set -euo pipefail
upload=$1 build_id=$2 health_url=$3
[[ $(id -u) == 0 ]] || { echo 'Root or passwordless sudo required' >&2; exit 1; }
exec 9>/run/lock/totem-deploy.lock
flock -n 9 || { echo 'Another deployment is running' >&2; exit 1; }
export PATH=/opt/node/bin:/usr/sbin:/usr/bin:/sbin:/bin
state=/opt/totem releases=/opt/totem-releases
release=$releases/$build_id
dropin=/etc/systemd/system/totem.service.d/zz-totem-release.conf
stage= backup= switched=0 created=0

# Parse the response rather than matching a header from a different build.
probe() {
  /opt/node/bin/node --input-type=module - "$health_url" "${1:-}" <<'JS'
const [url, expected] = process.argv.slice(2);
try {
  const r = await fetch(url, { signal: AbortSignal.timeout(2000) });
  const body = await r.json();
  if (!r.ok || body.status !== "ok" || (expected && body.build !== expected) ||
      (body.build !== undefined && typeof body.build !== "string")) process.exit(1);
  console.log(body.build ?? "");
} catch { process.exit(1); }
JS
}
credentials_owned() {
  local pid
  pid=$(systemctl show -p MainPID --value totem.service)
  [[ $pid =~ ^[1-9][0-9]*$ ]] || return 1
  /opt/node/bin/node --input-type=module - "$state/.config/totem/tokens.json.lock" "$pid" <<'JS'
import { readFileSync } from "node:fs";
import { hostname } from "node:os";
try {
  const [path, pid] = process.argv.slice(2);
  const lock = JSON.parse(readFileSync(path, "utf8"));
  if (lock.pid !== Number(pid) || lock.host !== hostname()) process.exit(1);
  process.kill(Number(pid), 0);
} catch { process.exit(1); }
JS
}
running_from() {
  local pid
  pid=$(systemctl show -p MainPID --value totem.service)
  [[ $pid =~ ^[1-9][0-9]*$ ]] && [[ $(readlink -e "/proc/$pid/cwd") == "$1" ]]
}
wait_healthy() {
  local attempt
  for attempt in {1..30}; do
    if systemctl is-active --quiet totem.service && running_from "$2" && credentials_owned && probe "$1" >/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}
finish() {
  local status=$?
  trap - EXIT
  trap '' INT TERM HUP PIPE
  set +e
  if ((status != 0 && switched)); then
    echo 'Deployment failed; restoring the previous systemd configuration.' >&2
    if [[ -f $backup/previous.conf ]]; then
      cp -p "$backup/previous.conf" "$dropin.restore" && mv -f "$dropin.restore" "$dropin"
    else
      rm -f "$dropin"
    fi
    if (( $? == 0 )) && systemctl daemon-reload && systemctl reset-failed totem.service && systemctl restart totem.service && wait_healthy "$old_build" "$old_directory"; then
      echo "Rollback verified (${old_build:-legacy health})." >&2
      if ((created)) && [[ $release != "$old_directory" ]]; then
        quarantine=$releases/.failed-$build_id-${backup##*/}
        mv "$release" "$quarantine" && echo "Failed release quarantined: $quarantine" >&2
      fi
    else
      echo "ROLLBACK FAILED. Previous config: $backup; release retained: $release" >&2
    fi
  fi
  if [[ -n $stage ]]; then rm -rf "$stage"; fi
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 141' PIPE
[[ $(systemctl show -p User --value totem.service) == totem ]] || { echo 'Expected User=totem' >&2; exit 1; }
[[ -f $state/.env && -f $state/.config/totem/tokens.json ]] || { echo 'Existing server configuration/login required' >&2; exit 1; }
systemctl is-active --quiet totem.service
command=$(systemctl show -p ExecStart --value totem.service)
expected='^\{[[:space:]]*path=/opt/node/bin/node[[:space:]]*;[[:space:]]*argv\[\]=/opt/node/bin/node[[:space:]]+(--max-old-space-size=[1-9][0-9]*[[:space:]]+)?dist/server\.js[[:space:]]*;'
[[ $command =~ $expected ]] || { echo 'Expected /opt/node/bin/node [--max-old-space-size=N] dist/server.js; unit left unchanged' >&2; exit 1; }
old_directory=$(systemctl show -p WorkingDirectory --value totem.service)
running_from "$old_directory" || { echo 'Running process does not match the service working directory' >&2; exit 1; }
credentials_owned || { echo 'Standard token file is not owned by the active service; configuration left unchanged' >&2; exit 1; }
old_build=$(probe)
install -d -m 755 "$releases"
if [[ -e $release ]]; then
  [[ -f $release/.totem-commit && $(cat "$release/.totem-commit") == "$build_id" ]]
  cmp -s "$upload/runtime/SHA256SUMS" "$release/SHA256SUMS"
  (cd "$release" && sha256sum --check --quiet SHA256SUMS)
else
  stage=$(mktemp -d "$releases/.stage-$build_id.XXXXXXXX")
  cp -R "$upload/runtime/." "$stage/"
  chown -R totem:totem "$stage"
  runuser -u totem -- env npm_config_cache="$stage/.npm-cache" /opt/node/bin/npm ci --prefix "$stage" --omit=dev --ignore-scripts --no-audit --no-fund
  rm -rf "$stage/.npm-cache"
  # State stays at its original path; rotated WHOOP tokens are never copied.
  ln -s "$state/.env" "$stage/.env"
  ln -s "$state/.config" "$stage/.config"
  printf '%s\n' "$build_id" > "$stage/.totem-commit"
  chown -hR root:root "$stage"
  chmod -R a+rX,u+w,go-w "$stage"
  (cd "$stage" && sha256sum --check --quiet SHA256SUMS)
  mv "$stage" "$release"
  stage=
  created=1
fi
if [[ $old_build == "$build_id" && $old_directory == "$release" ]]; then
  running_from "$release" && credentials_owned || { echo 'Active release or credential owner changed; service left running' >&2; exit 1; }
  echo "Already healthy: $build_id (service left running)."
  exit 0
fi
credentials_owned || { echo 'Credential owner changed; service left running' >&2; exit 1; }
install -d -m 755 "$(dirname "$dropin")"
[[ ! -L $dropin ]] || { echo 'Refusing a symlinked deployment drop-in' >&2; exit 1; }
install -d -m 700 /var/lib/totem-deploy
backup=$(mktemp -d /var/lib/totem-deploy/rollback-XXXXXXXX)
if [[ -f $dropin ]]; then cp -p "$dropin" "$backup/previous.conf"; fi
printf '%s\n' "$old_build" > "$backup/previous-build"
cat > "$backup/next.conf" <<CONF
[Service]
WorkingDirectory=$release
Environment=TOTEM_BUILD_ID=$build_id
Environment=TOTEM_TOKEN_FILE=$state/.config/totem/tokens.json
CONF
install -m 644 "$backup/next.conf" "$dropin.next"
switched=1
mv -f "$dropin.next" "$dropin"
systemctl daemon-reload
systemctl restart totem.service
wait_healthy "$build_id" "$release"
echo "Deployed $build_id; rollback configuration: $backup"
REMOTE
# One SSH transfer; the unique upload is removed even if activation fails.
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$build/payload.tar.gz" -C "$build" deploy.sh runtime
printf 'Deploying commit %s to %s\n' "$commit" "$host"
ssh -- "$host" "set -eu; upload=\$(mktemp -d /tmp/totem-upload.XXXXXXXX); trap 'rm -rf \"\$upload\"' EXIT; tar -xzf - -C \"\$upload\"; if [ \"\$(id -u)\" = 0 ]; then bash \"\$upload/deploy.sh\" \"\$upload\" '$commit' '$health' </dev/null; else sudo -n bash \"\$upload/deploy.sh\" \"\$upload\" '$commit' '$health' </dev/null; fi" < "$build/payload.tar.gz"
