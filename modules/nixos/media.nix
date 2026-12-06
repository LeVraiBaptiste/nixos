{ pkgs, ... }:
{
  environment.systemPackages = with pkgs; [
    vlc
    gimp
    usbimager
    mlt
    ffmpeg
    # Native Jellyfin client (formerly Jellyfin Media Player): direct-plays
    # 4K HEVC/DV that browsers can't, decoded locally instead of a software
    # transcode on the server's GPU-less Xeon
    jellyfin-desktop
  ];
}
