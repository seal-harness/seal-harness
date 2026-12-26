{-# LANGUAGE OverloadedStrings #-}
-- | Pure capture vocabulary for BIN_EXEC output capture (design rev 8 §2.1,
-- §3, §6).
--
-- Everything here is pure: the wire vocabulary, the generated-name scheme,
-- the workdir-relative path rendering, and the reply renderer. IO (opening
-- the file, generating the token) lives in the executors, so this module can
-- be tested exhaustively with no process and no filesystem.
module Seal.Tools.Exec.CaptureSpec (spec) where

import Data.Either (isLeft)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck ()

import Seal.TestHelpers.Arbitrary ()  -- Arbitrary Text

import Seal.Tools.Exec.Capture

-- | The five wire strings, in the order the schema enumerates them.
wireStrings :: [Text]
wireStrings = ["none", "stdout", "stderr", "both", "combined"]

-- | A token shaped like 'generateToken' 4 produces: 8 lowercase hex chars.
isTokenShaped :: Text -> Bool
isTokenShaped t =
  T.length t == 8 && T.all (`elem` ("0123456789abcdef" :: String)) t

spec :: Spec
spec = describe "Seal.Tools.Exec.Capture" $ do

  -- -------------------------------------------------------------------------
  -- capture_output: the wire form (requirement 9: refused, never coerced)
  -- -------------------------------------------------------------------------

  describe "parseCaptureOutput" $ do

    it "maps absent to CaptureNone" $
      parseCaptureOutput Nothing `shouldBe` Right CaptureNone

    it "maps each of the five wire strings to its constructor" $ do
      parseCaptureOutput (Just "none")     `shouldBe` Right CaptureNone
      parseCaptureOutput (Just "stdout")   `shouldBe` Right CaptureStdout
      parseCaptureOutput (Just "stderr")   `shouldBe` Right CaptureStderr
      parseCaptureOutput (Just "both")     `shouldBe` Right CaptureBoth
      parseCaptureOutput (Just "combined") `shouldBe` Right CaptureBothCombined

    -- Requirement 9: an unknown value is REFUSED, not silently coerced to
    -- "none". This is the test that fails if someone writes
    -- `fromMaybe CaptureNone . parse`.
    it "refuses an unknown value rather than coercing it to none" $ do
      let bad = ["all", "", "Stdout", "stdout ", " both", "both ", "BOTH",
                 "stdout\n", "none ", "combined\t", "std-out"]
      mapM_ (\v -> parseCaptureOutput (Just v)
                    `shouldSatisfy` \r -> isLeft r)
            bad

    it "names the legal set and the offending value in the refusal" $ do
      case parseCaptureOutput (Just "all") of
        Left err -> do
          err `shouldSatisfy` \e ->
            all (`T.isInfixOf` e) ["none", "stdout", "stderr", "both", "combined"]
          err `shouldSatisfy` T.isInfixOf "all"
        Right ok -> expectationFailure ("expected a refusal, got " <> show ok)

    prop "round-trips every wire string" $ \(i :: Int) ->
      let v = wireStrings !! (i `mod` length wireStrings)
      in (captureOutputWire <$> parseCaptureOutput (Just v)) `shouldBe` Right v

    it "captureOutputWire is total over all constructors" $
      map captureOutputWire
          [CaptureNone, CaptureStdout, CaptureStderr, CaptureBoth, CaptureBothCombined]
        `shouldBe` wireStrings

  -- -------------------------------------------------------------------------
  -- The generated-name scheme (requirements' settled scheme, un-negotiable)
  -- -------------------------------------------------------------------------

  describe "captureBaseName" $ do

    it "renders the three role prefixes exactly as the requirements show" $ do
      captureBaseName RoleOut "3f9a2b1c"      `shouldBe` "out-3f9a2b1c.log"
      captureBaseName RoleErr "3f9a2b1c"      `shouldBe` "err-3f9a2b1c.log"
      captureBaseName RoleCombined "3f9a2b1c" `shouldBe` "output-3f9a2b1c.log"

    it "gives a pair one shared token, so the names visibly belong together" $ do
      let tok  = "3f9a2b1c"
          outN = captureBaseName RoleOut tok
          errN = captureBaseName RoleErr tok
      outN `shouldSatisfy` T.isInfixOf tok
      errN `shouldSatisfy` T.isInfixOf tok
      -- same token, different role prefix: the pair is visibly related
      T.drop 4 outN `shouldBe` T.drop 4 errN
      T.take 3 outN `shouldBe` "out"
      T.take 3 errN `shouldBe` "err"

    -- The token the executor generates must match the frozen examples
    -- (8 lowercase hex characters), whatever the prefix.
    it "a resolved token is 8 hex characters, as the examples show" $ do
      tok <- resolveToken noCapture
      tok `shouldSatisfy` isTokenShaped
      captureBaseName RoleOut tok `shouldSatisfy` \n ->
        "out-" `T.isPrefixOf` n && ".log" `T.isSuffixOf` n

    it "honours an injected token, so a test can pin the generated name" $ do
      tok <- resolveToken (CaptureSpec CaptureNone Nothing (Just "deadbeef"))
      tok `shouldBe` "deadbeef"
      captureBaseName RoleErr tok `shouldBe` "err-deadbeef.log"

    it "distinguishes the two-file roles from the combined role" $
      captureBaseName RoleCombined "aa" `shouldSatisfy` \c ->
        c /= captureBaseName RoleOut "aa" && c /= captureBaseName RoleErr "aa"

  -- -------------------------------------------------------------------------
  -- Workdir-relative paths (design §2.1: with a defined fallback)
  -- -------------------------------------------------------------------------

  describe "relativizeCapturePath" $ do

    it "makes an absolute path under the workdir relative to it" $
      relativizeCapturePath "/ws" "/ws/tmp/out-a.log"
        `shouldBe` "tmp/out-a.log"

    -- The fallback: a path that does NOT start with the root must not be
    -- turned into a fabricated relative path, because the reply's path is
    -- what the model passes to FILE_READ next.
    it "returns the absolute path unchanged when it is not under the root" $
      relativizeCapturePath "/ws" "/other/tmp/out-a.log"
        `shouldBe` "/other/tmp/out-a.log"

    -- `/wsx` is NOT under `/ws`. A naive T.isPrefixOf passes this wrongly.
    it "respects the segment boundary (root /wsx is not under /ws)" $
      relativizeCapturePath "/ws" "/wsx/a"
        `shouldBe` "/wsx/a"

    it "returns the root itself as \"\" rather than a bogus relative path" $
      relativizeCapturePath "/ws" "/ws" `shouldBe` ""

    it "handles the root with a trailing slash without doubling it" $
      relativizeCapturePath "/ws/" "/ws/tmp/x.log" `shouldBe` "tmp/x.log"

    prop "always yields a path that re-joins to the input under the root" $
      \(a :: Text) (b :: Text) ->
        let rel = T.filter (/= '/') a
            sub = T.filter (/= '/') b
            abs' = "/ws/tmp/" <> rel <> sub
            expected = T.intercalate "/"
                         (filter (not . T.null) ["tmp", rel <> sub])
        in relativizeCapturePath "/ws" (T.unpack abs') `shouldBe` expected

  -- -------------------------------------------------------------------------
  -- The reply renderer (design §6) — every frozen example, exact strings
  -- -------------------------------------------------------------------------

  describe "renderCapture" $ do

    -- The five "what the user sees" blocks from the frozen requirements.
    it "renders stdout captured" $
      renderCapture (CaptureResult CaptureStdout (Just ("tmp/out-3f9a2b1c.log", 48123)) Nothing)
                    "" "" 0
        `shouldBe` "[stdout \x2192 tmp/out-3f9a2b1c.log, 48123 bytes]\n[exit code: 0]"

    it "renders both captured separately" $
      renderCapture (CaptureResult CaptureBoth
                      (Just ("tmp/out-3f9a2b1c.log", 48123))
                      (Just ("tmp/err-3f9a2b1c.log", 312)))
                    "" "" 0
        `shouldBe` T.intercalate "\n"
          [ "[stdout \x2192 tmp/out-3f9a2b1c.log, 48123 bytes]"
          , "[stderr \x2192 tmp/err-3f9a2b1c.log, 312 bytes]"
          , "[exit code: 0]"
          ]

    it "renders combined as one output line with one size" $
      renderCapture (CaptureResult CaptureBothCombined
                      (Just ("tmp/output-3f9a2b1c.log", 48435))
                      (Just ("tmp/output-3f9a2b1c.log", 48435)))
                    "" "" 0
        `shouldBe` T.intercalate "\n"
          [ "[output \x2192 tmp/output-3f9a2b1c.log, 48435 bytes]"
          , "[exit code: 0]"
          ]

    it "renders stderr captured with stdout inline and the failure code" $
      renderCapture (CaptureResult CaptureStderr Nothing (Just ("tmp/err-3f9a2b1c.log", 312)))
                    "Build complete." "" 1
        `shouldBe` T.intercalate "\n"
          [ "Build complete."
          , "[stderr \x2192 tmp/err-3f9a2b1c.log, 312 bytes]"
          , "[exit code: 1]"
          ]

    -- This is the example whose ordering a naive "capture lines first" rule
    -- gets wrong: the capture line REPLACES the stdout slot, so it comes
    -- before the inline stderr.
    it "renders failing-with-stderr-inline in slot order" $
      renderCapture (CaptureResult CaptureStdout (Just ("tmp/out-3f9a2b1c.log", 48123)) Nothing)
                    "" "error: cannot find symbol" 1
        `shouldBe` T.intercalate "\n"
          [ "[stdout \x2192 tmp/out-3f9a2b1c.log, 48123 bytes]"
          , "error: cannot find symbol"
          , "[exit code: 1]"
          ]

    it "renders an empty captured stream as 0 bytes, not as absent" $
      renderCapture (CaptureResult CaptureStderr Nothing (Just ("tmp/err-aa.log", 0)))
                    "" "" 0
        `shouldBe` "[stderr \x2192 tmp/err-aa.log, 0 bytes]\n[exit code: 0]"

    -- The guard that catches inferring "combined" from the PAYLOAD rather
    -- than the mode: a CaptureBoth whose two fields happen to be identical
    -- must still render two lines, because the mode says two files. This is
    -- only representable in a unit test, which is exactly why it is asserted
    -- here — a mutation to `crOut cr == crErr` must go red.
    it "keys on the mode, not on payload equality" $
      renderCapture (CaptureResult CaptureBoth
                      (Just ("tmp/out-aa.log", 100))
                      (Just ("tmp/out-aa.log", 100)))
                    "" "" 0
        `shouldBe` T.intercalate "\n"
          [ "[stdout \x2192 tmp/out-aa.log, 100 bytes]"
          , "[stderr \x2192 tmp/out-aa.log, 100 bytes]"
          , "[exit code: 0]"
          ]

    it "renders two lines when a two-file capture has equal sizes" $
      renderCapture (CaptureResult CaptureBoth
                      (Just ("tmp/out-aa.log", 100))
                      (Just ("tmp/err-aa.log", 100)))
                    "" "" 0
        `shouldBe` T.intercalate "\n"
          [ "[stdout \x2192 tmp/out-aa.log, 100 bytes]"
          , "[stderr \x2192 tmp/err-aa.log, 100 bytes]"
          , "[exit code: 0]"
          ]

    -- Requirement 13: with no capture the renderer must not be involved at
    -- all. On success today's shape is BARE stdout (no exit-code line), which
    -- would break if renderCapture were applied unconditionally. renderCapture
    -- itself is only correct on failure for the CaptureNone case.
    it "keeps CaptureNone failure output byte-identical to today's shape" $
      renderCapture emptyCaptureResult "out" "err" 2
        `shouldBe` "out\nerr\n[exit code: 2]"

    it "on success with CaptureNone reproduces the failure-free body only" $
      renderCapture emptyCaptureResult "hello" "" 0 `shouldBe` "hello\n[exit code: 0]"

    prop "always ends with the exit code line" $
      \(n :: Int) ->
        let code = abs n `mod` 256
        in renderCapture emptyCaptureResult "" "" code
             `shouldSatisfy` T.isSuffixOf ("[exit code: " <> T.pack (show code) <> "]")
