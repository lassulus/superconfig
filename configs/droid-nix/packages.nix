{ pkgs, ... }:
{
  environment.packages = with pkgs; [
    procps
    curl
    jq
    htop
    android-tools
  ];
}
