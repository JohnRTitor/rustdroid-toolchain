{
  pkgs,
  lib,
  config,
  ...
}:

let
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
      xz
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
      export CONFIG_SHELL="$(command -v bash)"
      # Prevent Nix hardening/linker flags from leaking into Android Bionic builds
      unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS NIX_LDFLAGS_FOR_TARGET NIX_ENFORCE_NO_NATIVE
    '';
    runScript = "bash";
  };

  androidSdk = config.env.ANDROID_HOME or "";
in
{
  # Equivalent to pkgs.mkShellNoCC so Nix does not inject host CC wrappers or
  # hardening flags into Android NDK Bionic cross-compiles.
  stdenv = pkgs.stdenvNoCC;

  android = {
    enable = true;
    platforms.version = [ "37" ];
    buildTools.version = [ "37.0.0" ];
    ndk = {
      enable = true;
      version = [ "28.2.13676358" ];
    };
    emulator.enable = false;
    systemImages.enable = false;
    sources.enable = false;
    extraLicenses = [
      "android-sdk-preview-license"
    ];
  };

  packages = with pkgs; [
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
    rustBootstrapFhs
  ];

  env = {
    ANDROID_SDK_ROOT = androidSdk;
    hardeningDisable = [ "all" ];
  };

  scripts = {
    check-deps.exec = ''
      ./scripts/build_all.sh --check-deps
    '';
    verify.exec = ''
      python3 scripts/verify_toolchain.py --versions versions.toml --release-dir "''${1:-build/release}"
    '';
    test-tools.exec = ''
      python3 -m unittest discover -s tests -v
    '';
    build-all.exec = ''
      ./scripts/build_all.sh all "$@"
    '';
    build-git.exec = ''
      ./scripts/build_git.sh "$@"
    '';
    build-shell-utils.exec = ''
      ./scripts/build_shell_utils.sh "$@"
    '';
    build-curl.exec = ''
      ./scripts/build_curl.sh "$@"
    '';
  };

  enterShell = ''
    # Read-only /nix/store NDK: scripts must stage wrappers/headers into $WORK_DIR.
    export CONFIG_SHELL="$(command -v bash)"
    export SHELL="$CONFIG_SHELL"

    # Keep TMPDIR off small RAM-backed tmpfs mounts during LLVM/Rust builds.
    if [ -z "''${TMPDIR:-}" ]; then
      export TMPDIR="$PWD/build/tmp"
      mkdir -p "$TMPDIR"
    fi

    # Scrub any inherited Nix wrapper flags just in case.
    unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS NIX_LDFLAGS_FOR_TARGET NIX_ENFORCE_NO_NATIVE || true

    echo "rustdroid-toolchain devenv ready (stdenvNoCC, hardening disabled)."
    echo "  ANDROID_NDK_ROOT = $ANDROID_NDK_ROOT (read-only /nix/store)"
    echo "  TMPDIR           = $TMPDIR"
    echo "  CONFIG_SHELL     = $CONFIG_SHELL"
    echo "  Rust x.py FHS    = rustdroid-xpy-fhs"
    echo "  Helper scripts   = check-deps | test-tools | verify | build-all | build-git | build-shell-utils | build-curl"
  '';

  enterTest = ''
    set -euo pipefail
    for f in scripts/*.sh; do
      bash -n "$f"
    done
    python3 -m py_compile scripts/*.py tests/*.py
    python3 -m unittest discover -s tests -v
  '';
}
