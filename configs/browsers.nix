{ pkgs, self, ... }:
{
  environment.systemPackages = [
    self.packages.${pkgs.stdenv.hostPlatform.system}.firefox
    self.packages.${pkgs.stdenv.hostPlatform.system}.workspace-browser
    # MCP server bridging to the Browser MCP extension of our firefox
    self.packages.${pkgs.stdenv.hostPlatform.system}.browser-mcp
  ];
  environment.variables.BROWSER = "/run/current-system/sw/bin/firefox";
}
