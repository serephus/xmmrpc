#!/usr/bin/env bash
# Build the given flake outputs, sign them, and push only the store paths that
# aren't already available from cache.nixos.org to the R2 binary cache.
#
# Besides the final outputs' runtime closures, this also pushes the build-time
# outputs that make crate2nix projects avoid rebuilding:
#   - the generatedCargoNix *_crate2nix IFD outputs
#   - the crate2nix generated crate derivations (rust_* outputs)
# The Rust toolchain itself (rustc/cargo/rust-std/...) is deliberately not
# uploaded; those fixed-output toolchains are fetched independently of the
# cache.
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
build_log="$work/build.log"
outputs_file="$work/outputs"
mkdir -p "$store_cache" "$upload"

echo "==> Building $*"
if ! nix build --no-link --print-out-paths -- "$@" >"$outputs_file" 2>"$build_log"; then
  cat "$build_log" >&2
  exit 1
fi
cat "$build_log" >&2
mapfile -t outputs < "$outputs_file"
if [[ ${#outputs[@]} -eq 0 ]]; then
  echo "warning: no outputs built" >&2
  exit 0
fi

declare -A seen=()
paths=()
add_path() {
  local p="$1"
  [[ -n "$p" && -e "$p" ]] || return 0
  if [[ -z "${seen[$p]:-}" ]]; then
    seen[$p]=1
    paths+=("$p")
  fi
}

# Collect crate2nix crate build outputs and crate names from each output's
# build-time derivation closure. This includes the rust_* buildRustCrate
# derivations, but never the Rust toolchain (rustc/cargo/rust-std/rust-default
# use a different naming scheme and are not matched).
declare -A crate_names=()
echo "==> Collecting build-time crate derivatives"
for out in "${outputs[@]}"; do
  add_path "$out"
  drv=$(nix-store -q --deriver "$out" 2>/dev/null || true)
  [[ -n "$drv" ]] || continue
  while IFS= read -r d; do
    [[ "$d" == *-rust_*.drv ]] || continue
    crate_name=$(grep -oE '\("CARGO_CRATE_NAME","[^"]+"\)' "$d" 2>/dev/null |
      head -n 1 | sed -E 's/.*,"([^"]+)"\)/\1/' || true)
    if [[ -n "$crate_name" ]]; then
      crate_names["${crate_name//-/_}"]=1
    fi
    while IFS= read -r p; do
      add_path "$p"
    done < <(nix-store -q --outputs "$d" 2>/dev/null || true)
  done < <(nix-store -q --requisites "$drv" 2>/dev/null | grep -E -- '-rust_[^/]+\.drv$' || true)
done

# Collect generatedCargoNix IFD outputs. These are not part of the final
# derivation graph, so find them either from the build log (if they were built
# just now) or by matching an existing *-crate2nix in the store against the
# crate names we just collected.
echo "==> Collecting crate2nix IFD outputs"
while IFS= read -r ifd_drv; do
  while IFS= read -r p; do
    add_path "$p"
  done < <(nix-store -q --outputs "$ifd_drv" 2>/dev/null || true)
done < <(grep -oE "/nix/store/[a-z0-9]{32}-[^']*-crate2nix\.drv" "$build_log" | sort -u || true)

if [[ ${#crate_names[@]} -gt 0 ]]; then
  while IFS= read -r ifd; do
    [[ -d "$ifd/crate" ]] || continue
    matched=0
    while IFS= read -r manifest; do
      name=$(sed -nE 's/^[[:space:]]*name[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$manifest" | head -n 1)
      [[ -n "$name" ]] || continue
      if [[ -n "${crate_names[${name//-/_}]:-}" ]]; then
        matched=1
        break
      fi
    done < <(find "$ifd/crate" -name Cargo.toml -type f 2>/dev/null || true)
    if [[ "$matched" -eq 1 ]]; then
      add_path "$ifd"
    fi
  done < <(nix path-info --all 2>/dev/null | grep -E -- '-crate2nix$' || true)
fi

echo "==> Collected ${#paths[@]} outputs (final outputs + crate/IFD build deps)"

echo "==> Signing ${#paths[@]} paths"
nix store sign --key-file "$key_file" --recursive "${paths[@]}"

echo "==> Writing local binary cache"
nix copy --no-check-sigs --to "file://$store_cache" "${paths[@]}"

echo "==> Filtering store paths already on cache.nixos.org"
mapfile -t closure < <(nix path-info --recursive "${paths[@]}" | sort -u)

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
