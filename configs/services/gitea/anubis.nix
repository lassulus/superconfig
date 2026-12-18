# Anubis in front of Gitea's web pages, with the krebs look of tv's hrm
# (modules/anubis-krebs.nix, 3d59cbd664b251a57903363a1291283b3e907953):
# krebs.svg (krebs/painload cholerab/bling/krebs-v2.svg) for every mood of
# the mascot, anubis.css in place of Anubis's stylesheet, and the title and
# mascot credit changed in the binary.
{ config, pkgs, ... }:
{
  services.anubis.instances.gitea.settings.TARGET =
    "http://127.0.0.1:${toString config.lass.servicePorts.gitea}";
  # the socket's group
  users.users.nginx.extraGroups = [ config.users.groups.anubis.name ];

  # The page's texts are in the binary, the translations as the JSON files
  # are; spaces after a replacement keep the length.
  services.anubis.package =
    pkgs.runCommand "anubis-${pkgs.anubis.version}" { inherit (pkgs.anubis) meta; }
      ''
        cp ${pkgs.anubis}/bin/anubis anubis
        chmod u+w anubis
        # Replaces OLD by NEW, which must be found N times.
        replace() {
          N=$1 OLD=$2 NEW=$3 ${pkgs.perl}/bin/perl -0777 -i -pe '
            my ($n, $old, $new) = @ENV{qw(N OLD NEW)};
            die "$old: too short\n" if length $old < length $new;
            $new .= " " x (length($old) - length($new));
            my $found = s/\Q$old\E/$new/g;
            die "$old: found $found times, not $n\n" unless $found == $n;
          ' anubis
        }
        locales=${pkgs.anubis.src}/lib/localization/locales
        # the title and heading, in every language
        for locale in $locales/*.json; do
          old=$(grep -o '"making_sure_not_bot": *"[^"]*"' "$locale") || continue
          replace 1 "$old" '"making_sure_not_bot": "hello! robot?"'
        done
        # the mascot's credit
        replace 1 ' <a href="https://bsky.app/profile/celphase.bsky.social"' \
                  ' <a href="https://github.com/krebs"'
        grep -ho '"celphase": *"[^"]*"' $locales/*.json | sort | uniq -c |
        while read -r n old; do
          replace "$n" "$old" "''${old/CELPHASE/krebs}"
        done
        install -D anubis $out/bin/anubis
      '';

  services.nginx.virtualHosts."git.lassul.us".locations = {
    "= /.within.website/x/xess/xess.min.css".alias = ./anubis.css;
    "~ ^/\\.within\\.website/x/cmd/anubis/static/img/".extraConfig = ''
      alias ${./krebs.svg};
      types { }
      default_type image/svg+xml;
    '';
  };
}
