# The host keys of the initrd sshds (configs/initrd-unlock), pinned under
# the alias <machine>-initrd: the onion names are secret, so they appear
# nowhere in the repo or the store. Connect with
# `torify ssh -o HostKeyAlias=<machine>-initrd root@<onion>`. Read from the
# public vars of every machine that has them.
{ lib, self, ... }:
let
  dir = self + "/vars/per-machine";
  pub = machine: dir + "/${machine}/initrd-unlock-ssh/ssh_host_ed25519_key.pub/value";
  machines = lib.filter (m: builtins.pathExists (pub m)) (lib.attrNames (builtins.readDir dir));
in
{
  programs.ssh.knownHosts = lib.genAttrs (map (m: "${m}-initrd") machines) (alias: {
    publicKey = lib.removeSuffix "\n" (builtins.readFile (pub (lib.removeSuffix "-initrd" alias)));
  });
}
