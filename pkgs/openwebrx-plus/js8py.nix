{
  lib,
  buildPythonPackage,
  fetchFromGitHub,
  setuptools,
  packaging,
}:

buildPythonPackage (finalAttrs: {
  pname = "js8py";
  version = "0.1.2";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "jketterl";
    repo = "js8py";
    tag = finalAttrs.version;
    hash = "sha256-06ilrMowapJRqBdAkoWkoM00kq/36uin1bBESVN3JdI=";
  };

  # distutils is gone since Python 3.12, pkg_resources since setuptools 83
  postPatch = ''
    substituteInPlace js8py/version.py \
      --replace-fail "from distutils.version import StrictVersion" \
        "from packaging.version import Version as StrictVersion"
    substituteInPlace js8py/jsc.py \
      --replace-fail "import pkg_resources" "import importlib.resources" \
      --replace-fail 'pkg_resources.resource_stream("js8py", "jsc_map.pickle")' \
        'importlib.resources.files("js8py").joinpath("jsc_map.pickle").open("rb")'
  '';

  build-system = [
    setuptools
    packaging
  ];

  dependencies = [ packaging ];

  pythonImportsCheck = [ "js8py.jsc" ];

  meta = {
    homepage = "https://github.com/jketterl/js8py";
    description = "Library to decode the output of the js8 binary of JS8Call";
    license = lib.licenses.gpl3Only;
  };
})
