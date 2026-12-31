{-# LANGUAGE OverloadedStrings #-}
-- | Pure helpers for a schedule that runs a program (design D1/D2/D3/D5).
--
-- Nothing here touches the filesystem or the environment: resolution
-- (@~\/@ expansion, PATH search, @canonicalizePath@) is IO and lives in
-- 'Seal.Cron.Runner'. These are the rules that can be tested as values.
module Seal.Cron.Program
  ( splitProgramArgs
  , isAllowedProgram
  , pathInside
  , renderOutputPrefix
  , renderSessionPrompt
  , programFailureText
  , programPathShape
  , ProgramExit (..)
  , ProgramOutcome (..)
  ) where

import Data.List (isPrefixOf)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import Data.Text qualified as T
import System.FilePath (splitDirectories)

import Seal.Tools.Args (BinArg, mkBinArg)

-- ---------------------------------------------------------------------------
-- The outcome types (pure data, no executor import)
-- ---------------------------------------------------------------------------

-- | How a program run ended: a normal exit with its status, or the time limit
-- being reached (in which case it was stopped and given that many seconds).
data ProgramExit
  = PeExited  !Int
  | PeTimedOut !Int
  deriving stock (Eq, Show)

-- | What a program run produced: the exit, the kept prefix of what it printed
-- and how many code points it printed in all.
data ProgramOutcome = ProgramOutcome
  { poExit        :: !ProgramExit
  , poStdout      :: !Text
  , poStdoutChars :: !Int
  } deriving stock (Eq, Show)

-- ---------------------------------------------------------------------------
-- Arguments
-- ---------------------------------------------------------------------------

-- | Split the stored argument text into argv words.
--
-- Splits on runs of whitespace and nothing else: there is no quoting, no
-- variable expansion and no interpretation of any kind, so @a;b@, @&&@,
-- @$HOME@, @*@ and quotes each reach the program as a single word exactly as
-- typed. Every word goes through 'mkBinArg', so a NUL is refused rather than
-- truncating the argv entry.
splitProgramArgs :: Text -> Either Text [BinArg]
splitProgramArgs t = traverse mkBinArg (T.words t)

-- ---------------------------------------------------------------------------
-- The operator allow-list and path containment
-- ---------------------------------------------------------------------------

-- | Membership in the operator's allow-list. Both sides are canonical
-- absolute paths — the runner canonicalizes the candidate and the entries are
-- canonicalized once at boot — so this is a plain membership test and PATH
-- order cannot change what is allowed.
isAllowedProgram :: Set FilePath -> FilePath -> Bool
isAllowedProgram allowed candidate = Set.member candidate allowed

-- | Segment-wise containment on already-canonical paths: is the candidate the
-- root itself or something under it?
--
-- Deliberately lexical and deliberately not normalising: @..@ is the caller's
-- problem (it canonicalizes first), so a path that merely spells a way into
-- the root — @~\/x\/..\/.seal\/keys@ — is not treated as inside it here. The
-- containment check on the resolved path is what closes that door.
pathInside :: FilePath -> FilePath -> Bool
pathInside root candidate = splitDirectories root `isPrefixOf` splitDirectories candidate

-- ---------------------------------------------------------------------------
-- Output and the session prompt
-- ---------------------------------------------------------------------------

-- | Keep at most 4,000 code points of what a program printed, and say whether
-- anything was cut. The second argument is the total number of code points
-- printed in all, which is what tells a prefix from the whole output.
renderOutputPrefix :: Text -> Int -> (Text, Bool)
renderOutputPrefix printed total = (kept, total > T.length kept)
  where
    kept = T.take 4000 printed

-- | The message a session is started with when @Message the agent after the
-- run@ is ticked: the lead-in, the kept output, the cut-off line when the
-- output was cut, and the written message when there is one.
--
-- The lead-in is mechanical, not cosmetic: a prompt starting with @/@ is
-- routed to the slash-command path, which never starts a turn, so a program
-- whose output begins with @/@ would produce a prompt that can never complete.
-- The lead-in makes the composed prompt unable to start with @/@ whatever the
-- program printed.
--
-- The cut-off line ends @… cut off (12,340 characters in all)@ — the same
-- sentence the page shows — so a session is never handed a prefix as though it
-- were the whole output.
renderSessionPrompt :: Text -> Int -> Text -> Text
renderSessionPrompt printed total message =
  T.intercalate "\n" $ ["The scheduled program printed:", "", printed]
    ++ cutLine ++ messageLine
  where
    cutLine = [ "… cut off (" <> groupThousands total <> " characters in all)"
              | total > T.length printed ]
    messageLine = [ "\n" <> message | not (T.null message) ]

-- | @12340@ → @12,340@ (the thousands grouping the page and the prompt show).
groupThousands :: Int -> Text
groupThousands n
  | n < 0 = "-" <> groupThousands (negate n)
  | otherwise = T.intercalate "," (reverse (map (T.pack . reverse) (chunks (reverse (show n)))))
  where
    chunks [] = []
    chunks s = let (a, b) = splitAt 3 s in a : chunks b

-- ---------------------------------------------------------------------------
-- Failure text and the program's shape
-- ---------------------------------------------------------------------------

-- | The reason a run failed, in the requirements' own words.
programFailureText :: ProgramExit -> Text
programFailureText (PeExited n)  = "exited with status " <> T.pack (show n)
programFailureText (PeTimedOut n) = "stopped after " <> T.pack (show n) <> " seconds"

-- | The write-time shape rule for a program: a bare name, an absolute path, a
-- @~\/…@ path, or a @.\/…@ path (which the runner joins to the working
-- directory); 1-255 characters, no NUL and no newline.
--
-- Shape only: whether the program may actually run is the fire-time allow-list
-- check (canonical, in the runner).
programPathShape :: Text -> Either Text ()
programPathShape p
  | T.null p = Left "program must be 1-255 characters"
  | T.length p > 255 = Left "program must be 1-255 characters"
  | T.any (\c -> c == '\0' || c == '\n') p =
      Left "program must not contain a NUL or a newline"
  | otherwise =
      if isBareName p || isAbsPath p || isHomePath p || isDotPath p
        then Right ()
        else Left "Use a name, an absolute path, or one starting with ~/."
  where
    isBareName s = not (T.any (== '/') s)
    isAbsPath s = "/" `T.isPrefixOf` s
    isHomePath s = "~/" `T.isPrefixOf` s
    isDotPath s = "./" `T.isPrefixOf` s
