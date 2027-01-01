{-# LANGUAGE OverloadedStrings #-}
-- | The cron program runner (design D5): the gate, the fork and the
-- completion of a program schedule's run.
--
-- Moved out of 'Seal.Command.Serve' into its own IO module so the whole path
-- can be driven in a test with a fake program runner and a fake \"open a
-- session\" callback. 'Serve.hs' keeps only the wiring (build the record,
-- pass it in).
--
-- This is the only caller of 'uioProgramRun' (pinned by a source assertion in
-- 'Seal.Tools.Exec.HardenedBuildSpec').
module Seal.Cron.Runner
  ( RunnerDeps (..)
  , startProgram
  ) where

import Control.Concurrent (forkIO)
import Control.Exception (SomeException, try)
import Data.Set (Set)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time (UTCTime, getCurrentTime)
import System.Directory (doesDirectoryExist, doesFileExist)

import Seal.Core.Types (SessionId, sessionIdText)
import Seal.Cron.Program
  ( ProgramExit (..), ProgramOutcome (..), isAllowedProgram, pathInside
  , programFailureText, renderOutputPrefix, renderSessionPrompt
  , splitProgramArgs )
import Seal.Cron.Types
  ( CronJob (..), CronJobId, CronProgram (..), CronRun (..), CronRunStatus (..)
  , CronTask (..) )
import Seal.Tools.Args (mkBinName)
import Seal.Tools.Exec.UntrustedIO (ProgramSpec (..))

-- | Everything the runner needs from the outside world, as a seam: the
-- operator's allow-list, the two home directories, the PATH, the time limit,
-- the program executor, the run-row writer, the broadcast, the session
-- opener and the auto-disable hook. The runner holds no 'CronStore' of its
-- own, which is why 'rdOnFailed' exists.
data RunnerDeps = RunnerDeps
  { rdAllowed     :: !(Set FilePath)
    -- ^ The allow-list, canonicalized once at boot (design D2).
  , rdHome        :: !FilePath
    -- ^ The user's home: for @~\/@ expansion and the default working
    -- directory.
  , rdSealHome    :: !FilePath
    -- ^ The refusal root: nothing inside @~\/.seal/@ may run or be a working
    -- directory (design D2).
  , rdPathEnv     :: ![FilePath]
    -- ^ The PATH to search for a bare program name.
  , rdLimitSecs   :: !Int
    -- ^ From 'Seal.Tools.Timeout.ToolTimeoutConfig'.
  , rdResolve     :: !(FilePath -> IO (Maybe FilePath))
    -- ^ Canonicalize, when the path exists. The caller still requires
    -- 'doesDirectoryExist' for a working directory and 'doesFileExist' for a
    -- program, so a directory is never run and a missing path is refused.
  , rdRun         :: !(ProgramSpec -> IO (Either Text ProgramOutcome))
    -- ^ The local executor ('uioProgramRun'), returning a run failure as
    -- 'Left'.
  , rdWriteRun    :: !(CronJobId -> (CronRun -> CronRun) -> IO ())
    -- ^ @csUpdateRun@: apply a transformation to the job's run rows.
  , rdAnnounce    :: !(IO ())
    -- ^ @broadcastChanged broker ChangedSchedules@: so an open page re-reads
    -- the detail and @Last output@ refreshes.
  , rdOpenSession :: !(CronJob -> Text -> IO (Either Text SessionId))
    -- ^ Today's session start + 'handleSend'.
  , rdOnFailed    :: UTCTime -> CronRun -> IO ()
    -- ^ Wired to 'checkAutoDisable' (its notify callback is today a no-op).
  }

-- | Start a program schedule's run (design D5 steps 1-6).
--
-- Synchronous, before any fork: every refusal is a 'Left', so nothing can be
-- half-started — the delegate has one channel and a refusal becomes a failed
-- run with that text. 'Right ()' means the gate passed and the completion is
-- forked; the row is left @Running@ by the scheduler's @fireNow@.
startProgram :: RunnerDeps -> CronJob -> UTCTime -> IO (Either Text ())
startProgram deps job startedAt = case cjTask job of
  CtMessage _ -> pure (Left "not a program schedule")
  CtProgram prog -> do
    -- 1. The working directory first: a "./…" program is joined to it.
    eWorkdir <- resolveWorkdir deps (cpWorkdir prog)
    case eWorkdir of
      Left e -> pure (Left e)
      Right workdir -> do
        -- 2. The program path (design D2's resolution).
        eProgram <- resolveProgram deps workdir (cpProgram prog)
        case eProgram of
          Left e -> pure (Left e)
          Right canonProgram
            -- 3. Nothing inside the Seal home, ever.
            | pathInside (rdSealHome deps) canonProgram ->
                pure (Left ("not allowed: " <> cpProgram prog))
            -- 4. The operator's allow-list.
            | not (isAllowedProgram (rdAllowed deps) canonProgram) ->
                pure (Left ("not allowed: " <> cpProgram prog))
            | otherwise -> case mkBinName (T.pack canonProgram) of
                Left e -> pure (Left e)
                Right bin -> case splitProgramArgs (cpArgs prog) of
                  Left e -> pure (Left e)
                  Right argv -> do
                    -- 6. Gate passed: fork the completion, report started.
                    let spec = ProgramSpec
                          { psProgram = bin
                          , psArgs = argv
                          , psWorkdir = workdir
                          , psLimit = rdLimitSecs deps
                          }
                    _ <- forkIO (completeProgram deps job prog spec startedAt)
                    pure (Right ())

-- | Completion of a run that started (design D5). Runs on the forked thread.
--
-- Every completion write goes through the guarded transformation
-- @\r -> if crStartedAt r == startedAt then <change> else r@ and then
-- announces, so an open page re-reads the detail. Deliberately NOT
-- terminal-guarded: this is the authoritative write for its own start time,
-- and must be able to correct a row another fire wrongly terminalized.
completeProgram
  :: RunnerDeps -> CronJob -> CronProgram -> ProgramSpec -> UTCTime -> IO ()
completeProgram deps job prog spec startedAt = do
  -- Catch every exception, not only IOException: this runs on a forked
  -- thread, and an exception escaping it would leave the row Running until
  -- the 6 h stale window instead of failing the run it belongs to.
  eOutcome <- try (rdRun deps spec) :: IO (Either SomeException (Either Text ProgramOutcome))
  endedAt <- getCurrentTime
  let jid = cjId job
  case eOutcome of
    Left exn -> failRun jid endedAt (T.pack (show exn)) id
    Right (Left e) -> failRun jid endedAt e id
    Right (Right o) -> do
      let (kept, _cut) = renderOutputPrefix (poStdout o) (poStdoutChars o)
          outFields r = r { crOutput = Just kept, crOutputChars = Just (poStdoutChars o) }
      case poExit o of
        PeTimedOut _ -> failRun jid endedAt (programFailureText (poExit o)) outFields
        PeExited n | n /= 0 -> failRun jid endedAt (programFailureText (poExit o)) outFields
        _ -> do
          -- Exit 0: a session opens only when the box is ticked AND the
          -- program printed something (the kept prefix is non-blank).
          if cpMessageAfter prog && printedSomething kept
            then do
              let prompt = renderSessionPrompt kept (poStdoutChars o) (cpMessage prog)
              eSid <- rdOpenSession deps job prompt
              case eSid of
                Right sid -> do
                  -- The row stays Running with the session id stamped; the
                  -- existing turn-complete handler ends it, so a failed
                  -- session makes the run Failed.
                  writeRun deps jid startedAt $ \r -> outFields r
                    { crSessionId = sessionIdText sid, crStatus = CrRunning }
                  rdAnnounce deps
                Left e -> failRun jid endedAt e outFields
            else do
              writeRun deps jid startedAt $ \r -> outFields r
                { crStatus = CrCompleted, crEndedAt = Just endedAt, crError = Nothing }
              rdAnnounce deps
  where
    -- A failure; @outFields@ carries the program's output when it ran and is
    -- @id@ when it never did. The row's start time is @startedAt@; @endedAt@
    -- is when the completion actually happened.
    failRun jid ended err outFields = do
      writeRun deps jid startedAt $ \r -> (outFields r)
        { crStatus = CrFailed, crEndedAt = Just ended, crError = Just err }
      -- Every CrFailed write is followed by the auto-disable check.
      rdOnFailed deps ended CronRun
        { crJobId = jid, crSessionId = "", crStartedAt = startedAt
        , crEndedAt = Just ended, crStatus = CrFailed, crError = Just err
        , crOutput = Nothing, crOutputChars = Nothing }
      rdAnnounce deps

-- | Was anything actually printed? The kept prefix has already had leading
-- whitespace dropped by the drain, so a blank prefix means nothing was said —
-- whatever @output_chars@ says (design D8's rule, applied to the session).
printedSomething :: Text -> Bool
printedSomething kept = not (T.null (T.strip kept))

-- | The guarded completion write: only the row for this start time changes.
writeRun :: RunnerDeps -> CronJobId -> UTCTime -> (CronRun -> CronRun) -> IO ()
writeRun deps jid startedAt f =
  rdWriteRun deps jid (\r -> if crStartedAt r == startedAt then f r else r)

-- ---------------------------------------------------------------------------
-- Resolution (IO)
-- ---------------------------------------------------------------------------

-- | Step 1: the working directory. @Nothing@ is the home directory; @~\/…@ is
-- expanded; the result is canonicalized and must be an existing directory
-- and not inside the Seal home.
resolveWorkdir :: RunnerDeps -> Maybe Text -> IO (Either Text FilePath)
resolveWorkdir deps mWorkdir = do
  let raw = case mWorkdir of
        Nothing -> Just (rdHome deps)
        Just w | T.null (T.strip w) -> Just (rdHome deps)
               | otherwise -> Just (T.unpack (expandHome deps w))
  case raw of
    Nothing -> pure (Left "no working directory")
    Just dir -> do
      eCanon <- rdResolve deps dir
      isDir <- maybe (pure False) doesDirectoryExist eCanon
      case eCanon of
        Just canon | isDir ->
          if pathInside (rdSealHome deps) canon
            then pure (Left ("working directory not allowed: " <> T.pack dir))
            else pure (Right canon)
        _ -> pure (Left ("working directory not found: " <> T.pack dir))

-- | Step 2: the program path. @~/…@ is expanded; a path with a slash that is
-- not absolute is joined to the working directory; a bare name is searched in
-- the PATH (first hit that exists); the result is canonicalized and must be an
-- existing file (a directory is not a program).
resolveProgram :: RunnerDeps -> FilePath -> Text -> IO (Either Text FilePath)
resolveProgram deps workdir progText =
  firstExisting (candidatePaths deps workdir (T.unpack progText))
  where
    firstExisting [] = pure (Left ("not found: " <> progText))
    firstExisting (c : cs) = do
      eCanon <- rdResolve deps c
      isFile <- maybe (pure False) doesFileExist eCanon
      case eCanon of
        Just canon | isFile -> pure (Right canon)
        _ -> firstExisting cs

-- | Where a program's text points, before canonicalization: one candidate for
-- a path, one per PATH entry for a bare name.
candidatePaths :: RunnerDeps -> FilePath -> FilePath -> [FilePath]
candidatePaths deps workdir p
  | "~/" `T.isPrefixOf` T.pack p = [T.unpack (expandHome deps (T.pack p))]
  | isAbsolute p = [p]
  | '/' `elem` p = [workdir ++ "/" ++ p]
  | otherwise = [d ++ "/" ++ p | d <- rdPathEnv deps]
  where
    isAbsolute ('/' : _) = True
    isAbsolute _ = False

-- | @~/x@ becomes @<home>/x@. A bare @~@ is the home directory itself.
expandHome :: RunnerDeps -> Text -> Text
expandHome deps t
  | t == "~" = T.pack (rdHome deps)
  | "~/" `T.isPrefixOf` t = T.pack (rdHome deps) <> T.drop 1 t
  | otherwise = t
