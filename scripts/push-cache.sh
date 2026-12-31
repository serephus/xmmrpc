#!/usr/bin/env bash
# Build the given flake outputs, sign them, and push only the store paths that
# aren't already available from cache.nixos.org to the R2 binary cache.
#
# Environment:
#   R2_BUCKET                  bucket behind https://cache.sereph.us
#   R2_ENDPOINT                https://<account-id>.r2.cloudflarestorage.com
#   AWS_ACCESS_KEY_ID          R2 API token access key
#   AWS_SECRET_ACCESS_KEY      R2 API token secret key
#   NIX_CACHE_SIGNING_KEY_FILE signing key (default: ~/.config/nix/nyx-cache-1.key)
set -euo pipefail

if [[ $# -eq 0 ]]; then
  echo "usage: $0 <flake-output>..." >&2
  exit 2
fi

: "${R2_BUCKET:?R2_BUCKET is required}"
: "${R2_ENDPOINT:?R2_ENDPOINT is required}"
: "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID is required}"
: "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY is required}"

key_file="${NIX_CACHE_SIGNING_KEY_FILE:-$HOME/.config/nix/nyx-cache-1.key}"
if [[ ! -f "$key_file" ]]; then
  echo "signing key not found at $key_file" >&2
  exit 1
fi

umask 077
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
store_cache="$work/cache"
upload="$work/upload"
mkdir -p "$store_cache" "$upload"

echo "==> Building $*"
mapfile -t outputs < <(nix build --no-link --print-out-paths -- "$@")
if [[ ${#outputs[@]} -eq 0 ]]; then
  echo "warning: no outputs built" >&2
  exit 0
fi

echo "==> Signing ${#outputs[@]} outputs"
nix store sign --key-file "$key_file" --recursive "${outputs[@]}"

echo "==> Writing local binary cache"
nix copy --no-check-sigs --to "file://$store_cache" "${outputs[@]}"

echo "==> Filtering store paths already on cache.nixos.org"
mapfile -t closure < <(nix path-info --recursive "${outputs[@]}" | sort -u)

is_upstream() {
  local path="$1" base hash
  base=${path##*/}
  hash=${base%%-*}
  curl -fsSIL --max-time 15 --retry 3 --retry-delay 1 \
    "https://cache.nixos.org/$hash.narinfo" >/dev/null 2>&1
}
export -f is_upstream

mapfile -t missing < <(
  printf '%s\n' "${closure[@]}" |
    xargs -r -P 16 -n 1 bash -c 'if ! is_upstream "$1"; then printf "%s\n" "$1"; fi' _
)

cp "$store_cache/nix-cache-info" "$upload/"

for path in "${missing[@]}"; do
  base=${path##*/}
  hash=${base%%-*}
  narinfo="$store_cache/$hash.narinfo"
  if [[ ! -f "$narinfo" ]]; then
    echo "error: missing narinfo for $path" >&2
    exit 1
  fi
  cp "$narinfo" "$upload/$hash.narinfo"
  url=$(sed -n 's/^URL: //p' "$narinfo")
  if [[ -z "$url" ]]; then
    echo "error: no URL in narinfo for $path" >&2
    exit 1
  fi
  mkdir -p "$upload/$(dirname "$url")"
  cp "$store_cache/$url" "$upload/$url"
done

echo "==> Uploading ${#missing[@]} new paths to r2:$R2_BUCKET"
cat > "$work/rclone.conf" <<EOF
[r2]
type = s3
provider = Cloudflare
access_key_id = $AWS_ACCESS_KEY_ID
secret_access_key = $AWS_SECRET_ACCESS_KEY
endpoint = $R2_ENDPOINT
region = auto
EOF

rclone --config "$work/rclone.conf" copy "$upload" "r2:$R2_BUCKET"
