{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE RankNTypes #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
-- | The ISA as data: an 'Opcode' is a GADT-style sum keyed by trust level.
-- A 'TrustedOpcode' carries 'toRun' (no untrusted capability); an
-- 'UntrustedOpcode' carries 'uoRun' (which threads an 'UntrustedIO' — the
-- unified capability handle for all side-effecting IO an untrusted opcode
-- can perform). This split makes the capability-scoping guarantee
-- type-level (spec §4 line 129, §8): a Trusted opcode that shells out
-- literally cannot be constructed — it has no 'UntrustedIO' in scope. The
-- compile-fail fixture ('Seal.Tools.Exec.CapabilityScopingFail') asserts
-- this.
--
-- Trusted opcodes use 'BackendExec' for their own non-untrusted IO (e.g.
-- memory/skill file writes under @config/@); Untrusted opcodes use
-- 'UntrustedIO' for ALL their side-effecting IO (files, commands, process
-- management, search). The 'UntrustedIO' is the single seam — backend
-- (local vs remote SSH) is selected once at wiring time; the opcode never
-- sees the backend, only the capability.
module Seal.ISA.Opcode
  ( OpResult (orParts, orIsError, orRecorded, orTail, OpResult)
  , mkOpResult
  , trailingExitTail
  , execOpResult
  , Opcode (..)
  , BackendExec (..)
  , localBackend
  , opName
  , opTrust
  , opDesc
  , opInSchema
  , opOutSchema
  , opAuthorize
  , opBlocking
  , opRun
  , withAuthorize
  ) where

import Control.Monad.IO.Class (liftIO)
import Data.Aeson (Value)
import Data.Text (Text)
import Data.Text qualified as T

import Seal.Core.Types
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Types.App
import Seal.Tools.Exec.Types (exitCodeAt, exitCodeNote, insertExitNote, toolFailureCode)
import Seal.Tools.Exec.UIO (UIO)

data OpResult = MkOpResult
  { orParts :: [ToolResultPart]  -- ^ what the model sees (may include secret values)
  , orIsError :: Bool
  , orRecorded :: Value          -- ^ what the transcript records (secret-free)
  , orTail :: !Text              -- ^ appended after the transformed body, never cut
  } deriving stock (Eq)

-- | Three-argument view of 'OpResult' with an empty 'orTail', so existing
-- constructions and matches keep working unchanged.
pattern OpResult :: [ToolResultPart] -> Bool -> Value -> OpResult
pattern OpResult ps e r <- MkOpResult ps e r _
  where
    OpResult ps e r = MkOpResult ps e r ""

{-# COMPLETE OpResult #-}

-- | Build an OpResult with an explicit tail.
mkOpResult :: [ToolResultPart] -> Bool -> Value -> Text -> OpResult
mkOpResult = MkOpResult

-- | The 'OpResult' for a command that ran: the verdict comes from
-- 'toolFailureCode', not from "any non-zero code". The first argument names
-- the command that set the exit status, so a benign code can be explained to
-- the model ('exitCodeNote').
--
-- A command that exited 1 (or 2, or 42) did what it was asked and told us
-- something — @grep@ with no matches, @diff@ with differences, a test suite
-- that reports failures. That is the model's to read, not a failed call. Only
-- 126/127 — the shell saying it never got as far as running anything — make
-- the *tool* the thing that failed ('toolFailureCode').
--
-- The annotation stays in the text (both in the parts and in the tail, which
-- the loop de-duplicates) so the model can still see the code.
execOpResult :: Text -> [ToolResultPart] -> Value -> Text -> OpResult
execOpResult cmdName parts recorded out =
  let code = exitCodeAt out
      failed = maybe False toolFailureCode code
      note = case code of
        Nothing -> Nothing
        Just n -> exitCodeNote cmdName n
      parts' = case (note, parts) of
        (Just noteText, [TrpText body]) -> [TrpText (insertExitNote noteText body)]
        _ -> parts
  in mkOpResult parts' failed recorded (trailingExitTail out)

-- | The trailing @[exit code: N]@ annotation (including its separating
-- newline when there is a body), or empty when the text has none.
trailingExitTail :: Text -> Text
trailingExitTail t
  | T.null t = ""
  | otherwise =
      let (prefix, suffix) = T.breakOnEnd "\n" t
          line = T.stripEnd suffix
      in if "[exit code: " `T.isPrefixOf` line && "]" `T.isSuffixOf` line
           then if T.null prefix then t else "\n" <> suffix
           else ""

-- | Manual Show that never renders 'orParts': those slots may hold secret values
-- (e.g. vault credentials returned by SECRET_MANAGE) that must not appear in logs.
instance Show OpResult where
  show r = "OpResult {orParts = <" <> show (length (orParts r)) <> " part(s) redacted>, orIsError = "
             <> show (orIsError r) <> ", orRecorded = " <> show (orRecorded r) <> "}"

-- | The execution seam. Untrusted opcodes funnel their IO through 'runLocal';
-- Phase 4 introduces a remote-SSH 'BackendExec' with the same shape.
newtype BackendExec = BackendExec { runLocal :: forall a. IO a -> App a }

localBackend :: BackendExec
localBackend = BackendExec liftIO

-- | The opcode sum. 'TrustedOpcode' covers both 'Trusted' and 'Audited'
-- (Audited is treated as Trusted by the dispatcher — record async, then
-- run; the 'toTrust' field carries the distinction for 'opTrust').
-- 'UntrustedOpcode' is always 'Untrusted' and carries the 'UntrustedIO'
-- its 'uoRun' threads. The field-name prefixes (@to@ / @uo@) keep the two
-- constructors' record namespaces disjoint (Haskell requires this when
-- constructors share a type but have different fields).
--
-- The 'toBlocking' flag on 'TrustedOpcode' marks opcodes that block on
-- human input (ASK_HUMAN). The dispatcher skips the timeout/abort/retry
-- race for blocking opcodes — the timeout is designed for subprocess
-- execution, not human prompts. A human can take arbitrarily long to
-- answer, and the 'AskReplyStore' has its own cancel mechanism
-- ('cancelAsk'/'cancelSessionAsks'). Always 'False' for 'UntrustedOpcode'
-- (untrusted opcodes never block on human input — the confirmation gate
-- is in the agent loop, not the opcode).
data Opcode
  = TrustedOpcode
      { toName       :: OpName
      , toTrust      :: TrustLevel       -- ^ 'Trusted' or 'Audited'
      , toDesc       :: Text
      , toInSchema   :: Value
      , toOutSchema  :: Value
      , toAuthorize  :: Value -> Either Text ()
      , toBlocking   :: Bool            -- ^ blocks on human input (ASK_HUMAN); skips the timeout/abort/retry race
      , toRun        :: BackendExec -> Value -> App OpResult
      }
  | UntrustedOpcode
      { uoName       :: OpName
      , uoDesc       :: Text
      , uoInSchema   :: Value
      , uoOutSchema  :: Value
      , uoAuthorize  :: Value -> Either Text ()
      , uoRun        :: Value -> UIO OpResult
      }

-- | Accessor: the opcode's name (works for both constructors).
opName :: Opcode -> OpName
opName (TrustedOpcode n _ _ _ _ _ _ _) = n
opName (UntrustedOpcode n _ _ _ _ _) = n

-- | Accessor: the trust level. 'UntrustedOpcode' is always 'Untrusted'.
opTrust :: Opcode -> TrustLevel
opTrust (TrustedOpcode _ tl _ _ _ _ _ _) = tl
opTrust (UntrustedOpcode {})  = Untrusted

-- | Accessor: the description (for tool definitions).
opDesc :: Opcode -> Text
opDesc (TrustedOpcode _ _ d _ _ _ _ _) = d
opDesc (UntrustedOpcode _ d _ _ _ _) = d

-- | Accessor: the input JSON schema.
opInSchema :: Opcode -> Value
opInSchema (TrustedOpcode _ _ _ s _ _ _ _) = s
opInSchema (UntrustedOpcode _ _ s _ _ _) = s

-- | Accessor: the output JSON schema.
opOutSchema :: Opcode -> Value
opOutSchema (TrustedOpcode _ _ _ _ s _ _ _) = s
opOutSchema (UntrustedOpcode _ _ _ s _ _) = s

-- | Accessor: the authorization gate.
opAuthorize :: Opcode -> Value -> Either Text ()
opAuthorize (TrustedOpcode _ _ _ _ _ a _ _) = a
opAuthorize (UntrustedOpcode _ _ _ _ a _) = a

-- | Accessor: whether this opcode blocks on human input (skips the
-- timeout/abort/retry race in the dispatcher). Always 'False' for
-- 'UntrustedOpcode'.
opBlocking :: Opcode -> Bool
opBlocking (TrustedOpcode _ _ _ _ _ _ b _) = b
opBlocking (UntrustedOpcode {}) = False

-- | Accessor: the run action for a TRUSTED opcode. Calling this on an
-- 'UntrustedOpcode' is an error (use the dispatcher, which pattern-matches
-- the GADT and calls 'uoRun' for untrusted). Provided so legacy call
-- sites that read 'opRun' on a known-trusted opcode keep working.
opRun :: Opcode -> BackendExec -> Value -> App OpResult
opRun (TrustedOpcode _ _ _ _ _ _ _ r) = r
opRun UntrustedOpcode {} =
  error "opRun: UntrustedOpcode has no toRun; use the dispatcher's uoRun path"

-- | Helper for the one record-update site (DispatchSpec): replace the
-- authorize function on an opcode (GADTs forbid record-update on a sum
-- whose fields differ per constructor).
withAuthorize :: Opcode -> (Value -> Either Text ()) -> Opcode
withAuthorize (TrustedOpcode n tl d is os _ b r) f =
  TrustedOpcode n tl d is os f b r
withAuthorize (UntrustedOpcode n d is os _ r) f =
  UntrustedOpcode n d is os f r