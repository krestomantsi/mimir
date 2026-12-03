{
  lib,
  stdenv,
  odin,
  curl,
  zlib,
  version ? "0-unstable",
}:

stdenv.mkDerivation {
  pname = "mimir";
  inherit version;

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./LICENSE
      (lib.fileset.fileFilter (file: file.hasExt "odin") ./.)
    ];
  };

  strictDeps = true;

  nativeBuildInputs = [
    odin
  ];

  buildInputs = [
    curl
    zlib
  ];

  buildPhase = ''
    runHook preBuild
    odin build . -out:mimir -o:speed
    runHook postBuild
  '';

  doCheck = true;

  checkPhase = ''
    runHook preCheck
    odin test .
    runHook postCheck
  '';

  installPhase = ''
    runHook preInstall
    install -Dm755 mimir "$out/bin/mimir"
    runHook postInstall
  '';

  meta = {
    description = "Minimal GitHub Copilot coding agent harness written in Odin";
    homepage = "https://github.com/krestomantsi/mimir";
    license = lib.licenses.gpl3Only;
    mainProgram = "mimir";
    platforms = lib.platforms.unix;
  };
}
