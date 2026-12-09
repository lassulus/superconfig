# The host keys of the initrd sshds (configs/initrd-unlock) under their
# onion names, so `torify ssh root@<onion>` checks them. Read from the
# public vars of every machine that has them.
{ lib, self, ... }:
let
  dir = self + "/vars/per-machine";
  value =
    machine: gen: file:
    dir + "/${machine}/${gen}/${file}/value";
  machines = lib.filter (
    m:
    builtins.pathExists (value m "initrd-unlock-tor" "hostname")
    && builtins.pathExists (value m "initrd-unlock-ssh" "ssh_host_ed25519_key.pub")
  ) (lib.attrNames (builtins.readDir dir));
  read = path: lib.removeSuffix "\n" (builtins.readFile path);
in
{
  services.openssh.knownHosts = lib.listToAttrs (
    map (
      m:
      lib.nameValuePair "${m}-initrd" {
        hostNames = [ (read (value m "initrd-unlock-tor" "hostname")) ];
        publicKey = read (value m "initrd-unlock-ssh" "ssh_host_ed25519_key.pub");
      }
    ) machines
  );
}
