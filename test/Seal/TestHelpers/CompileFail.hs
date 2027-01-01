{-# LANGUAGE OverloadedStrings #-}
module Seal.TestHelpers.CompileFail
  ( assertCompileFail
  ) where

import Control.Exception (try)
import Data.Text (Text)
import Data.Text qualified as T
import System.Exit (ExitCode (..))
import System.IO.Temp (withSystemTempDirectory)
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)
import Test.Hspec (pendingWith)

assertCompileFail :: String -> Text -> String -> IO ()
assertCompileFail label expectedErr src =
  withSystemTempDirectory ("seal-cf-" <> label) $ \dir -> do
    let path = dir </> "Probe.hs"
    writeFile path src
    ghcRes <- try @IOError (readProcessWithExitCode "ghc" ["-fno-code", "-i" <> dir, path] "")
    case ghcRes of
      Left _ -> pendingWith ("ghc not on PATH (skipping compile-fail fixture: " <> label <> ")")
      Right (ec, _out, err) ->
        case ec of
          ExitSuccess -> error ("assertCompileFail: " <> label <> " compiled but should have failed")
          ExitFailure _ -> case T.breakOn expectedErr (T.pack err) of
            (T.Empty, _) -> error ("assertCompileFail: " <> label <> " failed but stderr did not contain: " <> show expectedErr <> "\nstderr:\n" <> err)
            _ -> pure ()