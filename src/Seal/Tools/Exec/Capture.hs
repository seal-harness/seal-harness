{-# LANGUAGE OverloadedStrings #-}
-- | Pure vocabulary for BIN_EXEC output capture: which streams are captured,
-- the generated capture-file names, the workdir-relative path we report, and
-- the reply renderer.
--
-- __Why this module is pure.__ Everything here is a pure function of its
-- arguments, so the reply strings the requirements freeze are asserted with
-- exact equality and no process, filesystem or clock. IO — opening the file,
-- generating the token, running the command — belongs to the executors
-- ("Seal.Tools.Exec.UntrustedIO"), which call into this module. Keeping the
-- split means a renderer regression cannot hide behind a mock.
--
-- __Nothing here trusts its input path.__ 'relativizeCapturePath' returns a
-- path unchanged rather than inventing a relative one it cannot verify, because
-- the string it produces is what the model passes to @FILE_READ@ next.
module Seal.Tools.Exec.Capture
  ( -- * Capture mode
    CaptureOutput (..)
  , captureOutputWire
  , parseCaptureOutput
    -- * Capture role and the generated name
  , CaptureRole (..)
  , captureBaseName
    -- * What the opcode asks for, and what the executor reports
  , CaptureSpec (..)
  , noCapture
  , resolveToken
  , CaptureResult (..)
  , emptyCaptureResult
  , ExecOutput (..)
    -- * Rendering
  , relativizeCapturePath
  , renderCapture
  ) where

import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (dropTrailingPathSeparator, splitDirectories)

import Seal.Security.Crypto (generateToken)

-- ---------------------------------------------------------------------------
-- Capture mode
-- ---------------------------------------------------------------------------

-- | Which streams go to a file instead of the reply. The five constructors
-- correspond one-to-one with the @capture_output@ enum the model sees, so an
-- unknown wire value is a refusal rather than a silent default.
data CaptureOutput
  = CaptureNone
  | CaptureStdout
  | CaptureStderr
  | CaptureBoth
  | CaptureBothCombined
  deriving stock (Eq, Show)

-- | The wire form of a 'CaptureOutput' — the value the schema enumerates.
captureOutputWire :: CaptureOutput -> Text
captureOutputWire = \case
  CaptureNone         -> "none"
  CaptureStdout       -> "stdout"
  CaptureStderr       -> "stderr"
  CaptureBoth         -> "both"
  CaptureBothCombined -> "combined"

-- | Parse the @capture_output@ argument.
--
-- Absent means 'CaptureNone' (today's behaviour). An unknown value is a
-- 'Left' naming the legal set and the offending value: requirement 9 says it
-- is refused, never coerced to @none@, because a silent coercion would make a
-- typo look like a deliberate choice to capture nothing.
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

-- ---------------------------------------------------------------------------
-- The generated name
-- ---------------------------------------------------------------------------

-- | The role a capture file plays, which fixes its filename prefix. Combined
-- output is its own role because it is one file holding both streams, and its
-- name says @output@ rather than either stream's name.
data CaptureRole = RoleOut | RoleErr | RoleCombined
  deriving stock (Eq, Show)

-- | The basename of a capture file: @out-\<token\>.log@, @err-\<token\>.log@
-- or @output-\<token\>.log@.
--
-- The pair (out, err) shares one token, so an stdout/stderr pair visibly
-- belongs together in a directory listing. The scheme is fixed by the
-- requirements (\"role prefix, one shared token"), so it lives in one function
-- rather than being assembled at each call site.
captureBaseName :: CaptureRole -> Text -> Text
captureBaseName role token =
  case role of
    RoleOut      -> "out-"    <> token <> ".log"
    RoleErr      -> "err-"    <> token <> ".log"
    RoleCombined -> "output-" <> token <> ".log"

-- ---------------------------------------------------------------------------
-- What the opcode asks for, and what the executor reports
-- ---------------------------------------------------------------------------

-- | What the opcode asks the executor to do.
--
-- 'csToken' is the token seam: 'Nothing' means the executor generates one with
-- 'generateToken'; @Just t@ supplies a deterministic token so a test can pin
-- the exact generated name (needed to test a name collision). It is a plain
-- field rather than an @IO Text@ action so the record keeps its 'Eq' and 'Show'
-- instances — @IO a@ has neither.
data CaptureSpec = CaptureSpec
  { csCapture :: !CaptureOutput
  , csStdin   :: !(Maybe Text)
    -- ^ workdir-relative or absolute path whose bytes become stdin
  , csToken   :: !(Maybe Text)
  }
  deriving stock (Eq, Show)

-- | Today's behaviour: no capture, no stdin redirection, a generated token.
noCapture :: CaptureSpec
noCapture = CaptureSpec CaptureNone Nothing Nothing

-- | The token this call uses: the injected one, or a fresh 4-byte hex token
-- (8 characters, matching the frozen examples such as @3f9a2b1c@).
resolveToken :: CaptureSpec -> IO Text
resolveToken cs = maybe (generateToken 4) pure (csToken cs)

-- | What the executor reports back. 'Nothing' for a stream that was not
-- captured; @Just (workdirRelativePath, sizeInBytes)@ for one that was.
--
-- 'crMode' echoes the request so the renderer never has to infer the combined
-- case by comparing the two sizes — two separate files that happen to be the
-- same size would then render as one line.
data CaptureResult = CaptureResult
  { crMode :: !CaptureOutput
  , crOut  :: !(Maybe (Text, Integer))
  , crErr  :: !(Maybe (Text, Integer))
  }
  deriving stock (Eq, Show)

-- | Nothing captured.
emptyCaptureResult :: CaptureResult
emptyCaptureResult = CaptureResult CaptureNone Nothing Nothing

-- | What the exec methods return. A call may capture one stream and return the
-- other inline, so both halves are needed; 'eoInline' is the executor's final
-- text and 'eoCode' rides along because the reply must state the exit code on
-- a capturing call even when it is 0.
data ExecOutput = ExecOutput
  { eoInline  :: !Text
  , eoCapture :: !CaptureResult
  , eoCode    :: !Int
  }
  deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Workdir-relative paths
-- ---------------------------------------------------------------------------

-- | Render an absolute capture path as workdir-relative, for the reply.
--
-- The frozen reply shows @tmp/out-….log@, and on the remote arm the absolute
-- path belongs to another machine, so the executor relativizes before
-- reporting.
--
-- __The fallback is deliberate.__ When the path is not under the root — a
-- symlinked workdir such as @/var@ vs @/private/var@ — the absolute path is
-- returned unchanged. Fabricating a relative path here would be worse than
-- useless: the model's next @FILE_READ@ would resolve it to the wrong file.
--
-- The comparison is on whole path segments, so @/wsx@ is not treated as under
-- @/ws@.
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

-- ---------------------------------------------------------------------------
-- The reply renderer
-- ---------------------------------------------------------------------------

-- | Render the reply for a capturing call.
--
-- Each capture line __replaces the slot of the stream it stands in for__,
-- inside 'formatExitResult''s shape (stdout slot, then stderr slot, then the
-- exit code). That rule — not "capture lines first" — is what reproduces all
-- five examples in the frozen requirements: when stdout is captured and stderr
-- fails inline, the capture line precedes the diagnostic, because that is the
-- order of the slots.
--
-- Combined mode renders exactly one line, labelled @output@: the two streams
-- share one file and therefore one size.
--
-- An empty (but captured) stream renders @0 bytes@, which distinguishes "the
-- command wrote nothing" from "that stream was not captured".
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
