# Helios with a local PostgreSQL: the web server, the task worker (cast
# votes, voter files, tallies, emails; tasks are queued in the database)
# and a setup unit that migrates the database and marks the admins. Only
# GitHub logins; only the admins may create elections. A function of the
# data that differs between the host (./host.nix) and the NixOS test
# (./test.nix).
{
  package,
  # public URL; also the only host name Helios answers to
  url,
  listen,
  # GitHub logins that may create elections; an admin no longer listed
  # loses the flag
  admins,
  # SECRET_KEY, EMAIL_OPTOUT_SECRET, GH_CLIENT_ID, GH_CLIENT_SECRET
  environmentFiles,
  # SMTP and the like
  environment ? { },
}:
{ lib, pkgs, ... }:
let
  # settings.py hardcodes HELIOS_ADMIN_ONLY = False
  settings = pkgs.writeTextDir "helios_nixos.py" ''
    from settings import *  # noqa: F401,F403
    HELIOS_ADMIN_ONLY = True
  '';
  env = {
    DJANGO_SETTINGS_MODULE = "helios_nixos";
    PYTHONPATH = toString settings;
    DEBUG = "0";
    # TLS ends at the proxy, which sets X-Forwarded-Proto
    SSL = "1";
    URL_HOST = url;
    ALLOWED_HOSTS = lib.head (lib.splitString "/" (lib.removePrefix "https://" url));
    AUTH_ENABLED_SYSTEMS = "github";
    AUTH_DEFAULT_SYSTEM = "github";
    DATABASE_URL = "postgres://helios@%2Frun%2Fpostgresql/helios";
    DATABASE_SSL_REQUIRE = "0";
    # A GitHub App grants no OAuth scopes, and its token response says so
    # (scope=""); oauthlib takes that for a changed scope and refuses it.
    OAUTHLIB_RELAX_TOKEN_SCOPE = "1";
  }
  // environment;
  setAdmins = pkgs.writeText "helios-admins.py" ''
    from django.db.models.functions import Lower
    from helios_auth.models import User

    admins = ${builtins.toJSON admins}
    for login in admins:
        try:
            user = User.get_by_type_and_id("github", login)
        except User.DoesNotExist:
            # the login fills in name and email
            user = User.objects.create(user_type="github", user_id=login, name=login, info={})
        if not user.admin_p:
            user.admin_p = True
            user.save()
    (User.objects.filter(admin_p=True)
        .annotate(login=Lower("user_id"))
        .exclude(user_type="github", login__in=[a.lower() for a in admins])
        .update(admin_p=False))
  '';
  service = {
    User = "helios";
    Group = "helios";
    EnvironmentFile = environmentFiles;
    NoNewPrivileges = true;
    PrivateTmp = true;
    PrivateDevices = true;
    ProtectHome = true;
    ProtectSystem = "strict";
    ProtectKernelTunables = true;
    ProtectKernelModules = true;
    ProtectControlGroups = true;
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
    ];
  };
in
{
  users.users.helios = {
    isSystemUser = true;
    group = "helios";
  };
  users.groups.helios = { };

  services.postgresql = {
    enable = true;
    ensureDatabases = [ "helios" ];
    ensureUsers = [
      {
        name = "helios";
        ensureDBOwnership = true;
      }
    ];
  };

  systemd.services.helios-setup = {
    description = "Helios database migrations and admins";
    requires = [ "postgresql.target" ];
    after = [ "postgresql.target" ];
    environment = env;
    serviceConfig = service // {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${package}/bin/helios-manage migrate --no-input
      ${package}/bin/helios-manage shell --no-imports -c "exec(open('${setAdmins}').read())"
    '';
  };

  systemd.services.helios = {
    description = "Helios voting";
    wantedBy = [ "multi-user.target" ];
    requires = [ "helios-setup.service" ];
    after = [ "helios-setup.service" ];
    environment = env;
    serviceConfig = service // {
      # no control socket: it would go into $HOME
      ExecStart = "${package}/bin/helios-gunicorn wsgi:application --bind ${listen} --workers 4 --no-control-socket";
      Restart = "on-failure";
    };
  };

  systemd.services.helios-worker = {
    description = "Helios tasks";
    wantedBy = [ "multi-user.target" ];
    requires = [ "helios-setup.service" ];
    after = [ "helios-setup.service" ];
    environment = env;
    serviceConfig = service // {
      ExecStart = "${package}/bin/helios-manage db_worker";
      Restart = "on-failure";
    };
  };
}
