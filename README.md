# github-action-testing

Scratch repo for isolated GitHub Actions experiments. Not OBI CI.

## `qemu-kvm-probe`

Validates assumptions behind OBI's "ARM VM tests are blocked" claim
(`open-telemetry/opentelemetry-ebpf-instrumentation` issue #2849 / planned PR 8).

The workflow runs on `ubuntu-latest` (amd64) and `ubuntu-24.04-arm` and records:

1. Whether `/dev/kvm` exists and is usable (nested KVM).
2. Whether Cilium LVH kernel images still publish an **arm64** 6.12 artifact
   (same tag/digest OBI pins today).
3. Whether that arm64 kernel **boots under TCG** with a tiny busybox initramfs —
   no nested KVM required. On amd64 this is a cross-arch guest; on arm64 it is
   same-arch TCG.
4. On amd64 only: wall-clock **TCG vs KVM** ratio for the same LVH amd64 kernel
   and initramfs, as a check on the "~12× slower" claim.

Grep Actions logs for `PROBE_`.
