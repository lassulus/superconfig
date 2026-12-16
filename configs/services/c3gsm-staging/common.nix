# Staging instances of the c3gsm room's Hermes (configs/hermes-agent/bots/c3gsm.nix):
# https://<name>.c3gsm.lassul.us ends TLS on `proxy` (proxy.nix: wildcard
# cert, login on id.lassul.us for the Zitadel project c3gsm) and goes over
# retiolum to a Caddy on `backend` (host.nix), whose Caddyfile the bot edits
# itself to route each name to one of its services. Imported by both.
{
  domain = "c3gsm.lassul.us";
  backend = "styx";
  proxy = "neoprism";
  port = 8640;
}
