#!/usr/bin/env bash
# Isolated GitHub Actions probe for the OBI ARM VM/verifier research.
# Does not use the OBI tree. Prints PROBE_* lines for Actions-log grepping.
#
# Questions:
#   1. Is /dev/kvm present on ubuntu-latest and ubuntu-24.04-arm?
#   2. Can we pull and boot an arm64 LVH kernel under TCG (no KVM)?
#   3. What is the TCG vs KVM wall-clock ratio for a tiny same-kernel boot?
set -u

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stderr}"
WORKDIR="$(mktemp -d "${RUNNER_TEMP:-/tmp}/qemu-probe.XXXXXX")"
PROBE_FILE="$WORKDIR/probe.env"
trap 'rm -rf "$WORKDIR"' EXIT
cd "$WORKDIR"
: >"$PROBE_FILE"

# Same LVH tag OBI uses for 6.12-lts. The index digest cannot be pulled twice
# with different --platform values (docker: "cannot overwrite digest"), so we
# pull the per-architecture manifest digests from that index.
LVH_TAG_HINT="6.12-20260824.013042"
LVH_AMD64_REF="quay.io/lvh-images/kernel-images@sha256:5c9eed1cc0738ce00273083f924ba288923e82a865dda18fc25aad9e02099d35"
LVH_ARM64_REF="quay.io/lvh-images/kernel-images@sha256:387e3507d39d627f55b0a5ba227af5b2d6ca39f6336e58b0eb7fb7f4685414a9"
BUSYBOX_IMAGE="busybox:1.37.0-musl"

record() {
    local k="$1" v="$2"
    # Flatten newlines so the env file stays greppable.
    v="${v//$'\n'/ }"
    printf 'PROBE_%s=%s\n' "$k" "$v" | tee -a "$PROBE_FILE"
}

section() {
    echo
    echo "======== $* ========"
}

host_arch="$(uname -m)"
record HOST_ARCH "$host_arch"
record HOST_UNAME "$(uname -a)"
record HOST_KERNEL "$(uname -r)"
record RUNNER_ARCH "${RUNNER_ARCH:-unknown}"

section "virtualisation facts"
if [[ -e /dev/kvm ]]; then
    record KVM_NODE yes
    ls -l /dev/kvm || true
    if [[ -r /dev/kvm && -w /dev/kvm ]]; then
        record KVM_RW yes
    else
        record KVM_RW no
        echo "applying GitHub Android-emulator udev rule"
        echo 'KERNEL=="kvm", GROUP="kvm", MODE="0666", OPTIONS+="static_node=kvm"' \
            | sudo tee /etc/udev/rules.d/99-kvm4all.rules >/dev/null
        sudo udevadm control --reload-rules || true
        sudo udevadm trigger --name-match=kvm || true
        sudo chmod 666 /dev/kvm || true
        if [[ -r /dev/kvm && -w /dev/kvm ]]; then
            record KVM_RW yes_after_udev
        else
            record KVM_RW still_no
        fi
    fi
else
    record KVM_NODE no
    record KVM_RW no
fi

if command -v kvm-ok >/dev/null 2>&1; then
    kvm-ok || true
fi

echo "--- cpu / hypervisor ---"
lscpu | grep -Ei 'Hypervisor|Virtualization|Architecture|Model name|CPU\(s\)|Vendor' || true
if [[ "$host_arch" == "x86_64" ]]; then
    grep -m1 -E '^flags' /proc/cpuinfo || true
else
    grep -E '^Features' /proc/cpuinfo | head -2 || true
fi

section "install qemu"
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
    qemu-system-x86 qemu-system-arm qemu-utils cpu-checker file cpio gzip >/dev/null
record QEMU_X86 "$(command -v qemu-system-x86_64 || echo missing)"
record QEMU_AARCH64 "$(command -v qemu-system-aarch64 || echo missing)"
qemu-system-x86_64 --version | head -1 || true
qemu-system-aarch64 --version | head -1 || true

build_initramfs() {
    local guest_arch="$1" out="$2" platform ird cid
    case "$guest_arch" in
        amd64) platform=linux/amd64 ;;
        arm64) platform=linux/arm64 ;;
        *) echo "bad guest_arch $guest_arch" >&2; return 1 ;;
    esac
    ird="$WORKDIR/ird-$guest_arch"
    rm -rf "$ird"
    mkdir -p "$ird/bin" "$ird/proc" "$ird/sys" "$ird/dev"
    docker pull --quiet --platform "$platform" "$BUSYBOX_IMAGE" >&2
    cid="$(docker create --platform "$platform" "$BUSYBOX_IMAGE")"
    docker cp "$cid:/bin/busybox" "$ird/bin/busybox"
    docker rm "$cid" >/dev/null
    chmod +x "$ird/bin/busybox"
    cat > "$ird/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox mkdir -p /bin /proc /sys /dev
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
echo "PROBE_GUEST_UNAME=$(uname -a)"
echo "PROBE_GUEST_ARCH=$(uname -m)"
echo "PROBE_BENCH_BEGIN=$(awk '{print $1}' /proc/uptime)"
# CPU+MMU proxy: hash 128MiB of zeros. Sequential dd is too cheap on KVM
# (previous run: 30ms) to measure the TCG ratio.
dd if=/dev/zero bs=1M count=128 2>/dev/null | sha256sum >/dev/null
echo "PROBE_BENCH_END=$(awk '{print $1}' /proc/uptime)"
echo "PROBE_OK"
echo 1 > /proc/sys/kernel/sysrq 2>/dev/null || true
echo o > /proc/sysrq-trigger 2>/dev/null || true
poweroff -f 2>/dev/null || true
while :; do sleep 1; done
INIT
    chmod +x "$ird/init"
    (cd "$ird" && find . | cpio -o -H newc 2>/dev/null | gzip -1) > "$out"
    record "INITRD_${guest_arch}" "$(du -h "$out" | awk '{print $1}')"
}

section "build initramfs"
build_initramfs amd64 "$WORKDIR/initrd-amd64.cpio.gz"
build_initramfs arm64 "$WORKDIR/initrd-arm64.cpio.gz"

pull_lvh_kernel() {
    local arch="$1" dest_dir="$2" ref="$3" cid kernel
    mkdir -p "$dest_dir"
    echo "pulling LVH $LVH_TAG_HINT $arch from $ref" >&2
    if ! docker pull --quiet --platform "linux/${arch}" "$ref" >&2; then
        echo "docker pull failed for $arch" >&2
        return 1
    fi
    cid="$(docker create --platform "linux/${arch}" "$ref")"
    if [[ -z "$cid" ]]; then
        echo "docker create failed for $arch" >&2
        return 1
    fi
    docker cp "${cid}:/data" "$dest_dir/data" >&2 || true
    echo "--- $arch image paths matching kernel/data ---" >&2
    docker export "$cid" | tar -t | grep -E 'kernel|boot|vmlinuz|Image|data/' | head -60 >&2 || true
    docker rm "$cid" >/dev/null
    sudo chmod -R a+rX "$dest_dir" 2>/dev/null || true
    find "$dest_dir" \( \
        -iname 'vmlinuz*' -o -iname 'Image' -o -iname 'Image.gz' \
        -o -iname 'vmlinux*' -o -iname 'bzImage' \
    \) -type f -print 2>/dev/null | tee "$dest_dir/kernel-candidates" >&2
    kernel="$(grep -E '/vmlinuz-|/Image\.gz$|/Image$|/bzImage$' "$dest_dir/kernel-candidates" | head -1 || true)"
    if [[ -z "$kernel" ]]; then
        echo "no LVH kernel found for $arch" >&2
        find "$dest_dir" -maxdepth 6 -print | head -80 >&2
        return 1
    fi
    file "$kernel" >&2 || true
    ls -lh "$kernel" >&2
    printf '%s\n' "$kernel"
}

boot_guest() {
    local name="$1" timeout_sec="$2" qemu_bin="$3"
    shift 3
    local qemu_args=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do
        qemu_args+=("$1")
        shift
    done
    shift
    local kernel="$1" initrd="$2" append="$3"
    local log="$WORKDIR/${name}.log" start end elapsed rc
    record "BOOT_${name}_KERNEL" "$(basename "$kernel")"
    echo "launching $name: $qemu_bin ${qemu_args[*]} -kernel $(basename "$kernel")"
    start="$(date +%s)"
    set +e
    timeout --signal=KILL "$timeout_sec" "$qemu_bin" \
        "${qemu_args[@]}" \
        -m 512 -smp 2 \
        -kernel "$kernel" \
        -initrd "$initrd" \
        -append "$append" \
        -no-reboot -nographic \
        >"$log" 2>&1
    rc=$?
    set -e
    end="$(date +%s)"
    elapsed=$((end - start))
    record "BOOT_${name}_SEC" "$elapsed"
    record "BOOT_${name}_RC" "$rc"
    if grep -q 'PROBE_OK' "$log"; then
        record "BOOT_${name}_OK" yes
        grep '^PROBE_GUEST_' "$log" | tee -a "$PROBE_FILE" || true
        grep '^PROBE_BENCH_' "$log" | tee -a "$PROBE_FILE" || true
        local begin endb
        begin="$(grep '^PROBE_BENCH_BEGIN=' "$log" | tail -1 | cut -d= -f2)"
        endb="$(grep '^PROBE_BENCH_END=' "$log" | tail -1 | cut -d= -f2)"
        if [[ -n "$begin" && -n "$endb" ]]; then
            record "BOOT_${name}_BENCH_GUEST_SEC" "$(awk -v a="$begin" -v b="$endb" 'BEGIN{printf "%.3f", b-a}')"
        fi
    else
        record "BOOT_${name}_OK" no
        echo "---- last 80 lines of $name ----"
        tail -80 "$log" || true
    fi
}

probe_get() {
    grep "^PROBE_${1}=" "$PROBE_FILE" | tail -1 | cut -d= -f2-
}

section "pull LVH kernels"
AMD64_KERNEL=""
ARM64_KERNEL=""
if AMD64_KERNEL="$(pull_lvh_kernel amd64 "$WORKDIR/lvh-amd64" "$LVH_AMD64_REF")"; then
    record LVH_AMD64_PULL yes
    record LVH_AMD64_FILE "$(file -b "$AMD64_KERNEL")"
else
    record LVH_AMD64_PULL no
    AMD64_KERNEL=""
fi
if ARM64_KERNEL="$(pull_lvh_kernel arm64 "$WORKDIR/lvh-arm64" "$LVH_ARM64_REF")"; then
    record LVH_ARM64_PULL yes
    record LVH_ARM64_FILE "$(file -b "$ARM64_KERNEL")"
else
    record LVH_ARM64_PULL no
    ARM64_KERNEL=""
fi

if [[ "$host_arch" == "x86_64" && -n "$AMD64_KERNEL" ]]; then
    section "amd64 guest KVM vs TCG (same LVH kernel + initrd)"
    if [[ -e /dev/kvm ]]; then
        boot_guest AMD64_KVM 180 qemu-system-x86_64 \
            -enable-kvm -cpu host \
            -- "$AMD64_KERNEL" "$WORKDIR/initrd-amd64.cpio.gz" \
            "console=ttyS0 earlyprintk=ttyS0 rdinit=/init panic=3 loglevel=7"
    else
        record BOOT_AMD64_KVM_OK skipped_no_kvm
    fi
    boot_guest AMD64_TCG 600 qemu-system-x86_64 \
        -accel tcg,thread=multi -cpu qemu64 \
        -- "$AMD64_KERNEL" "$WORKDIR/initrd-amd64.cpio.gz" \
        "console=ttyS0 earlyprintk=ttyS0 rdinit=/init panic=3 loglevel=7"
fi

if [[ -n "$ARM64_KERNEL" ]]; then
    section "arm64 guest under TCG (LVH kernel, no KVM required)"
    boot_guest ARM64_TCG 900 qemu-system-aarch64 \
        -M virt -cpu max -accel tcg,thread=multi \
        -- "$ARM64_KERNEL" "$WORKDIR/initrd-arm64.cpio.gz" \
        "console=ttyAMA0 earlycon=pl011,0x09000000 rdinit=/init panic=3 loglevel=7"

    if [[ "$host_arch" == "aarch64" && -e /dev/kvm ]]; then
        section "arm64 guest under KVM (same-arch nested virt)"
        boot_guest ARM64_KVM 180 qemu-system-aarch64 \
            -M virt -enable-kvm -cpu host \
            -- "$ARM64_KERNEL" "$WORKDIR/initrd-arm64.cpio.gz" \
            "console=ttyAMA0 earlycon=pl011,0x09000000 rdinit=/init panic=3 loglevel=7"
    else
        record BOOT_ARM64_KVM_OK skipped
    fi
fi

section "ratio"
kvm_ok="$(probe_get BOOT_AMD64_KVM_OK)"
tcg_ok="$(probe_get BOOT_AMD64_TCG_OK)"
kvm_sec="$(probe_get BOOT_AMD64_KVM_SEC)"
tcg_sec="$(probe_get BOOT_AMD64_TCG_SEC)"
if [[ "$kvm_ok" == "yes" && "$tcg_ok" == "yes" && -n "$kvm_sec" && -n "$tcg_sec" && "$kvm_sec" != "0" ]]; then
    record TCG_OVER_KVM_WALL_RATIO "$(awk -v a="$kvm_sec" -v b="$tcg_sec" 'BEGIN{printf "%.2f", b/a}')"
fi
kvm_b="$(probe_get BOOT_AMD64_KVM_BENCH_GUEST_SEC)"
tcg_b="$(probe_get BOOT_AMD64_TCG_BENCH_GUEST_SEC)"
if [[ -n "$kvm_b" && -n "$tcg_b" && "$kvm_b" != "0" && "$kvm_b" != "0.000" ]]; then
    record TCG_OVER_KVM_BENCH_RATIO "$(awk -v a="$kvm_b" -v b="$tcg_b" 'BEGIN{printf "%.2f", b/a}')"
fi

{
    echo "### qemu-kvm-probe"
    echo
    echo "- host arch: \`$host_arch\`"
    echo "- host kernel: \`$(uname -r)\`"
    echo "- /dev/kvm: \`$(probe_get KVM_NODE)\` (rw=\`$(probe_get KVM_RW)\`)"
    echo "- LVH amd64 pull: \`$(probe_get LVH_AMD64_PULL)\`"
    echo "- LVH arm64 pull: \`$(probe_get LVH_ARM64_PULL)\`"
    echo "- amd64 KVM boot: ok=\`$(probe_get BOOT_AMD64_KVM_OK)\` sec=\`$(probe_get BOOT_AMD64_KVM_SEC)\`"
    echo "- amd64 TCG boot: ok=\`$(probe_get BOOT_AMD64_TCG_OK)\` sec=\`$(probe_get BOOT_AMD64_TCG_SEC)\`"
    echo "- arm64 TCG boot: ok=\`$(probe_get BOOT_ARM64_TCG_OK)\` sec=\`$(probe_get BOOT_ARM64_TCG_SEC)\`"
    echo "- arm64 KVM boot: ok=\`$(probe_get BOOT_ARM64_KVM_OK)\` sec=\`$(probe_get BOOT_ARM64_KVM_SEC)\`"
    echo "- TCG/KVM wall ratio: \`$(probe_get TCG_OVER_KVM_WALL_RATIO)\`"
    echo "- TCG/KVM bench ratio: \`$(probe_get TCG_OVER_KVM_BENCH_RATIO)\`"
    echo
    echo "<details><summary>all PROBE_ lines</summary>"
    echo
    echo '```'
    cat "$PROBE_FILE"
    echo '```'
    echo "</details>"
} | tee -a "$SUMMARY"

record DONE yes
exit 0
