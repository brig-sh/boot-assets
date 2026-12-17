# boot-assets

To boot an OCI image that was never built to be a guest, something has to
supply a kernel and an initrd. The image cannot: it carries neither, and we
deliberately do not let it nominate a file on the host. So it is the runtime's
job to bring them, and this repo is where they are built.

We build two things per guest architecture -- the Linux kernel and the generic
container-boot initrd -- and publish them to GHCR as an OCI artifact per host
platform. [hull](https://github.com/brig-sh/hull)
and [brig](https://github.com/brig-sh/brig) fetch the bundle for the host they
are running on and point the boot annotations at it.

## What is in a bundle

| File | What it is |
| --- | --- |
| `Image` / `bzImage` | The guest kernel. `Image` on arm64, `bzImage` on x86_64, which is how the runtimes look it up |
| `container-initrd` | The generic boot initrd -- one static `urunit`, with `init` and `urunit-agent` as links to it, in an uncompressed cpio |
| `KVER`, `bundle.json` | Kernel version, and the provenance of everything else |

That is the whole bundle, and the list is deliberately short. Everything that
goes into it is here: the kernel config and its gates
(`kernel/build-kernel.sh`), the initrd assembly (`initrd/`, `urunit/`), the
pins and the workflows that publish. `make kernel` and `make initrd` rebuild
either from a clone. `urunit` is not a
layer of its own: it travels inside `container-initrd`, which is where the guest
takes it from. A loose second copy would be two artifacts that have to agree,
with only the initrd's copy actually booting.

The interesting one is `container-initrd`. The kernel is handed it as `rdinit`,
and urunit, as `/init` on every host, mounts the image's root -- virtiofs, or an overlay on a read-only and a
writable disk -- switches to it, and runs the image's command as its child. The
image itself is never rebuilt or modified. The same binary is the exec agent
inside the guest, which is what makes `hull exec` work against a stock image,
and it stops the application on the VM's ACPI power button.

Two properties of that file are contracts, not preferences:

- It stays **uncompressed**. hull appends the container's argv, environment and
  network identity to a private copy of it at run time, and concatenated cpio
  archives only work because the kernel's initramfs loader walks them in
  sequence. A gzipped initrd would accept the append and boot without it.
- It holds `/urunit` and the links `/init` and `/urunit-agent` to
  it, the layout of urunc's `packaging/container-initrd` at `URUNC_REF`. urunit
  picks its role from the name it runs under.

`build-container-initrd.sh` checks both before it writes anything.

## Registry layout

```
ghcr.io/brig-sh/boot-assets:<version>-<commit>-<os>-<arch>      immutable, every commit on main
ghcr.io/brig-sh/boot-assets:<version>-<os>-<arch>               immutable, first commit at a version
ghcr.io/brig-sh/boot-assets:<os>-<arch>                         moving, tracks main
ghcr.io/brig-sh/boot-assets:<...>-<os>-<arch>-nested            the nested flavor, same three tags
ghcr.io/brig-sh/guest-kernel:<profile>-<arch>-<kver>-i<inputs>  immutable, one per kernel inputs
ghcr.io/brig-sh/guest-kernel:<profile>-<arch>                   moving
ghcr.io/brig-sh/guest-kernel:<profile>-<arch>-<kver>-i<inputs>-source
                                                                the kernel's source, see License
```

All three are signed with cosign, keylessly, by the workflow that published them.
To check a bundle before you boot it:

```
cosign verify \
  --certificate-identity-regexp '^https://github\.com/brig-sh/boot-assets/\.github/workflows/build-assets\.yml@refs/heads/main$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/brig-sh/boot-assets:linux-arm64
```

The certificate names the workflow and the commit it ran on, and the run's
logs are public. For the kernel, use `build-kernel.yml` and
`ghcr.io/brig-sh/guest-kernel`.

The media types (`application/vnd.nofire.hull-assets.*`,
`application/vnd.nofire.hull-kernel.*`) and the `sh.brig.hull-*` annotation
keys keep the names the runtimes already read.

Platforms are `darwin-arm64`, `linux-arm64` and `linux-amd64`.

Every publish pushes two flavors of each bundle with the same initrd. The
default one carries the `minimal` kernel. The nested one, tagged with
`-nested` appended, carries the `nested` kernel, for a guest that runs VMs of
its own (see [Kernel profiles](#kernel-profiles)). `bundle.json` and the
`sh.brig.hull-assets.flavor` annotation name the flavor.

`<commit>` is the first seven hex digits of the commit the bundle was built
from. `<inputs>` is the kernel's inputs hash: a change to the kernel
configuration keeps the kernel version, so the version alone does not name one
build, and a change that does not touch the kernel keeps the hash and reuses
the kernel already published. `bundle.json` in each bundle names the kernel by
tag and digest.

`darwin-arm64` and `linux-arm64` carry the same bytes at the moment. The guest
is Linux on both, and the kernel has the PCI *and* MMIO virtio transports built
in, so one build serves Vz, hvi and QEMU. They are separate tags so that the two
can diverge later without any consumer changing what it asks for.

The `guest-kernel` artifact holds more than the bundle takes from it: the boot
image (`Image` or `bzImage`), the ELF `vmlinux` with its DWARF stripped and its
symbol table and `.BTF` kept, the exact `config`, and `KVER`. The bundle carries
the boot image and the initrd alone. A consumer that reasons about the running
kernel from outside, an introspector resolving symbols and struct layouts, or a
VMM that boots an ELF through PVH, pulls `guest-kernel` at the digest `PINS`
records and gets the same kernel the bundle boots.

One artifact per platform rather than one multi-platform index, because
`oras manifest index create` takes each child's platform from its config blob,
and an OCI artifact has an empty config. The descriptors come out with no
platform and a platform-matching client resolves nothing. A tag per platform
costs the consumer one string concatenation and fails loudly instead.

## Building

```
make bundle ARCH=arm64          # kernel + initrd (and the agent it needs) into dist/arm64
make initrd ARCH=arm64          # just the initrd (and the agent it needs)
make push PLATFORM=darwin-arm64 KERNEL_SOURCE=<ref@digest>
                                # push dist/arm64 as the darwin-arm64 bundle (see License)
make lint
```

The kernel is the only slow part -- 15 to 40 minutes cold, minutes with a warm
ccache. Everything else takes well under two, which is why CI publishes the
kernel separately (`build-kernel.yml`) and the bundles pull back the digest
`PINS` records (`build-assets.yml`). A change to the init scripts, or a bump of
the pinned urunc, does not rebuild a kernel that would come out byte-identical.

`build-kernel.sh` hard-gates the built-ins the boot path needs, that BTF was
generated, the boot magic and a size cap, and for the minimal profile that the
dropped drivers stay dropped. A `.config` that silently demotes `VIRTIO_FS` to
`=m`, or a build that leaks DWARF into the shipped image (the ~400MB failure
mode), fails here rather than in someone's guest.

### Kernel profiles

`PROFILE` picks the kernel, with `make kernel PROFILE=desktop` or the `profile`
input of `build-kernel.yml`:

- `minimal` is the default, and the kernel the default bundle carries. It is a
  headless guest with only the virtual hardware a VMM presents. The
  physical-machine drivers `defconfig` builds in are switched off: GPUs, sound,
  USB, HID, Wi-Fi, Ethernet NICs, SATA, laptop platform drivers, and on arm64
  every SoC platform. So is what a sandbox guest never uses: SCSI and MD/DM,
  NFS, 9p and FAT, suspend and hibernation, cpufreq, the VT and framebuffer
  console, kexec and crash dumps, NUMA, and `/dev/mem`, `/dev/port`,
  `/proc/kcore` and debugfs. tracefs stays, and so do kprobe events.
- `desktop` is opt-in. It adds virtio-gpu, USB HID and evdev for a Wayland GUI
  guest, and keeps `defconfig`'s hardware drivers.
- `nested` is the kernel of the nested bundle. It is `minimal` plus what a guest needs to run VMs of
  its own: KVM (with the Intel and AMD backends on x86_64), vhost-net and
  vhost-vsock, TUN and macvtap, and user namespaces for a rootless runtime
  inside.
  `/dev/kvm` appears only when the VMM exposes the virtualization extensions:
  EL2 on arm64 (Vz with nested virtualization on macOS 15 and an M3 or later,
  or hvi `--nested-virt`), VMX or SVM on x86_64 (`nested=1` in the host's
  `kvm_intel` or `kvm_amd`, and `nested=on` in cloud-hypervisor's `--cpus`).
  With no udev in the guest it is `root:root 0600`.

All three carry container networking, the memory and BPF cgroup controllers,
virtio-rng, BTF, and the tracing built-ins an eBPF producer attaches to (the
function tracer and syscall tracepoints, kprobes, the BPF JIT and the BPF LSM,
which is also in the boot-time LSM list). Those are inert until a program is
loaded, which takes root in the guest; they are there so one kernel serves the
stock guest and an introspected one.

### Variants

A variant is a profile plus config fragments and driver sources of your own,
built by the same script and held to the same gates:

```
make kernel EXTRA_CONFIG=my.config EXTRA_SRC=path/to/mydriver
make kernel-example             # the example in kernel/example
```

- `EXTRA_CONFIG` is a colon-separated list of fragments, applied after the
  profile. `CONFIG_X=y` lines must come out `=y`; `CONFIG_X=n` and
  `# CONFIG_X is not set` lines must come out unset. `=m` is refused, since the
  guest has no modprobe. A fragment can turn on what the profile turns off, but
  cannot turn off what every kernel here needs.
- `EXTRA_SRC` is a colon-separated list of driver directories, each with a
  `Kconfig` and a `Kbuild`. Each is copied into the tree as `drivers/<name>`
  before configuration, and the build fails if it links nothing into the
  kernel.

A fragment with `CONFIG_RUST=y` builds in the Rust image `PINS` names, with the
bindgen and libclang the kernel's Rust support needs. A fragment that turns
`MODULES` off drops what the profile would have built as modules. The build
writes `EXTRA` beside the kernel: each fragment and source directory with its
sha256. The fragments and directories themselves go into
`source/build.tar.gz`, the kernel's corresponding source (see
[License](#license)).

`kernel/example` is the minimal kernel with Rust, one Rust driver built in and
modules off. CI builds it on both architectures for every pull request that
touches the kernel build, and publishes nothing.

## Fetching

hull and brig fetch the bundle themselves when the assets are not on disk. To do
it by hand -- seeding a machine, pinning a version, or checking what the registry
is actually serving:

```
./oci/pull-bundle.sh            # latest, into this host's asset directory
./oci/pull-bundle.sh v0.1.0     # a specific version
```

The destination follows the runtimes: `~/.hull/assets` on macOS,
`${XDG_DATA_HOME:-~/.local/share}/brig/assets` on Linux, overridden by
`HULL_BOOT_ASSETS` / `BRIG_BOOT_ASSETS`. The packages are public, so `oras`
needs no credentials to pull them.

## Pins

Everything upstream is pinned to an exact commit or digest in [`PINS`](PINS).
This is not tidiness -- the bundle has to match the runtime that consumes it.
The initrd payload layout is a contract with urunc's
`AugmentInitrdForContainerBoot`, and the agent wire protocol is a contract with
hull's exec path. On a floating branch those drift apart between a hull release
and an asset rebuild, and the symptom is a guest that boots fine and then
refuses to exec.

`URUNC_REF` must equal the commit hull's `internal/urunckeys/go.mod` replaces
`github.com/urunc-dev/urunc` with, the urunc the Linux bundle ships.
`URUNIT_REF` must equal `URUNIT_REF` in community-images' `images/agent.mk`,
and the urunit that urunc's `urunit.pin` names at `URUNC_REF`. boot-assets
moves first and publishes; hull and community-images follow it to the same
commits. `ci/check-pin-coherence.sh` fails on a pin that is wrong here, and
reports a consumer that has not followed yet; `COHERENCE_STRICT=1` fails on
that too.

Nothing is published by hand. Every change merged to `main` publishes:
`build-kernel.yml` builds and signs the kernel when its inputs changed (the tag
carries their hash, `kernel/inputs-hash.sh`), and `build-assets.yml` pulls the
kernel for its tree by that tag, checks the signature, and publishes the
bundles. A kernel bump is one commit, `KVER` and `KVER_SHA256`; the bundle
follows once the kernel is published. `bundle.json` in every bundle records the
commit and the kernel's digest.

Renovate opens the `KVER` bump for every release of the longterm series the
kernel follows, and keeps the SHA-pinned actions current. The urunc and urunit
pins move by hand, together with hull and community-images.

Sources, each at the commit `PINS` names:

- [NOFireAI/urunc_fork](https://github.com/NOFireAI/urunc_fork), branch
  `brig` -- the initrd layout and the `urunit.conf` format
- [NOFireAI/urunit](https://github.com/NOFireAI/urunit) -- the binary the
  initrd is made of
- the Linux kernel from kernel.org, checked against `KVER_SHA256`

## Status

The arm64 path is the one in daily use. The x86_64 kernel boots end to end
under cloud-hypervisor and QEMU through urunc, which is how brig's Linux bundle
runs it.

## License

The scripts, workflows and docs in this repo are Apache-2.0, see
[LICENSE](LICENSE). What they build is licensed separately:

| Artifact | License | Source |
| --- | --- | --- |
| The kernel (`Image`, `bzImage`, `vmlinux`) | GPL-2.0-only | `guest-kernel:<tag>-source`, see below |
| `urunit` in `container-initrd` | Apache-2.0 | [NOFireAI/urunit](https://github.com/NOFireAI/urunit) at `URUNIT_REF` |
| musl, statically linked into `urunit` | MIT | Alpine's `musl` package, in the build image `urunit/build-urunit.sh` names |

The kernel is published as a binary, so GPL-2.0 section 3 applies. Every
kernel `build-kernel.yml` publishes has its corresponding source in the same
GHCR package, under the kernel's immutable tag with `-source` appended:

| File | What it is |
| --- | --- |
| `linux-<kver>.tar.xz`, `.tar.sign` | The upstream tarball, unmodified, and kernel.org's signature. The build checks both before it unpacks the tarball |
| `config` | The `.config` the kernel was built with |
| `build.tar.gz` | `kernel/build-kernel.sh`, `kernel/inputs-hash.sh`, `PINS`, `kernel/keys` and `LICENSE`; a variant's fragments and driver directories under `extra/` |
| `SOURCE` | What these are, the builder image, and the command that rebuilds the kernel from them |

The build scripts in `build.tar.gz` are Apache-2.0, so the artifact's
`org.opencontainers.image.licenses` is `GPL-2.0-only AND Apache-2.0`.

The kernel's manifest names that artifact by digest in its
`sh.brig.hull-kernel.source` annotation. Each bundle does the same in
`sh.brig.hull-assets.kernel-source` and in `bundle.json`. `push-bundle.sh`
refuses to publish a bundle whose kernel has no source recorded.

To fetch the source of the kernel a bundle carries:

```
src=$(oras manifest fetch ghcr.io/brig-sh/boot-assets:linux-arm64 \
  | jq -r '.annotations["sh.brig.hull-assets.kernel-source"]')
oras pull "$src" --output kernel-source
cat kernel-source/SOURCE
```

`make kernel` writes the same files to `dist/<arch>/source/`. Whoever
publishes a variant built from these scripts publishes that directory with it.
The directory holds the variant's own driver sources, and those are part of the
kernel too. `make push` needs `KERNEL_SOURCE`, the digest reference of that
published source:

```
make push PLATFORM=linux-arm64 KERNEL_SOURCE=ghcr.io/<org>/<repo>@sha256:<digest>
```

## AI policy

AI-assisted development is welcome in boot-assets. See [AI_POLICY.md](AI_POLICY.md).
