{
  lib,
  buildPythonPackage,
  fetchPypi,
  hatchling,
}:
# Not in nixpkgs. The samsung_wam provider needs it, and core tests of the player model import that
# provider (tests/models/test_player_offered_formats.py and others).
buildPythonPackage (finalAttrs: {
  pname = "pywam";
  version = "0.2.3";
  pyproject = true;

  src = fetchPypi {
    inherit (finalAttrs) pname version;
    hash = "sha256-9An4xT8RuS7H3Z6i7CEVL9qk1Wav4XB1cXI9l06sU/U=";
  };

  build-system = [hatchling];

  # standard library only

  # the sdist ships no tests
  doCheck = false;

  pythonImportsCheck = [
    "pywam.device"
    "pywam.speaker"
  ];

  meta = {
    description = "AsyncIO library for Samsung Wireless Audio (WAM) speakers";
    homepage = "https://github.com/Strixx76/pywam";
    license = lib.licenses.mit;
  };
})
