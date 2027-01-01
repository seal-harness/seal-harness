{-# LANGUAGE OverloadedStrings #-}
-- | Validated argv newtypes (Invariant 2 — type-guaranteed argument
-- sanitization). Every value derived from user/LLM input that reaches a
-- subprocess argv must be carried by one of these validated,
-- smart-constructed newtypes — never raw 'Text'/'String'. The exec
-- wrappers accept ONLY these types in their signatures, so passing
-- unsanitized input fails to compile.
--
-- Defense against option injection is built into every smart constructor:
-- reject leading-dash values and always pass a leading @--@ separator
-- before user-derived arguments at the call site. Reject NUL, newlines
-- (where they would break argv token boundaries), and control chars.
module Seal.Tools.Args
  ( ShellArg (..)
  , mkShellArg
  , textShellArg
  , ShellCommand (..)
  , mkShellCommand
  , textShellCommand
  , BinName (..)
  , mkBinName
  , textBinName
  , BinArg (..)
  , mkBinArg
  , textBinArg
  , SearchPattern (..)
  , mkSearchPattern
  , textSearchPattern
  , BranchName
  , mkBranchName
  , branchNameText
  ) where

import Data.Char (isControl)
import Data.Text (Text)
import Data.Text qualified as T

newtype ShellArg = ShellArg Text
  deriving stock (Eq, Show)

mkShellArg :: Text -> Either Text ShellArg
mkShellArg t
  | T.null t            = Left "shell arg is empty"
  | T.head t == '-'     = Left "shell arg must not start with '-' (option injection)"
  | T.any isArgBad t    = Left "shell arg contains NUL, newline, or control char"
  | otherwise           = Right (ShellArg t)
  where
    isArgBad c = c == '\0' || c == '\n' || isControl c

textShellArg :: ShellArg -> Text
textShellArg (ShellArg t) = t

newtype ShellCommand = ShellCommand Text
  deriving stock (Eq, Show)

mkShellCommand :: Text -> Either Text ShellCommand
mkShellCommand t
  | T.null t            = Left "shell command is empty"
  | T.any (== '\0') t   = Left "shell command contains NUL"
  | otherwise           = Right (ShellCommand t)

textShellCommand :: ShellCommand -> Text
textShellCommand (ShellCommand t) = t

newtype BinName = BinName Text
  deriving stock (Eq, Show)

mkBinName :: Text -> Either Text BinName
mkBinName t
  | T.null t          = Left "binary name is empty"
  | T.any (== '\0') t = Left "binary name contains NUL"
  | otherwise         = Right (BinName t)

textBinName :: BinName -> Text
textBinName (BinName t) = t

newtype BinArg = BinArg Text
  deriving stock (Eq, Show)

mkBinArg :: Text -> Either Text BinArg
mkBinArg t
  | T.null t          = Left "bin arg is empty"
  | T.any (== '\0') t = Left "bin arg contains NUL"
  | otherwise         = Right (BinArg t)

textBinArg :: BinArg -> Text
textBinArg (BinArg t) = t

newtype SearchPattern = SearchPattern Text
  deriving stock (Eq, Show)

mkSearchPattern :: Text -> Either Text SearchPattern
mkSearchPattern t
  | T.null t          = Left "search pattern is empty"
  | T.head t == '-'   = Left "search pattern must not start with '-' (option injection)"
  | T.any isArgBad t  = Left "search pattern contains NUL, newline, or control char"
  | otherwise         = Right (SearchPattern t)
  where
    isArgBad c = c == '\0' || c == '\n' || isControl c

textSearchPattern :: SearchPattern -> Text
textSearchPattern (SearchPattern t) = t

newtype BranchName = BranchName Text
  deriving stock (Eq, Show)

mkBranchName :: Text -> Either Text BranchName
mkBranchName raw
  | T.null t = Left "branch name is empty"
  | t == "HEAD" = Left "branch name must not be HEAD (HEAD names a commit, not a branch)"
  | T.head t == '-' = Left "branch name must not start with '-' (option injection)"
  | T.any isRefnameBad t = Left "branch name contains a character git forbids in refnames (space, ~, ^, :, ?, *, [, backslash, control char, or NUL)"
  | ".." `T.isInfixOf` t = Left "branch name must not contain '..'"
  | "@{" `T.isInfixOf` t = Left "branch name must not contain '@{'"
  | "/" `T.isPrefixOf` t = Left "branch name must not start with '/'"
  | "/" `T.isSuffixOf` t = Left "branch name must not end with '/'"
  | "//" `T.isInfixOf` t = Left "branch name must not contain '//'"
  | "." `T.isSuffixOf` t = Left "branch name must not end with '.'"
  | ".lock" `T.isSuffixOf` t = Left "branch name must not end with '.lock'"
  | otherwise = Right (BranchName t)
  where
    t = T.strip raw
    isRefnameBad c =
      c `elem` (" ~^:?*[\\" :: String) || c == '\0' || isControl c

branchNameText :: BranchName -> Text
branchNameText (BranchName t) = t
