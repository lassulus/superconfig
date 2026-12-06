# Helios (pkgs/helios-server) for the NixOS SC election 2026: voters log in
# with GitHub and are matched by their login against the election's voter
# list, which helios-voters builds from the eligible voter list at upload
# time. The host runs Helios with its database; the proxy holds the public
# name and forwards to it over retiolum. Imported by host.nix and proxy.nix.
{
  domain = "vote.lassul.us";
  host = "coaxmetal";
  proxy = "neoprism";
  port = 9132;
  # GitHub logins that may create elections (and administer all of them)
  admins = [ "Lassulus" ];
  # read by helios-voters when run; only the githubId column is used
  votersUrl = "https://raw.githubusercontent.com/NixOS/SC-election-2026/main/eligible.csv";
}
