{ self, ... }:
{
  services.sshd.enable = true;
  services.sshd.authorizedKeys = with self.keys.ssh; [
    barnacle.public
    ignavia.public
    yubi_pgp.public
    yubi1.public
    yubi2.public
    solo2.public
    phonetpm_massulus.public
  ];
}
