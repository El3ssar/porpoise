#!/bin/bash
# Test the unprivileged client's failure signals without mounting anything.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
# Compile the installed variant without launching a service or installing drivers.
for script in "$src"/Package/*.sh "$src"/Package/*.command; do bash -n "$script"; done
clang -target arm64-apple-macos15.4 -Wall -Wextra -Werror -DPORPOISE_PACKAGE_TRIAL \
    -framework DiskArbitration -framework CoreFoundation -framework IOKit \
    "$src/USBApproval.c" -o service-check
clang -target arm64-apple-macos15.4 -Wall -Wextra -Werror -DPORPOISE_PACKAGE_TRIAL \
    -framework DiskArbitration -framework CoreFoundation -framework IOKit \
    "$src/ImageVerificationTest.c" -o image-test
./image-test
swiftc -parse-as-library -target arm64-apple-macos15.4 "$src/Package/DriveSetup.swift" -o setup-check
# Only the bounded file and lock checks run here. Never fill a host volume.
mkdir -p replacements/Workload
(
    cd replacements/Workload
    printf 'Porpoise synthetic payload\n' >"../Foundation document.bin"
    perl -e 'require shift; exercise();' "$src/USBWorkload.pl"
    printf 'space restored' >recovered
    python3 -B "$src/verify_workload.py" ..
    ln -s missing fill
    if python3 -B "$src/verify_workload.py" .. 2>/dev/null; then exit 1; fi
    unlink fill
    printf 'wrong' >document-1
    if python3 -B "$src/verify_workload.py" .. 2>/dev/null; then exit 1; fi
)
mkdir client-test
cd client-test
# Only the function, never the guest launcher or its administrator command.
sed -n '/^client() {$/,/^}$/p' "$src/USB.command" >function.sh
source function.sh
disc=$PWD
provider=volisle
p=$PWD/fixture
mkdir fixture
bound() { [[ $caseName != changed ]]; }
field() {
    case "$1" in
        MountPoint) echo "$p" ;;
        Ejectable|RemovableMediaOrExternalDevice) echo true ;;
        Removable) echo false ;;
        *) exit 1 ;;
    esac
}
mount() { echo "/dev/disk17s1 on $p (volisle, local)"; }
sync() { :; }
cat >visible-volume <<'MOCK'
#!/bin/bash
set -eu
if [[ $# == 2 ]]; then
    [[ $caseName != saveFailure ]] || exit 2
    cp "$2" "$1/Foundation document.bin"
    exit
fi
echo "kernelLocal=yes foundationLocal=yes internal=no noBrowse=no hiddenFlag=no foundationHidden=no nodevNosuidNoexec=$protected" >&2
MOCK
chmod 700 visible-volume
export caseName protected
for caseName in changed missingFlags saveFailure success existing; do
    mkdir "$caseName"
    cd "$caseName"
    work=$PWD
    protected=yes
    if [[ $caseName == missingFlags ]]; then protected=no; fi
    mkfifo reply
    exec 8<>reply
    set +e
    (set -e; echo disk17s1 | client >mock-output)
    result=$?
    set -e
    read -r -t 3 -n 1 response <&8
    exec 8>&-
    if [[ $caseName == success ]]; then
        [[ $response == Y && $result == 0 && $(cat completed) == disk17s1 && ! -e $p/save ]]
        cmp pattern "$p/Foundation document.bin"
    else
        [[ $response == N && $result != 0 && ! -e completed ]]
        if [[ $caseName != existing ]]; then [[ ! -e "$p/Foundation document.bin" ]]; fi
    fi
    echo "Simulated USB client case passed ($caseName)"
    cd ..
done

# Installed mode has no controller pipe. It consumes an already verified
# partition and must still reject mismatched devices or missing mount flags.
for caseName in changed missingFlags saveFailure wrongDevice success existing; do
    mkdir "service-$caseName"
    cd "service-$caseName"
    work=$PWD
    p=$work/fixture
    mkdir fixture
    protected=yes
    device=disk17s1
    if [[ $caseName == missingFlags ]]; then protected=no; fi
    if [[ $caseName == wrongDevice ]]; then device=disk18s1; fi
    if [[ $caseName == existing ]]; then echo original >"$p/Foundation document.bin"; fi
    set +e
    (set -e; client "$device" >mock-output)
    result=$?
    set -e
    if [[ $caseName == success ]]; then
        [[ $result == 0 && ! -e $p/save && $(cat completed) == disk17s1 ]]
        cmp pattern "$p/Foundation document.bin"
    else
        [[ $result != 0 && ! -e completed ]]
        if [[ $caseName == existing ]]; then
            [[ $(cat "$p/Foundation document.bin") == original ]]
        else
            [[ ! -e "$p/Foundation document.bin" ]]
        fi
    fi
    echo "Simulated installed client case passed ($caseName)"
    cd ..
done
