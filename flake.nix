{
  description = "Reproducible source-build environment for rustdroid-toolchain (aarch64-linux-android, API 24+)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        config = {
          allowUnfree = true;
          android_sdk.accept_license = true;
        };
      };

      androidComposition = pkgs.androidenv.composeAndroidPackages {
        platformVersions = [ "35" ];
        buildToolsVersions = [ "35.0.0" ];
        ndkVersions = [ "27.2.12479018" ];
        includeNDK = true;
        includeEmulator = false;
        includeSystemImages = false;
      };

      ndkRoot = "${androidComposition.androidsdk}/libexec/android-sdk/ndk/27.2.12479018";

      hostPackages = with pkgs; [
        bash
        coreutils
        findutils
        gnused
        gnugrep
        gawk
        gnutar
        gzip
        xz
        bzip2
        zstd
        zip
        unzip
        patch
        diffutils
        which
        file
        binutils
        patchelf
        gnumake
        # Host build tools only (Ninja is NOT packaged for Android)
        cmake
        ninja
        pkg-config
        autoconf
        automake
        libtool
        gettext
        perl
        python3
        curl
        git
        jq
        sccache
        ccache
        # Host compilers for build-side tablegen / x.py host bootstrap
        gcc
        clang
      ];

      # FHS wrapper for upstream/rust's x.py stage0 bootstrap:
      # x.py downloads prebuilt stage0 rustc/cargo linked against
      # /lib64/ld-linux-x86-64.so.2, which fails on stock NixOS outside an FHS env
      # (unless nix-ld is enabled on the host).
      rustBootstrapFhs = pkgs.buildFHSEnv {
        name = "rustdroid-xpy-fhs";
        targetPkgs = p: (with p; [
          zlib
          zlib.dev
          openssl
          openssl.dev
          pkg-config
          libxml2
          ncurses
          stdenv.cc.cc.lib
          glibc
          gcc
          clang
          cmake
          ninja
          python3
          perl
          gnumake
          git
          curl
          patchelf
          file
          binutils
          zip
          unzip
          xz
          zstd
          bash
          coreutils
          findutils
          gnused
          gnugrep
          gawk
          gnutar
          which
          sccache
        ]);
        profile = ''
          export ANDROID_NDK_ROOT="''${ANDROID_NDK_ROOT:-${ndkRoot}}"
          export ANDROID_NDK_HOME="''${ANDROID_NDK_HOME:-$ANDROID_NDK_ROOT}"
          export CONFIG_SHELL="$(command -v bash)"
          # Prevent Nix hardening/linker flags from leaking into Android Bionic builds
          unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS NIX_LDFLAGS_FOR_TARGET NIX_ENFORCE_NO_NATIVE
        '';
        runScript = "bash";
      };
    in
    {
      packages.${system} = {
        xpy-fhs = rustBootstrapFhs;
      };

      # IMPORTANT: Use mkShellNoCC + hardeningDisable = ["all"] so Nix does NOT
      # inject NIX_CFLAGS_COMPILE, NIX_LDFLAGS, CC/CXX/LD/AR wrappers, or host
      # hardening flags (-fstack-protector, _FORTIFY_SOURCE) into Android NDK
      # Bionic cross-compiles.
      devShells.${system}.default = pkgs.mkShellNoCC {
        name = "rustdroid-toolchain-dev";
        packages = hostPackages ++ [ rustBootstrapFhs ];
        hardeningDisable = [ "all" ];

        shellHook = ''
          export ANDROID_NDK_ROOT="''${ANDROID_NDK_ROOT:-${ndkRoot}}"
          export ANDROID_NDK_HOME="''${ANDROID_NDK_HOME:-$ANDROID_NDK_ROOT}"
          # The NDK in /nix/store is strictly read-only; scripts must stage any
          # wrappers/headers/libs into $WORK_DIR and never write into $ANDROID_NDK_ROOT.
          export CONFIG_SHELL="$(command -v bash)"
          export SHELL="$CONFIG_SHELL"

          # Keep TMPDIR off small RAM-backed tmpfs mounts during LLVM/Rust builds.
          if [ -z "''${TMPDIR:-}" ]; then
            export TMPDIR="$PWD/build/tmp"
            mkdir -p "$TMPDIR"
          fi

          # Scrub any inherited Nix wrapper flags just in case.
          unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS NIX_LDFLAGS_FOR_TARGET NIX_ENFORCE_NO_NATIVE || true

          echo "rustdroid-toolchain devShell ready (mkShellNoCC, hardening disabled)."
          echo "  ANDROID_NDK_ROOT = $ANDROID_NDK_ROOT (read-only /nix/store)"
          echo "  TMPDIR           = $TMPDIR"
          echo "  CONFIG_SHELL     = $CONFIG_SHELL"
          echo "  Rust x.py FHS    = rustdroid-xpy-fhs"
        '';
      };
    };
}
