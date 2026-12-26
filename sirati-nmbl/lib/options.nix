# NixOS Module Options for NMBL (NixOS Minimal BootLoader)
# This file defines all configuration options available for the bootloader

{ config, lib, pkgs, utils, ... }:

let
  cfg = config.boot.nmbl;

  # Recovery only needs native Btrfs inspection/repair.  Omitting the
  # ext-to-Btrfs converter avoids pulling the complete e2fsprogs runtime
  # into a space-constrained rescue image.
  minimalBtrfsProgs = pkgs.btrfs-progs.overrideAttrs (old: {
    configureFlags = (old.configureFlags or [ ]) ++ [ "--disable-convert" ];
    buildInputs = lib.filter (input: input != pkgs.e2fsprogs.dev)
      (old.buildInputs or [ ]);
  });

  # Storage stacks in use; the rescue only ships tools for these.
  rescueStorage = import ./rescue/storage-features.nix { inherit lib config; };

  # Filesystem-driver modules derived from `config.fileSystems.*.fsType`.
  # NMBL has no udev to auto-load drivers on mount(2), so anything that
  # gets mounted before kexec must appear in the explicit-load list.
  # Pure function over `lib` + `config`, so importing it here at the
  # let-binding level is safe (no extra module-system fixpoint).
  fsDerivedKernelModules = import ./modules/fs-modules.nix {
    inherit lib config;
  };

  # The cosmic-greeter repo stores assets via Git LFS, so the
  # raw.githubusercontent.com URL returns a pointer file. The
  # media.githubusercontent.com prefix transparently smudges LFS
  # content and gives us the actual JPEG.
  cosmicGreeterBackgroundPng = pkgs.runCommand "cosmic-greeter-background.png"
    { nativeBuildInputs = [ pkgs.imagemagick ]; }
    ''
      magick ${pkgs.fetchurl {
        url = "https://media.githubusercontent.com/media/pop-os/cosmic-greeter/master/res/background.jpg";
        sha256 = "sha256-dQD3AvBIjUqN8sWr63ypEHp8p5mOBEFyfLr3lGWwI4g=";
      }} -strip -define png:color-type=6 "$out"
    '';

  # Default splash font: Adobe Source Code Pro (SIL OFL 1.1, freely
  # redistributable). The upstream release tarball lays the faces out as
  # `OTF/SourceCodePro-Regular.otf` at its root, which is exactly the
  # `font.dir = "OTF"` / `font.variant = "SourceCodePro-Regular"`
  # defaults below. The nixpkgs `source-code-pro` attr instead uses the
  # XDG `share/fonts/opentype/...` layout, so we fetch the Adobe release
  # directly to keep the out-of-the-box defaults resolvable.
  sourceCodeProDefault = pkgs.fetchzip {
    url = "https://github.com/adobe-fonts/source-code-pro/archive/refs/tags/2.042R-u/1.062R-i/1.026R-vf.tar.gz";
    sha256 = "sha256-Pl7cuBFtbk9tPv421ejKnKFKdsW6oezMnAGCWKI3OVY=";
  };

  # Normalise a font.dir value: strip a leading `./` and any
  # leading/trailing slashes so callers may write `OTF`, `./OTF`,
  # `OTF/`, or `./OTF/` interchangeably.
  normalizeFontDir = dir:
    let
      noDotSlash = lib.removePrefix "./" dir;
      noLead = lib.removePrefix "/" noDotSlash;
    in
    lib.removeSuffix "/" noLead;

  # Resolve `font.package`/`font.dir`/`font.variant` into the concrete
  # `.otf` store path and VALIDATE at build time that it exists. The
  # validator `test -f`s the resolved file; on failure it `ls`es the
  # directory (or, if the dir itself is missing, the package root) so
  # the build log lists the available options, then exits non-zero.
  # Avoids import-from-derivation: the resolved font is emitted as the
  # derivation's output so it can be embedded into the initramfs
  # directly. Only OTF is supported, so `.otf` is implied.
  resolveSplashFont = font:
    let
      dir = normalizeFontDir font.dir;
      rel = "${dir}/${font.variant}.otf";
    in
    pkgs.runCommand "nmbl-splash-font.otf" { } ''
      pkg=${font.package}
      rel=${lib.escapeShellArg rel}
      src="$pkg/$rel"
      if [ ! -f "$src" ]; then
        echo "nmbl splash font not found: $rel" >&2
        echo "  resolved from package $pkg" >&2
        if [ -d "$pkg/${lib.escapeShellArg dir}" ]; then
          echo "  available faces in '${dir}':" >&2
          ls -1 "$pkg/${lib.escapeShellArg dir}" >&2 || true
        else
          echo "  directory '${dir}' does not exist in the package; package root:" >&2
          ls -1 "$pkg" >&2 || true
        fi
        exit 1
      fi
      cp "$src" "$out"
    '';

  # Auto-detected NIC driver modules from hardware-configuration.nix.
  # Pure function over `lib` + `config`; consumed only when
  # `boot.nmbl.rescue.network = true`.
  nicDetectedKernelModules = import ./modules/nic-modules.nix {
    inherit lib config;
  };
in
{
  imports = [
    ./modules/activation.nix
    ./modules/log-import.nix
    ./modules/stateful.nix
    # Self-registering hub for the security/staged-boot slices (#6–#10):
    # auto-imports every ./modules/security/*.nix so each slice drops a file
    # with no shared-line edit here (FIX-60).
    ./modules/default.nix
  ];

  options.boot.nmbl = {
    enable = lib.mkEnableOption "Linux-as-bootloader (NMBL)";

    bootstrapper = lib.mkOption {
      type = lib.types.submodule {
        options = {
          partition_table = lib.mkOption {
            type = lib.types.enum [ "gpt" ];
            default = "gpt";
            description = lib.mdDoc ''
              Partition table type for the bootloader.
              Currently only GPT is supported.
            '';
          };

          bootMode = lib.mkOption {
            type = lib.types.enum [
              "bios"
              "uefi"
              "qemu_kernel_invoke"
            ];
            default = "uefi";
            description = lib.mdDoc ''
              Boot mode for the system:
              - bios: Legacy BIOS boot with GPT partition table (requires BIOS boot partition)
              - uefi: UEFI boot with GPT partition table (requires ESP)
              - qemu_kernel_invoke: Direct kernel invocation by QEMU (bypasses bootloader installation)
            '';
          };

          loader = lib.mkOption {
            type = lib.types.nullOr (
              lib.types.enum [
                "grub"
                "systemd"
                "efi-stub"
              ]
            );
            default = null;
            description = lib.mdDoc ''
              Bootloader to use:
              - grub: GRUB bootloader (supports both BIOS and UEFI)
              - systemd: systemd-boot (UEFI only, formerly gummiboot)
              - efi-stub: UEFI direct boot. NMBL's kernel + initrd are
                combined into a single UKI (Unified Kernel Image) PE and
                installed on the ESP — by default at the fallback path
                EFI/BOOT/BOOTX64.EFI (no GRUB/systemd-boot binary written).
                Set loader_extra_args.efiStubInstallPath to an own path
                (e.g. EFI/nmbl/nmbl.efi) to install alongside an existing
                bootloader without overwriting its fallback binary. UEFI only.
              - null: No loader (used for qemu_kernel_invoke mode)

              Defaults to "grub" for bios/uefi modes, null for qemu_kernel_invoke.
            '';
          };

          loader_extra_args = lib.mkOption {
            type = lib.types.nullOr (
              lib.types.submodule {
                options = {
                  timeout = lib.mkOption {
                    type = lib.types.int;
                    default = 0;
                    description = lib.mdDoc ''
                      Timeout in seconds before auto-selecting the default boot entry.
                      Set to 0 for immediate boot with no menu delay.
                    '';
                  };

                  canTouchEfiVariables = lib.mkOption {
                    type = lib.types.bool;
                    default = false;
                    description = lib.mdDoc ''
                      Whether the installation process is allowed to modify EFI boot variables.
                      Only applies to UEFI boot mode.
                    '';
                  };

                  efiInstallAsRemovable = lib.mkOption {
                    type = lib.types.bool;
                    default = false;
                    description = lib.mdDoc ''
                      Whether to install the bootloader as a removable device.
                      This installs to the fallback path (EFI/BOOT/BOOTX64.EFI) which
                      firmware looks for when no NVRAM entries exist.
                      Only applies to UEFI boot mode with GRUB.
                    '';
                  };

                  efiStubInstallPath = lib.mkOption {
                    type = lib.types.str;
                    default = "EFI/BOOT/BOOTX64.EFI";
                    example = "EFI/nmbl/nmbl.efi";
                    description = lib.mdDoc ''
                      ESP-relative path the efi-stub UKI is installed to
                      (loader = "efi-stub").

                      Defaults to the UEFI removable/fallback path
                      EFI/BOOT/BOOTX64.EFI, which firmware auto-boots with no
                      NVRAM entry — the right choice for a dedicated NMBL disk
                      or a manually-uploaded image (e.g. stardust, live-usb).

                      Set to an own path such as EFI/nmbl/nmbl.efi to install
                      ALONGSIDE an existing bootloader (e.g. GRUB) without
                      overwriting its fallback binary. An own path is not
                      auto-booted by firmware, so NMBL registers a UEFI NVRAM
                      boot entry ("NMBL", placed first in BootOrder) pointing at
                      it — this requires canTouchEfiVariables = true; otherwise
                      the file is written and a warning tells you to add the
                      boot entry by hand. GRUB's own NVRAM entry is left intact.

                      Only applies to loader = "efi-stub".
                    '';
                  };

                  default = lib.mkOption {
                    type = lib.types.either lib.types.int lib.types.str;
                    default = "0";
                    apply = toString;
                    description = lib.mdDoc ''
                      Index of the default menu item to be booted.
                      Can also be set to "saved" for GRUB to remember the last selection.
                    '';
                  };

                  configurationLimit = lib.mkOption {
                    type = lib.types.int;
                    default = 100;
                    description = lib.mdDoc ''
                      Maximum number of configurations in boot menu.
                    '';
                  };

                  extraConfig = lib.mkOption {
                    type = lib.types.lines;
                    default = "";
                    example = ''
                      # GRUB example
                      set theme=$prefix/themes/starfield/theme.txt
                    '';
                    description = lib.mdDoc ''
                      Additional bootloader-specific configuration.
                      For GRUB: inserted before menu entries.
                      For systemd-boot: additional loader.conf settings.
                    '';
                  };

                  extraEntries = lib.mkOption {
                    type = lib.types.lines;
                    default = "";
                    example = ''
                      menuentry "Windows" {
                        chainloader (hd0,2)+1
                      }
                    '';
                    description = lib.mdDoc ''
                      Additional boot entries (GRUB-specific).
                    '';
                  };

                  theme = lib.mkOption {
                    type = lib.types.nullOr lib.types.path;
                    default = null;
                    example = lib.literalExpression ''"''${pkgs.kdePackages.breeze-grub}/grub/themes/breeze"'';
                    description = lib.mdDoc ''
                      Path to the bootloader theme (GRUB-specific).
                    '';
                  };
                };
              }
            );
            default = null;
            description = lib.mdDoc ''
              Extra arguments to pass to the bootloader configuration.
              These settings are merged with NMBL's bootloader configuration.
              The timeout is set to 0 by default for immediate boot.

              Set to null for qemu_kernel_invoke mode (no bootloader).
            '';
          };

          bootDisks = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [
              "/dev/nvme0n1"
              "/dev/nvme1n1"
            ];
            description = lib.mdDoc ''
              Block devices to install the bootloader to.

              When empty (the default), NMBL auto-discovers boot disks at
              install time:
              - BIOS: every whole disk with an EF02 partition gets
                `grub-install`, so each member of e.g. a RAID1 mirror is
                independently bootable.
              - UEFI: the single mounted /boot ESP is used; multi-ESP
                mirroring is currently a manual post-install step.

              Set this to pin the candidate set explicitly — e.g. when
              EF02 discovery would match disks you don't want touched, or
              when your layout doesn't expose EF02 partitions (rare).
            '';
          };

          failOnLoaderError = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = lib.mdDoc ''
              Fail install-bootloader immediately if grub-install or bootctl
              exits non-zero.
            '';
          };

          grubLockEditing = lib.mkOption {
            type = lib.types.bool;
            default = false;
            description = lib.mdDoc ''
              Lock interactive GRUB editing and command-line access by
              configuring superusers with an unusable PBKDF2 hash and
              marking the NMBL boot entry --unrestricted.
            '';
          };
        };
      };
      default = { };
      description = lib.mdDoc ''
        Bootstrapper configuration for NMBL.
        Defines partition table, boot mode, loader type, and loader-specific settings.
      '';
    };

    kernelPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.linux_6_6;
      defaultText = lib.literalExpression "pkgs.linux_6_6";
      description = lib.mdDoc ''
        Kernel package for the bootloader.
        It's recommended to use a pinned, stable kernel version (like linux_6_6)
        for the bootloader to ensure stability and predictability.
        The bootloader will automatically inherit the necessary kernel modules
        from your system's initrd configuration.
      '';
    };

    availableKernelModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "crc32c" ];
      example = [
        "crc32c"
        "ext4"
        "virtio_blk"
      ];
      description = lib.mdDoc ''
        Base kernel modules available in the bootloader initramfs.
        These modules are always included and available for loading.
        The default includes crc32c which is required by ext4.
      '';
    };

    kernelModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "nvme"
        "ahci"
        "sd_mod"
      ];
      description = lib.mdDoc ''
        Kernel modules to load explicitly in the bootloader initramfs.
        These are added to boot.initrd.kernelModules from your system configuration.
        The bootloader will also include all modules from boot.initrd.availableKernelModules
        in the initramfs (available but not loaded explicitly).
        Include modules needed for:
        - Your filesystem (ext4, btrfs, xfs, etc.)
        - Your storage controller (ahci, nvme, virtio_blk, etc.)

        Loaded in phase 2b, after the boot console is up so the operator
        sees per-module progress. For graphics drivers that must be in
        place BEFORE the splash console attaches (e.g. on
        `bootMode = "qemu_kernel_invoke"` where there is no kmod
        auto-load), use `boot.nmbl.earlyKernelModules` instead.
      '';
    };

    earlyKernelModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "virtio_pci"
        "virtio_gpu"
        "simpledrm"
      ];
      description = lib.mdDoc ''
        Kernel modules loaded BEFORE the NMBL boot console is brought up.

        Reserved for graphics drivers that must populate
        `/dev/dri/card*` so the splash backend can attach. NMBL ships
        without udev / kmod auto-load — anything the splash needs to
        find at `open_console` time has to be listed here, otherwise
        the splash falls back to the tty console.

        Loaded in phase 2a, immediately after pseudo-filesystem mount
        and before the boot console open. Storage / filesystem drivers
        belong in `boot.nmbl.kernelModules` (phase 2b) so the operator
        sees their progress on the live console.
      '';
    };

    blacklistedKernelModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "nouveau"
        "i915"
      ];
      description = lib.mdDoc ''
        List of kernel modules to blacklist in the bootloader initramfs.
        These modules will not be loaded even if requested.
        Useful for preventing problematic drivers from loading during boot.
      '';
    };

    mountPrefix = lib.mkOption {
      type = lib.types.str;
      default = "/mnt";
      example = "/mnt";
      description = lib.mdDoc ''
        Prefix path where filesystems will be mounted in the bootloader environment.
        For example, if set to "/mnt", the root filesystem (/) will be mounted at /mnt,
        /boot will be mounted at /mnt/boot, etc.

        This allows the bootloader to access all system filesystems read-only
        to find available NixOS generations for kexec.
      '';
    };

    kernelParams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "console=ttyS0,115200"
        "quiet"
      ];
      description = lib.mdDoc ''
        Extra kernel parameters for the NMBL bootloader kernel only.
        These parameters are used when booting the bootloader itself,
        not the target NixOS system.
      '';
    };

    timeoutSeconds = lib.mkOption {
      type = lib.types.int;
      default = 3;
      description = lib.mdDoc ''
        Timeout in seconds before auto-selecting the default boot entry.
        Set to 0 for no timeout (manual selection required).
        Note: This is for NMBL's own menu, not the underlying bootloader.
      '';
    };

    instantBoot.enable = lib.mkEnableOption ''
      instant boot: skip NMBL's selector countdown entirely and boot the
      default generation immediately whenever the last boot succeeded, there
      is no rollback/fallback in effect, no rescue sentinel, and no pending
      untested generation — AND no key was pressed during early boot. NMBL
      listens for keypresses from stage 0 onward (console and serial); a
      single key anywhere before the selector cancels the instant boot and
      restores the normal timeout/menu. In every other case the normal timer
      applies. Requires a boot-health source (`boot.nmbl.stateful.enable`
      or signed `boot.nmbl.generationImage`): without one NMBL cannot prove
      the previous boot was healthy and always uses the normal timer
    '';

    timeoutMillis = lib.mkOption {
      type = lib.types.int;
      default = cfg.timeoutSeconds * 1000;
      defaultText = lib.literalMD "`boot.nmbl.timeoutSeconds * 1000`.";
      description = lib.mdDoc ''
        Timeout in milliseconds before auto-selecting the default boot
        entry. Overrides `boot.nmbl.timeoutSeconds` at runtime, enabling
        sub-second auto-boot delays (e.g. `500` for a near-instant
        selector). Defaults to the whole-second `timeoutSeconds`
        converted to milliseconds, so leaving it unset preserves the
        historic behaviour.
        Note: This is for NMBL's own menu, not the underlying bootloader.
      '';
    };

    emergencyTimeoutSecs = lib.mkOption {
      default = null;
      description = lib.mdDoc ''
        Auto-reboot countdown (seconds) shown on NMBL's emergency/error
        screen when a boot phase fails and the operator is not present.
        When `null` (the default) the built-in 30 s budget applies; set
        a positive integer to override it (e.g. `1` for fast reboot
        loops on a headless test host).
      '';
    };

    deviceTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = lib.mdDoc ''
        Per-device readiness budget (seconds) used while waiting for a
        `fileSystems.<name>.device` to appear during the system-root
        mount cascade, and while waiting for cryptsetup / LVM / mdraid
        activations to materialise the block devices they produce.

        Raise this on slow USB enclosures or hot-plug HBAs where a
        single device can take longer than the default 30 s to show up
        after its driver loads.
      '';
    };

    serialConsole = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "ttyS0,115200";
      description = lib.mdDoc ''
        Serial console configuration for input/output.
        Useful for headless systems or virtual machines.
        Format: device,baudrate (e.g., ttyS0,115200)
      '';
    };

    verbose = lib.mkOption {
      type = lib.types.nullOr lib.types.bool;
      default = null;
      description = lib.mdDoc ''
        Whether to show verbose messages during NMBL boot.
        When null (default), inherits the value from boot.initrd.verbose.
        Set to true for verbose output, false for silent boot (only critical messages will be shown).
      '';
    };

    ignoreMissingDiskModules = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = lib.mdDoc ''
        Whether to skip validation for missing storage driver kernel modules.

        NMBL validates that required storage drivers (like virtio_blk for /dev/vda*,
        nvme for NVMe drives, etc.) are available in boot.initrd.kernelModules or
        boot.initrd.availableKernelModules. This prevents boot failures where devices
        don't appear because drivers weren't loaded.

        Set to true to disable this validation if you know what you're doing or are
        using a custom kernel with built-in drivers.

        Default: false (validation enabled for safety)
      '';
    };

    # --- Runtime TOML options consumed by nmbl-init-rs -------------------
    # The fields below are surfaced to /etc/nmbl/config.toml via
    # lib/config-toml.nix. Their names follow Nix-side conventions
    # (camelCase); the emitter rewrites them to snake_case keys that match
    # the Rust serde structs in nmbl-init-rs/src/config.rs.

    verbosity = lib.mkOption {
      type = lib.types.enum [ "quiet" "info" "verbose" ];
      default =
        if cfg.verbose == true then "verbose"
        else if cfg.verbose == false then "quiet"
        else "info";
      defaultText = lib.literalMD ''derived from `boot.nmbl.verbose`: `true` → "verbose", `false` → "quiet", `null` → "info".'';
      description = lib.mdDoc ''
        Verbosity level for the NMBL /init runtime (mapped to the Rust
        `Verbosity` enum). Prefer this over the legacy nullable
        `boot.nmbl.verbose` option, which is kept for backwards
        compatibility.
      '';
    };

    timeoutMs = lib.mkOption {
      type = lib.types.int;
      default = cfg.timeoutMillis;
      defaultText = lib.literalMD "inherits from `boot.nmbl.timeoutMillis`.";
      description = lib.mdDoc ''
        Alias for `boot.nmbl.timeoutMillis` matching the snake_case
        `timeout_ms` key in the runtime TOML config consumed by
        nmbl-init-rs. This is the single selector countdown knob; set
        `boot.nmbl.timeoutSeconds` for whole seconds or
        `boot.nmbl.timeoutMillis` for sub-second delays.
      '';
    };

    deviceTimeoutSecs = lib.mkOption {
      type = lib.types.ints.positive;
      default = cfg.deviceTimeoutSeconds;
      defaultText = lib.literalMD "inherits from `boot.nmbl.deviceTimeoutSeconds`.";
      description = lib.mdDoc ''
        Alias for `boot.nmbl.deviceTimeoutSeconds` matching the
        snake_case `device_timeout_secs` key in the runtime TOML config
        consumed by nmbl-init-rs.
      '';
    };

    panicReportDir = lib.mkOption {
      type = lib.types.path;
      default = "/run";
      description = lib.mdDoc ''
        Directory inside the initramfs where the Rust /init writes panic
        reports before bailing into the emergency shell.
      '';
    };

    explicitKernelModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.unique (
        lib.filter (m: !(lib.elem m cfg.blacklistedKernelModules)) (
          cfg.kernelModules
          ++ config.boot.initrd.kernelModules
          ++ fsDerivedKernelModules
          ++ lib.optionals (cfg.rescue.network && cfg.rescue.mode == "external") (
            cfg.rescue.nicDrivers ++ nicDetectedKernelModules
            # af_packet is the kernel module that enables AF_PACKET sockets.
            # The DHCP client in rescue/net.rs opens socket(AF_PACKET, SOCK_DGRAM,
            # ETH_P_IP) to send/receive raw DHCP frames; without this module the
            # call fails with EAFNOSUPPORT before any packet leaves the NIC.
            # NOTE: this is NMBL's OWN in-initramfs DHCP path (gated on
            # rescue.network), distinct from the full recovery system, which
            # ships + loads af_packet itself from the squashfs (see below).
            ++ [ "af_packet" ]
          )
          # NOTE: `loop` + `squashfs` are NOT eagerly loaded here merely
          # because external rescue is configured. NMBL needs them only to
          # loop-mount the rescue blob, which happens at most once per boot
          # (and usually never), so the Rust rescue dispatch loads them ON
          # DEMAND right before `LOOP_CTL_GET_FREE` / the squashfs mount (see
          # `rescue::disk::ensure_loop_squashfs_modules`). Their .ko still
          # ship in the initramfs (config.nix `rescueDiskModules` →
          # `extraExplicitModules` keeps them in the staged closure). They
          # appear in THIS eager list only if the NORMAL boot path needs them
          # independently — e.g. a root on squashfs surfaces `squashfs` via
          # `fsDerivedKernelModules`, or the operator lists `loop` in
          # `boot.initrd.kernelModules`.
          #
          # NOTE: the full recovery system (rescue.fullSystem) deliberately
          # does NOT append its NIC drivers / overlay / ext4 / af_packet
          # here. Those modules are built into the rescue SQUASHFS against
          # NMBL's exact kernel (see lib/config.nix `rescueModuleClosure`)
          # and the rescue `/init` modprobes them ITSELF after switch_root
          # (the running kernel is still NMBL's, so `uname -r` matches the
          # staged module tree). Loading them into NMBL's own initramfs is
          # wrong: NMBL does not need them, and firmware-dependent drivers
          # (esp. wifi) would fail because NMBL's initramfs has no
          # /lib/firmware.
        )
      );
      defaultText = lib.literalMD ''
        union of `boot.nmbl.kernelModules`, `boot.initrd.kernelModules`,
        and filesystem driver modules derived from
        `config.fileSystems.*.fsType` (e.g. `ext4`, `vfat`, `btrfs`),
        plus `boot.nmbl.rescue.nicDrivers`, any NIC modules detected from
        hardware-configuration, and `af_packet` when
        `boot.nmbl.rescue.network = true` and
        `boot.nmbl.rescue.mode = "external"`, with
        `boot.nmbl.blacklistedKernelModules` removed. `loop` + `squashfs`
        are NOT added here for rescue — the Rust dispatch loads them on
        demand before the loop-mount; they appear only if the normal boot
        path needs them (e.g. root on squashfs via `fsType`). The full
        recovery system (`boot.nmbl.rescue.fullSystem`) does NOT add
        modules here either: its drivers ship in the rescue squashfs and
        are loaded by the rescue `/init` after switch_root.
      '';
      description = lib.mdDoc ''
        Kernel modules the NMBL /init will load explicitly at startup
        (modprobe-style). Computed by default from
        `boot.nmbl.kernelModules` plus `boot.initrd.kernelModules`
        plus filesystem-driver modules derived from
        `config.fileSystems.*.fsType` (NMBL has no udev to auto-load
        them on mount(2)); set directly to override.
      '';
    };

    earlyExplicitKernelModules = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.unique (
        lib.filter (m: !(lib.elem m cfg.blacklistedKernelModules))
          cfg.earlyKernelModules
      );
      defaultText = lib.literalMD ''
        `boot.nmbl.earlyKernelModules` with
        `boot.nmbl.blacklistedKernelModules` removed.
      '';
      description = lib.mdDoc ''
        Kernel modules the NMBL /init will load BEFORE bringing up the
        boot console. Computed by default from
        `boot.nmbl.earlyKernelModules` with the blacklist applied; set
        directly to override.

        Surfaced to the runtime TOML config as
        `kernel_modules.early`; the Rust side calls
        `modules::load_modules(_, ModuleSet::Early)` in phase 2a,
        immediately before `open_console`.
      '';
    };

    fileSystems = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      internal = true;
      readOnly = true;
      default = lib.filterAttrs (_: utils.fsNeededForBoot) config.fileSystems;
      defaultText = lib.literalMD ''
        the subset of `config.fileSystems` matched by `utils.fsNeededForBoot`
        — i.e. `neededForBoot = true` plus stage-1's hardcoded
        `pathsNeededForBoot` set (`/`, `/nix`, `/var`, `/etc`, `/usr`).
      '';
      description = lib.mdDoc ''
        Filesystem set NMBL mounts before kexec'ing the target system.
        Uses the standard NixOS stage-1 filter `utils.fsNeededForBoot`
        directly, so the set matches what initrd-1 would mount, and is
        exposed as an attribute so `lib/config-toml.nix` can serialise
        it without re-importing `utils`.
      '';
    };

    tui = {
      enableEditor = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = lib.mdDoc ''
          Whether the TUI allows in-place editing of the kernel
          command line before kexec.
        '';
      };

      showKernelParams = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = lib.mdDoc ''
          Whether the TUI displays the resolved kernel command line for
          the highlighted generation.
        '';
      };
    };

    splash = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = lib.mdDoc ''
          Render the boot menu as a PNG-backed graphical splash via
          simpledrm. Falls back to the tty UI on any failure. Selecting
          this also switches `system.build.nmblInit` to the
          `nmbl-init-splash` package built with the `image-splash`
          cargo feature.
        '';
      };

      backgroundImage = lib.mkOption {
        type = lib.types.path;
        default = cosmicGreeterBackgroundPng;
        defaultText = lib.literalExpression "cosmic-greeter background.jpg converted to PNG";
        description = lib.mdDoc ''
          PNG to use as the splash background. Must be a real PNG, RGBA8.
          The default is the cosmic-greeter project's background.jpg,
          fetched at Nix build time and converted to PNG via imagemagick.

          Where this PNG lands is controlled by `backgroundLocation`:
          with `"initrd"` (the default) it is embedded into the
          initramfs at `/etc/splash/image.png`; with `"boot-partition"`
          it is staged on the boot partition next to the initrd as a
          sidecar (`nmblsplash.png`) and read at runtime, keeping the
          initramfs lean.
        '';
      };

      # --- Splash background location (sidecar on the boot partition) ---
      # Mirrors `rescue.mode`'s shape: `"initrd"` keeps today's embedded
      # behaviour (PNG baked into the initramfs); `"boot-partition"`
      # stages the PNG on the boot partition next to the initrd and the
      # Rust /init reads it at runtime from the Phase-0.5 mountpoint.
      # The sidecar basename is FIXED (`nmblsplash.png`) and not
      # configurable — it always sits next to `nmbl-initrd` at the boot
      # partition root.
      backgroundLocation = lib.mkOption {
        type = lib.types.enum [ "initrd" "boot-partition" ];
        default = "initrd";
        description = lib.mdDoc ''
          Where the splash background PNG lives:
          - `initrd`: embedded into the initramfs at
            `/etc/splash/image.png` (legacy behaviour; keeps the image
            available before any partition is mounted).
          - `boot-partition`: staged on the boot partition next to the
            initrd as a sidecar file (`nmblsplash.png`) and read at
            runtime, after the bootstrap stage (Phase 0.5) mounts the
            boot partition. This keeps the initramfs small. Requires
            `boot.nmbl.configLocation = "external"` so the boot
            partition is mounted before the splash comes up; if the
            sidecar is missing or unreadable NMBL renders the menu over
            a solid background instead of failing the boot. The sidecar
            filename is fixed and not configurable.
        '';
      };

      # --- Splash font (structured: package + dir + variant) ----------
      # The resolved face is `${font.package}/${font.dir}/${font.variant}.otf`
      # (dir normalised, `.otf` implied — only OTF is supported). The
      # resolved path is validated to EXIST at build time; a missing dir
      # or variant fails the build with the available options listed in
      # the build log. The validated face is embedded into the initramfs
      # at `/etc/splash/font.ttf` (path name kept for back-compat; the
      # Rust loader is format-agnostic and reads OTF fine).
      font = {
        package = lib.mkOption {
          type = lib.types.package;
          default = sourceCodeProDefault;
          defaultText = lib.literalExpression "Adobe Source Code Pro release (OFL)";
          description = lib.mdDoc ''
            Nix package (derivation) containing the splash font files.
            The face is resolved as
            `''${font.package}/''${font.dir}/''${font.variant}.otf`.

            The default is the Adobe Source Code Pro release, whose
            tarball lays faces out as `OTF/SourceCodePro-Regular.otf` at
            its root — matching the default `dir`/`variant`. Note the
            nixpkgs `source-code-pro` attr uses a different
            (`share/fonts/opentype/...`) layout, so if you point this at
            a nixpkgs font package you must adjust `dir`/`variant`
            accordingly.
          '';
        };

        dir = lib.mkOption {
          type = lib.types.str;
          default = "OTF";
          description = lib.mdDoc ''
            Subdirectory within `font.package` that holds the OTF faces.
            A leading `./` and/or surrounding slashes are normalised away,
            so `OTF`, `./OTF`, `OTF/`, and `./OTF/` are all equivalent.
          '';
        };

        variant = lib.mkOption {
          type = lib.types.str;
          default = "SourceCodePro-Regular";
          description = lib.mdDoc ''
            Face filename WITHOUT extension. Only OTF is supported, so the
            trailing `.otf` is implied. Resolved as
            `''${font.package}/''${font.dir}/''${font.variant}.otf`; if the
            file does not exist the build fails and lists the available
            faces in the build log.
          '';
        };
      };

      # Resolved + build-time-validated splash font face. Internal: it is
      # derived from `font.*` by `resolveSplashFont` and consumed by
      # `lib/config.nix` to embed the face into the initramfs at
      # `/etc/splash/font.ttf`. Forcing this build also runs the
      # existence validator (missing dir/variant fails with a listing).
      resolvedFontPath = lib.mkOption {
        type = lib.types.path;
        internal = true;
        readOnly = true;
        default = resolveSplashFont cfg.splash.font;
        defaultText = lib.literalMD
          "`font.package`/`font.dir`/`font.variant` resolved + validated to exist";
        description = lib.mdDoc ''
          The validated splash font face, embedded into the initramfs.
          Computed from `boot.nmbl.splash.font.*`; not set directly.
        '';
      };
    };

    # --- Bootstrap (Option 1: external config on the boot partition) ----
    # When `configLocation = "external"`, the initramfs only carries the
    # tiny bootstrap.toml emitted by `lib/bootstrap-toml.nix`; the full
    # runtime config lives on the boot partition and is loaded via Phase
    # 0.5 of the Rust /init. The default `"embedded"` keeps today's
    # behaviour (full config.toml embedded in the initramfs).
    configLocation = lib.mkOption {
      type = lib.types.enum [ "embedded" "external" ];
      default = "embedded";
      description = lib.mdDoc ''
        Where the NMBL runtime config lives: `"embedded"` ships the full
        `config.toml` inside the initramfs; `"external"` embeds only the
        bootstrap.toml descriptor and reads `config.toml` from the boot
        partition at runtime.
      '';
    };

    # Gate for the install-time `--validate-hardware` check. When true a
    # failed check aborts the bootloader install; when false the check
    # still runs but a failure is only a SEVERE WARNING and the install
    # proceeds (useful for installs from a rescue environment where the
    # target devices are not yet present).
    refuseInvalidHardwareOnInstall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = lib.mdDoc ''
        Whether a failed install-time `nmbl-init --validate-hardware`
        check aborts the bootloader installation.

        Before writing the bootloader files, the installer runs a
        read-only hardware validation of the staged `config.toml` against
        the actual machine: each LUKS activation's backing device must
        exist and carry a LUKS header, and each non-`/dev/mapper/`
        filesystem device must exist.

        When `true` (the default) a failure aborts the install. When
        `false` the check still runs, but a failure prints a SEVERE
        WARNING and the install continues anyway.
      '';
    };

    bootstrap = {
      configPath = lib.mkOption {
        # `types.str`, not `types.path`: this is a target-filesystem
        # path interpreted by the NMBL runtime, not a build-host path
        # Nix should resolve to the store.
        type = lib.types.str;
        default = "/nmbl/config.toml";
        description = lib.mdDoc ''
          Path to the full runtime `config.toml`, relative to
          `boot.nmbl.bootstrap.bootFs.mountpoint`, used when
          `configLocation = "external"`.
        '';
      };

      bootFs = {
        device = lib.mkOption {
          type = lib.types.str;
          default = "/dev/disk/by-partlabel/disk-main-ESP";
          example = "/dev/disk/by-partlabel/disk-main-ESP";
          description = lib.mdDoc ''
            Block device holding the boot partition that contains the
            external `config.toml`. Must be a `/dev/disk/by-*` symlink or
            a raw `/dev/...` path; short forms (`LABEL=`, `UUID=`,
            `PARTUUID=`) are rejected by the Rust loader.
          '';
        };

        fstype = lib.mkOption {
          type = lib.types.str;
          default = "vfat";
          description = lib.mdDoc ''
            Filesystem type of the boot partition (e.g. `vfat`, `ext4`).
          '';
        };

        options = lib.mkOption {
          type = lib.types.str;
          default = "ro";
          description = lib.mdDoc ''
            Comma-joined `mount(2)` options applied when the bootstrap
            stage mounts the boot partition. Defaults to read-only.
          '';
        };

        mountpoint = lib.mkOption {
          # `types.str`, not `types.path`: this is a target-filesystem
          # path interpreted by the NMBL runtime, not a build-host path
          # Nix should resolve to the store.
          type = lib.types.str;
          default = "/mnt/boot";
          description = lib.mdDoc ''
            Mountpoint inside the NMBL initramfs where the boot
            partition is mounted by the bootstrap stage.
          '';
        };
      };

      kernelModules = {
        explicit = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ "vfat" "nls_cp437" "nls_iso8859_1" "ahci" "nvme" ];
          example = [ "vfat" "nls_cp437" "nls_iso8859_1" "ahci" "nvme" ];
          description = lib.mdDoc ''
            Kernel modules the bootstrap stage loads before mounting the
            boot partition. Must cover the boot filesystem driver and
            the storage controller drivers needed to expose its block
            device.
          '';
        };

        modulesDir = lib.mkOption {
          # `types.str`: target-fs path interpreted by the NMBL runtime,
          # not a build-host path Nix should resolve to the store.
          type = lib.types.str;
          default = "/lib/modules";
          description = lib.mdDoc ''
            Directory inside the NMBL initramfs that contains
            `modules.dep` for the bootstrap stage's module loader. Mirrors
            the analogous knob the full-config stage respects via the
            runtime `kernel_modules.modules_dir` key.
          '';
        };
      };

      rescue = {
        defaultUrl = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "https://example.invalid/rescue.cpio";
          description = lib.mdDoc ''
            Pre-filled URL for the rescue prompt (Option 2). Leave empty
            to omit; if set, `defaultSha256` must also be set — the Rust
            validator rejects half-configured rescue defaults.
          '';
        };

        defaultSha256 = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "deadbeef";
          description = lib.mdDoc ''
            Pre-filled SHA-256 for the rescue prompt (Option 2). Leave
            empty to omit; if set, `defaultUrl` must also be set.
          '';
        };
      };
    };

    # --- Rescue mode (Option 2: external rescue squashfs) ---------------
    # When `rescue.mode = "external"`, the initramfs no longer ships
    # busybox + storage activation tools. Instead, they live in a
    # squashfs blob (`nmbl-rescue.sfs`) on the boot partition, which
    # the Rust /init loop-mounts and switch_roots into when the
    # emergency shell is requested. The default `"embedded"` keeps the
    # legacy v1 behaviour so existing setups don't silently lose their
    # rescue path.
    rescue = {
      automatic = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = lib.mdDoc ''
          The single setting that decides what happens when a boot fails and
          nothing is left to fall back to: `true` enters the configured
          rescue without operator input, `false` opens the interactive
          emergency menu. It applies uniformly to every such path: a failed
          tested generation (`generationImage`), exhausted stateful retries
          (`stateful`), and any boot-phase failure (mount, activation,
          generation scan, kexec, config load, panic).

          No other option changes this decision. `rescue.mode` only selects
          WHICH rescue is entered. The automatic rollback of a failed
          untested generation to its tested predecessor still happens first
          whenever a rollback target exists. Security refusals (bad
          signatures, the priority-file gate, a failed TPM seal) are not
          affected: they take the refuse terminus, which locks the TPM and
          reboots into rescue regardless of this setting.

          Defaults to `false` so existing installations keep the interactive
          menu; unattended servers should set `true`. Requires a rescue
          image (`rescue.mode = "external"` or `"embedded"`); `"none"` has
          nothing to enter and is rejected at evaluation time.
        '';
      };

      mode = lib.mkOption {
        type = lib.types.enum [ "embedded" "external" "none" ];
        default = "embedded";
        description = lib.mdDoc ''
          - `embedded`: busybox + activation tools live in the initramfs (legacy v1 behaviour).
          - `external`: tools live in `nmbl-rescue.sfs` on the boot partition; loop-mounted on demand.
          - `none`: no rescue tools shipped; PID 1 halts on the emergency path.
        '';
      };

      squashfsContents = lib.mkOption {
        type = lib.types.listOf lib.types.package;
        default = with pkgs; [ busybox-sandbox-shell cryptsetup lvm2 mdadm ];
        defaultText = lib.literalExpression "with pkgs; [ busybox-sandbox-shell cryptsetup lvm2 mdadm ]";
        description = lib.mdDoc ''
          Packages bundled into `nmbl-rescue.sfs` when
          `rescue.mode = "external"` and `rescue.fullSystem.enable =
          false`. The Rust loader expects `/bin/sh` to exist in the
          resulting tree (provided by busybox).
        '';
      };

      # --- Full recovery system (closure-store squashfs) ---------------
      # When `rescue.fullSystem.enable = true` (and `rescue.mode =
      # "external"`), the rescue squashfs is built with a real
      # /nix/store + nix-db instead of the flat busybox buildEnv tree.
      # The image then carries bash, btop, a root nix-daemon (flakes on),
      # and sshd — enough for `nix-shell -p` and remote recovery.
      fullSystem = {
        enable = lib.mkEnableOption "the closure-store minimal recovery system for external rescue";

        minimal = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = lib.mdDoc ''
            Build a small SSH recovery image without Nix, flake support, CA
            certificates, btop, cryptsetup, LVM, or ext filesystem tools.
            Intended for a constrained /boot while retaining networking,
            the NMBL TUI and a shell (plus Btrfs, mdraid and NVMe support
            when the host uses them).
          '';
        };

        allowScratchDiskFormat = lib.mkOption {
          type = lib.types.bool;
          default = false;
          internal = true;
          description = lib.mdDoc ''
            VM test only. Permit non-minimal rescue init to format an exact-match
            empty block device whose serial is literally NMBLSCRATCH.
          '';
        };

        compression = lib.mkOption {
          type = lib.types.enum [ "lz4hc" "zstd" "none" ];
          default = "lz4hc";
          description = lib.mdDoc ''
            Compressor for the stage-2 EROFS rescue image. `lz4hc` (the
            default) decompresses fastest. `zstd` gives a smaller image for a
            tight boot partition but needs a kernel with
            `CONFIG_EROFS_FS_ZIP_ZSTD` (6.10 or later). `none` stores the
            image uncompressed.
          '';
        };

        console = lib.mkOption {
          type = lib.types.nullOr lib.types.package;
          default = null;
          internal = true;
          visible = false;
          description = lib.mdDoc ''
            Test-only replacement for the rescue console launcher
            (`nmbl-rescue-console`). Only accepted together with
            `rescue.forceOnBoot`, the deterministic test trigger, so a
            production rescue always runs the real launcher.
          '';
        };

        packages = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          # Storage tools only for the stacks this host uses (see
          # lib/rescue/storage-features.nix): no cryptsetup without LUKS, no
          # btrfs-progs without Btrfs, no LVM or mdadm without them.
          default = with pkgs; if cfg.rescue.fullSystem.minimal then [
            bashInteractive
            openssh
            coreutils-full
            util-linux
            iproute2
            dhcpcd
            gnugrep
            gnused
            gawk
            procps
            kmod
          ]
          ++ lib.optional rescueStorage.btrfs minimalBtrfsProgs
          ++ lib.optional rescueStorage.mdraid mdadm
          else [
            bashInteractive
            btop
            nixVersions.stable
            openssh
            cacert
            coreutils-full
            util-linux
            e2fsprogs
            iproute2
            dhcpcd
            gnugrep
            gnused
            gawk
            procps
            kmod
          ]
          ++ lib.optional rescueStorage.btrfs btrfs-progs
          ++ lib.optional rescueStorage.luks cryptsetup
          ++ lib.optional rescueStorage.lvm lvm2
          ++ lib.optional rescueStorage.mdraid mdadm;
          defaultText = lib.literalExpression ''
            The full or minimal built-in recovery profile, plus btrfs-progs,
            cryptsetup, lvm2 and mdadm only when the host uses Btrfs, LUKS,
            LVM or mdraid.
          '';
          description = lib.mdDoc ''
            Packages whose closures are baked into the full recovery
            squashfs. The full profile registers them in a Nix database;
            the minimal profile exposes their binaries without including
            the Nix daemon or package-fetching machinery.
          '';
        };

        firmware = lib.mkOption {
          type = lib.types.listOf lib.types.package;
          default = [ ];
          example = lib.literalExpression "[ pkgs.linux-firmware ]";
          description = lib.mdDoc ''
            Firmware packages whose blobs the rescue module closure may
            pull in. `pkgs.makeModulesClosure` extracts only the firmware
            files the rescue modules actually reference (via each module's
            embedded firmware request list), so passing a large package
            like `pkgs.linux-firmware` stays scoped — only the blobs the
            staged drivers need land in the squashfs `/lib/firmware`.

            This is what makes firmware-dependent drivers (notably wifi:
            iwlwifi, ath*, brcmfmac, rtw*, mt76) usable from the rescue
            console: the rescue `/init` modprobes the driver AFTER
            switch_root with `/lib/firmware` present in the squashfs root,
            so the kernel's firmware request succeeds — unlike loading it
            into NMBL's firmware-less initramfs, where the request fails
            and the module can never be reloaded.

            Only consulted when `rescue.fullSystem.enable = true` and
            `rescue.mode = "external"`.
          '';
        };

        sshdPort = lib.mkOption {
          type = lib.types.port;
          default = 22222;
          description = lib.mdDoc ''
            TCP port the recovery sshd listens on. Baked into the image's
            `/etc/ssh/sshd_config` as the `Port` directive.
          '';
        };

        rootAuthorizedKeys = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "ssh-ed25519 AAAA... operator@host" ];
          description = lib.mdDoc ''
            SSH public-key lines baked into the recovery image's
            `/root/.ssh/authorized_keys` (mode 600). With
            `PermitRootLogin prohibit-password` these are the only way to
            log in remotely as root.
          '';
        };
      };

      sfsPath = lib.mkOption {
        type = lib.types.str;
        default = "nmbl-rescue.sfs";
        description = lib.mdDoc ''
          Path on the boot partition, relative to the boot partition
          root, where the rescue image is staged when
          `rescue.mode = "external"` (a squashfs for the flat rescue, the
          stage-2 EROFS for `fullSystem.enable`; the format is declared in
          NMBL's config, not by the file name). Leading slash is tolerated and
          stripped at install time and at runtime. The Rust disk-rescue
          path joins this against the runtime boot mountpoint
          (`bootstrap.bootFs.mountpoint` in bootstrap mode).
        '';
      };

      forceOnBoot = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = lib.mdDoc ''
          Test/recovery escape hatch. When true (and
          `rescue.mode = "external"`), NMBL skips the normal
          generation-boot flow and switch_roots straight into the rescue
          squashfs on every boot. The decision is made right after the
          boot partition is mounted and before any interactive console
          comes up, so it is a fully deterministic, no-input trigger —
          intended for automated rescue verification, not production.
          Leave `false` for normal installs.
        '';
      };

      network = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = lib.mdDoc ''
          Enable HTTP rescue fallback. When true, NMBL ships NIC
          drivers + DHCP + HTTP client in the initramfs so the rescue
          path can pull `nmbl-rescue.sfs` over the network when the
          disk copy is unavailable. Enables the Rust `network-rescue`
          Cargo feature in the built /init binary.
        '';
      };

      nicDrivers = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "virtio_net" "e1000e" "igb" "r8169" ];
        description = lib.mdDoc ''
          Kernel modules bundled into the initramfs when
          `rescue.network = true`. NIC modules already recorded in
          `config.boot.initrd.availableKernelModules` or
          `config.boot.initrd.kernelModules` (typically by
          hardware-configuration.nix) are appended automatically and
          deduplicated.
        '';
      };

      defaultUrl = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "https://example.invalid/nmbl-rescue.sfs";
        description = lib.mdDoc ''
          Pre-fills the URL field in the network rescue prompt. Only
          emitted into the runtime TOML when `rescue.network = true`.
        '';
      };

      defaultSha256 = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = "deadbeef";
        description = lib.mdDoc ''
          Pre-fills the SHA-256 field in the hash-confirm prompt. Only
          emitted into the runtime TOML when `rescue.network = true`.
        '';
      };
    };

    emergencyShell = {
      extraConsoles = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "/dev/ttyS0" "/dev/tty1" ];
        description = lib.mdDoc ''
          Additional `/dev/<tty>` devices the operator may multiplex
          the emergency shell onto via the in-TUI picker dialog.

          Each entry MUST be a /dev path the operator considers
          acceptable to expose a root shell on. Untrusted serial
          access (IPMI SOL, server-room serial concentrators) becomes
          a privilege exposure when added here.

          Default: empty — only `/dev/console` (kernel-elected primary
          interactive console) gets the shell. The picker still lets
          the operator narrow the selection at runtime.
        '';
      };
    };

    debug = {
      allowKeyEcho = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = lib.mdDoc ''
          Permit the nmbl.key_echo=1 kernel cmdline diagnostic trap.
        '';
      };
    };

    paths = {
      nixProfilesDir = lib.mkOption {
        type = lib.types.path;
        default = "/mnt/system/nix/var/nix/profiles";
        description = lib.mdDoc ''
          Path (inside the NMBL initramfs, after mounting the target
          system) where NixOS system profile symlinks live.
        '';
      };

      systemRoot = lib.mkOption {
        type = lib.types.path;
        default = "/mnt/system";
        description = lib.mdDoc ''
          Mount point inside the NMBL initramfs where the target
          system's root filesystem is mounted.
        '';
      };

      shell = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = "/bin/sh";
        description = lib.mdDoc ''
          Path inside the initramfs to the emergency shell binary
          (typically busybox `sh`) executed when /init bails out, or `null`
          to omit busybox and disable the in-initramfs emergency shell.
        '';
      };
    };
  };
}
