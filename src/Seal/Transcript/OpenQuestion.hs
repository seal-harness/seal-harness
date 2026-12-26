{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Whether a conversation stands at a question the agent asked the person.
--
-- An @ASK_HUMAN@ call's result is recorded only once it is answered, so a
-- conversation whose newest message is the agent's call still waits for the
-- answer. That is so after a restart too, when the gateway's own list of
-- open questions is gone.
module Seal.Transcript.OpenQuestion
  ( waitsForAnswer
  , sessionsWaitingForAnswer
  ) where

import Control.Exception (SomeException, catch)
import Control.Monad (filterM)
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory)
import System.FilePath ((</>))

import Seal.Core.Types (OpName (..))
import Seal.Providers.Class (ContentBlock (..), Message, pattern Message, Role (..))
import Seal.Transcript.ConvIndex (convLineCount, ensureIndex, readConvLines)

-- | Whether the newest message (the last one) is the agent asking.
waitsForAnswer :: [Message] -> Bool
waitsForAnswer msgs = case reverse msgs of
  (Message Assistant blocks : _) -> any asks blocks
  _ -> False
  where
    asks (CbToolUse _ (OpName name) _) = name == "ASK_HUMAN"
    asks _ = False

-- | The sessions under @root@ that wait for an answer, by directory name.
-- Only each conversation's last line is decoded. A session that cannot be
-- read is left out; it must not hide the others.
sessionsWaitingForAnswer :: FilePath -> IO (Set Text)
sessionsWaitingForAnswer root = do
  rootExists <- doesDirectoryExist root
  if not rootExists
    then pure Set.empty
    else do
      names <- listDirectory root
      Set.fromList . map T.pack <$> filterM (waits . (root </>)) names
  where
    waits dir = readsAsWaiting dir `catch` \(_ :: SomeException) -> pure False
    readsAsWaiting dir = do
      let conv = dir </> "conversation.jsonl"
          idx = dir </> "conversation.idx"
      exists <- doesFileExist conv
      if not exists
        then pure False
        else do
          _ <- ensureIndex conv idx
          n <- convLineCount idx
          if n <= 0
            then pure False
            else either (const False) waitsForAnswer <$> readConvLines conv idx (n - 1) n
