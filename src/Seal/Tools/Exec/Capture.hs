{-# LANGUAGE OverloadedStrings #-}
module Seal.Tools.Exec.Capture
  (
    CaptureOutput (..)
  , captureOutputWire
  , parseCaptureOutput
  , CaptureRole (..)
  , captureBaseName
  , CaptureSpec (..)
  , noCapture
  , resolveToken
  , CaptureResult (..)
  , emptyCaptureResult
  , ExecOutput (..)
  , relativizeCapturePath
  , renderCapture
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (dropTrailingPathSeparator, splitDirectories)

import Seal.Security.Crypto (generateToken)

data CaptureOutput
  = CaptureNone
  | CaptureStdout
  | CaptureStderr
  | CaptureBoth
  | CaptureBothCombined
  deriving stock (Eq, Show)

captureOutputWire :: CaptureOutput -> Text
captureOutputWire = \case
  CaptureNone         -> "none"
  CaptureStdout       -> "stdout"
  CaptureStderr       -> "stderr"
  CaptureBoth         -> "both"
  CaptureBothCombined -> "combined"

parseCaptureOutput :: Maybe Text -> Either Text CaptureOutput
parseCaptureOutput Nothing           = Right CaptureNone
parseCaptureOutput (Just "none")     = Right CaptureNone
parseCaptureOutput (Just "stdout")   = Right CaptureStdout
parseCaptureOutput (Just "stderr")   = Right CaptureStderr
parseCaptureOutput (Just "both")     = Right CaptureBoth
parseCaptureOutput (Just "combined") = Right CaptureBothCombined
parseCaptureOutput (Just other)      =
  Left ("capture_output must be one of none, stdout, stderr, both, combined (got \""
        <> other <> "\")")

data CaptureRole = RoleOut | RoleErr | RoleCombined
  deriving stock (Eq, Show)

captureBaseName :: CaptureRole -> Text -> Text
captureBaseName role token =
  case role of
    RoleOut      -> "out-"    <> token <> ".log"
    RoleErr      -> "err-"    <> token <> ".log"
    RoleCombined -> "output-" <> token <> ".log"

data CaptureSpec = CaptureSpec
  { csCapture :: !CaptureOutput
  , csStdin   :: !(Maybe Text)
  , csToken   :: !(Maybe Text)
  }
  deriving stock (Eq, Show)

noCapture :: CaptureSpec
noCapture = CaptureSpec CaptureNone Nothing Nothing

resolveToken :: CaptureSpec -> IO Text
resolveToken cs = maybe (generateToken 4) pure (csToken cs)

data CaptureResult = CaptureResult
  { crMode :: !CaptureOutput
  , crOut  :: !(Maybe (Text, Integer))
  , crErr  :: !(Maybe (Text, Integer))
  }
  deriving stock (Eq, Show)

emptyCaptureResult :: CaptureResult
emptyCaptureResult = CaptureResult CaptureNone Nothing Nothing

data ExecOutput = ExecOutput
  { eoInline  :: !Text
  , eoCapture :: !CaptureResult
  , eoCode    :: !Int
  }
  deriving stock (Eq, Show)

relativizeCapturePath :: FilePath -> FilePath -> Text
relativizeCapturePath root absPath =
  let rootDirs = splitDirectories (dropTrailingPathSeparator root)
      absDirs  = splitDirectories absPath
  in case stripRoot rootDirs absDirs of
       Just []       -> ""
       Just segs     -> T.pack (foldr joinSeg "" segs)
       Nothing       -> T.pack absPath
  where
    joinSeg seg ""  = seg
    joinSeg seg acc = seg <> "/" <> acc
    stripRoot [] rest      = Just rest
    stripRoot _  []        = Nothing
    stripRoot (r : rs) (a : as)
      | r == a    = stripRoot rs as
      | otherwise = Nothing

renderCapture :: CaptureResult -> Text -> Text -> Int -> Text
renderCapture cr inlineOut inlineErr code =
  let parts = filter (not . T.null . T.strip)
                [ slot "stdout" (crOut cr) inlineOut
                , if combined then "" else slot "stderr" (crErr cr) inlineErr
                ]
      body = T.intercalate "\n" parts
      exitLine = "[exit code: " <> T.pack (show code) <> "]"
  in if null parts then exitLine else body <> "\n" <> exitLine
  where
    combined = crMode cr == CaptureBothCombined
    slot name mCaptured inline = case mCaptured of
      Just (path, bytes) ->
        "[" <> (if combined then "output" else name) <> " \x2192 " <> path
             <> ", " <> T.pack (show bytes) <> " bytes]"
      Nothing -> inline
