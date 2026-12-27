# The checks of nixs3 (`nix flake check`, or one: `nix build .#checks.x86_64-linux.<name>`). None builds rclone: the module check mounts a stub.
{ pkgs, lib, nixpkgs, self }:
let
  src = ../modules/rclone-volumes;

  # a host with one crypt volume and one LXC container, evaluated only; rclone is a stub so the start script builds in a second
  host = nixpkgs.lib.nixosSystem {
    system = "x86_64-linux";
    modules = [
      self.nixosModules.rclone-volumes
      {
        boot.isContainer = true;
        system.stateVersion = "26.05";
        nixs3.rcloneVolumes.media = {
          path = "/media-volume";
          package = pkgs.writeShellScriptBin "rclone" "exit 0";
          remote = { provider = "Mega"; endpoint = "https://s3.example.invalid"; region = "eu"; bucket = "media"; };
          crypt = { };
          secrets = { accessKeyId = "cat /run/k/id"; secretAccessKey = "cat /run/k/secret"; cryptPassword = "cat /run/k/pw"; cryptSalt = "cat /run/k/salt"; };
          cacheDir = "/cache/media";
          settings = { cacheMaxSize = "128G"; cacheMaxAge = "168h"; cacheMinFreeSpace = "24G"; writeBack = "10s"; transfers = 4; chunkSize = "64M"; uploadConcurrency = 4; readAhead = "256M"; bufferSize = "64M"; };
          uid = 1000;
          gid = 100;
          before = [ "lxc-desk.service" ];
          metrics.port = 9573;
          lxcPassThrough.desk = { lxcPath = "/var/lib/lxc"; unit = "lxc-desk.service"; };
        };
      }
    ];
  };
  svc = host.config.systemd.services;
  expect = cond: msg: if cond then null else throw "rclone-volumes check: ${msg}";
  facts = [
    (expect (svc ? rclone-media && svc ? rclone-media-metrics && svc ? rclone-media-desk) "the three units")
    (expect (svc.rclone-media.unitConfig.AssertPathIsMountPoint == "/cache/media") "the cache must be a mount point")
    (expect (lib.sort lib.lessThan svc.rclone-media.unitConfig.Upholds == [ "rclone-media-desk.service" "rclone-media-metrics.service" ]) "the mount upholds the writer and the attach")
    (expect (!svc.rclone-media.restartIfChanged) "a switch never restarts the mount")
    (expect (svc.rclone-media.serviceConfig.SuccessExitStatus == [ 143 ]) "a stop (rclone exits 143 on SIGTERM) ends clean")
    (expect (svc.rclone-media.before == [ "lxc-desk.service" ]) "ordered before its consumers")
    (expect (svc.rclone-media-desk.wantedBy == [ "lxc-desk.service" ] && svc.rclone-media-desk.bindsTo == [ "rclone-media.service" ]) "the attach follows the container and the mount")
    (expect (lib.elem "d /media-volume 0755 root root -" host.config.systemd.tmpfiles.rules) "the mount point")
  ];
in
{
  rclone-volumes-module = pkgs.runCommand "rclone-volumes-module" { script = svc.rclone-media.serviceConfig.ExecStart; facts = builtins.toJSON facts; } ''
    f=$script
    for want in 'exec rclone mount media: /media-volume' '--vfs-cache-mode full' '--vfs-cache-max-size 128G' '--vfs-cache-max-age 168h' \
                '--vfs-cache-min-free-space 24G' '--vfs-write-back 10s' '--transfers 4' '--s3-chunk-size 64M' '--s3-upload-concurrency 4' \
                '--vfs-read-ahead 256M' '--buffer-size 64M' '--allow-other' '--uid 1000 --gid 100 --umask 007' '--metrics-addr 127.0.0.1:9573' \
                'export RCLONE_CONFIG="$conf"' 'rclone obscure -'; do
      grep -qF -- "$want" "$f" || { echo "missing in the start script: $want" >&2; exit 1; }
    done
    # no secret value or command output ever on rclone's command line
    if grep -q 'exec rclone mount.*\$' "$f"; then echo "a variable on rclone's command line" >&2; exit 1; fi
    # no remote from the environment (it would rename the remote, and so the VFS cache, at every start)
    if grep -q 'RCLONE_CONFIG_[A-Z0-9]*_' "$f"; then echo "a remote set from RCLONE_CONFIG_<NAME>_* variables" >&2; exit 1; fi
    ${pkgs.bash}/bin/bash -n "$f"
    touch $out
  '';

  # The start script, run for real twice (a stub stands in for `rclone mount` only and records what it was given), must give rclone a
  # configuration file with the lower-case remotes and no remote in the environment; served with REAL rclone from both files (two starts,
  # each with a freshly obscured password), the volume must use ONE cache directory named after the remote: cacheDir/vfsMeta/media.
  rclone-volume-cache-name =
    let
      rclone = pkgs.rclone;
      stub = pkgs.writeShellScriptBin "rclone" ''
        if [ "$1" = mount ]; then
          cp "$RCLONE_CONFIG" "$OUT_CONF"; stat -c %a "$RCLONE_CONFIG" > "$OUT_CONF.mode"; printf '%s\n' "$@" > "$OUT_ARGS"; env > "$OUT_ENV"; exit 0
        fi
        exec ${rclone}/bin/rclone "$@"
      '';
      h = nixpkgs.lib.nixosSystem {
        system = "x86_64-linux";
        modules = [
          self.nixosModules.rclone-volumes
          {
            boot.isContainer = true;
            system.stateVersion = "26.05";
            nixs3.rcloneVolumes.media = {
              path = "/media-volume";
              package = stub;
              remote = { endpoint = "http://127.0.0.1:18095"; bucket = "media"; };
              crypt = { };
              secrets = { accessKeyId = "echo exampleaccesskey"; secretAccessKey = "echo examplesecretkey0123456789"; cryptPassword = "echo pw"; cryptSalt = "echo salt"; };
              cacheDir = "/cache/media";
              uid = 1000;
              gid = 100;
              metrics.enable = false;
            };
          }
        ];
      };
    in
    pkgs.runCommand "rclone-volume-cache-name" { nativeBuildInputs = [ rclone pkgs.coreutils pkgs.gnugrep pkgs.curl ]; script = h.config.systemd.services.rclone-media.serviceConfig.ExecStart; } ''
      export HOME=$PWD
      fail() { echo "FAIL - $*" >&2; exit 1; }
      # two starts of the mount's start script, as systemd runs them (only the RuntimeDirectory and the stub's outputs in the environment)
      for i in 1 2; do
        mkdir run$i
        env -i RUNTIME_DIRECTORY=$PWD/run$i OUT_CONF=$PWD/conf$i OUT_ARGS=$PWD/args$i OUT_ENV=$PWD/env$i ${pkgs.bash}/bin/bash "$script" 2> err$i || { cat err$i >&2; fail "start $i failed"; }
        # no HOME (as in a system unit): every rclone call must still have a configuration named, so nothing is logged as an error
        ! grep -q ERROR err$i || { cat err$i >&2; fail "start $i logged an rclone ERROR"; }
        [ "$(cat conf$i.mode)" = 600 ] || fail "the configuration file is not 0600"
        grep -qx '\[media\]' conf$i && grep -qx '\[medias3\]' conf$i && grep -qx 'remote = medias3:media' conf$i || { cat conf$i >&2; fail "the remotes are not media and medias3"; }
        grep -qx 'media:' args$i && grep -qx /media-volume args$i || { cat args$i >&2; fail "the mount is not of media:"; }
        ! grep -q '^RCLONE_CONFIG_' env$i || fail "a remote reached rclone through the environment"
      done
      cmp -s conf1 conf2 && fail "the two starts wrote the same obscured password (no fresh nonce?)"

      # a crypt bucket on loopback S3, read through each start's configuration with a VFS cache
      mkdir -p plain served/media cache
      echo hello > plain/a.txt
      printf '[seed]\ntype = crypt\nremote = %s/served/media\npassword = %s\npassword2 = %s\n' "$PWD" "$(printf 'pw\n' | rclone obscure -)" "$(printf 'salt\n' | rclone obscure -)" > seed.conf
      rclone --config seed.conf copy plain seed: -q
      rclone serve s3 --config /dev/null --auth-key exampleaccesskey,examplesecretkey0123456789 --addr 127.0.0.1:18095 served > s3.log 2>&1 &
      s3=$!
      for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18095) 2>/dev/null && break; sleep 0.1; done
      for i in 1 2; do
        rclone --config conf$i serve http media: --addr 127.0.0.1:18096 --vfs-cache-mode full --cache-dir $PWD/cache > http$i.log 2>&1 &
        p=$!
        for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/18096) 2>/dev/null && break; sleep 0.1; done
        [ "$(curl -fsS http://127.0.0.1:18096/a.txt)" = hello ] || { cat http$i.log >&2; fail "start $i does not read the volume"; }
        kill $p; wait $p 2>/dev/null || true
      done
      kill $s3 2>/dev/null || true
      [ "$(ls cache/vfsMeta)" = media ] && [ "$(ls cache/vfs)" = media ] || { ls -la cache/vfsMeta cache/vfs >&2; fail "the cache directory is not media, the same at both starts"; }
      echo "ok   - two starts, one cache directory: cacheDir/vfs/media and cacheDir/vfsMeta/media"
      touch $out
    '';

  # The module on a host that is NOT NixOS (system-manager on a distro): evaluated with only the options such a plane has (assertions, systemd.services,
  # systemd.tmpfiles.rules) and NO systemd.package, no users, no security.wrappers. A distro host's rclone is its own (`package` a wrapper), its
  # fusermount3 is in /usr/bin (extraPath), its journalctl is its own, and its start may wait for the network without a timeout.
  rclone-volumes-distro-host =
    let
      journalctlWrapper = pkgs.writeShellScriptBin "journalctl" ''exec /usr/bin/journalctl "$@"'';
      neutral = lib.evalModules {
        modules = [
          ../modules/rclone-volumes
          ({ lib, ... }: {
            options.assertions = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.unspecified; default = { }; };
            options.systemd.mounts = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.automounts = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.tmpfiles.rules = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
            config._module.args.pkgs = pkgs;
            config.nixs3.rcloneVolumes.studio = {
              path = "/studio";
              package = pkgs.writeShellScriptBin "rclone" ''exec /usr/bin/rclone "$@"'';
              extraPath = [ "/usr/bin" ];
              startTimeout = "infinity";
              remote = { provider = "Mega"; endpoint = "https://s3.example.invalid"; region = "eu"; bucket = "studio"; };
              crypt = { };
              secrets = { accessKeyId = "cat /run/k/id"; secretAccessKey = "cat /run/k/secret"; cryptPassword = "cat /run/k/pw"; cryptSalt = "cat /run/k/salt"; };
              cacheDir = "/caches/rclone/studio";
              uid = 1000;
              gid = 100;
              metrics = { port = 9573; journalctl = journalctlWrapper; };
            };
          })
        ];
      };
      svc = neutral.config.systemd.services;
      failed = lib.filter (a: !a.assertion) neutral.config.assertions;
      facts = builtins.toJSON [
        (expect (failed == [ ]) "the module's own assertions hold")
        (expect (svc.rclone-studio.serviceConfig.TimeoutStartSec == "infinity") "startTimeout reaches the unit")
        (expect (svc.rclone-studio.serviceConfig.Type == "notify" && !svc.rclone-studio.restartIfChanged) "the mount is notify and never restarted by a switch")
        (expect (svc ? rclone-studio-metrics && !(svc ? rclone-studio-desk)) "the metrics writer, and no attach without a container")
        (expect (lib.hasInfix "rclone-studio-metrics follow studio rclone-studio.service" svc.rclone-studio-metrics.serviceConfig.ExecStart) "the metrics writer follows the mount's journal")
      ];
    in
    pkgs.runCommand "rclone-volumes-distro-host" { script = svc.rclone-studio.serviceConfig.ExecStart; metrics = svc.rclone-studio-metrics.serviceConfig.ExecStart; inherit facts; } ''
      # the PATH line: the store paths first, the distro's directory last (fusermount3 is setuid in /usr/bin only)
      grep -E '^export PATH=.*:/usr/bin$' "$script" > /dev/null || { grep -n 'export PATH' "$script" >&2; echo "PATH does not end in /usr/bin" >&2; exit 1; }
      grep -qF 'exec rclone mount studio: /studio' "$script" || { echo "not mounting studio: at /studio" >&2; exit 1; }
      # the metrics writer finds the host's journalctl through its PATH
      grep -qF '${journalctlWrapper}/bin' "$(grep -o '/nix/store/[^ "]*' <<<"$metrics" | head -1)" || { echo "the metrics writer does not use the host's journalctl" >&2; exit 1; }
      ${pkgs.bash}/bin/bash -n "$script"
      touch $out
    '';

  # the lazy /s3 family: a ready row renders under the permanent renderer as rclone-s3mount-*
  # with a bind mount + automount, stages under /run/s3mount, takes its credential from the
  # sealed file, and a row without one is not generated (warning and pendingText only). Two rows
  # of this host at one mountpoint are refused, also when one of them is still pending.
  s3-mounts-lazy = let
    cred = pkgs.writeText "s3mount-mega-cache.enc" "RCLONE_CONFIG_MEGACACHE_ACCESS_KEY_ID=x\n";
    evalRows = remote: lib.evalModules {
      modules = [
        ../modules/rclone-volumes
        ../modules/s3-mounts
        {
          options.assertions = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
          options.systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.unspecified; default = { }; };
          options.systemd.mounts = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
          options.systemd.automounts = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
          options.systemd.tmpfiles.rules = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
          options.warnings = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
          config._module.args.pkgs = pkgs;
          config.nixs3.s3Mounts = {
            host = "alpha"; ageKeyFile = "/run/age.key"; cacheRoot = "/caches/s3";
            inherit remote;
          };
        }
      ];
    };
    ev = evalRows {
      mega-cache = { store = "mega"; bucket = "cache"; credentialFile = cred; present = true; hosts = [ "alpha" "beta" ]; };
      mega-store.present = false;
      mega-store.store = "mega";
      mega-store.hosts = [ "alpha" "beta" ];
      mega-store.credentialFile = /nonexistent/store.enc;
      r2-nope = { store = "r2"; hosts = [ "beta" ]; bucket = "nope"; credentialFile = /nonexistent/nope.enc; present = false; };
    };
    evDup = evalRows {
      mega-cache = { store = "mega"; bucket = "cache"; credentialFile = cred; present = true; hosts = [ "alpha" ]; };
      mega-again = { store = "mega"; bucket = "cache"; credentialFile = /nonexistent/again.enc; present = false; hosts = [ "alpha" ]; };
    };
    dupRefused = lib.length (lib.filter (a: !a.assertion && lib.hasInfix "share a mountpoint" a.message) evDup.config.assertions) == 1;
    pendingText = ev.config.nixs3.s3Mounts.pendingText;
    svc = ev.config.systemd.services.rclone-s3mount-mega-cache;
    txt = svc.serviceConfig.ExecStart.text;
    ok = (builtins.attrNames ev.config.systemd.services == [ "rclone-s3mount-mega-cache" ])
      && (map (m: m.where) ev.config.systemd.mounts == [ "/s3/mega/cache" ])
      && (map (a: a.where) ev.config.systemd.automounts == [ "/s3/mega/cache" ])
      && (lib.hasInfix "rclone mount MEGACACHE:cache /run/s3mount/s3mount-mega-cache" txt)
      && (lib.hasInfix "--read-only" txt)
      && (svc.unitConfig.StopWhenUnneeded == true)
      && (lib.filter (a: !a.assertion) ev.config.assertions == [ ])
      && (lib.length ev.config.warnings == 1)
      && (lib.hasInfix "/s3/mega  needs  /nonexistent/store.enc" pendingText)
      && !(lib.hasInfix "/s3/mega/cache" pendingText);
  in if ok && dupRefused then pkgs.runCommand "s3-mounts-lazy" { } "echo ok > $out" else throw "s3-mounts-lazy: expected one lazy rclone-s3mount-mega-cache with bind+automount at /s3/mega/cache, --read-only, StopWhenUnneeded, no failed assertions, one pending warning, pendingText naming /s3/mega and its credential file only, and two rows at one mountpoint refused; got dupRefused=${lib.boolToString dupRefused} pendingText=${pendingText} units=${toString (builtins.attrNames ev.config.systemd.services)} mounts=${toString (map (m: m.where) ev.config.systemd.mounts)} warnings=${toString ev.config.warnings}";

  # Offline proof of the lazy family against REAL rclone: two rendered rows (an R2-shaped row
  # whose catalog endpoint is null, so it must come from the sealed file, and a row with an
  # explicit catalog endpoint) are unsealed from dummy sealed files (a test age key made inside
  # the check), each rendered start script runs up to its config, and `rclone lsf
  # <remote>:<bucket>` (the remote string taken from the rendered mount line) must list the
  # served file. This fails on a config-section/mount-line name mismatch and on a lost endpoint.
  # Then the carry-over: a file written through `serve webdav` with a 10m write-back and killed
  # before upload must be uploaded by the next serve with the same remote name and cache dir.
  # And the cache stamp guard (lazy volumes, before `exec rclone mount`): a read-write row whose
  # cache holds files from an earlier renderer and has no stamp is refused (exit 1, file intact);
  # with the stamp it proceeds to the mount line; a read-only row with such a file and no stamp
  # proceeds and the stamp is written (cold start, a read-only cache holds no dirty data).
  s3-mounts-rclone-offline =
    let
      sealedR2 = pkgs.writeText "s3-mounts-rclone-offline-r2.enc" "sealed inside the check\n";
      sealedMega = pkgs.writeText "s3-mounts-rclone-offline-mega.enc" "sealed inside the check\n";
      sealedRw = pkgs.writeText "s3-mounts-rclone-offline-rw.enc" "sealed inside the check\n";
      ev = lib.evalModules {
        modules = [
          ../modules/rclone-volumes
          ../modules/s3-mounts
          {
            options.assertions = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.services = lib.mkOption { type = lib.types.attrsOf lib.types.unspecified; default = { }; };
            options.systemd.mounts = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.automounts = lib.mkOption { type = lib.types.listOf lib.types.unspecified; default = [ ]; };
            options.systemd.tmpfiles.rules = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
            options.warnings = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
            config._module.args.pkgs = pkgs;
            config.nixs3.s3Mounts = {
              host = "alpha"; ageKeyFile = "/nonexistent/age.key"; cacheRoot = "/nonexistent-cache";
              remote = {
                r2app = { store = "r2"; bucket = "app"; hosts = [ "alpha" ]; provider = "Cloudflare"; endpoint = null; region = "auto"; credentialFile = sealedR2; };
                megatest = { store = "mega"; bucket = "test"; hosts = [ "alpha" ]; provider = "Other"; endpoint = "http://127.0.0.1:8912"; region = null; credentialFile = sealedMega; };
                r2spread = { store = "r2"; bucket = "spread"; hosts = [ "alpha" ]; provider = "Cloudflare"; endpoint = null; region = "auto"; readWrite = true; credentialFile = sealedRw; };
              };
            };
          }
        ];
      };
      r2svc = ev.config.systemd.services.rclone-s3mount-r2app;
      mgsvc = ev.config.systemd.services.rclone-s3mount-megatest;
      rwsvc = ev.config.systemd.services.rclone-s3mount-r2spread;
    in
    assert r2svc.serviceConfig.TimeoutStopSec == "30s" || throw "s3-mounts-rclone-offline: a read-only lazy mount must stop in 30s";
    assert rwsvc.serviceConfig.TimeoutStopSec == "10min" || throw "s3-mounts-rclone-offline: a read-write lazy mount must stop in 10min";
    assert (r2svc.serviceConfig ? Restart) == false || throw "s3-mounts-rclone-offline: a lazy mount must have no Restart";
    pkgs.runCommand "s3-mounts-rclone-offline"
      { nativeBuildInputs = [ pkgs.rclone pkgs.sops pkgs.age pkgs.curl pkgs.coreutils pkgs.gnugrep pkgs.gnused ]; }
      ''
        set -u
        export HOME=$PWD
        fail() { echo "FAIL - $*" >&2; exit 1; }
        # dummy sealed credentials: a test age key made here, dummy files sealed here
        age-keygen -o age.key 2>/dev/null
        pub=$(grep 'public key' age.key | awk '{print $4}')
        printf "creation_rules:\n  - path_regex: '.*'\n    age: '%s'\n" "$pub" > .sops.yaml
        printf 'RCLONE_CONFIG_R2APP_ACCESS_KEY_ID=dummyid\nRCLONE_CONFIG_R2APP_SECRET_ACCESS_KEY=dummysecret\nRCLONE_CONFIG_R2APP_ENDPOINT=http://127.0.0.1:8911\nRCLONE_CONFIG_R2APP_REGION=auto\n' > plain-r2.txt
        printf 'RCLONE_CONFIG_MEGATEST_ACCESS_KEY_ID=dummyid\nRCLONE_CONFIG_MEGATEST_SECRET_ACCESS_KEY=dummysecret\n' > plain-mega.txt
        printf 'RCLONE_CONFIG_R2SPREAD_ACCESS_KEY_ID=dummyid\nRCLONE_CONFIG_R2SPREAD_SECRET_ACCESS_KEY=dummysecret\nRCLONE_CONFIG_R2SPREAD_ENDPOINT=http://127.0.0.1:8911\nRCLONE_CONFIG_R2SPREAD_REGION=auto\n' > plain-rw.txt
        sops --encrypt --age "$pub" --input-type binary --output-type binary plain-r2.txt > r2.enc 2>sops-r2.log || { cat sops-r2.log >&2; fail "sealing the r2 dummy failed"; }
        sops --encrypt --age "$pub" --input-type binary --output-type binary plain-mega.txt > mega.enc 2>sops-mega.log || { cat sops-mega.log >&2; fail "sealing the mega dummy failed"; }
        sops --encrypt --age "$pub" --input-type binary --output-type binary plain-rw.txt > rw.enc 2>sops-rw.log || { cat sops-rw.log >&2; fail "sealing the rw dummy failed"; }
        # the rendered start scripts, staged at this build dir (sealed file, age key, cache, mountpoint)
        cat > r2.script <<'R2EOF'
        ${r2svc.serviceConfig.ExecStart.text}
        R2EOF
        cat > mega.script <<'MGEOF'
        ${mgsvc.serviceConfig.ExecStart.text}
        MGEOF
        cat > rw.script <<'RWEOF'
        ${rwsvc.serviceConfig.ExecStart.text}
        RWEOF
        for f in r2.script mega.script rw.script; do bash -n "$f" || fail "$f has a syntax error"; done
        sed -i -e "s|/nonexistent/age.key|$PWD/age.key|g" -e "s|${sealedR2}|$PWD/r2.enc|g" -e "s|/nonexistent-cache|$PWD/cache-r2|g" -e "s|/run/s3mount/s3mount-r2-app|$PWD/mnt-r2|g" -e "s|/s3/r2/app|$PWD/mnt-r2|g" r2.script
        sed -i -e "s|/nonexistent/age.key|$PWD/age.key|g" -e "s|${sealedMega}|$PWD/mega.enc|g" -e "s|/nonexistent-cache|$PWD/cache-mega|g" -e "s|/run/s3mount/s3mount-mega-test|$PWD/mnt-mega|g" -e "s|/s3/mega/test|$PWD/mnt-mega|g" mega.script
        sed -i -e "s|/nonexistent/age.key|$PWD/age.key|g" -e "s|${sealedRw}|$PWD/rw.enc|g" -e "s|/nonexistent-cache|$PWD/cache-rw|g" -e "s|/run/s3mount/s3mount-r2-spread|$PWD/mnt-rw|g" -e "s|/s3/r2/spread|$PWD/mnt-rw|g" rw.script
        # the remote the mount line names (taken from the rendered script, never hand-written)
        r2remote=$(grep -o 'exec rclone mount [^ ]*' r2.script | awk '{print $4}')
        mgremote=$(grep -o 'exec rclone mount [^ ]*' mega.script | awk '{print $4}')
        [ -n "$r2remote" ] && [ -n "$mgremote" ] || fail "no mount line found in a rendered script"
        echo "mount lines: $r2remote / $mgremote"
        # run each start script up to (not including) its exec, then lsf the mount-line remote
        run_upto_config() { # $1 script $2 tag
          mkdir -p "run-$2"
          sed '/^exec rclone mount /,$d' "$1" > "$2.head"
          ( export RUNTIME_DIRECTORY=$PWD/run-$2; bash "$2.head" ) > "$2.out" 2> "$2.err" || { cat "$2.err" >&2; fail "start logic $2 failed"; }
        }
        mkdir -p served/app served/test served/spread
        echo hello-r2 > served/app/hello.txt
        echo hello-mega > served/test/hello.txt
        echo hello-rw > served/spread/hello.txt
        rclone serve s3 --config /dev/null --auth-key dummyid,dummysecret --addr 127.0.0.1:8911 served > s3-8911.log 2>&1 &
        s3pid1=$!
        rclone serve s3 --config /dev/null --auth-key dummyid,dummysecret --addr 127.0.0.1:8912 served > s3-8912.log 2>&1 &
        s3pid2=$!
        trap 'kill $s3pid1 $s3pid2 2>/dev/null || true' EXIT
        for p in 8911 8912; do for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null && break; sleep 0.1; done; (exec 3<>/dev/tcp/127.0.0.1/$p) 2>/dev/null || fail "serve s3 on $p did not come up"; done
        run_upto_config r2.script r2
        rclone --config run-r2/rclone.conf lsf "$r2remote" > r2.lsf 2> r2.lsferr || { cat r2.lsferr >&2; fail "lsf $r2remote failed (section or endpoint wrong)"; }
        grep -qx 'hello.txt' r2.lsf || { cat r2.lsf >&2; fail "lsf $r2remote does not list hello.txt"; }
        grep -qx 'endpoint = http://127.0.0.1:8911' run-r2/rclone.conf || { cat run-r2/rclone.conf >&2; fail "the r2 config lacks the sealed endpoint"; }
        grep -qx 'region = auto' run-r2/rclone.conf || { cat run-r2/rclone.conf >&2; fail "the r2 config lacks its region"; }
        section=$(head -1 run-r2/rclone.conf | tr -d '[]')
        [ "$r2remote" = "$section:app" ] || fail "the r2 mount line ($r2remote) does not name the config section ($section)"
        run_upto_config mega.script mega
        rclone --config run-mega/rclone.conf lsf "$mgremote" > mega.lsf 2> mega.lsferr || { cat mega.lsferr >&2; fail "lsf $mgremote failed"; }
        grep -qx 'hello.txt' mega.lsf || { cat mega.lsf >&2; fail "lsf $mgremote does not list hello.txt"; }
        grep -qx 'endpoint = http://127.0.0.1:8912' run-mega/rclone.conf || { cat run-mega/rclone.conf >&2; fail "the mega config lacks its catalog endpoint"; }
        section=$(head -1 run-mega/rclone.conf | tr -d '[]')
        [ "$mgremote" = "$section:test" ] || fail "the mega mount line ($mgremote) does not name the config section ($section)"
        # carry-over: a pending upload survives a restart under the same remote name and cache dir.
        # The serves use the rendered config plus no_check_bucket in the config (the mount line
        # carries --s3-no-check-bucket, above the config: rclone hashes a remote overridden on the
        # command line, which would rename its cache, so the check keeps the flag in the config).
        cp run-r2/rclone.conf carry.conf
        printf 'no_check_bucket = true\n' >> carry.conf
        mkdir -p cache-carry
        rclone --config carry.conf serve webdav "$r2remote" --addr 127.0.0.1:8913 --vfs-cache-mode full --cache-dir $PWD/cache-carry --vfs-write-back 10m > wd1.log 2>&1 &
        wdpid=$!
        for _ in $(seq 100); do (exec 3<>/dev/tcp/127.0.0.1/8913) 2>/dev/null && break; sleep 0.1; done
        echo pending-carry > pending.txt
        curl -fsS -T pending.txt http://127.0.0.1:8913/pending.txt >/dev/null || { cat wd1.log >&2; fail "the webdav PUT failed"; }
        kill $wdpid; wait $wdpid 2>/dev/null || true
        [ ! -e served/app/pending.txt ] || fail "pending.txt reached the store before the restart"
        [ -f cache-carry/vfs/R2APP/app/pending.txt ] || { find cache-carry >&2; fail "pending.txt is not in the R2APP cache"; }
        rclone --config carry.conf serve webdav "$r2remote" --addr 127.0.0.1:8913 --vfs-cache-mode full --cache-dir $PWD/cache-carry --vfs-write-back 1s > wd2.log 2>&1 &
        wdpid=$!
        for _ in $(seq 60); do [ -f served/app/pending.txt ] && break; sleep 1; done
        kill $wdpid 2>/dev/null; wait $wdpid 2>/dev/null || true
        [ -f served/app/pending.txt ] || { cat wd2.log >&2; fail "pending.txt did not upload after restart with the same remote name"; }
        [ "$(cat served/app/pending.txt)" = pending-carry ] || fail "pending.txt content differs after the carry-over"
        # cache stamp guard, through the rendered start script (the guard sits before `exec rclone mount`):
        # 1. read-write, planted file under vfs/, no stamp: refused, exit 1, message present, file intact.
        #    (the rendered cacheDir after staging is $PWD/cache-rw/r2/spread)
        mkdir -p cache-rw/r2/spread/vfs/'R2APP{abcde}'/app
        printf 'pending-old-renderer\n' > cache-rw/r2/spread/vfs/'R2APP{abcde}'/app/pending.txt
        mkdir -p run-rw-refuse
        sed '/^exec rclone mount /,$d' rw.script > rw-refuse.head
        set +e
        ( export RUNTIME_DIRECTORY=$PWD/run-rw-refuse; bash rw-refuse.head ) > rw-refuse.out 2> rw-refuse.err
        refuse_rc=$?
        set -e
        [ "$refuse_rc" -eq 1 ] || { cat rw-refuse.err >&2; fail "read-write guard: expected exit 1 from the refusal, got $refuse_rc"; }
        grep -F "NOT mounted:" rw-refuse.err | grep -F "holds files from an earlier renderer that may be pending uploads" >/dev/null || { cat rw-refuse.err >&2; fail "read-write guard refusal lacks the expected journal message"; }
        [ "$(cat cache-rw/r2/spread/vfs/'R2APP{abcde}'/app/pending.txt)" = pending-old-renderer ] || fail "read-write guard altered the planted file"
        [ ! -e cache-rw/r2/spread/.rclone-volumes-cache ] || fail "read-write guard wrote a stamp on refusal"
        # 2. same with the stamp present: proceeds to the mount line (lsf of the mount-line remote works).
        printf 'rclone-volumes 1\n' > cache-rw/r2/spread/.rclone-volumes-cache
        run_upto_config rw.script rw
        rwremote=$(grep -o 'exec rclone mount [^ ]*' rw.script | awk '{print $4}')
        rclone --config run-rw/rclone.conf lsf "$rwremote" > rw.lsf 2> rw.lsferr || { cat rw.lsferr >&2; fail "read-write with stamp: lsf $rwremote failed"; }
        grep -qx 'hello.txt' rw.lsf || { cat rw.lsf >&2; fail "read-write with stamp does not list hello.txt"; }
        # 3. read-only, planted file and no stamp: proceeds (cold start) and writes the stamp.
        #    (a copy of the rendered script routed to a fresh cache dir; the earlier r2 run already stamped cache-r2/r2/app)
        sed "s|$PWD/cache-r2|$PWD/cache-ro|g" r2.script > ro.script
        mkdir -p cache-ro/r2/app/vfs/'R2APP{abcde}'/app
        printf 'pending-old-renderer-ro\n' > cache-ro/r2/app/vfs/'R2APP{abcde}'/app/pending.txt
        [ ! -e cache-ro/r2/app/.rclone-volumes-cache ] || fail "cache-ro stamp exists before the read-only run"
        run_upto_config ro.script r2ro
        [ "$(cat cache-ro/r2/app/.rclone-volumes-cache)" = 'rclone-volumes 1' ] || fail "read-only run did not write the stamp 'rclone-volumes 1'"
        echo "ok   - offline lsf for both rows, sealed endpoint honoured, carry-over with the same remote name, cache stamp guard (refuse / stamp-present / read-only cold start)"
        touch $out
      '';

  rclone-version = let r = self.packages.x86_64-linux.rclone; in
    assert lib.versionAtLeast r.version "1.76.0";
    pkgs.runCommand "rclone-version" { } "echo ${r.version} > $out";

  rclone-volume-metrics = pkgs.runCommand "rclone-volume-metrics" { nativeBuildInputs = [ pkgs.jq pkgs.gawk pkgs.coreutils ]; } ''
    cp ${src}/metrics.sh ${src}/metrics.test.sh .
    bash ./metrics.test.sh
    touch $out
  '';

  # The attach unit hands the volume's path, the container's pid and the target to the released `czfs attach`, and that binary refuses what it must
  # (what it does to a container's mounts is tested where it is written, in chqf).
  rclone-volume-attach = pkgs.runCommand "rclone-volume-attach" { unit = svc.rclone-media-desk.serviceConfig.ExecStart; czfs = lib.getExe (pkgs.callPackage ../pkgs/czfs { }); } ''
    grep -F 'exec czfs attach /media-volume "$pid" "$3"' "''${unit%% *}"
    rc=0; "$czfs" attach /proc 1 /nowhere 2>err || rc=$?
    [ "$rc" = 2 ] && grep -qx 'attach: /proc is not a FUSE mount on this host: nothing to attach' err
    rc=0; "$czfs" attach /proc 2>err || rc=$?
    [ "$rc" = 64 ]
    touch $out
  '';
}
