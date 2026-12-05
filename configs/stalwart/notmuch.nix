# lass's notmuch on neoprism, frozen at the cutover: it stays on dovecot's
# old maildir (/var/vmail/lassul.us/lass/mail, with its .notmuch), which
# nothing delivers to any more, so notmuch and muchsync to the laptops show
# the mail up to the cutover and keep its tags; new mail is only in Stalwart
# until notmuch is synced with it again.
#
# Of nixos-mailserver's notmuch pieces, only these stay:
# - the ~/Maildir symlink;
# - lass's access: the POSIX ACLs (u:lass:rwX, default too) that dovecot's
#   ExecStartPost set on the maildir stay on the files, so the virtualMail
#   group (gone with nixos-mailserver) is not needed;
# - notmuch, muchsync and msmtp.
# notmuch-flag-sync (it renamed files for dovecot's IMAP view, as user lass
# in group virtualMail) and dovecot-acl-sync (bot@'s dovecot ACLs, now
# Stalwart's) are gone.
{
  config,
  pkgs,
  self,
  ...
}:
let
  maildir = "/var/vmail/lassul.us/lass/mail";
in
{
  environment.systemPackages = [
    self.packages.${pkgs.stdenv.hostPlatform.system}.notmuch
    pkgs.muchsync
    pkgs.msmtp
  ];

  systemd.tmpfiles.rules = [
    "L+ ${config.users.users.mainUser.home}/Maildir - - - - ${maildir}"
  ];

  # all of dovecot's maildirs, lass's notmuch included; the other accounts'
  # are the state before the cutover (and what a rollback goes back to)
  lass.backup.state.vmail.folders = [ "/var/vmail" ];
}
