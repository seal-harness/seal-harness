# codegraph — the mightybyte fork, which adds Haskell language support.
#
# Why a fork and not `pkgs.codegraph`: nixpkgs packages a prebuilt tarball of
# colbymchenry/codegraph, whose language table has no Haskell grammar at all.
# Run against a directory of `.hs` files it reports "No supported source files
# found — none in a language CodeGraph indexes", so it produces an empty graph
# for this repository. `make codegraph-sigs` filters on
# `language === 'haskell'`, i.e. it depends on precisely the thing upstream
# cannot do.
#
# The fork has no release artifacts, so it is built from source here. Two
# things make that affordable: the TypeScript build is deterministic from the
# pinned lockfile, and the tree-sitter grammars ship as checked-in `.wasm`
# files rather than being compiled. The Rust kernel (codegraph-kernel/) is NOT
# built — it is an optional accelerator; without it extraction falls back to
# the portable WASM engine, which is the path this derivation uses. That
# fallback is why the build needs no Rust toolchain.
#
# Maintenance: this pins a rebased feature branch that sits behind upstream, so
# it will drift. When GitHub's PR colbymchenry/codegraph#3114 lands, delete this
# file and use `pkgs.codegraph` directly.
{ lib, fetchgit, buildNpmPackage, makeWrapper, nodejs_22 }:

buildNpmPackage {
  pname = "codegraph";
  # Taken from the fork's package.json (not the version string of any tag —
  # the fork has no tags).
  version = "1.6.2";

  src = fetchgit {
    url = "https://github.com/mightybyte/codegraph";
    rev = "97d135ea6d378854e4a06dd63d1d4aa26c22d171";
    hash = "sha256-s6+iaAs1TCYvn0hyt7gGYHNFB/lUOO51a1vdRsVRUaY=";
  };

  # `ui/` is an npm workspace, so its dependencies live in the same lockfile
  # but need to be installed as part of the workspace.
  npmDepsHash = "sha256-5QPaaLBY3ORU1gFsFE+tkCbhC/Vd8YQ2z//xqYouUls=";
  npmWorkspaces = [ "ui" ];

  nativeBuildInputs = [ makeWrapper nodejs_22 ];

  # The upstream `build` script is `tsc && copy-assets && build:ui`; running it
  # (rather than hand-listing the steps) keeps this in step with any change to
  # how the fork assembles dist/. copy-assets is what places the tree-sitter
  # `.wasm` grammars — including tree-sitter-haskell.wasm — into dist/.
  buildPhase = ''
    runHook preBuild
    npm run build
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p $out/lib/codegraph
    cp -r dist $out/lib/codegraph/dist
    cp package.json $out/lib/codegraph/

    # Runtime dependencies: the compiled JS requires its npm deps (commander,
    # web-tree-sitter, ...) at run time, so node_modules has to ship. The `ui`
    # workspace is copied alongside because node_modules/.package-lock.json
    # links it as @colbymchenry/codegraph-ui; omitting it leaves a dangling
    # symlink that fails the install-phase symlink check.
    cp -r node_modules $out/lib/codegraph/node_modules
    cp -r ui $out/lib/codegraph/ui

    mkdir -p $out/bin
    makeWrapper ${lib.getExe nodejs_22} $out/bin/codegraph \
      --add-flags $out/lib/codegraph/dist/bin/codegraph.js

    runHook postInstall
  '';

  meta = {
    description = "Pre-indexed code knowledge graph for AI agents (Haskell-capable fork)";
    homepage = "https://github.com/mightybyte/codegraph";
    license = lib.licenses.mit;
    mainProgram = "codegraph";
    platforms = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
  };
}
