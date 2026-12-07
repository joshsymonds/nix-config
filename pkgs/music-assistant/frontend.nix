{
  lib,
  buildPythonPackage,
  fetchurl,
  music-assistant,
}:
buildPythonPackage (finalAttrs: {
  pname = "music-assistant-frontend";
  version = "2.17.392";
  format = "wheel";

  # Not published to PyPI; the server's pyproject.toml pins this GitHub release wheel (and its
  # sha256) directly.
  src = fetchurl {
    url = "https://github.com/music-assistant/frontend/releases/download/${finalAttrs.version}/music_assistant_frontend-${finalAttrs.version}-py3-none-any.whl";
    hash = "sha256-JNGZb66xHwv8pV8UBHWXKATndB68K1RsaF5ShoXd0uQ=";
  };

  doCheck = false;

  pythonImportsCheck = ["music_assistant_frontend"];

  meta = {
    changelog = "https://github.com/music-assistant/frontend/releases/tag/${finalAttrs.version}";
    description = "Music Assistant frontend";
    homepage = "https://github.com/music-assistant/frontend";
    license = lib.licenses.asl20;
    inherit (music-assistant.meta) maintainers;
  };
})
