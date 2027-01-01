{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
{-# LANGUAGE RankNTypes #-}
{-# OPTIONS_GHC -Wno-partial-fields #-}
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
  { orParts :: [ToolResultPart]
  , orIsError :: Bool
  , orRecorded :: Value
  , orTail :: !Text
  } deriving stock (Eq)

pattern OpResult :: [ToolResultPart] -> Bool -> Value -> OpResult
pattern OpResult ps e r <- MkOpResult ps e r _
  where
    OpResult ps e r = MkOpResult ps e r ""

{-# COMPLETE OpResult #-}

mkOpResult :: [ToolResultPart] -> Bool -> Value -> Text -> OpResult
mkOpResult = MkOpResult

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

newtype BackendExec = BackendExec { runLocal :: forall a. IO a -> App a }

localBackend :: BackendExec
localBackend = BackendExec liftIO

data Opcode
  = TrustedOpcode
      { toName       :: OpName
      , toTrust      :: TrustLevel
      , toDesc       :: Text
      , toInSchema   :: Value
      , toOutSchema  :: Value
      , toAuthorize  :: Value -> Either Text ()
      , toBlocking   :: Bool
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

opName :: Opcode -> OpName
opName (TrustedOpcode n _ _ _ _ _ _ _) = n
opName (UntrustedOpcode n _ _ _ _ _) = n

opTrust :: Opcode -> TrustLevel
opTrust (TrustedOpcode _ tl _ _ _ _ _ _) = tl
opTrust (UntrustedOpcode {})  = Untrusted

opDesc :: Opcode -> Text
opDesc (TrustedOpcode _ _ d _ _ _ _ _) = d
opDesc (UntrustedOpcode _ d _ _ _ _) = d

opInSchema :: Opcode -> Value
opInSchema (TrustedOpcode _ _ _ s _ _ _ _) = s
opInSchema (UntrustedOpcode _ _ s _ _ _) = s

opOutSchema :: Opcode -> Value
opOutSchema (TrustedOpcode _ _ _ _ s _ _ _) = s
opOutSchema (UntrustedOpcode _ _ _ s _ _) = s

opAuthorize :: Opcode -> Value -> Either Text ()
opAuthorize (TrustedOpcode _ _ _ _ _ a _ _) = a
opAuthorize (UntrustedOpcode _ _ _ _ a _) = a

opBlocking :: Opcode -> Bool
opBlocking (TrustedOpcode _ _ _ _ _ _ b _) = b
opBlocking (UntrustedOpcode {}) = False

opRun :: Opcode -> BackendExec -> Value -> App OpResult
opRun (TrustedOpcode _ _ _ _ _ _ _ r) = r
opRun UntrustedOpcode {} =
  error "opRun: UntrustedOpcode has no toRun; use the dispatcher's uoRun path"

withAuthorize :: Opcode -> (Value -> Either Text ()) -> Opcode
withAuthorize (TrustedOpcode n tl d is os _ b r) f =
  TrustedOpcode n tl d is os f b r
withAuthorize (UntrustedOpcode n d is os _ r) f =
  UntrustedOpcode n d is os f r