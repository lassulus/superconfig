{ ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      python = pkgs.python3.withPackages (ps: [
        ps.mcp
        ps.tzdata
      ]);
    in
    {
      # stdio MCP server for the glotz TV channel (tools/tv), Jellyseerr and
      # Jellyfin; URLs and keys from the environment
      packages.glotz-mcp = pkgs.stdenv.mkDerivation {
        pname = "glotz-mcp";
        version = "0.1.0";
        src = ./.;
        nativeBuildInputs = [
          pkgs.makeWrapper
          pkgs.ruff
          python.pkgs.mypy
        ];
        doCheck = true;
        checkPhase = ''
          runHook preCheck
          ruff check glotz_mcp.py
          ruff format --check glotz_mcp.py
          ${python}/bin/python -m mypy --strict glotz_mcp.py
          runHook postCheck
        '';
        installPhase = ''
          runHook preInstall
          install -Dm755 glotz_mcp.py $out/libexec/glotz_mcp.py
          makeWrapper ${python}/bin/python $out/bin/glotz-mcp \
            --add-flags $out/libexec/glotz_mcp.py
          runHook postInstall
        '';
        meta.mainProgram = "glotz-mcp";
      };
    };
}
