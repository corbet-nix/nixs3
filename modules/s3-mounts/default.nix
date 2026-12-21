# nixosModules.s3-mounts / systemManagerModules.s3-mounts: the lazy /s3 family.
#
# One declaration per mount: nixs3.s3Mounts.remote.<name> = { store; bucket (null = whole store);
# credentialFile (sealed env file in the CONSUMER's tree); hosts; provider; endpoint; region;
# readWrite; cacheMaxSize }. This module renders each row whose `hosts` contains this host
# (nixs3.s3Mounts.host) AND whose credentialFile exists (builtins.pathExists) as a lazy
# nixs3.rcloneVolumes volume named s3mount-<store>-<bucket> (s3mount-<store> for a store-level
# row): the rclone service mounts at a staging path under /run/s3mount, a bind mount presents
# it at /s3/<store>/<bucket> (or /s3/<store>), an automount mounts on first access and unmounts
# it idle. Rows without a credential file are not generated; they are listed in a warning and in
# /etc/s3mount-pending.txt (nixs3.s3Mounts.pendingText is exposed for the caller, who writes the
# file). Two rows of this host at one mountpoint are refused, ready or not.
#
# One implementation for all S3 mounts: this module is a thin mapper onto
# rclone-volumes. Deployment logic lives here, in the S3 domain repository;
# private values (catalog rows, sealed files, host identities, cache roots)
# stay in the consumer.
{ config, lib, pkgs, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.nixs3.s3Mounts;

  remoteOpts = { config, ... }: {
    options = {
      store = mkOption { type = types.str; description = "Where the store is (e.g. mega, r2, b2, filebase, idrive, scw; the consumer's own store names go here)."; };
      bucket = mkOption { type = types.nullOr types.str; default = null; description = "The bucket; null = the whole store (rclone remote:); /s3/<store> then lists the buckets of the key."; };
      credentialFile = mkOption { type = types.path; description = "The sealed env file (RCLONE_CONFIG_<REMOTE>_ACCESS_KEY_ID/_SECRET_ACCESS_KEY[, _ENDPOINT]) in the consumer's tree; need not exist yet."; };
      hosts = mkOption { type = types.listOf types.str; default = [ ]; description = "The hosts that mount this row; the consumer sets them (a row mounts nowhere until a host is listed)."; };
      provider = mkOption { type = types.str; default = "Other"; description = "rclone s3 provider."; };
      endpoint = mkOption { type = types.nullOr types.str; default = null; description = "S3 endpoint URL; null = a line of the credential file."; };
      region = mkOption { type = types.nullOr types.str; default = null; description = "S3 region; null = none from the table (a _REGION line of the credential file, if present, is written into the config)."; };
      readWrite = mkOption { type = types.bool; default = false; description = "Read-write mount; default read-only."; };
      cacheMaxSize = mkOption { type = types.nullOr types.str; default = null; description = "--vfs-cache-max-size of this mount; null = nixs3.s3Mounts.cacheMaxSize for its mode."; };
      dirCacheTime = mkOption { type = types.str; default = "5m"; description = "--dir-cache-time."; };
      present = mkOption { type = types.bool; default = builtins.pathExists config.credentialFile; description = "Does the credential file exist? Decides whether the mount is generated; overridable only in tests."; };
    };
  };

  mine = lib.filterAttrs (_: r: lib.elem cfg.host r.hosts) cfg.remote;
  ready = lib.filterAttrs (_: r: r.present) mine;
  pending = lib.filterAttrs (_: r: !r.present) mine;

  mountpointOf = r: "/s3/${if r.bucket == null then r.store else "${r.store}/${r.bucket}"}";
  cacheDirOf = r: "${cfg.cacheRoot}/${r.store}/${if r.bucket == null then "_store" else r.bucket}";
  sizeOf = r: if r.cacheMaxSize != null then r.cacheMaxSize else if r.readWrite then cfg.cacheMaxSize.readWrite else cfg.cacheMaxSize.readOnly;

  # The remote name the sealed credential files use: the store and bucket
  # letters and digits, upper case. It is the name of the config section and
  # of the mount line. The VFS cache directory is vfs/<NAME>{<hash>}, the
  # hash over the remote's backend flags (the mount line carries --s3-*
  # flags), so it is NOT the directory the previous renderer used: that one
  # defined its remote in the environment and rclone hashed it differently
  # (vfs/<NAME>{<other hash>}). Nothing carries over from the old renderer;
  # the old cache dirs are orphaned, the first start is cold, and the
  # rclone-volumes stamp guard refuses a read-write cache that still holds
  # files until an operator has checked them. Changing any --s3-* flag
  # renames the new cache directory again.
  alnumUpper = s: lib.toUpper (lib.concatStrings (lib.filter (c: builtins.match "[A-Za-z0-9]" c != null) (lib.stringToCharacters s)));
  volumes = lib.mapAttrs' (name: r: lib.nameValuePair "s3mount-${name}" {
    path = mountpointOf r;
    lazy = true;
    idleTimeout = cfg.idleTimeout;
    runtimeMountRoot = "/run/s3mount";
    startTimeout = cfg.startTimeout;
    remote = { inherit (r) provider endpoint region bucket; };
    secrets = {
      secretFile = r.credentialFile;
      environment.SOPS_AGE_KEY_FILE = cfg.ageKeyFile;
      requiresMountsFor = [ (builtins.dirOf cfg.ageKeyFile) ];
    };
    cacheDir = cacheDirOf r;
    remoteName = alnumUpper "${r.store}${if r.bucket == null then "" else r.bucket}";
    requireCacheMountPoint = false;
    settings = {
      readOnly = !r.readWrite;
      cacheMaxSize = sizeOf r;
      cacheMaxAge = cfg.cacheMaxAge;
      dirCacheTime = r.dirCacheTime;
      attrTimeout = cfg.attrTimeout;
      ioTimeout = cfg.ioTimeout;
      connectTimeout = cfg.connectTimeout;
      retries = 1;
      lowLevelRetries = 2;
      writeBack = if r.readWrite then cfg.writeBack else null;
    };
    uid = cfg.uid;
    gid = cfg.gid;
    umask = "077";
    # --s3-no-check-bucket comes from rclone-volumes (once); the lazy family logs at NOTICE, as the previous renderer did.
    extraArgs = [ "--log-level NOTICE" ];
    metrics.enable = false;
  }) ready;

  pendingText = ''
    # /s3 mounts declared for ${cfg.host} but not generated: their sealed credential file is not yet in the consumer tree.
    ${lib.concatStringsSep "\n" (map (n: "${mountpointOf pending.${n}}  needs  ${toString pending.${n}.credentialFile}") (lib.sort (a: b: a < b) (lib.attrNames pending)))}
  '';
in
{
  options.nixs3.s3Mounts = {
    enable = mkOption { type = types.bool; default = true; description = "Render /s3."; };
    host = mkOption { type = types.str; description = "This host's name in the rows' hosts filter (the consumer's name for this machine; a row mounts only where its hosts list names it)."; };
    remote = mkOption { type = types.attrsOf (types.submodule remoteOpts); default = { }; description = "The S3 mounts (catalog rows), filtered by hosts."; };
    uid = mkOption { type = types.int; default = 1000; description = "Owner of the files."; };
    gid = mkOption { type = types.int; default = 1000; description = "Group of the files."; };
    ageKeyFile = mkOption { type = types.str; description = "The age key that unseals the credential files on this host."; };
    cacheRoot = mkOption { type = types.str; description = "Directory holding one cache directory per mount (<cacheRoot>/<store>/<bucket>)."; };
    cacheMaxSize = {
      readOnly = mkOption { type = types.str; default = "5G"; description = "--vfs-cache-max-size of a read-only mount."; };
      readWrite = mkOption { type = types.str; default = "20G"; description = "--vfs-cache-max-size of a read-write mount."; };
    };
    cacheMaxAge = mkOption { type = types.str; default = "24h"; description = "--vfs-cache-max-age."; };
    attrTimeout = mkOption { type = types.str; default = "30s"; description = "--attr-timeout."; };
    ioTimeout = mkOption { type = types.str; default = "20s"; description = "--timeout."; };
    connectTimeout = mkOption { type = types.str; default = "10s"; description = "--contimeout."; };
    startTimeout = mkOption { type = types.str; default = "60s"; description = "TimeoutStartSec of the mount (first access)."; };
    idleTimeout = mkOption { type = types.str; default = "10min"; description = "TimeoutIdleSec of the automount."; };
    writeBack = mkOption { type = types.str; default = "5s"; description = "--vfs-write-back of a read-write mount."; };
    # no default: a read-only option takes one definition, and a default would count as the first
    pendingText = mkOption { type = types.str; readOnly = true; description = "The rows of this host that are not generated because their credential file does not exist yet, one line each (mountpoint and credential file); the text of the caller's /etc/s3mount-pending.txt."; };
  };

  config = lib.mkMerge [
    {
      nixs3.s3Mounts.pendingText = pendingText;
      assertions = [
        { assertion = lib.length (lib.unique (map mountpointOf (lib.attrValues mine))) == lib.length (lib.attrValues mine); message = "nixs3.s3Mounts (${cfg.host}): two mounts share a mountpoint"; }
      ];
    }
    (lib.mkIf (cfg.enable && ready != { }) {
      warnings = lib.optional (pending != { })
        "nixs3.s3Mounts (${cfg.host}): ${toString (lib.length (lib.attrNames pending))} mount(s) have no credential file yet and are NOT generated: ${lib.concatMapStringsSep ", " (n: "${mountpointOf pending.${n}} (${toString pending.${n}.credentialFile})") (lib.attrNames pending)}";
      nixs3.rcloneVolumes = volumes;
    })
  ];
}
