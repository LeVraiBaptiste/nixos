{ pkgs, ... }:
{
  services.ollama = {
    enable = true;
    package = pkgs.ollama-cuda;
    # All interfaces, but no firewall opening: only Nebula (trusted interface, filtered by
    # certificate group in hosts/desktop) reaches it from outside, never the LAN
    host = "0.0.0.0";
    loadModels = [ "gemma4:e4b" ];
    environmentVariables = {
      OLLAMA_KEEP_ALIVE = "5m";
    };
  };

  environment.systemPackages = [ pkgs.ollama-cuda ];
}
