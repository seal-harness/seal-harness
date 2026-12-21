{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
{-# OPTIONS_GHC -Wno-orphans #-}
module Seal.Tools.Exec.TypesSpec (spec) where

import Data.Either (isLeft, isRight)
import Data.Text (Text)
import Data.Text qualified as T
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck ()

import Seal.Tools.Exec.Types

import Seal.TestHelpers.Arbitrary ()  -- Arbitrary Text

isBadTargetChar :: Char -> Bool
isBadTargetChar c = c == '/' || c == '\\' || c == ':' || c < ' ' || c == '\DEL'

isBadSshNameChar :: Char -> Bool
isBadSshNameChar c = c < ' ' || c == ' ' || c == ':' || c == '\DEL'

spec :: Spec
spec = describe "Seal.Tools.Exec.Types" $ do

  describe "mkContainerTarget" $ do

    prop "never yields a Right value beginning with dash" $ \(t :: Text) ->
      case mkContainerTarget t of
        Right ct -> T.head (getContainerTarget ct) /= '-'
        Left _   -> True

    prop "Right results never contain slash, backslash, colon, or control chars and never empty" $ \(t :: Text) ->
      case mkContainerTarget t of
        Right ct -> let v = getContainerTarget ct
                    in  not (T.null v) && not (T.any isBadTargetChar v)
        Left _   -> True

    prop "round-trips safe input" $ \(t :: Text) ->
      case mkContainerTarget t of
        Right ct -> getContainerTarget ct == t
        Left _   -> True

    it "rejects --flag (option injection)" $
      mkContainerTarget "--flag" `shouldSatisfy` isLeft

    it "rejects empty" $
      mkContainerTarget "" `shouldSatisfy` isLeft

    prop "rejects any leading-dash value" $ \(t :: Text) ->
      let t' = "-" <> t
      in mkContainerTarget t' `shouldSatisfy` \case
             Right ct -> T.head (getContainerTarget ct) /= '-'
             Left _   -> True

    it "accepts a clearly-good target" $
      mkContainerTarget "ubuntu-22.04" `shouldSatisfy` isRight

    it "rejects a path separator" $
      mkContainerTarget "a/b" `shouldSatisfy` isLeft

    it "rejects a colon (option-injection / port-syntax defense)" $
      mkContainerTarget "host:port" `shouldSatisfy` isLeft

  describe "mkSshHost" $ do

    prop "rejects control, space, and colon characters" $ \(t :: Text) ->
      case mkSshHost t of
        Right h  -> not (T.any isBadSshNameChar (getSshHost h))
        Left _   -> True

    it "rejects empty" $
      mkSshHost "" `shouldSatisfy` isLeft

  describe "mkSshUser" $ do

    prop "rejects control, space, and colon characters" $ \(t :: Text) ->
      case mkSshUser t of
        Right u  -> not (T.any isBadSshNameChar (getSshUser u))
        Left _   -> True

    it "rejects empty" $
      mkSshUser "" `shouldSatisfy` isLeft

  describe "exitCodeAt" $ do
    it "reads the trailing bracket" $ do
      exitCodeAt "out\n[exit code: 2]" `shouldBe` Just 2
      exitCodeAt "[exit code: 0]" `shouldBe` Just 0
      exitCodeAt "out\n[exit code: 12]\n" `shouldBe` Just 12

    it "is Nothing when the text does not end with the bracket" $ do
      exitCodeAt "no code here" `shouldBe` Nothing
      exitCodeAt "[exit code: 2]\nand more after" `shouldBe` Nothing
      exitCodeAt "" `shouldBe` Nothing
      exitCodeAt "[exit code: ]" `shouldBe` Nothing
      exitCodeAt "[exit code: x]" `shouldBe` Nothing

  describe "toolFailureCode" $ do
    it "treats 126 and 127 as the tool failing to run" $ do
      toolFailureCode 126 `shouldBe` True
      toolFailureCode 127 `shouldBe` True

    it "treats every other code as the command's own answer" $ do
      mapM_ (\n -> toolFailureCode n `shouldBe` False) [0, 1, 2, 8, 42, 255]

    it "keeps grep's no-match exit (1) out of the tool-failure set" $
      toolFailureCode 1 `shouldBe` False

  describe "exitCodeNote" $ do
    it "explains grep's no-match exit and git's contextual 1" $ do
      exitCodeNote "grep" 1 `shouldBe` Just "No matches found (not an error)"
      exitCodeNote "rg" 1 `shouldBe` Just "No matches found (not an error)"
      exitCodeNote "diff" 1 `shouldBe` Just "Files differ (expected, not an error)"
      exitCodeNote "git" 1 `shouldSatisfy` maybe False ("exit 1" `T.isInfixOf`)
      exitCodeNote "curl" 28 `shouldBe` Just "Operation timed out"

    it "says nothing for a code it does not know, or for zero" $ do
      exitCodeNote "grep" 0 `shouldBe` Nothing
      exitCodeNote "grep" 2 `shouldBe` Nothing
      exitCodeNote "ls" 1 `shouldBe` Nothing

    it "never turns a code into a verdict: 1 is still not a tool failure" $ do
      exitCodeNote "grep" 1 `shouldSatisfy` (/= Nothing)
      toolFailureCode 1 `shouldBe` False

  describe "shellStatusCommand" $ do
    it "takes the command that set the exit status" $ do
      shellStatusCommand "grep -rn foo src/" `shouldBe` "grep"
      shellStatusCommand "cd /x && git -C repo diff" `shouldBe` "git"
      shellStatusCommand "cat a | rg pattern" `shouldBe` "rg"
      shellStatusCommand "a; b||c" `shouldBe` "c"

    it "strips a VAR=value prefix and a path" $ do
      shellStatusCommand "LC_ALL=C /usr/bin/grep x ." `shouldBe` "grep"
      shellStatusCommand "/usr/bin/rg pat" `shouldBe` "rg"

    it "is empty for an empty or all-env line" $ do
      shellStatusCommand "" `shouldBe` ""
      shellStatusCommand "VAR=1" `shouldBe` ""

  describe "insertExitNote" $ do
    it "puts the note just before the annotation, which stays last" $ do
      insertExitNote "NOTE" "out\n[exit code: 1]" `shouldBe` "out\nNOTE\n[exit code: 1]"
      insertExitNote "NOTE" "\n[exit code: 1]" `shouldBe` "\nNOTE\n[exit code: 1]"

    it "leaves text with no annotation alone" $
      insertExitNote "NOTE" "no annotation" `shouldBe` "no annotation"

    it "keeps the annotation the last line, so exitCodeAt still reads it" $
      exitCodeAt (insertExitNote "NOTE" "out\n[exit code: 1]") `shouldBe` Just 1

  describe "TerminalBackend" $ do

    it "constructs all four variants" $ do
      let _x1 = TbLocal
          _x2 = TbTmux TmuxConfig
          _x3 = TbSsh sshPlaceholder
          _x4 = TbContainer containerPlaceholder
      pure () :: IO ()

sshPlaceholder :: SshConfig
sshPlaceholder = SshConfig
  { scHost       = either (error "test fixture") id (mkSshHost "exec.internal")
  , scUser       = either (error "test fixture") id (mkSshUser "agent")
  , scPort       = 22
  , scKey   = MkNone
  , scKnownHosts = "/home/agent/.ssh/known_hosts"
  , scWorkspace  = either (error "test fixture") id (mkRemotePath "/srv/agent-workspace")
  }

containerPlaceholder :: ContainerSpec
containerPlaceholder = ContainerSpec
  { csTarget = either (error "test fixture") id (mkContainerTarget "ubuntu-22.04")
  , csImage  = "ubuntu:22.04"
  }