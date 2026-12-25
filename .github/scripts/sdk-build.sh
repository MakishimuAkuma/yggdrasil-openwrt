#!/usr/bin/env bash
# Build OpenWrt packages inside the official SDK container.
#
# Replaces the openwrt/gh-action-sdk action, which is unsafe on self-hosted
# runners that share one Docker daemon:
#   * it tags every image "sdk", so parallel jobs swap images with each other
#     and publish packages built for the wrong architecture;
#   * its Docker setup steps print host details (hostname, kernel, memory).
#
# The full build log stays in a temporary file. Only build phases are shown,
# plus a cleaned excerpt when the build fails.
#
# Required environment:
#   SDK_ARCH         package architecture, e.g. x86_64
#   OPENWRT_VERSION  e.g. 25.12.7
#   PACKAGES         space-separated package directories in the repository
#   PRIVATE_KEY      APK signing key (PEM)
#   OUT_DIR          output directory; receives bin/ and logs/
set -Eeuo pipefail

: "${SDK_ARCH:?}" "${OPENWRT_VERSION:?}" "${PACKAGES:?}" "${OUT_DIR:?}"
if [ -z "${PRIVATE_KEY:-}" ]; then
  echo "::error::Repository secret APK_SIGNING_KEY is empty or missing."
  exit 1
fi

# Pinned copy of the upstream build script that runs inside the container.
ENTRYPOINT_COMMIT=f5813d30eeef3534b58ac7e79c5d8842b6035434
ENTRYPOINT_SHA256=e78cc3ca3ffe9a15d47096e2e9a2aa07399a22a77acdca31f4e5aef2fa0e6a9c
IMAGE="ghcr.io/openwrt/sdk:${SDK_ARCH}-${OPENWRT_VERSION}"

work="$(mktemp -d)"
cid=""
image_pulled=false
cleanup() {
  [ -z "$cid" ] || docker rm -f -v "$cid" >/dev/null 2>&1 || true
  # Dozens of SDK images would fill the disk, so drop the one pulled here.
  # Docker refuses (no -f) while another runner's container uses it.
  [ "$image_pulled" = false ] || docker rmi "$IMAGE" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    "$@" && return 0
    [ "$attempt" = 5 ] || sleep $((attempt * 5))
  done
  return 1
}

sanitize() {
  local line value
  while IFS= read -r line || [ -n "$line" ]; do
    for value in "$(uname -n)" "$(uname -r)" "${GITHUB_WORKSPACE:-}" "${HOME:-}"; do
      [ "${#value}" -le 3 ] || line="${line//"$value"/***}"
    done
    # Keep log text from being read as a workflow command.
    printf '%s\n' "${line/#::/: :}"
  done | sed -E 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/***/g' # Docker errors show local IPs
}

docker image inspect "$IMAGE" >/dev/null 2>&1 || image_pulled=true
echo "Pulling SDK ${SDK_ARCH}-${OPENWRT_VERSION}"
if ! retry docker pull -q "$IMAGE" >/dev/null 2>"$work/pull.log"; then
  echo "::error::Cannot pull the OpenWrt SDK image."
  tail -n 3 "$work/pull.log" | sanitize
  exit 1
fi

mkdir -p "$work/root/feed" "$work/root/artifacts"
retry curl -fsSL --retry 3 -o "$work/root/sdk-entrypoint.sh" \
  "https://raw.githubusercontent.com/openwrt/gh-action-sdk/${ENTRYPOINT_COMMIT}/entrypoint.sh"
echo "${ENTRYPOINT_SHA256}  ${work}/root/sdk-entrypoint.sh" | sha256sum -c --status || {
  echo "::error::SDK entrypoint checksum mismatch."
  exit 1
}
chmod 755 "$work/root/sdk-entrypoint.sh"

for pkg in $PACKAGES; do
  test -f "$pkg/Makefile" || {
    echo "::error::Missing ${pkg}/Makefile"
    exit 1
  }
  cp -r "$pkg" "$work/root/feed/"
done

# Files are copied, not bind-mounted: no root-owned leftovers in the workspace,
# no sudo, and it also works when the runner itself lives in a container.
cid="$(docker create \
  --env PACKAGES --env PRIVATE_KEY \
  --env FEEDNAME=action --env INDEX=1 --env BUILD_LOG=1 --env V=s \
  --env NO_REFRESH_CHECK=1 --env NO_SHFMT_CHECK=1 \
  --entrypoint /sdk-entrypoint.sh "$IMAGE")"
# UID/GID 1000 is the "buildbot" user of the SDK image.
tar -C "$work/root" --owner=1000 --group=1000 -cf - feed artifacts sdk-entrypoint.sh |
  docker cp - "$cid:/" >/dev/null

echo "Building: ${PACKAGES}"
# In the background, so that a cancelled job runs the traps at once and does not
# leave the container building.
{
  docker start -a "$cid" 2>&1 | tee "$work/build.log" |
    sed -un 's/^::group:: */[sdk] /p' || true
} &
wait "$!"

status="$(docker inspect -f '{{.State.ExitCode}}' "$cid")"
if [ "$status" != 0 ]; then
  echo "::error::SDK build failed for ${SDK_ARCH} (exit code ${status})."
  echo "=== Error lines ==="
  grep -aE '(^|[^a-z])(error(\[|:)|ERROR:|FAILED|Hash of the|\*\*\* )' "$work/build.log" |
    tail -n 40 | cut -c1-400 | sanitize || true
  echo "=== End of build log ==="
  tail -n 150 "$work/build.log" | cut -c1-400 | sanitize
  exit 1
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"
docker cp "$cid:/artifacts/." "$OUT_DIR/" >/dev/null

# Never let a package for another architecture or version through.
for pkg in $PACKAGES; do
  version="$(sed -n 's/^PKG_VERSION:=//p' "$pkg/Makefile" | head -n 1)"
  release="$(sed -n 's/^PKG_RELEASE:=//p' "$pkg/Makefile" | head -n 1)"
  apk="${pkg}-${version}-r${release:-1}.apk"
  test -s "$OUT_DIR/bin/packages/${SDK_ARCH}/action/${apk}" || {
    echo "::error::Expected ${apk} for ${SDK_ARCH}, but the SDK did not produce it."
    (cd "$OUT_DIR" && find bin -name '*.apk' | sort)
    exit 1
  }
  echo "Built ${apk} for ${SDK_ARCH}"
done
test -s "$OUT_DIR/bin/packages/${SDK_ARCH}/action/packages.adb" || {
  echo "::error::Signed packages.adb was not generated for ${SDK_ARCH}."
  exit 1
}
