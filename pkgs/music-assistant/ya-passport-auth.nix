{
  lib,
  buildPythonPackage,
  fetchPypi,
  hatch-vcs,
  hatchling,
  aiohttp,
  yarl,
  music-assistant-models,
  aioresponses,
  hypothesis,
  pytest-asyncio,
  pytest-cov-stub,
  pytestCheckHook,
}:
# Not in nixpkgs. The yandex_station and yandex_ynison providers need it, and core tests of the
# player model import yandex_station (tests/models/test_player_offered_formats.py and others).
buildPythonPackage (finalAttrs: {
  pname = "ya-passport-auth";
  version = "2.2.0";
  pyproject = true;

  src = fetchPypi {
    pname = "ya_passport_auth";
    inherit (finalAttrs) version;
    hash = "sha256-ghvo3GE2nZOve3SbKri3yA45PKurzeQwDBD/XhfkZVY=";
  };

  env.SETUPTOOLS_SCM_PRETEND_VERSION = finalAttrs.version;

  build-system = [
    hatch-vcs
    hatchling
  ];

  dependencies = [
    aiohttp
    yarl
  ];

  optional-dependencies.ma = [music-assistant-models];

  nativeCheckInputs =
    [
      aioresponses
      hypothesis
      pytest-asyncio
      pytest-cov-stub
      pytestCheckHook
    ]
    ++ finalAttrs.passthru.optional-dependencies.ma;

  pythonImportsCheck = [
    "ya_passport_auth"
    "ya_passport_auth.ma"
  ];

  meta = {
    description = "Async Yandex Passport (mobile) auth library for Music Assistant providers";
    homepage = "https://github.com/trudenboy/ya-passport-auth";
    changelog = "https://github.com/trudenboy/ya-passport-auth/blob/main/CHANGELOG.md";
    license = lib.licenses.mit;
  };
})
