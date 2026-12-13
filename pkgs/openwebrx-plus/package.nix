# OpenWebRX+, the maintained fork of OpenWebRX. It needs csdr, pycsdr,
# digiham and pydigiham from the same fork: nixpkgs' versions lack modules it
# imports (pycsdr's newer chains, pydigiham's P25Decoder), and pycsdr and
# pydigiham have to be built against the same csdr. The forks keep the old
# version in their build files, so their version checks are off.
{
  lib,
  fetchFromGitHub,
  callPackage,
  python3Packages,
  csdr,
  digiham,
  soapysdr-with-plugins,
  direwolf,
  sox,
  wsjtx,
  codecserver,
  nix-update-script,
  versionCheckHook,
}:
let
  csdr' = csdr.overrideAttrs {
    version = "0.18.45";
    src = fetchFromGitHub {
      owner = "luarvique";
      repo = "csdr";
      tag = "0.18.45";
      hash = "sha256-+iQQbfiu2woOJhEJPvYBWfGH82EvO/7xtMhqshwy5E8=";
    };
    postPatch = "";
    doInstallCheck = false;
  };

  pycsdr = (python3Packages.pycsdr.override { csdr = csdr'; }).overridePythonAttrs {
    version = "0.18.45";
    src = fetchFromGitHub {
      owner = "luarvique";
      repo = "pycsdr";
      tag = "0.18.45";
      hash = "sha256-lKYhosDSSG4o9rnDXDA34klyqDXU6630Dn3YGR9JcwI=";
    };
    # the fork's module definition has no designated initializers to complete
    postPatch = "";
  };

  digiham' = (digiham.override { csdr = csdr'; }).overrideAttrs {
    version = "0.6.11";
    src = fetchFromGitHub {
      owner = "luarvique";
      repo = "digiham";
      tag = "0.6.11";
      hash = "sha256-QgzBVSX74qav5085XJ7D5B+X/UCGwax0EuqB/TOTdUs=";
    };
    doInstallCheck = false;
  };

  pydigiham =
    (python3Packages.pydigiham.override {
      digiham = digiham';
      inherit pycsdr;
    }).overridePythonAttrs
      {
        version = "0.6.11";
        src = fetchFromGitHub {
          owner = "luarvique";
          repo = "pydigiham";
          tag = "0.6.11";
          hash = "sha256-XLQVAwp1hI4FNASPAbUY7AGzxs1F6rQwBQRCtPyNByA=";
        };
      };

  owrx-connector = callPackage ./owrx-connector.nix { csdr = csdr'; };

  js8py = python3Packages.callPackage ./js8py.nix { };
in
python3Packages.buildPythonApplication (finalAttrs: {
  pname = "openwebrx-plus";
  version = "1.2.133";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "luarvique";
    repo = "openwebrx";
    tag = finalAttrs.version;
    hash = "sha256-TKKqcn8F9uRzhawDplhxXpGcxy80YPUTPhTEjYQf27Y=";
  };

  # distutils is gone since Python 3.12
  postPatch = ''
    substituteInPlace owrx/version.py \
      --replace-fail "from distutils.version import LooseVersion" "from looseversion import LooseVersion"
    substituteInPlace owrx/feature.py \
      --replace-fail "from distutils.version import LooseVersion, StrictVersion" \
        "from looseversion import LooseVersion; from packaging.version import Version as StrictVersion"
  '';

  build-system = with python3Packages; [
    setuptools
    looseversion
  ];

  # the binaries reach openwebrx's PATH through its wrapper
  dependencies =
    (with python3Packages; [
      looseversion
      packaging
    ])
    ++ [
      pycsdr
      pydigiham
      js8py
      csdr'
      owrx-connector
      soapysdr-with-plugins
      direwolf
      sox
      wsjtx
      codecserver
    ];

  pythonImportsCheck = [
    "owrx.feature"
    "owrx.js8"
    "csdr.chain.digiham"
  ];

  nativeInstallCheckInputs = [ versionCheckHook ];

  passthru = {
    csdr = csdr';
    digiham = digiham';
    inherit
      pycsdr
      pydigiham
      owrx-connector
      js8py
      ;
    updateScript = nix-update-script {
      extraArgs = [
        "--flake"
        # upstream also has image-* and v* tags
        "--version-regex"
        "^(\\d+\\.\\d+\\.\\d+)$"
      ];
    };
  };

  meta = {
    homepage = "https://github.com/luarvique/openwebrx";
    changelog = "https://github.com/luarvique/openwebrx/blob/${finalAttrs.version}/debian/changelog";
    description = "Multi-user web SDR receiver, OpenWebRX+ fork";
    mainProgram = "openwebrx";
    license = lib.licenses.agpl3Only;
    platforms = lib.platforms.linux;
  };
})
