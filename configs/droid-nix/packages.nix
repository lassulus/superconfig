{ pkgs, ... }:
{
  environment.packages = with pkgs; [
    procps
    curl
    jq
    htop
    openssh
    android-tools
  ];
}
