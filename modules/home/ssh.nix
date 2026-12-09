{ vars, ... }:
{
  home-manager.users.bat =
    { config, lib, ... }:
    {
      programs.ssh = {
        enable = true;
        settings = {
          # Over Nebula, at home and away alike: at home the tunnel goes straight over the
          # LAN, so there is no need to switch addresses. If the mesh is down, use the LAN IP.
          desktop = {
            hostname = vars.nebula.hosts.desktop.ip;
            user = "bat";
          };
          server = {
            hostname = vars.nebula.hosts.server.ip;
            user = "bat";
          };
          # remote's SSH is public (over Nebula, it only accepts the server's certificate pull)
          remote = {
            hostname = lib.head (lib.splitString "/" vars.remote.ipv4);
            user = "bat";
          };
        };
      };

      # ~/.ssh/config is a regular file copied at activation, not a symlink into the
      # store: Orca runs in a bubblewrap user namespace where root-owned store paths
      # show up as owned by `nobody`, and ssh then rejects the config with
      # "Bad owner or permissions" (breaking git pull and ssh from Orca terminals).
      home.file.".ssh/config".enable = false;
      home.activation.sshConfig = lib.hm.dag.entryAfter [ "linkGeneration" ] ''
        run mkdir -p -m 700 "$HOME/.ssh"
        run rm -f "$HOME/.ssh/config"
        run install -m 600 ${config.home.file.".ssh/config".source} "$HOME/.ssh/config"
      '';
    };
}
