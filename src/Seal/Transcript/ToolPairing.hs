{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
-- | Closing tool calls that never got a result, in the request sent to the
-- provider.
--
-- A turn that ends while one of its tool calls is still running (the
-- gateway is restarted while a question waits for its answer, or the
-- dispatch throws) leaves the assistant's tool use in @conversation.jsonl@
-- with no tool result after it. OpenAI-compatible endpoints and Anthropic
-- refuse a request with such a call (HTTP 400), so without a repair every
-- later turn of the session fails.
--
-- 'closeOpenToolCalls' is applied to the outgoing request only: the
-- transcript stays append-only and unchanged, and the result it adds says
-- truthfully that the tool never finished.
module Seal.Transcript.ToolPairing
  ( closeOpenToolCalls
  , unfinishedToolText
  ) where

import Data.List (nub)
import Data.Set qualified as Set
import Data.Text (Text)

import Seal.Core.Types (ToolCallId)
import Seal.Providers.Class
  ( ContentBlock (..), Message (..), Role (..), pattern Message, ToolResultPart (..) )

-- | The error result given to a tool call that never finished.
unfinishedToolText :: Text
unfinishedToolText = "The turn ended before this tool finished."

-- | Give every tool use without a result an error result, in the user
-- message right after its assistant message (inserting one when the next
-- message is not a user message). Results come before the user's other
-- blocks, as providers expect. A conversation whose tool uses are all
-- answered is returned unchanged, and the function is idempotent.
closeOpenToolCalls :: [Message] -> [Message]
closeOpenToolCalls = \case
  [] -> []
  (m : rest)
    | msgRole m == Assistant, ids@(_ : _) <- toolUseIds m -> case rest of
        (n : rest') | msgRole n == User ->
          let answered = Set.fromList [ i | CbToolResult i _ _ <- msgContent n ]
              missing = filter (`Set.notMember` answered) ids
              blocks = msgContent n
              n' | null missing = n
                 | otherwise = n { msgContent =
                     [ b | b@CbToolResult{} <- blocks ]
                       <> map unfinished missing
                       <> [ b | b <- blocks, not (isResult b) ] }
          in m : n' : closeOpenToolCalls rest'
        _ -> m : Message User (map unfinished ids) : closeOpenToolCalls rest
    | otherwise -> m : closeOpenToolCalls rest
  where
    toolUseIds msg = nub [ i | CbToolUse i _ _ <- msgContent msg ]
    isResult = \case
      CbToolResult{} -> True
      _ -> False

unfinished :: ToolCallId -> ContentBlock
unfinished i = CbToolResult i [TrpText unfinishedToolText] True
