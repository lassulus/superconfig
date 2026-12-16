{
  lib,
  stdenv,
  buildGoModule,
  fetchgit,
  installShellFiles,
}:

# Terminal client for Tangled (like gh for GitHub): slopulus and agentd open
# and update their superconfig PRs on tangled.org with it. Built from the
# tangled.org source; the GitHub mirror's flake lags behind.
buildGoModule {
  pname = "tg";
  version = "0-unstable-2026-12-15";

  src = fetchgit {
    url = "https://tangled.org/aly.codes/tg";
    rev = "e488f8a75f264b33b65595e286b171a207846dbf";
    hash = "sha256-ctqJ8eSSoALxfUWQr1miGPkErJl9CRKdwoUPbWX9nkk=";
  };

  proxyVendor = true;
  vendorHash = "sha256-cZ+tNsyK/lkk35iQ5RWl7S+RqmNoBpcvx92naFe13Es=";
  subPackages = [ "cmd/tg" ];
  ldflags = [
    "-s"
    "-w"
  ];
  # the tests need git and a network
  doCheck = false;

  nativeBuildInputs = [ installShellFiles ];
  postInstall = lib.optionalString (stdenv.buildPlatform.canExecute stdenv.hostPlatform) ''
    installShellCompletion --cmd tg \
      --bash <($out/bin/tg completion bash) \
      --fish <($out/bin/tg completion fish) \
      --zsh <($out/bin/tg completion zsh)
  '';

  passthru.updateScript = ./update.sh;

  meta = {
    description = "Terminal client for Tangled";
    homepage = "https://tangled.org/aly.codes/tg";
    license = lib.licenses.gpl3Plus;
    platforms = lib.platforms.unix;
    mainProgram = "tg";
  };
}
