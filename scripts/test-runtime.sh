#!/bin/bash
# Exercise the real installer and packager in a disposable tree. Stand-ins stop
# before launchd and supply the release team check without a signing identity.
set -euo pipefail
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
mkdir -p "$root"/{launchd,scripts,.build/release}
cp launchd/install.sh "$root/launchd/"
cp scripts/{check-runtime,release-package}.sh "$root/scripts/"
cp .build/gate-loadmon-api "$root/.build/release/loadmon-api"
cp .build/debug/loadmon-api "$root/legacy"
cd "$root"
export HOME="$root/home"
unset LAUNCHD_SKIP_LOAD
bin="$HOME/.local/bin/loadmon-api"
mkdir -p "$(dirname "$bin")"
for product in .build/release/{loadmond,loadmonctl} .build/Loadmon.app; do
    cp .build/release/loadmon-api "$product"
done
cat > scripts/sign.sh <<'EOF'
#!/bin/sh
# End the installer once it moves on to the CLI.
case "$2" in */.loadmonctl.*) exit 42 ;; esac
EOF
chmod +x scripts/sign.sh

install_fixture() {
    local result=0
    /bin/sh -c 'swift() { :; }; launchctl() { exit 99; }; . "$0"' launchd/install.sh || result=$?
    [[ "$result" == 42 ]] || { echo "unexpected installer exit $result" >&2; exit 1; }
    scripts/check-runtime.sh "$bin"
}

package_fixture() {
    /bin/sh -c 'make() { :; }; swift() { echo "$PWD/.build/release"; }
        codesign() { echo TeamIdentifier=N29CRQ669R; }; tar() { :; }; . "$0"' scripts/release-package.sh fixture
}

failed=0
cp legacy "$bin.previous"
install_fixture
if [[ -e "$bin.previous" ]]; then
    echo "installer left a stale unhardened backup" >&2
    failed=1
fi
cp legacy "$bin"
install_fixture
if [[ -e "$bin.previous" ]]; then
    echo "installer retained an unhardened previous daemon" >&2
    failed=1
fi
install_fixture
scripts/check-runtime.sh "$bin.previous"
cp legacy .build/release/loadmon-api
if package_fixture; then
    echo "packager accepted an unhardened daemon" >&2
    failed=1
fi
cp "$bin" .build/release/loadmon-api
package_fixture
exit "$failed"
