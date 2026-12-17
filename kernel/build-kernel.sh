#!/usr/bin/env bash
#
# Build the generic-container-boot guest kernel for hull and brig, for both
# guest architectures: the boot assets cover an x86_64 Linux host as well as
# Apple Silicon.
#
# The kernel boots an *unmodified* OCI image. There is no initramfs stage that
# could insmod anything before the root mount, so everything on the boot path
# has to be compiled in (=y). REQUIRED_Y below is the list, and the build FAILS
# if any of it silently demotes to =m or disappears -- a broken .config is much
# cheaper to catch here than in a guest that panics on mount_root.
#
#   ARCH=arm64   -> arch/arm64/boot/Image    uncompressed, magic "ARMd" @ 0x38.
#                   Apple's VZLinuxBootLoader rejects anything else, and hvi
#                   loads the same flat Image.
#   ARCH=x86_64  -> arch/x86/boot/bzImage    magic "HdrS" @ 0x202.
#
# Both architectures get VIRTIO_MMIO (hvi presents virtio over MMIO) *and*
# VIRTIO_PCI (Vz and QEMU present it over PCI), so one kernel per guest arch
# covers every backend we ship. The x86_64 defconfig leaves VIRTIO_MMIO off,
# so a stock x86 defconfig kernel cannot boot under hvi.
#
# Container networking (veth, bridge, conntrack, NAT, both iptables backends,
# IPv6) is built in for every profile and both architectures. defconfig makes
# all of it modular or leaves it out, which in a guest with no modprobe is
# indistinguishable from the kernel not having it -- see REQUIRED_Y_CONTAINER.
#
# PROFILE selects the feature set on top of that:
#   minimal  headless CLI guest, serial console only. What hull's generic
#            container boot uses, and the default. It carries only the virtual
#            hardware a VMM presents: the physical-machine drivers defconfig
#            builds in (GPUs, sound, USB, HID, Wi-Fi, Ethernet NICs, SATA,
#            laptop platform drivers, and on arm64 every SoC platform) are
#            switched off. See OFF_MINIMAL. So is what a sandbox guest never
#            uses: SCSI, NFS, FAT, power states, the VT console, kexec, and
#            /dev/mem, /proc/kcore and debugfs. See OFF_MINIMAL_GUEST.
#   desktop  adds virtio-gpu + USB HID + evdev for a Wayland GUI guest, and
#            keeps defconfig's hardware drivers. Opt in with PROFILE=desktop.
#   nested   minimal plus what a guest needs to run VMs of its own: KVM,
#            vhost-net and vhost-vsock, TUN for their taps, and user
#            namespaces for a rootless runtime inside. See REQUIRED_Y_NESTED.
#            Opt in with PROFILE=nested.
#
# EXTRA_CONFIG and EXTRA_SRC build a variant on top of a profile. Each takes a
# colon-separated list of paths; kernel/example is a variant built this way,
# and CI builds it on every pull request that touches the kernel.
#   EXTRA_CONFIG  config fragments, applied after the profile. A CONFIG_X=y
#                 line joins the REQUIRED_Y gate below, and a CONFIG_X=n or
#                 "# CONFIG_X is not set" line the REQUIRED_OFF gate, so a
#                 variant is held to its fragment the way a profile is held
#                 to its lists. =m and other values are refused: the guest
#                 has no modprobe. A fragment can turn on what the profile
#                 turns off, but cannot turn off a REQUIRED_Y symbol.
#   EXTRA_SRC     driver directories, each with a Kconfig and a Kbuild (or
#                 Makefile). Each is copied into the tree as drivers/<name>
#                 and hooked into drivers/Kconfig and drivers/Makefile before
#                 configuration, so the symbols it defines exist when the
#                 fragment turns them on. The build fails if one of them links
#                 nothing into the kernel.
# A variant that asks for CONFIG_RUST compiles in the Rust image PINS names,
# with bindgen and the Rust sources the kernel build needs. A variant that
# turns MODULES off gets what would have been =m dropped, not built in.
# The inputs of a variant are recorded, with their digests, in $OUT/EXTRA.
#
# Every profile enables BTF (/sys/kernel/btf/vmlinux) for in-guest bpf/CO-RE
# tooling, and the tracing built-ins an eBPF producer attaches to (ftrace,
# kprobes, the BPF LSM). The DWARF stays in the intermediate vmlinux and is
# stripped out of the shipped image; MAX_IMAGE_MB guards the regression where
# it leaks (the ~400MB failure mode).
#
# Beside the boot image the build keeps the ELF `vmlinux` with its DWARF
# stripped and its symbol table and .BTF section kept. Nothing boots it on the
# brig path (hvi can, cloud-hypervisor can through PVH); it is what an
# out-of-process introspector reads to resolve the running kernel's symbols
# and struct layouts, so the kernel a guest boots and the kernel a sidecar
# reasons about are one artifact. MAX_VMLINUX_MB caps it the same way.
#
# The compile runs in a Debian container for the target platform, so the host
# gcc builds natively and there is no cross-compiler to keep in sync. On CI
# that means an arm64 runner for ARCH=arm64 and an x86_64 runner for
# ARCH=x86_64; locally, Docker Desktop on Apple Silicon runs the arm64 one
# natively and emulates the other (slowly).
#
# Output (into $OUT, default ./dist):
#     Image | bzImage   the kernel, named as hull and brig look it up
#     vmlinux           the same kernel as an ELF, DWARF stripped, .BTF and
#                       .symtab kept, for an introspector (and a PVH boot)
#     config            the exact .config used
#     config.diff       defconfig -> final .config delta, for review
#     KVER              kernel version string, e.g. 6.12.95
#     EXTRA             variants only: each fragment and source directory
#                       with its sha256
#     source/           the kernel's corresponding source, which GPL-2.0
#                       section 3 asks to go with the binary:
#                         linux-$KVER.tar.xz, .tar.sign  the verified upstream
#                                                        tarball and signature
#                         config        the .config, again
#                         build.tar.gz  this script, inputs-hash.sh, PINS,
#                                       kernel/keys, LICENSE, and a variant's
#                                       fragments and driver directories
#                                       under extra/
#                         SOURCE        what these are and how to rebuild
#
# The tarball is checked against the sha256 recorded in PINS, and its
# signature against the stable release key in kernel/keys, before anything
# unpacks it. See the KVER_SHA256 note in PINS. It comes from cdn.kernel.org,
# or from KERNEL_TARBALL_DIR when that names a directory holding
# linux-$KVER.tar.xz and linux-$KVER.tar.sign, such as an unpacked source
# artifact. The checks are the same either way.
#
# Requires: docker, python3. A cold build is 15-40 min; $CCACHE_DIR is reused
# across runs to make iteration cheap.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$here/.." && pwd)"

# The version and its digest travel together, so they come from one place --
# PINS -- rather than from two defaults that can be bumped independently. An
# override of the version alone is refused: it would otherwise fetch a
# different kernel and check it against the pinned kernel's digest, which is
# either a confusing failure or, if someone "fixed" it by dropping the check,
# no check at all.
kver_env="${KVER:-}"
kver_sha_env="${KVER_SHA256:-}"
# shellcheck source=/dev/null
. "$repo_root/PINS"
kver_pinned="${KVER:-}"
KVER="${kver_env:-$kver_pinned}"
KVER_SHA256="${kver_sha_env:-${KVER_SHA256:-}}"
if [ -z "$KVER" ] || [ -z "$KVER_SHA256" ]; then
  echo "!! KVER / KVER_SHA256 are not set; PINS should define both" >&2; exit 1
fi
if [ "$KVER" != "$kver_pinned" ] && [ -z "$kver_sha_env" ]; then
  echo "!! KVER was overridden to '$KVER' without a matching KVER_SHA256." >&2
  echo "   Set both, or bump them together in PINS. See the KVER_SHA256 note there." >&2
  exit 1
fi
ARCH="${ARCH:-arm64}"
PROFILE="${PROFILE:-minimal}"
OUT="${OUT:-$(pwd)/dist}"
CCACHE_DIR="${CCACHE_DIR:-${TMPDIR:-/tmp}/guest-kernel-ccache-$ARCH-$PROFILE}"
BUILDER_IMG="${BUILDER_IMG:-debian:bookworm-slim}"
EXTRA_CONFIG="${EXTRA_CONFIG:-}"
EXTRA_SRC="${EXTRA_SRC:-}"

# The shipped kernel must stay small. See MAX_IMAGE_MB in the header.
MAX_IMAGE_MB="${MAX_IMAGE_MB:-80}"
# The ELF carries the symbol table and BTF on top of the image, so it is
# larger; a DWARF leak still shows as a multiple of this.
MAX_VMLINUX_MB="${MAX_VMLINUX_MB:-160}"

case "$ARCH" in
  arm64|aarch64)
    ARCH=arm64
    docker_platform=linux/arm64
    kbuild_arch=arm64
    kernel_src=arch/arm64/boot/Image
    kernel_out=Image
    ;;
  x86_64|amd64)
    ARCH=x86_64
    docker_platform=linux/amd64
    kbuild_arch=x86_64
    kernel_src=arch/x86/boot/bzImage
    kernel_out=bzImage
    ;;
  *)
    echo "!! unknown ARCH '$ARCH' (want: arm64|x86_64)" >&2; exit 1 ;;
esac

# Symbols that must be =y after `make olddefconfig`.
#
# REQUIRED_Y_BASE is the boot path itself and is not negotiable on either arch.
REQUIRED_Y_BASE=(
  # virtiofs root with no initramfs and no modules
  FUSE_FS VIRTIO_FS
  # core virtio transport + the devices the runtimes attach
  VIRTIO VIRTIO_PCI VIRTIO_BLK VIRTIO_NET VIRTIO_CONSOLE
  # virtio-mmio transport, so the same kernel boots under hvi (MMIO, described
  # in its ACPI tables on x86 and its FDT on arm64) as well as Vz/QEMU (PCI).
  # The cmdline form stays for an hvi older than brig-sh/hvi-vmm 21b8106,
  # which still passed virtio_mmio.device=, and for Firecracker.
  VIRTIO_MMIO VIRTIO_MMIO_CMDLINE_DEVICES
  # vsock, which carries the urunit-agent exec bridge
  VSOCKETS VIRTIO_VSOCKETS
  # the ACPI power button. urunc stops a cloud-hypervisor guest by pressing
  # it when the guest init cannot take the signal, and urunit hears the press
  # as an ACPI netlink event. defconfig sets it today; without it the press
  # is lost and the stop falls back to signalling the monitor.
  ACPI ACPI_BUTTON
  # kernel-level autoconfiguration, so the ip=dhcp the runtimes put on every
  # cmdline actually does something. Without these it is silently inert: no
  # address, no route, no /proc/net/pnp for the init wrappers to read.
  IP_PNP IP_PNP_DHCP
  # filesystems and pseudo-filesystems. OVERLAY_FS must be built in: the
  # vz-init mounts a tmpfs-upper overlay over the virtiofs root (dpkg's
  # mode-000 temp files fail on raw macOS virtiofs), and defconfig leaves it
  # =m -- dead weight in a guest that ships no /lib/modules.
  EXT4_FS DEVTMPFS DEVTMPFS_MOUNT TMPFS TMPFS_POSIX_ACL SHMEM OVERLAY_FS
  # unix sockets + inotify, which container userspace assumes
  UNIX INOTIFY_USER
  # Rosetta and any other foreign-ELF handler must be registrable before the
  # root's userspace runs, and with no initramfs a module cannot do that. One
  # symbol, negligible size, so every profile gets it.
  BINFMT_MISC
  # virtio-rng feeds the guest's entropy pool from the host when the VMM
  # offers the device, as cloud-hypervisor always does. x86_64's defconfig
  # leaves it out.
  HW_RANDOM HW_RANDOM_VIRTIO
)
# Container networking. Every symbol here is =m or unset in defconfig, and a
# guest that ships no /lib/modules and has no modprobe cannot load any of them,
# so in practice the kernel behaved as if the features did not exist:
#
#   ip link add ... type veth|bridge   -> Error: Unknown device type
#   dockerd                            -> Failed to create bridge docker0 via
#                                         netlink: operation not supported
#   iptables -L                        -> can't initialize iptables table
#                                         'filter': Table does not exist
#   socket(AF_INET6, ...)              -> EAFNOSUPPORT
#
# That is the whole of Docker's default networking model -- a bridge, a veth
# pair per container, NAT for published ports -- unavailable rather than merely
# awkward, which forced every container in the compose demo onto
# network_mode: host. IPv6 is here not for addressing but because userspace
# tries AF_INET6 first and treats the failure as fatal rather than falling
# back: Python's socket module, the glibc resolver, redis' default bind and
# php -S [::]:8080 all break on a v6-less kernel.
#
# Both iptables backends are built in on purpose. Ubuntu 24.04 defaults to the
# nft backend, which needs NF_TABLES -- absent from defconfig entirely, not
# merely modular -- while anything pinned to iptables-legacy needs the x_tables
# path. Shipping only one means the guest works or does not depending on which
# alternative the image happens to select, which is not a property worth
# having.
#
# The names were checked against 6.12's Kconfig rather than recalled: NFT_NAT
# is the symbol, NFT_CHAIN_NAT is not one, and requiring a name that does not
# exist fails the gate below after a 15-40 minute build.
REQUIRED_Y_CONTAINER=(
  # Must come first in spirit if not in order: with NETFILTER_ADVANCED off,
  # Kconfig hides most of what follows and silently drops it at olddefconfig.
  # arm64's defconfig sets it =y and x86_64's does not, which is why the first
  # run of this list passed four symbols on one arch and failed them on the
  # other -- BRIDGE_NETFILTER, both XT matches and IP6_NF_NAT all depend on it.
  NETFILTER_ADVANCED
  # the virtual netdevs a container network is assembled from
  VETH BRIDGE MACVLAN IPVLAN VLAN_8021Q
  # bridged traffic must traverse netfilter, or published ports never match
  BRIDGE_NETFILTER
  # userspace assumes AF_INET6 resolves, see above
  IPV6
  # conntrack and NAT: published ports and outbound masquerade rest on these
  NF_CONNTRACK NF_NAT NF_DEFRAG_IPV4 NF_DEFRAG_IPV6
  # nf_tables, the backend iptables-nft drives. NFT_COMPAT carries the xt
  # matches with no native equivalent, addrtype among them, which Docker uses.
  # NFT_FIB_INET is deliberately absent: it depends on NFT_FIB_IPV4 and
  # NFT_FIB_IPV6, and the fib expression is for reverse-path filtering, which
  # nothing in a container network path asks for.
  NF_TABLES NF_TABLES_INET NFT_COMPAT NFT_CT NFT_NAT NFT_MASQ NFT_REDIR
  NFT_REJECT NFT_REJECT_INET NFT_LOG NFT_LIMIT
  # x_tables and the legacy iptables path
  NETFILTER_XTABLES NETFILTER_XT_MARK NETFILTER_XT_NAT
  NETFILTER_XT_MATCH_ADDRTYPE NETFILTER_XT_MATCH_CONNTRACK
  NETFILTER_XT_MATCH_COMMENT NETFILTER_XT_MATCH_MULTIPORT NETFILTER_XT_MATCH_STATE
  NETFILTER_XT_TARGET_MASQUERADE NETFILTER_XT_TARGET_REDIRECT
  NETFILTER_XT_TARGET_LOG
  IP_NF_IPTABLES IP_NF_IPTABLES_LEGACY IP_NF_FILTER IP_NF_NAT IP_NF_MANGLE
  IP_NF_TARGET_MASQUERADE IP_NF_TARGET_REJECT
  IP6_NF_IPTABLES IP6_NF_IPTABLES_LEGACY IP6_NF_FILTER IP6_NF_NAT IP6_NF_MANGLE
  # CPU limits (docker run --cpus) need the bandwidth controller. Memory
  # limits (docker run --memory, systemd's MemoryMax=) need the memory
  # controller, which x86_64's defconfig leaves out. cgroup v2 filters device
  # access with a BPF program, which runc and systemd attach through
  # CGROUP_BPF. The rest of the controllers defconfig already sets =y.
  CFS_BANDWIDTH MEMCG CGROUP_BPF
  # Landlock, so an unprivileged process in the guest can confine itself and
  # its children to the paths it names. A sandbox supervisor that runs as the
  # guest's init needs it and refuses to start on a kernel without it.
  SECURITY SECURITY_LANDLOCK
)
# Required only on trees whose Kconfig defines them. 6.17 put the legacy
# xtables behind NETFILTER_XTABLES_LEGACY, which defconfig leaves off, and
# without it olddefconfig drops the legacy IP_NF_* and IP6_NF_* tables above.
# Older trees have no such symbol, and requiring it there would fail the gate.
REQUIRED_Y_IF_DEFINED=( NETFILTER_XTABLES_LEGACY )
# arm64: the PCIe host Vz exposes, the AMBA PL011 the console rides on, and
# the PL031 RTC cloud-hypervisor presents, which sets the clock at boot.
REQUIRED_Y_ARM64=( PCI PCI_HOST_GENERIC SERIAL_AMBA_PL011 SERIAL_AMBA_PL011_CONSOLE
  RTC_CLASS RTC_DRV_PL031 )
# x86_64: the 8250 console, the CMOS RTC, and the paravirt/KVM guest bits an
# x86 microVM host needs to get sane timing and IPIs. cloud-hypervisor lists
# each vCPU as an x2APIC entry in the MADT, and a kernel without X86_X2APIC
# ignores those entries and boots on one CPU. PVH is the entry point
# cloud-hypervisor and Firecracker use to boot the ELF vmlinux directly, and
# X86_MPPARSE reads the MP table hvi publishes beside its ACPI tables.
REQUIRED_Y_X86=( PCI SERIAL_8250 SERIAL_8250_CONSOLE RTC_CLASS RTC_DRV_CMOS
  HYPERVISOR_GUEST PARAVIRT KVM_GUEST X86_X2APIC PVH X86_MPPARSE )
# Nested virtualization, nested profile only: a guest that runs VMs of its own.
# KVM gives it /dev/kvm when the VMM exposes the virtualization extensions (EL2
# on arm64; VMX or SVM on x86_64), and on x86_64 needs the vendor backends too.
# TUN carries the inner VMs' taps and a rootless runtime's slirp4netns, and
# USER_NS the rootless runtime itself. hvi, cloud-hypervisor and Firecracker
# inside reach their agent over a unix socket; QEMU uses vhost-net and
# vhost-vsock, and urunc requires /dev/vhost-vsock for every container boot.
# MACVTAP gives the inner VMs macvtap networking. It also selects TAP=y, and
# VHOST_NET cannot be =y while TAP is =m, as arm64's defconfig leaves it.
REQUIRED_Y_NESTED=( KVM TUN MACVTAP USER_NS VHOST_NET VHOST_VSOCK )
REQUIRED_Y_NESTED_X86=( KVM_INTEL KVM_AMD )
# The GUI stack, desktop profile only.
REQUIRED_Y_DESKTOP=(
  DRM DRM_VIRTIO_GPU DRM_FBDEV_EMULATION
  INPUT_EVDEV HID HID_GENERIC USB USB_HID USB_XHCI_HCD USB_XHCI_PCI
)
# Physical-machine drivers defconfig builds in and no VMM we ship presents.
# The minimal profile switches them off, and the build FAILS if any is still =y
# or =m afterwards, so a Kconfig select cannot quietly bring one back. virtio,
# the serial consoles, the RTCs, ACPI itself and everything REQUIRED_Y names
# stay. On arm64 every SoC platform in arch/arm64/Kconfig.platforms goes too,
# read from the source tree so a kernel bump cannot leave a new one behind.
OFF_MINIMAL_COMMON=(
  DRM SOUND USB_SUPPORT HID_SUPPORT
  WIRELESS WLAN RFKILL ETHERNET PHYLIB ATA
  INPUT_MOUSE INPUT_JOYSTICK INPUT_TOUCHSCREEN
  I2C MMC MEDIA_SUPPORT
  ACPI_AC ACPI_BATTERY ACPI_FAN
)
# What a sandbox guest never uses on either architecture, past the hardware
# drivers above: storage no VMM presents (SCSI, MD/DM), filesystems nothing
# mounts (NFS, 9p, FAT, quota), power states the VMM owns, the VT and
# framebuffer console, host-only facilities (kexec, crash dumps, NUMA), and
# raw access for guest root (/dev/mem, /dev/port, /proc/kcore, debugfs).
# Measured with initcall_debug on hvi (arm64, x86_64) and cloud-hypervisor
# (x86_64): none of it binds a device, and the guest still mounts tracefs and
# creates kprobe events. Without it the arm64 kernel reaches /init in 25 ms
# instead of 90, the x86_64 one in 323 ms instead of 380 under hvi, and the
# images are 16 to 22% smaller.
#
# VT has a prompt only with EXPERT, so the minimal profile sets EXPERT
# (REQUIRED_Y_MINIMAL). EXPERT also turns KCMP on, which goes here too.
# BLK_DEV_IO_TRACE selects DEBUG_FS, so it goes with it.
OFF_MINIMAL_GUEST=(
  SCSI MD NFS_FS NET_9P VFAT_FS MSDOS_FS FAT_FS QUOTA
  HIBERNATION SUSPEND CPU_FREQ
  VT FB WATCHDOG NEW_LEDS HWMON EDAC MAILBOX
  KEXEC CRASH_DUMP NUMA
  DEVMEM DEVPORT PROC_KCORE DEBUG_FS BLK_DEV_IO_TRACE KCMP
)
REQUIRED_Y_MINIMAL=( EXPERT )
# x86_64: EFI, since every VMM boots the bzImage directly; and SCHED_MC_PRIO,
# which selects CPU_FREQ and through the pstate drivers MAILBOX. arm64 keeps
# EFI: its kernel finds the ACPI tables, which the cloud-hypervisor power
# button needs, through UEFI.
OFF_MINIMAL_X86=(
  PCCARD AGP INTEL_MEI X86_PLATFORM_DEVICES MACINTOSH_DRIVERS ACPI_VIDEO
  INPUT_KEYBOARD SERIO EFI SCHED_MC_PRIO
)
OFF_MINIMAL_ARM64=( SPI MTD IIO PWM REMOTEPROC TEE NET_DSA PCS_XPCS RESET_SIMPLE )
# Off in every profile. A FUSE_DAX guest asks the virtio-fs device for a DAX
# window at probe. An hvi older than brig-sh/hvi-vmm#252 reports a zero-length
# one, and the root share never mounts. brig fetches a newly published bundle
# on its next run, before the user upgrades hull, so a FUSE_DAX bundle reaches
# those hvis.
OFF_ALL=( FUSE_DAX )
# DWARF5 keeps the intermediate debug info smaller than DWARF4; pahole encodes
# it into the compact .BTF section that survives into the stripped image.
# DEBUG_INFO_BTF has real dependencies: DEBUG_KERNEL gates the "Debug
# information" choice and BPF_SYSCALL is required. The conflicting
# DEBUG_INFO_{NONE,REDUCED,SPLIT} are cleared before the flip, below.
REQUIRED_Y_BTF=( DEBUG_KERNEL BPF_SYSCALL DEBUG_INFO_DWARF5 DEBUG_INFO_BTF )
# What an eBPF producer inside the guest attaches to: the function tracer and
# syscall tracepoints, kprobes and their trace events, the JIT, and the BPF
# LSM. Each is inert until a program is loaded, which takes root in the guest,
# and together they let one kernel serve the stock guest and an introspected
# one. BPF_LSM also has to be in the boot-time LSM list; see the CONFIG_LSM
# edit below.
REQUIRED_Y_TRACE=(
  FTRACE FUNCTION_TRACER FTRACE_SYSCALLS KPROBES KPROBE_EVENTS
  BPF_JIT BPF_EVENTS BPF_LSM
)

REQUIRED_Y=( "${REQUIRED_Y_BASE[@]}" "${REQUIRED_Y_CONTAINER[@]}" "${REQUIRED_Y_BTF[@]}" "${REQUIRED_Y_TRACE[@]}" )
if [ "$ARCH" = arm64 ]; then
  REQUIRED_Y=( "${REQUIRED_Y[@]}" "${REQUIRED_Y_ARM64[@]}" )
else
  REQUIRED_Y=( "${REQUIRED_Y[@]}" "${REQUIRED_Y_X86[@]}" )
fi
REQUIRED_OFF=( "${OFF_ALL[@]}" )
case "$PROFILE" in
  minimal|nested)
    REQUIRED_Y=( "${REQUIRED_Y[@]}" "${REQUIRED_Y_MINIMAL[@]}" )
    REQUIRED_OFF=( "${REQUIRED_OFF[@]}" "${OFF_MINIMAL_COMMON[@]}" "${OFF_MINIMAL_GUEST[@]}" )
    if [ "$ARCH" = arm64 ]; then
      REQUIRED_OFF=( "${REQUIRED_OFF[@]}" "${OFF_MINIMAL_ARM64[@]}" )
    else
      REQUIRED_OFF=( "${REQUIRED_OFF[@]}" "${OFF_MINIMAL_X86[@]}" )
    fi
    if [ "$PROFILE" = nested ]; then
      REQUIRED_Y=( "${REQUIRED_Y[@]}" "${REQUIRED_Y_NESTED[@]}" )
      [ "$ARCH" = arm64 ] || REQUIRED_Y=( "${REQUIRED_Y[@]}" "${REQUIRED_Y_NESTED_X86[@]}" )
    fi
    ;;
  desktop) REQUIRED_Y=( "${REQUIRED_Y[@]}" "${REQUIRED_Y_DESKTOP[@]}" ) ;;
  *) echo "!! unknown PROFILE '$PROFILE' (want: minimal|desktop|nested)" >&2; exit 1 ;;
esac

# ---- variant: EXTRA_CONFIG and EXTRA_SRC ---------------------------------------
# Everything here is checked before the first docker run, so a malformed
# variant fails in seconds rather than after the builder image is pulled.
in_list() {
  local want="$1" x
  shift
  for x in "$@"; do [ "$x" = "$want" ] && return 0; done
  return 1
}

extra_configs=()
extra_srcs=()
[ -z "$EXTRA_CONFIG" ] || IFS=: read -r -a extra_configs <<< "$EXTRA_CONFIG"
[ -z "$EXTRA_SRC" ] || IFS=: read -r -a extra_srcs <<< "$EXTRA_SRC"

extra_y=()
extra_off=()
for frag in ${extra_configs[@]+"${extra_configs[@]}"}; do
  [ -f "$frag" ] || { echo "!! EXTRA_CONFIG: no such file '$frag'" >&2; exit 1; }
  n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    case "$line" in
      "# CONFIG_"*" is not set") sym="${line#\# CONFIG_}"; sym="${sym% is not set}"; val=n ;;
      ""|"#"*) continue ;;
      CONFIG_*=*) sym="${line%%=*}"; sym="${sym#CONFIG_}"; val="${line#*=}" ;;
      *) echo "!! $frag:$n: not a config line: $line" >&2; exit 1 ;;
    esac
    case "$sym" in
      ""|*[![:upper:][:digit:]_]*) echo "!! $frag:$n: bad symbol name in: $line" >&2; exit 1 ;;
    esac
    case "$val" in
      y) extra_y+=( "$sym" ) ;;
      n) extra_off+=( "$sym" ) ;;
      m) echo "!! $frag:$n: CONFIG_$sym=m: the guest has no modprobe, build it in (=y)" >&2; exit 1 ;;
      *) echo "!! $frag:$n: CONFIG_$sym=$val: a fragment sets symbols to y or n, nothing else" >&2; exit 1 ;;
    esac
  done < "$frag"
done

fail=0
for sym in ${extra_off[@]+"${extra_off[@]}"}; do
  if in_list "$sym" ${extra_y[@]+"${extra_y[@]}"}; then
    echo "!! EXTRA_CONFIG turns CONFIG_$sym both on and off" >&2; fail=1
  fi
  if in_list "$sym" "${REQUIRED_Y[@]}"; then
    echo "!! EXTRA_CONFIG turns off CONFIG_$sym, which every kernel here needs (REQUIRED_Y)" >&2; fail=1
  fi
done
[ "$fail" = 0 ] || exit 1

# Applied after the profile: what the fragment turns on leaves REQUIRED_OFF.
if [ "${#extra_y[@]}" -gt 0 ]; then
  kept_off=()
  for sym in ${REQUIRED_OFF[@]+"${REQUIRED_OFF[@]}"}; do
    in_list "$sym" "${extra_y[@]}" || kept_off+=( "$sym" )
  done
  REQUIRED_OFF=( ${kept_off[@]+"${kept_off[@]}"} )
  for sym in "${extra_y[@]}"; do
    in_list "$sym" "${REQUIRED_Y[@]}" || REQUIRED_Y+=( "$sym" )
  done
fi
for sym in ${extra_off[@]+"${extra_off[@]}"}; do
  in_list "$sym" ${REQUIRED_OFF[@]+"${REQUIRED_OFF[@]}"} || REQUIRED_OFF+=( "$sym" )
done

extra_names=()
for d in ${extra_srcs[@]+"${extra_srcs[@]}"}; do
  [ -d "$d" ] || { echo "!! EXTRA_SRC: no such directory '$d'" >&2; exit 1; }
  name="$(basename "$d")"
  case "$name" in
    ""|*[![:lower:][:digit:]_-]*) echo "!! EXTRA_SRC: '$name' is not a driver directory name ([a-z0-9_-])" >&2; exit 1 ;;
  esac
  if in_list "$name" ${extra_names[@]+"${extra_names[@]}"}; then
    echo "!! EXTRA_SRC: two directories named '$name'" >&2; exit 1
  fi
  [ -f "$d/Kconfig" ] || { echo "!! EXTRA_SRC: '$d' has no Kconfig" >&2; exit 1; }
  [ -f "$d/Kbuild" ] || [ -f "$d/Makefile" ] \
    || { echo "!! EXTRA_SRC: '$d' has neither a Kbuild nor a Makefile" >&2; exit 1; }
  extra_names+=( "$name" )
done

# Rust support. The image carries rustc and cargo at RUST_CHANNEL; the
# container adds rust-src, rustfmt, libclang and bindgen. The tag stays in the
# reference so a `docker images` listing still says which Rust it is.
RUST_KERNEL=0
if in_list RUST "${REQUIRED_Y[@]}"; then
  RUST_KERNEL=1
  for v in RUST_CHANNEL BINDGEN_VERSION RUST_IMAGE RUST_IMAGE_DIGEST_AMD64 RUST_IMAGE_DIGEST_ARM64; do
    [ -n "${!v:-}" ] || { echo "!! $v is not set; PINS should define it" >&2; exit 1; }
  done
  case "$RUST_IMAGE" in
    *:"$RUST_CHANNEL"-*) ;;
    *) echo "!! RUST_IMAGE '$RUST_IMAGE' is not the RUST_CHANNEL $RUST_CHANNEL image; PINS pins both" >&2; exit 1 ;;
  esac
  if [ "$ARCH" = arm64 ]; then
    BUILDER_IMG="$RUST_IMAGE@$RUST_IMAGE_DIGEST_ARM64"
  else
    BUILDER_IMG="$RUST_IMAGE@$RUST_IMAGE_DIGEST_AMD64"
  fi
fi

mkdir -p "$OUT" "$CCACHE_DIR"

# The variant's inputs, staged into $OUT/.extra, which the container mounts
# read-only. Fragments keep their order in the file names; their symbols
# already travel in REQUIRED_Y and REQUIRED_OFF, the copies are for the record.
extra_dir="$OUT/.extra"
rm -rf "$extra_dir"
mkdir -p "$extra_dir/config" "$extra_dir/src"
i=0
for frag in ${extra_configs[@]+"${extra_configs[@]}"}; do
  i=$((i + 1))
  cp "$frag" "$extra_dir/config/$i-$(basename "$frag")"
done
for d in ${extra_srcs[@]+"${extra_srcs[@]}"}; do
  cp -R "$d" "$extra_dir/src/$(basename "$d")"
done
if [ "${#extra_configs[@]}" -gt 0 ] || [ "${#extra_srcs[@]}" -gt 0 ]; then
  echo ">> variant: ${#extra_y[@]} symbols on, ${#extra_off[@]} off, sources: ${extra_names[*]+${extra_names[*]}}"
fi

# The corresponding source of this build, staged for the container to pack
# into $OUT/source with the upstream tarball and the .config. A variant's
# fragments and driver directories go in with it: they are built into the
# kernel, so whoever is given the kernel is owed them too.
src_tree="$OUT/.source-tree"
rm -rf "$src_tree" "$OUT/source"
mkdir -p "$src_tree/kernel" "$OUT/source"
trap 'rm -rf "$src_tree"' EXIT
cp "$repo_root/PINS" "$repo_root/LICENSE" "$src_tree/"
cp "$here/build-kernel.sh" "$here/inputs-hash.sh" "$src_tree/kernel/"
cp -R "$here/keys" "$src_tree/kernel/keys"
rebuild="ARCH=$ARCH PROFILE=$PROFILE"
extra_note=""
if [ "${#extra_configs[@]}" -gt 0 ] || [ "${#extra_srcs[@]}" -gt 0 ]; then
  mkdir -p "$src_tree/extra"
  cp -R "$extra_dir/config" "$extra_dir/src" "$src_tree/extra/"
  ec="$(cd "$src_tree" && find extra/config -type f | LC_ALL=C sort | paste -sd: -)"
  es="$(cd "$src_tree" && find extra/src -mindepth 1 -maxdepth 1 -type d | LC_ALL=C sort | paste -sd: -)"
  [ -z "$ec" ] || rebuild="$rebuild EXTRA_CONFIG=\$PWD/${ec//:/:\$PWD/}"
  [ -z "$es" ] || rebuild="$rebuild EXTRA_SRC=\$PWD/${es//:/:\$PWD/}"
  extra_note="
      extra/, the config fragments and driver sources built into this kernel"
fi
cat > "$OUT/source/SOURCE" <<EOF
Corresponding source for the Linux $KVER kernel built for $ARCH, profile
$PROFILE, by brig-sh/boot-assets. The kernel is licensed GPL-2.0-only.

  linux-$KVER.tar.xz
      upstream source from cdn.kernel.org, unmodified,
      sha256 $KVER_SHA256
  linux-$KVER.tar.sign
      kernel.org signature over the uncompressed tarball
  config
      the .config the kernel was built with
  build.tar.gz
      kernel/build-kernel.sh, the build script
      kernel/inputs-hash.sh, which names the build in the registry tag
      PINS, the pinned versions it reads
      kernel/keys, the keys it checks the tarball against$extra_note
      LICENSE, the Apache-2.0 license of the build scripts and PINS

The build ran in the $BUILDER_IMG container.

To rebuild from the files here (needs docker). The script checks the
tarball against the sha256 above and the signature before it unpacks it.
Without KERNEL_TARBALL_DIR it fetches the tarball from cdn.kernel.org.

  mkdir build && tar -xzf build.tar.gz -C build && cd build
  KERNEL_TARBALL_DIR=\$PWD/.. $rebuild \\
    OUT=\$PWD/dist kernel/build-kernel.sh
EOF

# A local copy of the upstream tarball, verified like a downloaded one.
tarball_mount=()
local_tarball=0
if [ -n "${KERNEL_TARBALL_DIR:-}" ]; then
  for f in "linux-$KVER.tar.xz" "linux-$KVER.tar.sign"; do
    [ -s "$KERNEL_TARBALL_DIR/$f" ] || {
      echo "!! KERNEL_TARBALL_DIR: no $f in '$KERNEL_TARBALL_DIR'" >&2; exit 1; }
  done
  tarball_mount=( -v "$(cd "$KERNEL_TARBALL_DIR" && pwd)":/tarball:ro )
  local_tarball=1
fi

JOBS="${JOBS:-$(docker run --rm --platform "$docker_platform" "$BUILDER_IMG" nproc)}"

echo ">> building Linux $KVER $kernel_out ($PROFILE profile, $docker_platform, $JOBS jobs, ccache=$CCACHE_DIR)"

docker run --rm --platform "$docker_platform" \
  -e KVER="$KVER" -e KVER_SHA256="$KVER_SHA256" -e JOBS="$JOBS" \
  -e KBUILD_ARCH="$kbuild_arch" -e KERNEL_SRC="$kernel_src" -e KERNEL_OUT="$kernel_out" \
  -e REQUIRED_Y="${REQUIRED_Y[*]}" -e REQUIRED_Y_IF_DEFINED="${REQUIRED_Y_IF_DEFINED[*]}" \
  -e MAX_IMAGE_MB="$MAX_IMAGE_MB" -e MAX_VMLINUX_MB="$MAX_VMLINUX_MB" \
  -e PROFILE="$PROFILE" -e REQUIRED_OFF="${REQUIRED_OFF[*]+${REQUIRED_OFF[*]}}" \
  -e RUST_KERNEL="$RUST_KERNEL" -e RUST_CHANNEL="${RUST_CHANNEL:-}" \
  -e BINDGEN_VERSION="${BINDGEN_VERSION:-}" -e LOCAL_TARBALL="$local_tarball" \
  -v "$OUT":/out -v "$CCACHE_DIR":/ccache -v "$extra_dir":/extra:ro \
  -v "$here/keys":/keys:ro -v "$src_tree":/srctree:ro \
  ${tarball_mount[@]+"${tarball_mount[@]}"} \
  "$BUILDER_IMG" bash -euxo pipefail -c '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    # dwarves provides pahole, which generates the BTF from the DWARF info.
    apt-get install -y -qq --no-install-recommends \
      build-essential bc bison flex libssl-dev libelf-dev dwarves \
      cpio xz-utils wget kmod ccache python3 ca-certificates gpg gpgv
    if [ "$RUST_KERNEL" = 1 ]; then
      # The kernel Rust build: rust-src (the core and alloc sources it
      # compiles itself), rustfmt (bindings formatting), and bindgen-cli at
      # the pinned version, which needs libclang. The unversioned
      # libclang-dev of bookworm is 14, below the 15 the kernel needs
      # (scripts/min-tool-version.sh llvm); libclang-16-dev is in bookworm
      # main, and LIBCLANG_PATH points bindgen at it.
      apt-get install -y -qq --no-install-recommends libclang-16-dev llvm-16
      export LIBCLANG_PATH=/usr/lib/llvm-16/lib PATH=/usr/lib/llvm-16/bin:$PATH
      rustup component add rust-src rustfmt
      # Installed into the ccache volume, which CI keeps between runs, so
      # bindgen is built from source once per version.
      cargo install -q --locked --root /ccache/cargo bindgen-cli --version "$BINDGEN_VERSION"
      export PATH=/ccache/cargo/bin:$PATH
      rustc --version | grep -q " $RUST_CHANNEL " || {
        echo "!! builder rustc is $(rustc --version), PINS RUST_CHANNEL is $RUST_CHANNEL" >&2; exit 1; }
      bindgen --version | grep -q " $BINDGEN_VERSION$" || {
        echo "!! bindgen is $(bindgen --version), PINS BINDGEN_VERSION is $BINDGEN_VERSION" >&2; exit 1; }
    fi
    export PATH=/usr/lib/ccache:$PATH
    export CCACHE_DIR=/ccache CCACHE_MAXSIZE=5G
    ccache -z >/dev/null || true

    cd /usr/src
    SER="v${KVER%%.*}.x"
    if [ "$LOCAL_TARBALL" = 1 ]; then
      cp "/tarball/linux-$KVER.tar.xz" "/tarball/linux-$KVER.tar.sign" .
    else
      wget -q "https://cdn.kernel.org/pub/linux/kernel/$SER/linux-$KVER.tar.xz"
      wget -q "https://cdn.kernel.org/pub/linux/kernel/$SER/linux-$KVER.tar.sign"
    fi

    # Verify BEFORE unpacking, not after. Everything downstream -- the .config
    # gates, the BTF check, the boot magic, the signature over the finished
    # bundle -- describes whatever came out of this tarball, so this is the one
    # place where the identity of the source can still be established. A
    # mismatch is fatal and says both digests, because the usual cause is a
    # KVER bump whose KVER_SHA256 was not bumped with it.
    echo "$KVER_SHA256  linux-$KVER.tar.xz" > linux.sha256
    if ! sha256sum -c linux.sha256; then
      echo "!! linux-$KVER.tar.xz does not match the digest pinned in PINS" >&2
      echo "   expected: $KVER_SHA256" >&2
      echo "   got:      $(sha256sum "linux-$KVER.tar.xz" | cut -d" " -f1)" >&2
      echo "   refusing to build a kernel from an unverified tarball" >&2
      exit 3
    fi
    # The digest ties the tarball to the pin; the signature shows that a
    # stable maintainer released it. The maintainer signs the uncompressed
    # tarball, so gpgv reads it through xz, and trusts only the keys in
    # kernel/keys, dearmored because gpgv takes a binary keyring.
    gpg --dearmor < /keys/kernel-stable-signers.asc > /tmp/kernel-stable-signers.gpg
    if ! xz -dc "linux-$KVER.tar.xz" | gpgv --keyring /tmp/kernel-stable-signers.gpg "linux-$KVER.tar.sign" -; then
      echo "!! linux-$KVER.tar.sign is not a good signature from a key in kernel/keys" >&2
      echo "   refusing to build a kernel that no stable maintainer signed" >&2
      exit 3
    fi

    # The same verified bytes go with the kernel as its source.
    cp "linux-$KVER.tar.xz" "linux-$KVER.tar.sign" /out/source/

    tar -xf "linux-$KVER.tar.xz"
    cd "linux-$KVER"

    # EXTRA_SRC: each directory becomes drivers/<name>, sourced inside the
    # Device Drivers menu (before its closing endmenu) and descended into
    # from drivers/Makefile. Its own Kbuild decides what it builds, keyed on
    # the symbols its Kconfig defines.
    for d in /extra/src/*; do
      [ -d "$d" ] || continue
      n=$(basename "$d")
      [ ! -e "drivers/$n" ] || {
        echo "!! drivers/$n already exists in linux $KVER; rename that EXTRA_SRC directory" >&2; exit 2; }
      cp -R "$d" "drivers/$n"
      python3 - "$n" <<"PY"
import sys
p = "drivers/Kconfig"
s = open(p).read()
i = s.rstrip().rfind("endmenu")
assert i > 0, "drivers/Kconfig has no closing endmenu"
open(p, "w").write(s[:i] + "source \"drivers/%s/Kconfig\"\n\n" % sys.argv[1] + s[i:])
PY
      echo "obj-y += $n/" >> drivers/Makefile
    done

    export ARCH="$KBUILD_ARCH"
    if [ "$RUST_KERNEL" = 1 ]; then
      # The kernel judges the toolchain itself and says why it refuses one.
      # Kconfig runs the same check silently and leaves CONFIG_RUST off on
      # failure, which the gate below would report as a bare "RUST is NOT =y".
      make rustavailable || {
        echo "!! the kernel rejects this Rust toolchain for linux $KVER (see above)" >&2; exit 2; }
    fi
    for sym in $REQUIRED_Y_IF_DEFINED; do
      if grep -rqx --include="Kconfig*" "config $sym" .; then
        REQUIRED_Y="$REQUIRED_Y $sym"
      fi
    done
    make defconfig
    cp .config /out/defconfig.base

    # BTF needs the DWARF "Debug information" choice active, so clear the
    # conflicting members first; olddefconfig would otherwise keep NONE.
    ./scripts/config --disable DEBUG_INFO_NONE
    ./scripts/config --disable DEBUG_INFO_REDUCED
    ./scripts/config --disable DEBUG_INFO_SPLIT

    # Flip the required options on. Idempotent; olddefconfig resolves the deps.
    for sym in $REQUIRED_Y; do
      ./scripts/config --enable "$sym"
    done
    # The minimal and nested profiles drop the physical-machine drivers, and
    # on arm64 every SoC platform the source tree lists.
    # A platform a variant turns on stays on.
    if [ "$PROFILE" != desktop ] && [ "$KBUILD_ARCH" = arm64 ]; then
      for sym in $(awk "/^config ARCH_/ {print \$2}" arch/arm64/Kconfig.platforms); do
        case " $REQUIRED_Y " in *" $sym "*) ;; *) REQUIRED_OFF="$REQUIRED_OFF $sym" ;; esac
      done
    fi
    for sym in $REQUIRED_OFF; do
      ./scripts/config --disable "$sym"
    done
    case " $REQUIRED_OFF " in
      *" MODULES "*)
        # Resolving the config with MODULES off promotes every =m to =y, so
        # the kernel would grow by whatever the profile builds as a module and
        # never ships. Resolve it with modules on, turn each =m off, and only
        # then drop MODULES; the REQUIRED_OFF gate below checks the result.
        ./scripts/config --enable MODULES
        make olddefconfig
        sed -i "s/^\(CONFIG_[A-Z0-9_]*\)=m$/# \1 is not set/" .config
        ./scripts/config --disable MODULES
        ;;
    esac
    make olddefconfig
    # Built in is not enough for an LSM: one left out of the boot-time list
    # is never initialised. defconfig lists landlock already (checked below);
    # "bpf" is appended so a BPF LSM program can attach, as the introspecting
    # guest kernel has it. Appended, not prepended: landlock and the rest keep
    # their order, and the BPF hooks run after them.
    lsm=$(sed -n "s/^CONFIG_LSM=\"\(.*\)\"$/\1/p" .config)
    case ",$lsm," in
      *,bpf,*) ;;
      *) ./scripts/config --set-str LSM "$lsm,bpf"; make olddefconfig ;;
    esac

    # Hard gate: every REQUIRED_Y symbol must actually be =y now.
    fail=0
    for sym in $REQUIRED_Y; do
      if ! grep -q "^CONFIG_${sym}=y$" .config; then
        echo "!! CONFIG_${sym} is NOT =y (got: $(grep "CONFIG_${sym}\b" .config || echo unset))" >&2
        fail=1
      fi
    done
    [ "$fail" = 0 ] || { echo "!! required built-ins missing -- aborting" >&2; exit 2; }
    # Built in is not enough: an LSM left out of the boot-time list is never
    # initialised, and landlock_create_ruleset then fails with EOPNOTSUPP.
    grep -q "^CONFIG_LSM=\".*landlock" .config \
      || { echo "!! landlock is not in CONFIG_LSM ($(grep "^CONFIG_LSM=" .config))" >&2; exit 2; }
    grep -q "^CONFIG_LSM=\".*bpf" .config \
      || { echo "!! bpf is not in CONFIG_LSM ($(grep "^CONFIG_LSM=" .config))" >&2; exit 2; }

    # And every REQUIRED_OFF symbol must be gone: a select from something that
    # stayed would otherwise put it back without a word.
    for sym in $REQUIRED_OFF; do
      if grep -q -E "^CONFIG_${sym}=(y|m)$" .config; then
        echo "!! CONFIG_${sym} is still $(grep -E "^CONFIG_${sym}=" .config | cut -d= -f2), the $PROFILE profile switches it off" >&2
        fail=1
      fi
    done
    [ "$fail" = 0 ] || { echo "!! $PROFILE profile drivers came back -- aborting" >&2; exit 2; }

    make -j"$JOBS" CC="ccache gcc" "$(basename "$KERNEL_SRC")"

    # Every staged directory must have put something into the kernel. A
    # directory whose symbol stayed off builds an empty archive, and the
    # variant would ship without the driver it exists for.
    for d in /extra/src/*; do
      [ -d "$d" ] || continue
      n=$(basename "$d")
      [ -n "$(ar t "drivers/$n/built-in.a" 2>/dev/null)" ] || {
        echo "!! drivers/$n linked nothing into the kernel; is its symbol in EXTRA_CONFIG?" >&2; exit 4; }
    done

    # BTF must have been generated; an empty section means pahole was missing
    # or failed, and the guest tooling would silently lose CO-RE.
    grep -q "^CONFIG_DEBUG_INFO_BTF=y$" .config || { echo "!! BTF not enabled" >&2; exit 4; }

    # Size gate: the shipped kernel must not carry DWARF.
    sz_mb=$(( $(stat -c %s "$KERNEL_SRC") / 1024 / 1024 ))
    if [ "$sz_mb" -gt "$MAX_IMAGE_MB" ]; then
      echo "!! $KERNEL_OUT is ${sz_mb}MB > ${MAX_IMAGE_MB}MB cap (debug info leaked?)" >&2
      exit 5
    fi

    cp "$KERNEL_SRC" "/out/$KERNEL_OUT"

    # The ELF for introspectors and PVH boots: DWARF out, .symtab and .BTF
    # kept. --strip-debug removes the .debug_* sections and leaves the rest,
    # which is exactly the split the shipped image already relies on. An
    # introspector that cannot find .BTF or the symbol table falls back to
    # nothing, so both are checked here by name.
    objcopy --strip-debug vmlinux /out/vmlinux
    # The section list is read whole before it is searched: piped into grep
    # -q under pipefail, readelf can take a SIGPIPE after the match and fail
    # the check on a vmlinux that has the section.
    sections=$(readelf -S /out/vmlinux)
    for sec in .BTF .symtab; do
      grep -q " $sec " <<< "$sections" || {
        echo "!! vmlinux lost its $sec section" >&2; exit 4; }
    done
    vm_mb=$(( $(stat -c %s /out/vmlinux) / 1024 / 1024 ))
    if [ "$vm_mb" -gt "$MAX_VMLINUX_MB" ]; then
      echo "!! vmlinux is ${vm_mb}MB > ${MAX_VMLINUX_MB}MB cap (debug info leaked?)" >&2
      exit 5
    fi
    ls -l /out/vmlinux

    cp .config /out/config
    cp .config /out/source/config
    tar --sort=name --owner=0 --group=0 --numeric-owner --mtime=@0 \
      -C /srctree -cf - . | gzip -n > /out/source/build.tar.gz
    echo "$KVER" > /out/KVER
    # What a variant added: each fragment, and each source directory as the
    # sha256 of its sorted file list with their digests.
    rm -f /out/EXTRA
    for f in /extra/config/*; do
      [ -f "$f" ] || continue
      echo "config $(basename "$f" | cut -d- -f2-) $(sha256sum < "$f" | cut -d" " -f1)" >> /out/EXTRA
    done
    for d in /extra/src/*; do
      [ -d "$d" ] || continue
      sum=$(cd "$d" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sha256sum | cut -d" " -f1)
      echo "src $(basename "$d") $sum" >> /out/EXTRA
    done
    diff -u /out/defconfig.base .config > /out/config.diff || true
    rm -f /out/defconfig.base
    ccache -s | sed "s/^/   ccache: /" || true
    ls -l "/out/$KERNEL_OUT"
  '

echo ">> OK. kernel $(cat "$OUT/KVER")"

# Boot-header check on the host, so a truncated or wrongly-named artifact never
# reaches the registry. Both bootloaders read a fixed magic at a fixed offset.
python3 - "$OUT/$kernel_out" "$ARCH" <<'PY'
import sys
path, arch = sys.argv[1], sys.argv[2]
d = open(path, "rb").read()
if arch == "arm64":
    off, want, why = 0x38, b"ARMd", "VZLinuxBootLoader-ready"
else:
    off, want, why = 0x202, b"HdrS", "bzImage setup header"
got = d[off:off + len(want)]
assert got == want, "bad magic at 0x%x: %r, expected %r" % (off, got, want)
print("   %s  %.1f MB  magic@0x%x=%s (%s)"
      % (path, len(d) / 1024 / 1024, off, want.decode(), why))
PY
echo "   $OUT/vmlinux       (ELF, DWARF stripped, .BTF and .symtab kept)"
echo "   $OUT/config        (final .config)"
echo "   $OUT/config.diff   (defconfig -> final delta)"
echo "   $OUT/source/       (corresponding source: tarball, signature, config, build.tar.gz)"
