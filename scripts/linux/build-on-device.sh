#!/usr/bin/env bash
#
# Builds a Nuvio desktop .deb on the Linux machine it runs on, e.g. a Raspberry Pi
# running 64-bit Raspberry Pi OS. No Android SDK or release secrets are needed.
#
# Usage: bash scripts/linux/build-on-device.sh [deb|rpm|run]
#   deb (default)  package a .deb into composeApp/build/compose/binaries/main-release/deb
#   run            build and start the app without packaging it

set -euo pipefail

target="${1:-deb}"
repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$repo_root"

arch="$(uname -m)"
if [[ "$arch" != "aarch64" && "$arch" != "x86_64" ]]; then
    echo "Unsupported CPU '$arch'. Use a 64-bit OS (aarch64 or x86_64)." >&2
    echo "On a Raspberry Pi this means the 64-bit edition of Raspberry Pi OS." >&2
    exit 1
fi

# jpackage needs a full JDK of the same major version the release builds use.
required_java=25
# CMake's FindJNI (used by the native video player) needs JAVA_HOME, and does not
# search every JDK location, e.g. /usr/lib/jvm/temurin-25-jdk-arm64. Derive it from
# the java on PATH when it is not set.
if [[ -z "${JAVA_HOME:-}" ]] && command -v java >/dev/null 2>&1; then
    JAVA_HOME="$(dirname -- "$(dirname -- "$(readlink -f -- "$(command -v java)")")")"
    export JAVA_HOME
fi
java_bin="${JAVA_HOME:+$JAVA_HOME/bin/}java"
java_major="$("$java_bin" -XshowSettings:properties -version 2>&1 \
    | awk -F'= ' '/java.specification.version/ {print $2}' || true)"
if [[ -z "$java_major" || "$java_major" -lt "$required_java" ]] \
    || ! command -v "${JAVA_HOME:+$JAVA_HOME/bin/}jpackage" >/dev/null 2>&1; then
    cat >&2 <<EOF
A JDK ${required_java} (with jpackage) is required; found: ${java_major:-none}.
Install Eclipse Temurin ${required_java}, for example:

  sudo apt-get install -y wget gpg
  wget -qO- https://packages.adoptium.net/artifactory/api/gpg/key/public | sudo gpg --dearmor -o /usr/share/keyrings/adoptium.gpg
  echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb \$(. /etc/os-release; echo \$VERSION_CODENAME) main" | sudo tee /etc/apt/sources.list.d/adoptium.list
  sudo apt-get update && sudo apt-get install -y temurin-${required_java}-jdk

Or set JAVA_HOME to an existing JDK ${required_java}, then run this script again.
EOF
    exit 1
fi

extra_packages=()
case "$target" in
    deb) extra_packages=(fakeroot) ;;
    rpm) extra_packages=(fakeroot rpm cpio) ;;
    run) ;;
    *)
        echo "Unknown target '$target'. Use deb, rpm or run." >&2
        exit 2
        ;;
esac
bash ./scripts/linux/install-desktop-build-dependencies.sh "${extra_packages[@]}"

# API keys (Trakt, Supabase, ...) are optional for a local build; features that
# need them stay disabled when they are missing.
if [[ ! -f local.properties ]]; then
    echo "Creating an empty local.properties (add API keys there if you have them)."
    : > local.properties
fi

# The repository defaults ask for a 12 GB Gradle heap plus a separate 8 GB Kotlin
# daemon. On a small machine, compile Kotlin inside the single Gradle JVM instead and
# size that heap from RAM + swap; compiling composeApp needs about 4 GB of heap.
mem_mb="$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo)"
swap_mb="$(awk '/SwapTotal/ {print int($2 / 1024)}' /proc/meminfo)"
total_mb=$(( mem_mb + swap_mb ))
min_total_mb=7000
if (( total_mb < min_total_mb )); then
    cat >&2 <<EOF
Only ${mem_mb} MB RAM + ${swap_mb} MB swap. Compiling the app needs about ${min_total_mb} MB in total.
Add swap first, for example a temporary 4 GB swap file (gone after a reboot):

  sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile

Then run this script again.
EOF
    exit 1
fi
gradle_heap_mb=$(( total_mb * 60 / 100 ))
(( gradle_heap_mb > 12288 )) && gradle_heap_mb=12288

gradle_args=(
    -Pnuvio.desktopOnly=true
    -Pcompose.desktop.packaging.checkJdkVendor=false
    "-Dorg.gradle.jvmargs=-Xmx${gradle_heap_mb}m -Dfile.encoding=UTF-8 -XX:MaxMetaspaceSize=1024m"
    -Pkotlin.compiler.execution.strategy=in-process
    --max-workers=2
    --no-configuration-cache
)

# Stop daemons left over from earlier runs so the memory settings above apply.
./gradlew --stop >/dev/null 2>&1 || true
pkill -f KotlinCompileDaemon >/dev/null 2>&1 || true

case "$target" in
    deb) task=:composeApp:packageReleaseDeb ;;
    rpm) task=:composeApp:packageReleaseRpm ;;
    run) task=:composeApp:run ;;
esac

echo "Building $task for $arch with a ${gradle_heap_mb} MB heap (${mem_mb} MB RAM + ${swap_mb} MB swap)..."
./gradlew "$task" "${gradle_args[@]}"

case "$target" in
    deb)
        find composeApp/build/compose/binaries/main-release/deb -maxdepth 1 -name '*.deb' -print \
            | sed 's/^/Built: /'
        echo "Install it with: sudo apt install ./<file>.deb"
        ;;
    rpm)
        find composeApp/build/compose/binaries/main-release/rpm -maxdepth 1 -name '*.rpm' -print \
            | sed 's/^/Built: /'
        ;;
esac
