{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.HardenedBuildSpec (spec) where

import Control.Exception (IOException, catch)
import Control.Monad (forM_)
import Data.List (isPrefixOf, isSuffixOf)
import Data.Char (isAsciiLower, isAsciiUpper, isDigit)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))
import Test.Hspec

import Seal.Config.Security
  ( SecurityConfig, defaultSecurityConfig, untrustedExecConfigFromSecurity )
import Seal.Tools.Exec.Untrusted
  ( UntrustedExecConfig (..), enforceRemoteOnly )

spec :: Spec
spec = describe "the hardened build (-f remote-only-untrusted)" $ do

  describe "the boot gate on the local wiring path" $ do
    it "the gate is CPP-gated to the hardened build, not run unconditionally" $ do
      serve <- readSrc "src/Seal/Command/Serve.hs"
      cli <- readSrc "src/Seal/Channel/Cli.hs"
      gatedIn "src/Seal/Command/Serve.hs" serve `shouldBe` True
      gatedIn "src/Seal/Channel/Cli.hs" cli `shouldBe` True

    it "refuses the absent-section default, which is allow_localhost = true" $ do
      let cfg = untrustedExecConfigFromSecurity' defaultSecurityConfig
      enforceRemoteOnly cfg `shouldSatisfy` \case
        Left _  -> True
        Right _ -> False

    it "accepts allow_localhost = false" $
      enforceRemoteOnly (UntrustedExecConfig False) `shouldBe` Right ()

    it "rejects allow_localhost = true" $
      enforceRemoteOnly (UntrustedExecConfig True) `shouldSatisfy` \case
        Left _  -> True
        Right _ -> False

    it "mkLocalExec fail-closes under the flag instead of building a handle" $ do
      src <- readSrc "src/Seal/Session/Workdir.hs"
      T.isInfixOf "#if defined(REMOTE_ONLY_UNTRUSTED)\nmkLocalExec _ cloneDeps ="
        src
        `shouldBe` True

    it "no boot path can skip the gate: both call enforceRemoteOnly" $ do
      serve <- readSrc "src/Seal/Command/Serve.hs"
      cli <- readSrc "src/Seal/Channel/Cli.hs"
      T.isInfixOf "enforceRemoteOnly" serve `shouldBe` True
      T.isInfixOf "enforceRemoteOnly" cli `shouldBe` True

  describe "the artifact boundary the flag creates" $ do
    it "only the local arm imports Seal.Tools.Exec.Local" $ do
      offenders <- filterM importsRemovedModule =<< collectHsFiles "src"
      offenders `shouldBe` []

    it "the shared process helpers live in a module the flag keeps" $ do
      exists <- doesFileExist "src/Seal/Tools/Exec/Proc.hs"
      exists `shouldBe` True

    it "Seal.Tools.Exec.Local is the ONLY executor module the flag omits" $ do
      cabal <- readSrc "seal-harness.cabal"
      let omitted = omittedExecutorModules cabal
      omitted `shouldBe` ["Seal.Tools.Exec.Local"]

    it "LocalSpec is CPP-gated, so the hardened suite does not import a removed module" $ do
      src <- readSrc "test/Seal/Tools/Exec/LocalSpec.hs"
      T.isInfixOf "REMOTE_ONLY_UNTRUSTED" src `shouldBe` True

  describe "the gate is a real Makefile/CI step, not just a doc claim" $ do
    it "the Makefile has a hardened target that builds AND tests with the flag" $ do
      mk <- readSrc "Makefile"
      let commands = [ T.unwords (T.words ln)
                     | ln <- T.lines mk
                     , "remote-only-untrusted" `T.isInfixOf` ln ]
      any (T.isInfixOf "cabal build") commands `shouldBe` True
      any (T.isInfixOf "cabal test") commands `shouldBe` True

    it "CI runs the hardened gate" $ do
      ci <- readSrc ".github/workflows/ci.yml"
      gate <- readSrc ".github/workflows/gate.yml"
      release <- readSrc ".github/workflows/release.yml"
      any (T.isInfixOf "remote-only-untrusted") (T.lines gate) `shouldBe` True
      let gatedStepNames =
            [ "Hardened build — build and test with -f remote-only-untrusted"
            , "Hardened build — test suite"
            , "Build portable artifact"
            , "Check install script — install from the portable tarball"
            ]
          stepIsGuarded name = any guardedAfter (zip (T.lines gate) (drop 1 (T.lines gate)))
            where
              guardedAfter (cur, nxt) =
                T.isInfixOf ("- name: " <> name) cur
                  && T.isInfixOf "if: inputs.release-checks" nxt
      forM_ gatedStepNames $ \name ->
        T.unpack name `shouldSatisfy` \_ -> stepIsGuarded name
      ("release-checks: true" `T.isInfixOf` release) `shouldBe` True
      ("release-checks: true" `T.isInfixOf` ci) `shouldBe` False

untrustedExecConfigFromSecurity'
  :: SecurityConfig -> UntrustedExecConfig
untrustedExecConfigFromSecurity' = untrustedExecConfigFromSecurity

readSrc :: FilePath -> IO Text
readSrc path = do
  exists <- doesFileExist path
  if not exists
    then pure ""
    else TIO.readFile path `catch` \(_ :: IOException) -> pure ""

collectHsFiles :: FilePath -> IO [FilePath]
collectHsFiles dir = do
  exists <- doesDirectoryExist dir
  if not exists
    then pure []
    else do
      entries <- listDirectory dir `catch` \(_ :: IOException) -> pure []
      concat <$> mapM visit entries
  where
    visit e = do
      let path = dir </> e
      isDir <- doesDirectoryExist path
      if isDir
        then collectHsFiles path
        else pure [ path | ".hs" `isSuffixOf` e ]

importsRemovedModule :: FilePath -> IO Bool
importsRemovedModule path
  | "Seal/Tools/Exec/Local.hs" `isSuffixOf` path = pure False
  | otherwise = do
      src <- readSrc path
      pure (any lineImports (T.lines src))
  where
    lineImports line =
      let s = T.strip line
          needle = "import Seal.Tools.Exec.Local"
          needleQ = "import qualified Seal.Tools.Exec.Local"
          -- Must be the module itself, not a longer sibling such as
          -- Seal.Tools.Exec.LocalFoo: the character after the name must not
          -- be an identifier character.
          bare p = p `isPrefixOf` T.unpack s
                   && case drop (length p) (T.unpack s) of
                        (c : _) -> not (isIdentChar c)
                        []      -> True
      in bare needle || bare needleQ
    isIdentChar c = c `elem` ("_.'" :: String)
                    || isAsciiLower c || isAsciiUpper c
                    || isDigit c

omittedExecutorModules :: Text -> [Text]
omittedExecutorModules cabal =
  case dropWhile (not . T.isInfixOf "if !flag(remote-only-untrusted)")
                 (T.lines cabal) of
    [] -> []
    (_ : rest) ->
      let block = takeWhile bodyLine rest
      in [ T.strip ln
         | ln <- drop 1 (dropWhile (not . isExposedHeader) block)
         , let s = T.strip ln, not (T.null s), not ("--" `T.isPrefixOf` s) ]
  where
    isExposedHeader ln = "exposed-modules:" `T.isPrefixOf` T.strip ln
    bodyLine ln =
      let s = T.strip ln
      in (T.null s || " " `T.isPrefixOf` ln || "\t" `T.isPrefixOf` ln)
         && not ("if " `T.isPrefixOf` s)

gatedIn :: FilePath -> T.Text -> Bool
gatedIn _path src = go (T.lines src) False False
  where
    go [] _ _ = True
    go (ln : rest) inFlag seen
      | "#if defined(REMOTE_ONLY_UNTRUSTED)" `T.isInfixOf` ln = go rest True seen
      | "#endif" `T.isPrefixOf` T.strip ln                     = go rest False seen
      | "enforceRemoteOnly" `T.isInfixOf` ln && not inFlag     = False
      | "enforceRemoteOnly" `T.isInfixOf` ln                   = go rest inFlag True
      | otherwise                                              = go rest inFlag seen

filterM :: (a -> IO Bool) -> [a] -> IO [a]
filterM _ [] = pure []
filterM p (x:xs) = do
  keep <- p x
  rest <- filterM p xs
  pure (if keep then x : rest else rest)
