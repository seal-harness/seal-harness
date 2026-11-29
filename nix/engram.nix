# engram — semantic memory / RAG over plain-text and Markdown files.
#
# Not in nixpkgs, and the project publishes no crate we can `cargo install`
# reproducibly (its Cargo.toml is workspace-less and the repo gitignores
# Cargo.lock, so `buildRustPackage` has no lockfile to vendor from). Upstream
# ships prebuilt single binaries per platform instead, which is what we pin
# here.
#
# Security note: these are third-party native binaries, not built from source
# in this repo. The hashes below pin the exact bytes, but pinning is not
# reviewing — nothing here has audited engram's implementation. engram reads
# the Markdown/text files it is pointed at and writes only its own SQLite
# index; it is invoked by Seal as a subprocess for embedding search
# (Seal.Memory.EngramBackend) and never receives vault or credential material.
#
# Runtime requirement: engram's default embedding provider is a local Ollama
# with `nomic-embed-text` pulled. Without a reachable Ollama it falls back to
# OpenAI-compatible cloud embeddings when OPENAI_API_KEY is set, and otherwise
# fails per-command — which Seal's backend treats as "no results" and falls
# back from, so a missing Ollama degrades rather than breaks.
{ lib, stdenv, fetchurl }:

let
  version = "0.2.0";

  sources = {
    x86_64-linux = {
      url = "https://github.com/equitek/engram/releases/download/v${version}/engram-v${version}-x86_64-unknown-linux-gnu.tar.gz";
      hash = "sha256-UH4zKsGgv0gxdupY0gmpLk5baiK6zdFtVHGEEONNHUY=";
    };
    aarch64-linux = {
      url = "https://github.com/equitek/engram/releases/download/v${version}/engram-v${version}-aarch64-unknown-linux-gnu.tar.gz";
      hash = "sha256-Jbr4tShLvCXzbDoqbElyoutiTeXX21JsgsGTLTOcMdw=";
    };
    aarch64-darwin = {
      url = "https://github.com/equitek/engram/releases/download/v${version}/engram-v${version}-aarch64-apple-darwin.tar.gz";
      hash = "sha256-Uwx1mgdscujauAodmzEX2hvjQApGAHQ3f1SaIJ3CmZQ=";
    };
    x86_64-darwin = {
      url = "https://github.com/equitek/engram/releases/download/v${version}/engram-v${version}-x86_64-apple-darwin.tar.gz";
      hash = "sha256-ebUEW6OH6qdWdu9b/YanVN6PCSyo0z9YYjfUfS8eAUA=";
    };
  };

  source = sources.${stdenv.hostPlatform.system}
    or (throw "engram: no prebuilt binary for ${stdenv.hostPlatform.system}");
in
stdenv.mkDerivation {
  pname = "engram";
  inherit version;

  src = fetchurl { inherit (source) url hash; };

  # The tarball is a bare `engram` binary at its root, with no enclosing
  # directory to strip.
  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm 755 engram $out/bin/engram
    runHook postInstall
  '';

  meta = {
    description = "Semantic memory and document retrieval over plain-text files";
    homepage = "https://github.com/equitek/engram";
    license = lib.licenses.mit;
    mainProgram = "engram";
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = builtins.attrNames sources;
  };
}
