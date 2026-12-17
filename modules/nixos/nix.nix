_: {
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];
  # trusted-users stays at its default (root): a trusted user can make the daemon accept
  # any store path, which is root without sudo. Only the deploy targets add bat
  # (nixos-rebuild --target-host copies the closure as bat).

  # Auto garbage-collect old generations
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # Allow unfree packages
  nixpkgs = {
    config = {
      allowUnfree = true;
      allowUnfreePredicate = _: true;
    };
  };
}
