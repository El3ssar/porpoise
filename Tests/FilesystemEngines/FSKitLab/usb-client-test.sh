#!/bin/bash
# Test the unprivileged client's failure signals without mounting anything.
set -euo pipefail
umask 077
[[ $# == 0 && $EUID -ne 0 && $(stat -f '%u:%Lp' .) == "$EUID:700" ]] || exit 1
src=$(cd "$(dirname "$0")" && pwd -P)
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
