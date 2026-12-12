{
  description = "dependency-cruiser, built with its TypeScript parser bundled";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    tool-sandbox = {
      url = "github:systemfsoftware/tool-sandbox";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, tool-sandbox }:
    let
      lib = nixpkgs.lib;
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forEachSystem = f:
        lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
      mkDependencyCruiser = pkgs:
        pkgs.buildNpmPackage {
          pname = "dependency-cruiser";
          version = (builtins.fromJSON (builtins.readFile ./package.json)).version;
          src = self;
          npmDepsHash = "sha256-RYKAHJ23EWvksIPnMmAbdNG3jzfn/5vJROyoW6g90iw=";
          dontNpmBuild = true;
          npmFlags = [ "--ignore-scripts" ];
          meta = {
            description = "Validate and visualize dependencies";
            homepage = "https://github.com/sverweij/dependency-cruiser";
            license = lib.licenses.mit;
            mainProgram = "depcruise";
          };
        };

      cwdGuard = name: ''
        safe_cwd() {
          home_real="$(cd "$HOME" 2>/dev/null && pwd -P)"
          case "$1" in
            "" | / | "$HOME" | "''${HOME%/}" | "$home_real" | "''${home_real%/}") return 1 ;;
            *[!A-Za-z0-9_/.-]*) return 1 ;;
          esac
          return 0
        }
        refuse_cwd() {
          echo "${name}: refusing to run: working directory '$1' is not a plain path in [A-Za-z0-9_/.-]" >&2
          exit 1
        }
        cache_dir() {
          local dir="$1" part
          [ -d "$dir/node_modules" ] || return 1
          for part in node_modules .cache dependency-cruiser; do
            dir="$dir/$part"
            [ -L "$dir" ] && return 1
            [ -d "$dir" ] || mkdir "$dir" 2>/dev/null || return 1
          done
          dir="$(cd "$dir" && pwd -P)" || return 1
          case "$dir" in "$1"/*) printf '%s' "$dir" ;; *) return 1 ;; esac
        }
      '';

      seatbelt = pkgs: pkgs.writeText "dependency-cruiser.sb" ''
        (version 1)
        (deny default)
        (allow process-fork)
        (allow process-exec)
        (allow process-info* (target same-sandbox))
        (allow signal (target same-sandbox))
        (allow sysctl-read)
        (allow file-read-metadata)
        (allow mach-lookup
            (global-name "com.apple.system.notification_center")
            (global-name "com.apple.system.logger")
            (global-name "com.apple.distributed_notifications@Uv3")
            (global-name "com.apple.CoreServices.coreservicesd")
            (global-name "com.apple.FSEvents"))
        (allow file-read-data (literal "/"))
        (allow file-read*
            (subpath "/nix")
            (subpath "/usr/lib")
            (subpath "/usr/share")
            (subpath "/System")
            (subpath "/Library")
            (subpath "/private/etc")
            (subpath "/private/var/db/dyld")
            (subpath "/private/var/db/timezone"))
        (allow file-map-executable (subpath "/nix"))
        (allow file-read* (subpath "/dev/fd"))
        (allow file-read* file-write* file-ioctl
            (literal "/dev/tty")
            (regex #"^/dev/ttys[0-9]+$"))
        (allow file-read* file-write*
            (literal "/dev/null")
            (literal "/dev/zero")
            (literal "/dev/random")
            (literal "/dev/urandom"))
      '';

      mkSandbox = pkgs: { name, binary, cwdMode }:
        let
          nodePath = lib.makeBinPath [ pkgs.nodejs ];
          requireCwd = cwdMode == "required";
          linuxCwd = if requireCwd then ''
            real="$(pwd -P)"
            safe_cwd "$real" || refuse_cwd "$real"
            binds=(--ro-bind "$real" "$real")
            cache="$(cache_dir "$real")" && binds+=(--bind "$cache" "$cache")
            binds+=(--chdir "$real")
          '' else ''
            real="$(pwd -P)"
            binds=()
            safe_cwd "$real" && binds=(--ro-bind "$real" "$real" --chdir "$real")
          '';
          darwinCwd = if requireCwd then ''
            real="$(pwd -P)"
            safe_cwd "$real" || refuse_cwd "$real"
            cwdRules=" (subpath \"$real\")"
            cacheRules=""
            cache="$(cache_dir "$real")" && cacheRules="
            (allow file-read* file-write* (subpath \"$cache\"))"
          '' else ''
            real="$(pwd -P)"
            cwdRules=""
            cacheRules=""
            safe_cwd "$real" && cwdRules=" (subpath \"$real\")"
          '';
          # The two-key stand-down from tool-sandbox: inside an outer sandbox that forbids nesting
          # and sets SANDBOX_DELEGATED=1, run on the checked directory with a scrubbed environment.
          standDown = { bound, mktemp, env }: ''
            rc=0; ${tool-sandbox.lib.delegationGate pkgs { inherit name; }}/bin/${name}-delegation-gate || rc=$?
            case $rc in
              0)
                if ${bound}; then cd "$real" || exit 1
                else empty="$(${mktemp} -d)" && cd "$empty" || exit 1; fi
                scratch="$(${mktemp} -d)" || exit 1
                exec ${env} -i HOME="$scratch" TMPDIR="$scratch" LANG=C.UTF-8 PATH="${nodePath}" ${binary} "$@"
                ;;
              1) ;;
              *) exit "$rc" ;;
            esac
          '';
        in
        if pkgs.stdenv.hostPlatform.isLinux then
          pkgs.writeShellScriptBin name ''
            ${cwdGuard name}
            ${linuxCwd}
            ${standDown { bound = "[ \"\${#binds[@]}\" -gt 0 ]"; mktemp = "${pkgs.coreutils}/bin/mktemp"; env = "${pkgs.coreutils}/bin/env"; }}
            exec ${pkgs.bubblewrap}/bin/bwrap \
              --ro-bind /nix/store /nix/store \
              --dev /dev --tmpfs /tmp \
              --unshare-all --new-session --die-with-parent --clearenv \
              --setenv HOME /tmp --setenv TMPDIR /tmp --setenv LANG C.UTF-8 --setenv PATH "${nodePath}" \
              "''${binds[@]}" \
              -- ${binary} "$@"
          ''
        else if pkgs.stdenv.hostPlatform.isDarwin then
          pkgs.writeShellScriptBin name ''
            ${cwdGuard name}
            ${darwinCwd}
            ${standDown { bound = "[ -n \"$cwdRules\" ]"; mktemp = "/usr/bin/mktemp"; env = "/usr/bin/env"; }}
            sandbox_tmp="$(mktemp -d /private/tmp/${name}.XXXXXX)"
            sandbox_tmp="$(cd "$sandbox_tmp" && pwd -P)"
            err="$(mktemp /private/tmp/${name}-stderr.XXXXXX)"
            trap 'rm -rf "$sandbox_tmp"; rm -f "$err"' EXIT INT TERM
            profile=$(cat ${seatbelt pkgs})
            [ -n "$cwdRules" ] && profile="$profile
            (allow file-read*$cwdRules)$cacheRules"
            profile="$profile
            (allow file-read* file-write* (subpath \"$sandbox_tmp\"))"
            /usr/bin/env -i HOME="$sandbox_tmp" TMPDIR="$sandbox_tmp" LANG=C.UTF-8 PATH="${nodePath}" \
              /usr/bin/sandbox-exec -p "$profile" -- ${binary} "$@" 2>"$err"
            status=$?
            grep -vF 'sandbox-exec is deprecated' "$err" >&2
            exit $status
          ''
        else
          throw "${name}: no sandbox for ${pkgs.stdenv.hostPlatform.system}";

      probe = pkgs: pkgs.writeShellScriptBin "sandbox-probe" (builtins.readFile ./nix/sandbox-probe.sh);
    in
    {
      packages = forEachSystem (pkgs:
        let
          unwrapped = mkDependencyCruiser pkgs;
          sandboxed = mkSandbox pkgs {
            name = "depcruise";
            binary = "${unwrapped}/bin/depcruise";
            cwdMode = "required";
          };
        in
        {
          dependency-cruiser = sandboxed;
          dependency-cruiser-unwrapped = unwrapped;
          default = sandboxed;
        });

      checks = forEachSystem (pkgs:
        let
          raw = probe pkgs;
        in
        {
          sandbox-probe-raw = raw;
          sandbox-probe = mkSandbox pkgs {
            name = "sandbox-probe";
            binary = "${raw}/bin/sandbox-probe";
            cwdMode = "optional";
          };
          sandbox-probe-required = mkSandbox pkgs {
            name = "sandbox-probe-required";
            binary = "${raw}/bin/sandbox-probe";
            cwdMode = "required";
          };
        } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          # Inside an outer sandbox that denies namespaces, the wrapper stands down only on
          # SANDBOX_DELEGATED=1 with a scrubbed environment, fails closed without it, and
          # refuses the signal where nesting works.
          sandbox-stands-down =
            let
              tool = pkgs.writeShellScript "standdown-tool" ''
                [ -z "''${STANDDOWN_CANARY-}" ] || { echo "kept the caller's environment" >&2; exit 3; }
                [ "$PWD" = "$1" ] || { echo "ran in $PWD, not $1" >&2; exit 4; }
                echo ran
              '';
              w = "${mkSandbox pkgs { name = "standdown"; binary = "${tool}"; cwdMode = "required"; }}/bin/standdown";
              deny = "${tool-sandbox.lib.seccompDenyNs pkgs}/bin/seccomp-deny-ns";
            in
            pkgs.runCommand "sandbox-stands-down" { } ''
              fail() { echo "sandbox-stands-down: $*" >&2; exit 1; }
              mkdir work && cd work && root="$(pwd -P)"
              [ "$(SANDBOX_DELEGATED=1 STANDDOWN_CANARY=1 ${deny} ${w} "$root")" = ran ] || fail "no stand-down under the filter"
              ! ${deny} ${w} "$root" >/dev/null 2>&1 || fail "ran under the filter without the signal"
              set +e; SANDBOX_DELEGATED=1 ${w} "$root" >/dev/null 2>&1; rc=$?; set -e
              [ "$rc" = 126 ] || fail "the signal where nesting works: expected 126, got $rc"
              touch $out
            '';
        });
    };
}
