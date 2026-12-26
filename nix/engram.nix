# engram — semantic memory / RAG over plain-text and Markdown files.
#
# Built from source. Upstream now commits a Cargo.lock and a Cargo.toml, so
# `buildRustPackage` has what it needs to build reproducibly — this replaces
# the pinned prebuilt binaries this file used before.
#
# Source comes from the `engram` flake input (flake.nix, `flake = false` so it
# is a plain source tree), pinned by flake.lock. Bumping engram is therefore
# `nix flake update engram`, not an edit here.
#
# Why the build expression lives here rather than reusing upstream's
# `packages.<system>.default`: that one is evaluated against their own nixpkgs
# pin (nixos-25.11). Restating it against our `rustPlatform` keeps engram on the
# same nixpkgs as the rest of the shell, which is what lets it compose with
# haskell.nix. The one deviation their expression needs against nixpkgs-unstable
# is `buildInputs` below.
#
# Invoked by Seal as a subprocess for embedding search
# (Seal.Memory.EngramBackend). It reads the Markdown/text files it is pointed
# at and writes only its own SQLite index; it is never given vault or
# credential material.
#
# Runtime requirement: engram's default embedding provider is a local Ollama
# with `nomic-embed-text` pulled. Without a reachable Ollama it falls back to
# OpenAI-compatible cloud embeddings when OPENAI_API_KEY is set, and otherwise
# fails per-command — which Seal's backend treats as "no results" and falls
# back from, so a missing Ollama degrades rather than breaks.
{ lib, rustPlatform, sqlite, engramSrc }:

rustPlatform.buildRustPackage {
  pname = "engram";
  version = "0.2.0";

  src = engramSrc;

  cargoLock.lockFile = "${engramSrc}/Cargo.lock";

  # `sqlite-vec` links with `-lsqlite3`. Upstream's own build expression does
  # not put it on the link path — its comment says the bundled SQLite covers
  # it, and under their nixos-25.11 pin that holds. Against nixpkgs-unstable,
  # which is what this repo builds with, the link fails with "ld: library not
  # found for -lsqlite3", so the library is supplied explicitly here.
  buildInputs = [ sqlite.out ];

  # Integration tests spawn the built binary; they set ENGRAM_TEST_EMBED=1
  # themselves, so they need no network access and no Ollama server.
  preCheck = ''
    export RUST_BACKTRACE=1
  '';

  meta = {
    description = "Semantic memory and document retrieval over plain-text files";
    homepage = "https://github.com/equitek/engram";
    license = lib.licenses.mit;
    mainProgram = "engram";
    platforms = lib.platforms.unix;
  };
}
