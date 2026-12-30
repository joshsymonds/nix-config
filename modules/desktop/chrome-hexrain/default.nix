# Historical single-pass Hexrain for the shader wallpaper backend and
# comparison benchmarks. The desktop and Android bundles are maintained
# in the Halmasuit repository under hexrain/. This snapshot predates them.
# halmasuitSource emits GLSL ES 100 with runtime uniforms from uniforms.nix.
{lib}: rec {
  uniforms = import ./uniforms.nix;

  glslType = v:
    if builtins.isList v
    then "vec4"
    else "float";

  body = builtins.readFile ./body.glsl;

  halmasuitSource = pkgs:
    pkgs.writeText "chrome-hexrain-halmasuit.glsl" ''
      // Assembled by modules/desktop/chrome-hexrain (halmasuit target).
      // halmasuit's shader compiler prepends its GLSL ES 100 preamble
      // declaring iTime/iResolution/iTimeDelta/iFrame/iMouse and wraps
      // mainImage, passing gl_FragCoord.xy (y down: halmasuit renders
      // into scanout buffers top row first); uniform values arrive at
      // runtime from services.halmasuit.wallpaper.uniforms.

      precision highp float;
      precision highp int;

      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (
          name: v: "uniform ${glslType v} ${name};"
        )
        uniforms)}

      ${body}
    '';
}
