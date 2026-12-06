# Helios (heliosvoting.org), end-to-end verifiable voting: a Django app
# run from its source tree, as upstream does (Procfile). Static files are
# served by Django itself (urls.py), uploads live in the database.
#   helios-gunicorn wsgi:application ...   the web server
#   helios-manage migrate | db_worker ...  manage.py
# Settings come from the environment (settings.py); DJANGO_SETTINGS_MODULE
# may name a module on PYTHONPATH that starts with `from settings import *`.
{
  lib,
  python3,
  fetchFromGitHub,
  fetchPypi,
  makeWrapper,
  stdenvNoCC,
}:
let
  python = python3.override {
    self = python;
    packageOverrides = final: prev: {
      # settings.py uses the CSP_* settings of 3.x, which 4.x refuses
      django-csp = prev.django-csp.overridePythonAttrs (_old: rec {
        version = "3.8";
        src = fetchPypi {
          pname = "django_csp";
          inherit version;
          hash = "sha256-7w8an32Nporm4WnALprGYcDs8E23Dg0dhWQFEqaEccA=";
        };
        build-system = [ final.setuptools ];
        nativeCheckInputs = [ ];
        doCheck = false;
      });
      # the database backend of django-tasks, not in nixpkgs
      django-tasks-db = final.buildPythonPackage rec {
        pname = "django-tasks-db";
        version = "0.13.0";
        format = "wheel";
        src = fetchPypi {
          pname = "django_tasks_db";
          inherit version format;
          dist = "py3";
          python = "py3";
          hash = "sha256-o6RyULCdQOmyiYUdKlUNhA0p5Z7j5xFRKYMeKRuzVXY=";
        };
        dependencies = with final; [
          django
          django-stubs-ext
          django-tasks
          typing-extensions
        ];
        pythonImportsCheck = [ "django_tasks_db" ];
      };
    };
  };
  # pyproject.toml, without the test and Amazon SES (EMAIL_USE_AWS) ones
  env = python.withPackages (
    ps: with ps; [
      django
      django-tasks
      django-tasks-db
      django-picklefield
      django-anymail
      python-dateutil
      nh3
      django-csp
      validate-email
      pycryptodome
      python3-openid
      google-auth
      google-auth-oauthlib
      requests
      requests-oauthlib
      rollbar
      django-auth-ldap
      python-ldap
      dj-database-url
      psycopg2
      gunicorn
    ]
  );
in
stdenvNoCC.mkDerivation {
  pname = "helios-server";
  version = "4.0.0-unstable-2026-11-29";

  src = fetchFromGitHub {
    owner = "benadida";
    repo = "helios-server";
    rev = "4b5956d3953a680b1d6e66ddd389ccd226e408a2";
    hash = "sha256-2/FpX3PCb1rtMJeE8gcTbYTEyDfAlNhjaw5Ltmsu3xw=";
  };

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share $out/bin
    cp -r . $out/share/helios-server
    makeWrapper ${env}/bin/python $out/bin/helios-manage \
      --add-flags $out/share/helios-server/manage.py
    makeWrapper ${env}/bin/gunicorn $out/bin/helios-gunicorn \
      --add-flags "--chdir $out/share/helios-server"
    runHook postInstall
  '';

  passthru.python = env;

  meta = {
    description = "Helios, an end-to-end verifiable voting system";
    homepage = "https://github.com/benadida/helios-server";
    license = lib.licenses.asl20;
    platforms = lib.platforms.linux;
  };
}
