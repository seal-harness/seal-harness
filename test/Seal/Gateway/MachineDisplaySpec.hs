{-# LANGUAGE OverloadedStrings #-}
-- | WU-11 — the display surfaces, pinned to their frozen strings.
--
-- Obligations from design §5.5/§10.2 that this module pins:
--
--   * T-STR-12 — @sessionInfoJson@'s @machine@ agrees with the name the tab
--     line embeds, for the same session. (The ill-posed "TUI and web renderers
--     agree" test was dropped in review — the tab line is TUI-only. This is the
--     shared projection both actually emit.)
--   * @machine@ is never @null@ on upgrade.
--
-- T-STR-9 (banner) and T-STR-10 (tab line) are pinned in @MachinePromptSpec@'s
-- neighbourhood but exercised through the renderers directly; the banner is
-- inline in the CLI boot path and the tab line needs a 'Tab', so both live with
-- their own assertions rather than being reconstructed here.
module Seal.Gateway.MachineDisplaySpec (spec) where

import Data.Aeson (Value (..))
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Time (UTCTime (..), fromGregorian)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Control.Monad (forM_)

import Seal.Config.Machines (MachineName, machineNameText, mkMachineName)
import Seal.Core.Types (mkSessionId)
import Seal.Session.Mark (SessionMark (..), markWire)
import Seal.Gateway.SessionJson (SessionExtras (..), sessionInfoJson)
import Seal.Gateway.Transcript (SessionEntryFacts (..))
import Seal.Session.Meta (SessionMeta (..))

spec :: Spec
spec = describe "WU-11 machine display surfaces" $ do

  describe "sessionInfoJson (T-STR-12)" $ do

    it "emits the recorded machine" $
      machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta (Just alpha)))
        `shouldBe` Just (machineNameText alpha)

    it "never emits null — a legacy session reports a machine, not a blank" $ do
      -- Design §5.6: "resolved name (never null on upgrade)". A blank column for
      -- every pre-feature session would make the sidebar look broken, and a JSON
      -- null would force every consumer to branch.
      case machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing)) of
        Nothing -> expectationFailure "machine field absent"
        Just t  -> T.null t `shouldBe` False

    it "agrees with the raw record, so the two surfaces cannot drift" $
      machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta (Just alpha)))
        `shouldBe` (machineNameText <$> smMachine (meta (Just alpha)))

    it "an unrecorded session uses the resolved fallback, not a hardcoded local" $ do
      -- The reported bug: `allow_localhost = false` and a remote default, yet
      -- the sidebar showed `local`. The fallback must be the machine the
      -- session actually resolves to (the registry default), supplied by the
      -- caller that can read machines.toml.
      machineField (sessionInfoJson (Just alpha) Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing))
        `shouldBe` Just (machineNameText alpha)

    it "an unrecorded session reports `local` only when no fallback is known" $ do
      -- A caller with no registry (e.g. this unit test) has no better answer;
      -- `local` is the documented legacy value rather than a blank.
      machineField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing))
        `shouldBe` Just "local"

  describe "the mark field" $ do
    it "carries each of the four words" $
      forM_ [MarkActive, MarkOnHold, MarkDone, MarkAbandoned] $ \m ->
        markField (sessionInfoJson Nothing Nothing noFacts (SessionExtras m Nothing) (meta Nothing))
          `shouldBe` Just (markWire m)

    -- Absent from a server that does not say, but when the parameter is there
    -- the field is always present and always one of the four words.
    it "is never null and never a blank" $
      markField (sessionInfoJson Nothing Nothing noFacts (SessionExtras MarkActive Nothing) (meta Nothing))
        `shouldBe` Just "active"

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- | The @mark@ field of the built JSON.
markField :: Value -> Maybe Text
markField (Object o) = case KeyMap.lookup (Key.fromText "mark") o of
  Just (String t) -> Just t
  _               -> Nothing
markField _ = Nothing

machineField :: Value -> Maybe Text
machineField (Object o) = case KeyMap.lookup (Key.fromText "machine") o of
  Just (String t) -> Just t
  _               -> Nothing
machineField _ = Nothing

meta :: Maybe MachineName -> SessionMeta
meta mM = SessionMeta
  { smId              = either (error "fixture id") id
                          (mkSessionId "20260101-000000-001")
  , smProvider        = "anthropic"
  , smModel           = "claude-sonnet-4"
  , smChannel         = "web"
  , smParent          = Nothing
  , smAgent           = Nothing
  , smSystemOverride  = Nothing
  , smAgentName       = Nothing
  , smDescription     = Nothing
  , smSealFrontMatter = True
  , smRepoUrl         = Nothing
  , smMachine         = mM
  , smRepoBranch      = Nothing
  , smBranchedFrom    = Nothing, smAgentChosen = False, smModelChosen = False
  , smCreatedAt       = sampleTime
  , smLastActive      = sampleTime
  }

-- | A session with no entries yet.
noFacts :: SessionEntryFacts
noFacts = SessionEntryFacts
  { sefLastUserMessageAt = Nothing
  , sefTokensUsed = Nothing
  , sefLastEntryAt = Nothing
  , sefNewestEntry = Nothing
  , sefTokensTotal = Nothing
  , sefToolCalls = Nothing
  }

-- | A fixed timestamp: the display assertions do not depend on time.
sampleTime :: UTCTime
sampleTime = UTCTime (fromGregorian 2026 1 1) 0

alpha :: MachineName
alpha = case mkMachineName "alpha" of
  Right n -> n
  Left e  -> error ("fixture: " <> T.unpack e)
