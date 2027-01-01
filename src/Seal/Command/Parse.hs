{-# LANGUAGE OverloadedStrings #-}
module Seal.Command.Parse
  ( tokenize
  , ParseOutcome(..)
  , parseSlash
  ) where

import Data.Char (isSpace)
import Data.Maybe (isJust)
import Data.Text (Text)
import Data.Text qualified as T
import Options.Applicative
  ( ParserResult(..)
  , defaultPrefs
  , execParserPure
  , renderFailure
  )

import Seal.Command.Spec
  ( CommandAction
  , CommandName(..)
  , Registry
  , csParserInfo
  , lookupSpec
  )

data TokSt
  = Outside
  | InWord  [Char]
  | InQuote [Char]

tokenize :: Text -> Either Text [Text]
tokenize input = go Outside (T.unpack input) []
  where
    flushWord :: [Char] -> [Text] -> [Text]
    flushWord cs acc = T.pack (reverse cs) : acc

    finish :: TokSt -> [Text] -> Either Text [Text]
    finish Outside     acc = Right (reverse acc)
    finish (InWord cs) acc = Right (reverse (flushWord cs acc))
    finish (InQuote _) _   = Left "unterminated double-quote"

    go :: TokSt -> [Char] -> [Text] -> Either Text [Text]
    go st          []     acc = finish st acc
    go Outside     (c:cs) acc
      | c == '"'             = go (InQuote []) cs acc
      | isSpace c            = go Outside cs acc
      | otherwise            = go (InWord [c]) cs acc
    go (InWord ws) (c:cs) acc
      | c == '"'             = go (InQuote ws) cs acc
      | isSpace c            = go Outside cs (flushWord ws acc)
      | otherwise            = go (InWord (c:ws)) cs acc
    go (InQuote ws) (c:cs) acc
      | c == '"'             = go (InWord ws) cs acc
      | otherwise            = go (InQuote (c:ws)) cs acc

data ParseOutcome
  = ParsedAction CommandAction
  | ParseHelp    (Maybe CommandName)
  | ParseFailure Text

-- | Parse a full slash-command line; input MUST begin with @\/@.
--
-- Routing rules (in order):
--   1. head word == "help" (case-insensitive)     -> 'ParseHelp'
--   2. "--help"/"-h" is the command's SOLE argument -> 'ParseHelp' (Just head):
--      top-level help for the command itself.
--   3. head word found in registry                 -> 'execParserPure' -> 'ParsedAction'
--      or 'ParseFailure'. A help flag that follows a subcommand token (e.g.
--      @provider add -h@) falls through to here: 'execParserPure' handles
--      @--help@/@-h@ natively at every level (the command parsers use
--      'hsubparser', which gives each subcommand its own help), so the
--      subcommand's help is rendered — as 'ParseFailure' text, which the caller
--      echoes identically to any other help. Rule 2 is deliberately narrow so
--      it never swallows a subcommand-scoped help flag.
--   4. head word not in registry                   -> 'ParseFailure'
--
-- 'CompletionInvoked' from 'execParserPure' is reserved for future
-- shell-completion integration (seal --bash-completion-*); the TUI
-- never triggers it, so it maps to @ParseFailure ""@ (empty, not shown).
parseSlash :: Registry -> Text -> ParseOutcome
parseSlash registry fullLine =
  let line = T.drop 1 fullLine
  in case tokenize line of
    Left err     -> ParseFailure ("parse error: " <> err)
    Right []     -> ParseFailure "empty command"
    Right (h:rest) ->
      let headName = CommandName h
          isHelp   = T.toCaseFold h == "help"
          isTopLevelHelp = rest == ["--help"] || rest == ["-h"]
      in if isHelp
         then ParseHelp (case rest of
                []    -> Nothing
                (n:_) -> Just (CommandName n))
         else if isTopLevelHelp
              then ParseHelp (Just headName)
              else if T.toCaseFold h == "call" && isJust (lookupSpec registry headName)
                   then parseCallRaw registry h line
                   else case lookupSpec registry headName of
                     Nothing   -> ParseFailure ("unknown command: " <> h)
                     Just spec ->
                       let args  = map T.unpack rest
                           prefs = defaultPrefs
                       in case execParserPure prefs (csParserInfo spec) args of
                         Success act         -> ParsedAction act
                         Failure f           ->
                           let (msg, _) = renderFailure f (T.unpack h)
                           in ParseFailure (T.pack msg)
                         CompletionInvoked _ -> ParseFailure ""

parseCallRaw :: Registry -> Text -> Text -> ParseOutcome
parseCallRaw registry h line =
  let afterCall = T.dropWhile (== ' ') (T.drop (T.length h) line)
      (opText, jsonRest) = T.break isSpace afterCall
      jsonRest' = T.dropWhile isSpace jsonRest
      mSpec = lookupSpec registry (CommandName h)
      args = case T.null jsonRest' of
               True  -> [T.unpack opText]
               False -> [T.unpack opText, T.unpack jsonRest']
  in case mSpec of
       Nothing   -> ParseFailure ("unknown command: " <> h)
       Just spec ->
         case execParserPure defaultPrefs (csParserInfo spec) args of
           Success act         -> ParsedAction act
           Failure f           ->
             let (msg, _) = renderFailure f (T.unpack h)
             in ParseFailure (T.pack msg)
           CompletionInvoked _ -> ParseFailure ""
