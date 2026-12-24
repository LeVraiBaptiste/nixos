# Quick settings tile (top right) to cut this host off the Internet:
#   Internet      no restriction
#   LAN + Nebula  local networks (private ranges, link-local, multicast) and the mesh
#   Nebula only   the mesh alone
# Each restriction is an nftables table loaded by its own systemd unit (no WantedBy: a
# reboot always comes back to Internet). The tables only filter what leaves the host or
# its containers, by destination; existing Internet connections are cut too, as there is
# no "established" shortcut. Nebula keeps working everywhere: its UDP underlay (source
# port vars.nebula.port, to the lighthouse/relay and to peers) is always allowed.
# Polkit lets the wheel group start/stop these two units without a password, one unit
# per systemctl call (a multi-unit call is a batch request polkit sees without the unit).
# The extension must be enabled once (GNOME keeps the enabled list per user):
#   gnome-extensions enable network-scope@levraibaptiste.github.io
{
  config,
  lib,
  pkgs,
  vars,
  ...
}:
let
  uuid = "network-scope@levraibaptiste.github.io";
  src = ../../config/gnome-network-scope;
  nft = "${pkgs.nftables}/bin/nft";
  systemctl = "${config.systemd.package}/bin/systemctl";
  nebulaIf = "nebula.homelab";

  scopes = {
    lan = {
      description = "Network scope: LAN + Nebula only";
      rules = ''
        ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 224.0.0.0/4, 255.255.255.255 } accept
        ip6 daddr { fc00::/7, fe80::/10, ff00::/8 } accept
      '';
    };
    nebula = {
      description = "Network scope: Nebula only";
      rules = "";
    };
  };

  table = name: "network_scope_${name}";

  # The table is created empty then deleted first, so loading it again replaces it
  ruleset =
    name: scope:
    pkgs.writeText "network-scope-${name}.nft" ''
      table inet ${table name} {}
      delete table inet ${table name}
      table inet ${table name} {
        chain allowed {
          oifname "lo" accept
          oifname "${nebulaIf}" accept
          # Nebula underlay: lighthouse, relay and direct tunnels to the peers
          udp sport ${toString vars.nebula.port} accept
          # Local containers (Docker bridges)
          oifname "docker0" accept
          oifname "br-*" accept
          # DHCP and IPv6 neighbor discovery, to keep the link itself up
          udp sport 68 udp dport 67 accept
          udp dport 547 accept
          icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert, mld-listener-report, mld2-listener-report } accept
          ${scope.rules}
          drop
        }

        chain output {
          type filter hook output priority filter; policy accept;
          jump allowed
        }

        # Traffic of the containers, which doesn't go through the output hook
        chain forward {
          type filter hook forward priority filter; policy accept;
          iifname "docker0" jump allowed
          iifname "br-*" jump allowed
        }
      }
    '';

  units = lib.mapAttrsToList (name: _: "network-scope-${name}.service") scopes;

  extension = pkgs.runCommand "gnome-shell-extension-network-scope" { } ''
    dir=$out/share/gnome-shell/extensions/${uuid}
    mkdir -p $dir
    cp ${src}/metadata.json $dir/
    substitute ${src}/extension.js $dir/extension.js \
      --subst-var-by systemctl ${systemctl}
  '';
in
{
  environment.systemPackages = [ extension ];

  systemd.services = lib.mapAttrs' (
    name: scope:
    lib.nameValuePair "network-scope-${name}" {
      inherit (scope) description;
      # One restriction at a time. Each has its own table, so the stop of one and the
      # start of the other can run in any order without opening a gap.
      conflicts = lib.filter (u: u != "network-scope-${name}.service") units;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${nft} -f ${ruleset name scope}";
        ExecStop = "${nft} delete table inet ${table name}";
      };
    }
  ) scopes;

  security.polkit.enable = true;
  security.polkit.extraConfig = ''
    // Network scope tile: start/stop of its units for the local active session
    polkit.addRule(function (action, subject) {
      if (action.id == "org.freedesktop.systemd1.manage-units" &&
          ${builtins.toJSON units}.indexOf(action.lookup("unit")) >= 0 &&
          ["start", "stop"].indexOf(action.lookup("verb")) >= 0 &&
          subject.local && subject.active && subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';
}
