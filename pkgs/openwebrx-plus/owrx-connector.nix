{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  pkg-config,
  libsamplerate,
  fftwFloat,
  csdr,
  rtl-sdr-blog,
  soapysdr-with-plugins,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "owrx-connector";
  version = "0.6.5";

  src = fetchFromGitHub {
    owner = "luarvique";
    repo = "owrx_connector";
    tag = finalAttrs.version;
    hash = "sha256-e0VEv9t4gVDxJEbDJm1aKSJeqlmhT/QimC3x4JJ6ke8=";
  };

  # CMake 4 refuses a minimum below 3.5
  postPatch = ''
    substituteInPlace CMakeLists.txt --replace-fail \
      "cmake_minimum_required (VERSION 3.0)" \
      "cmake_minimum_required (VERSION 3.10)"
  '';

  nativeBuildInputs = [
    cmake
    pkg-config
  ];

  # rtl-sdr-blog also drives the RTL-SDR Blog V4
  buildInputs = [
    libsamplerate
    fftwFloat
    csdr
    rtl-sdr-blog
    soapysdr-with-plugins
  ];

  meta = {
    homepage = "https://github.com/luarvique/owrx_connector";
    description = "Connectors between SDR hardware and OpenWebRX";
    license = lib.licenses.gpl3Only;
    platforms = lib.platforms.linux;
  };
})
