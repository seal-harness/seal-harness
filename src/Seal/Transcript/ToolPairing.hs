{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE PatternSynonyms #-}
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

unfinishedToolText :: Text
unfinishedToolText = "The turn ended before this tool finished."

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
