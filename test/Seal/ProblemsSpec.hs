{-# LANGUAGE OverloadedStrings #-}
module Seal.ProblemsSpec (spec) where

import Data.ByteString qualified as BS
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Time (UTCTime (..), fromGregorian)
import System.Directory (createDirectory)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Seal.Problems
import Seal.Problems.Model
import Seal.Transcript.TurnFailure (FailureCause (..), TurnFailure (..))

t0 :: UTCTime
t0 = UTCTime (fromGregorian 2026 11 1) 0

failed :: Text -> Occurrence
failed eid = turnOccurrence Nothing StartedWeb "s1" eid t0
  TurnFailure { tfHeadline = "h", tfCause = CauseNoSpace, tfRef = "r" }

spec :: Spec
spec = describe "Seal.Problems" $ do
  it "saves each failure once, tells the listener after saving, and rebuilds it after a restart" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      seen <- newIORef []
      h <- openProblems path (\st -> modifyIORef' seen (_problemsState_version st :))
      recordOccurrence h (failed "e1") `shouldReturn` True
      recordOccurrence h (failed "e1") `shouldReturn` False
      recordOccurrence h (failed "e2") `shouldReturn` True
      readIORef seen `shouldReturn` [2, 1]
      saved <- readProblemsState h
      h' <- openProblems path (\_ -> pure ())
      readProblemsState h' `shouldReturn` saved

  it "skips a torn last line and keeps appending after it" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      h <- openProblems path (\_ -> pure ())
      _ <- recordOccurrence h (failed "e1")
      BS.appendFile path "{\"type\":\"occ"
      h' <- openProblems path (\_ -> pure ())
      (_problemsState_version <$> readProblemsState h') `shouldReturn` 1
      recordOccurrence h' (failed "e2") `shouldReturn` True
      h'' <- openProblems path (\_ -> pure ())
      (_problemsState_version <$> readProblemsState h'') `shouldReturn` 2

  it "changes nothing in memory when the line can't be saved" $
    withSystemTempDirectory "problems" $ \dir -> do
      let path = dir </> "problems.jsonl"
      h <- openProblems path (\_ -> pure ())
      -- A directory in the file's place makes the append fail.
      createDirectory path
      recordOccurrence h (failed "e1") `shouldThrow` anyIOException
      (_problemsState_version <$> readProblemsState h) `shouldReturn` 0
