# Server uplinks: Wi-Fi (USB adapter, RTL8822BU) by default, powerline (eno2) as fallback.
# NetworkManager drops the Wi-Fi routes when the association is lost, which leaves the
# powerline ones. Wake-on-LAN always goes out on the powerline side.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  # Named after the USB port: keep the adapter there. On a USB 3 port it disconnected in a
  # loop; plugged elsewhere, it has another name and the server stays on powerline.
  wifi = "wlp0s20f0u9";
  powerline = "eno2";
  adapter = {
    vendor = "0bda";
    product = "b812";
  };
in
{
  # No OpenVPN plugin on the server (network.nix adds it for the workstations): built with
  # its GNOME editor, it brought GTK, GStreamer, ffmpeg and avahi into a headless system,
  # along with their CVEs. The VPN runs in gluetun.
  networking.networkmanager.plugins = lib.mkForce [ ];

  networking.networkmanager.ensureProfiles = {
    environmentFiles = [ config.sops.templates."wifi.env".path ];
    profiles.wifi = {
      connection = {
        id = "wifi";
        type = "wifi";
        interface-name = wifi;
        autoconnect = "true";
      };
      wifi = {
        mode = "infrastructure";
        ssid = "$WIFI_SSID";
        band = "a"; # 5 GHz
        powersave = 2; # disabled
      };
      wifi-security = {
        key-mgmt = "wpa-psk";
        psk = "$WIFI_PSK";
      };
      # Lowest metric wins. Set for IPv6 too, or that traffic would stay on powerline.
      ipv4 = {
        method = "auto";
        route-metric = 100;
      };
      ipv6 = {
        method = "auto";
        route-metric = 100;
      };
    };
  };

  # A default for the interface rather than a profile: it also applies to the one
  # NetworkManager generates by itself, so powerline never depends on the profiles above
  networking.networkmanager.settings."connection-powerline" = {
    match-device = "interface-name:${powerline}";
    "ipv4.route-metric" = 600;
    "ipv6.route-metric" = 600;
  };

  # SSID kept out of the public repo as well (it can be used to locate the house)
  sops = {
    secrets = {
      "wifi/ssid" = { };
      "wifi/psk" = { };
    };
    templates."wifi.env" = {
      content = ''
        WIFI_SSID="${config.sops.placeholder."wifi/ssid"}"
        WIFI_PSK="${config.sops.placeholder."wifi/psk"}"
      '';
      restartUnits = [ "NetworkManager-ensure-profiles.service" ];
    };
  };

  # Both uplinks are on the same subnet: each one only answers ARP for its own address,
  # otherwise the box may send the Wi-Fi traffic back over powerline.
  boot.kernel.sysctl = {
    "net.ipv4.conf.all.arp_ignore" = 1;
    "net.ipv4.conf.all.arp_announce" = 2;
  };

  # Replies may come back on the other uplink
  networking.firewall.checkReversePath = lib.mkDefault "loose";

  # No USB autosuspend for the adapter: when plugged in, and again after powertop, which
  # turns every power saving back on at boot
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="${adapter.vendor}", ATTR{idProduct}=="${adapter.product}", ATTR{power/control}="on"
  '';
  powerManagement.powertop.postStart = ''
    for dev in /sys/bus/usb/devices/*; do
      if [ "$(cat "$dev/idVendor" 2>/dev/null)" = ${adapter.vendor} ] &&
        [ "$(cat "$dev/idProduct" 2>/dev/null)" = ${adapter.product} ]; then
        echo on > "$dev/power/control"
      fi
    done
    ${pkgs.iw}/bin/iw dev ${wifi} set power_save off || true
  '';

  environment.systemPackages = [ pkgs.iw ];

  # Used by `wake-desktop` (modules/home/fish.nix): unlike wol, it sends on a given interface.
  # It writes raw Ethernet frames, so it gets that single capability instead of sudo.
  security.wrappers.ether-wake = {
    source = "${pkgs.busybox}/bin/ether-wake";
    owner = "root";
    group = "wheel";
    permissions = "u+rx,g+rx";
    capabilities = "cap_net_raw+ep";
  };
}
