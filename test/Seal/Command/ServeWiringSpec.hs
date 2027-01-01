{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.ServeWiringSpec (spec) where

import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.IO qualified as TIO
import Test.Hspec

spec :: Spec
spec = describe "Seal.Command.Serve wiring (source assertions, call-site scoped)" $ do
  src <- runIO (TIO.readFile "src/Seal/Command/Serve.hs")

  describe "25b: mkOllamaProbes is built on the provider manager" $ do

    it "has exactly one mkOllamaProbes call site" $
      T.count "mkOllamaProbes " src `shouldBe` 1

    it "passes `mgr` as the manager argument" $
      case lineOf "mkOllamaProbes " src of
        Nothing -> expectationFailure "no mkOllamaProbes call found in Serve.hs"
        Just _ ->
          case firstLineContaining "mkOllamaProbes " src of
            Nothing -> expectationFailure "no mkOllamaProbes call found"
            Just line -> do
              line `shouldSatisfy` T.isInfixOf "defaultProbesConfig mgr"
              line `shouldNotSatisfy` T.isInfixOf "gatewayManager"

  describe "DoD 23: the startup warm precedes the deps literal and runGateway" $ do

    it "creates the probes before the ApiDeps literal" $
      case (lineOf "mkOllamaProbes " src, lineOf "let deps = ApiDeps" src) of
        (Just probeAt, Just depsAt) -> probeAt `shouldSatisfy` (< depsAt)
        _ -> expectationFailure "mkOllamaProbes or `let deps = ApiDeps` not found"

    it "kicks the startup warm before the ApiDeps literal" $
      case (lineOf "oprRefresh probes" src, lineOf "let deps = ApiDeps" src) of
        (Just warmAt, Just depsAt) -> warmAt `shouldSatisfy` (< depsAt)
        _ -> expectationFailure "oprRefresh or `let deps = ApiDeps` not found"

    it "runs the gateway after the ApiDeps literal" $
      case (lineOf "let deps = ApiDeps" src, lineOf "runGateway logger" src) of
        (Just depsAt, Just gwAt) -> depsAt `shouldSatisfy` (< gwAt)
        _ -> expectationFailure "ApiDeps literal or runGateway not found"

    it "kicks the warm non-blocking (via oprRefresh, never a blocking probe)" $
      src `shouldSatisfy` T.isInfixOf "oprRefresh probes"

  describe "requirement 8: the [context] range warning is emitted at boot" $ do

    it "logs each warning from resolveContextThreshold, and only that line does" $
      case firstLineContaining "resolveContextThreshold cfg" src of
        Nothing -> expectationFailure "no resolveContextThreshold call found in Serve.hs"
        Just line -> do
          line `shouldSatisfy` T.isInfixOf "forM_"
          line `shouldSatisfy` T.isInfixOf "WarningS"
          line `shouldSatisfy` T.isInfixOf "logIO"
          line `shouldSatisfy` T.isInfixOf "snd"

    it "emits the warning before any turn can run: before runGateway" $
      case (lineOf "resolveContextThreshold cfg" src, lineOf "runGateway " src) of
        (Just warnAt, Just gwAt) -> warnAt `shouldSatisfy` (< gwAt)
        _ -> expectationFailure "resolveContextThreshold or runGateway not found"

codeLines :: Text -> [(Int, Text)]
codeLines hay =
  [ (i, l)
  | (i, l) <- zip [1 :: Int ..] (T.lines hay)
  , not ("--" `T.isPrefixOf` T.stripStart l)
  ]

firstLineContaining :: Text -> Text -> Maybe Text
firstLineContaining needle hay =
  case [l | (_, l) <- codeLines hay, needle `T.isInfixOf` l] of
    (l : _) -> Just l
    []      -> Nothing

lineOf :: Text -> Text -> Maybe Int
lineOf needle hay =
  case [i | (i, l) <- codeLines hay, needle `T.isInfixOf` l] of
    (i : _) -> Just i
    []      -> Nothing
