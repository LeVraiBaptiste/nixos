# Public ingress on remote: a TLS passthrough, it never holds a key nor sees plaintext.
# nginx reads the SNI of the ClientHello and splices the TCP stream of any *.<domain> to
# the server's Caddy over Nebula, with the client's address in a PROXY protocol header.
# The whole configuration is config/remote/nginx.conf.
{
  lib,
  vars,
  ...
}:
{
  services.nginx = {
    enable = true;
    # Verbatim nginx.conf, with this host's values in place of its placeholders.
    # Still checked at build time (validateConfigFile, gixy).
    config =
      builtins.replaceStrings
        [ "@server_ip@" "@subdomain@" ]
        [
          vars.nebula.hosts.server.ip
          "^([a-z0-9-]+\\.)+${lib.escapeRegex vars.domain}$"
        ]
        (builtins.readFile ../../config/remote/nginx.conf);
  };
}
