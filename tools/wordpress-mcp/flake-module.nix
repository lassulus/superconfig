{ ... }:
{
  perSystem =
    { pkgs, ... }:
    let
      python = pkgs.python3.withPackages (ps: [ ps.mcp ]);
    in
    {
      # stdio MCP server for the MCP Adapter plugin of any WordPress site,
      # credentials per site in ~/.config/wordpress-mcp/sites.json
      packages.wordpress-mcp = pkgs.stdenv.mkDerivation {
        pname = "wordpress-mcp";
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
          ruff check wordpress_mcp.py
          ruff format --check wordpress_mcp.py
          ${python}/bin/python -m mypy --strict wordpress_mcp.py
          runHook postCheck
        '';
        installPhase = ''
          runHook preInstall
          install -Dm755 wordpress_mcp.py $out/libexec/wordpress_mcp.py
          makeWrapper ${python}/bin/python $out/bin/wordpress-mcp \
            --add-flags $out/libexec/wordpress_mcp.py
          runHook postInstall
        '';
        meta.mainProgram = "wordpress-mcp";
      };
    };
}
