{
  description = "nixs3: Nix deployment of S3 (nixstorage family)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
      };

  outputs = { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      lib = nixpkgs.lib;
    in
    {
      packages.${system} = {
        seaweedfs-cw = pkgs.callPackage ./pkgs/seaweedfs-cw { };
        # the outcome check of an S3 gateway (verify-s3) and the SeaweedFS roll gate: the released binary of cswd
        swfs-tool = pkgs.callPackage ./pkgs/swfs-tool { };
        # `czfs attach` of the LXC pass-through: the released binary of czfs
        czfs = pkgs.callPackage ./pkgs/czfs { };
        # rclone 1.76.0, the floor of the rclone volumes: the upstream release, fetched
        rclone = pkgs.callPackage ./pkgs/rclone { };
      };

      # S3 buckets (optionally rclone crypt) mounted as permanent read-write volumes: modules/rclone-volumes/default.nix
      nixosModules.rclone-volumes = ./modules/rclone-volumes;
      # the same file for a distro host managed by system-manager (it needs nothing NixOS-only; see the module's header)
      systemManagerModules.rclone-volumes = ./modules/rclone-volumes;
      # the lazy /s3 family (on-demand binds over staging rclone mounts); maps onto rclone-volumes
      nixosModules.s3-mounts = ./modules/s3-mounts;
      systemManagerModules.s3-mounts = ./modules/s3-mounts;

      checks.${system} = import ./checks { inherit pkgs lib nixpkgs self; };
    };
}
