{
  lib,
  buildPythonPackage,
  fetchPypi,
  setuptools,
  aiohttp,
  pydantic,
  python-dotenv,
  pyyaml,
  requests,
  tabulate,
  urllib3,
  validators,
}:
# Not in nixpkgs. The amplipi provider needs it, and core tests of the player model import that
# provider (tests/models/test_player_offered_formats.py and others).
buildPythonPackage (finalAttrs: {
  pname = "pyamplipi";
  version = "0.4.12";
  pyproject = true;

  src = fetchPypi {
    inherit (finalAttrs) pname version;
    hash = "sha256-cckipWc0+NxY6TdCHPfzNAkwlSh7w+yziTdu+YM7FP0=";
  };

  build-system = [setuptools];

  # argparse is in the standard library; setuptools is only needed to build
  pythonRemoveDeps = [
    "argparse"
    "setuptools"
  ];

  dependencies = [
    aiohttp
    pydantic
    python-dotenv
    pyyaml
    requests
    tabulate
    urllib3
    validators
  ];

  # the sdist ships no tests
  doCheck = false;

  pythonImportsCheck = [
    "pyamplipi.amplipi"
    "pyamplipi.models"
  ];

  meta = {
    description = "Python API for interacting with the AmpliPi multizone audio controller";
    homepage = "https://github.com/brianhealey/pyamplipi";
    license = lib.licenses.gpl3Plus;
    mainProgram = "pyamplipi";
  };
})
