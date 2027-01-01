{-# LANGUAGE OverloadedStrings #-}
-- | The shared logger handle for Seal Harness. Wraps a katip 'LogEnv' and
-- provides 'IO'-level logging functions ('logIO') so that channel, transport,
-- and gateway code (which runs in 'IO', not 'App') can emit structured katip
-- logs without a monad transformer stack.
--
-- The logger is built once at startup via 'withSealLogger' (a bracket that
-- closes the scribe on exit) and threaded through the shared dependency
-- records ('ChannelDeps', 'SendDeps') and 'Env' ('envLogger'). Turn code
-- refines the logger via 'withChannelContext' to attach 'ChannelContext'
-- (channel kind, conversation id hash, session id) so every 'logIO' call
-- within a turn automatically carries the metadata — context-free logging
-- is never the easy path within a turn.
--
-- 'logIO' is best-effort: if the scribe write throws (e.g. closed handle,
-- I/O error), the error is silently swallowed. The logger must never crash
-- the caller, especially inside 'withExceptionLogging' where a logger crash
-- would defeat the exception handler. Newlines in the 'LogStr' are escaped
-- to @\\n@ / @\\r@ before emission (log-injection defense).
module Seal.Logging.Logger
  ( SealLogger (..)
  , withSealLogger
  , newSealLoggerWithScribe
  , closeSealLogger
  , testSealLogger
  , logIO
  , withChannelContext
  , escapeNewlines
  ) where

import Control.Exception (catch, try, SomeException, bracket)
import Control.Monad (void)
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import System.IO (stderr, hPutStrLn, openFile, hSetBuffering, BufferMode (..), Handle, IOMode (..))

import Katip
  ( Severity (..), LogEnv, LogContexts, Namespace, Scribe (..)
  , LogStr, unLogStr, permitItem, mkHandleScribeWithFormatter, bracketFormat
  , registerScribe, defaultScribeSettings, initLogEnv
  , closeScribes, textToSeverity, runKatipContextT
  , liftPayload
  )
import qualified Katip as K
import Katip.Monadic (logFM)

data SealLogger = SealLogger
  { slLogEnv    :: LogEnv
  , slContext   :: LogContexts
  , slNamespace :: Namespace
  }

withSealLogger :: Text -> Maybe FilePath -> (SealLogger -> IO a) -> IO a
withSealLogger logLevel mLogFile = bracket makeLogEnv' closeLogEnv'
  where
    makeLogEnv' = do
      let sev = fromMaybe InfoS (textToSeverity logLevel)
      scribe <- mkHandleScribeWithFormatter bracketFormat
        K.ColorIfTerminal stderr (permitItem sev) K.V2
      le0 <- initLogEnv "seal-harness" "production"
      le1 <- registerScribe "stderr" scribe defaultScribeSettings le0
      le2 <- case mLogFile of
        Nothing -> pure le1
        Just path -> do
          eHandle <- try (openFile path AppendMode) :: IO (Either SomeException Handle)
          case eHandle of
            Left e -> do
              hPutStrLn stderr ("Warning: could not open log file " <> path <> ": " <> show e)
              pure le1
            Right h -> do
              hSetBuffering h LineBuffering
              fileScribe <- mkHandleScribeWithFormatter bracketFormat
                (K.ColorLog False) h (permitItem sev) K.V2
              registerScribe "file" fileScribe defaultScribeSettings le1
      pure SealLogger
        { slLogEnv = le2
        , slContext = mempty
        , slNamespace = "seal-harness"
        }
    closeLogEnv' logger = void (closeScribes (slLogEnv logger))

newSealLoggerWithScribe :: Scribe -> Severity -> IO SealLogger
newSealLoggerWithScribe scribe _sev = do
  le <- registerScribe "capture" scribe defaultScribeSettings
    =<< initLogEnv "seal-harness" "test"
  pure SealLogger
    { slLogEnv = le
    , slContext = mempty
    , slNamespace = "seal-harness"
    }

closeSealLogger :: SealLogger -> IO ()
closeSealLogger logger = void (closeScribes (slLogEnv logger))

testSealLogger :: IO SealLogger
testSealLogger = do
  let noopScribe = Scribe
        { liPush = \_ -> pure ()
        , scribePermitItem = permitItem DebugS
        , scribeFinalizer = pure ()
        }
  newSealLoggerWithScribe noopScribe DebugS

-- | Emit a log line from 'IO'. Uses the logger's 'LogEnv' + context +
-- namespace. Newlines in the 'LogStr' are escaped to @\\n@ / @\\r@ before
-- emission (log-injection defense). If the scribe write throws, the error
-- is silently swallowed (best-effort logging — the logger must never crash
-- the caller).
logIO :: SealLogger -> Severity -> LogStr -> IO ()
logIO logger sev msg =
  runKatipContextT (slLogEnv logger) (slContext logger)
    (slNamespace logger) (logFM sev (escapeNewlines msg))
  `catch` \(_ :: SomeException) -> pure ()

withChannelContext :: K.LogItem a => SealLogger -> a -> SealLogger
withChannelContext logger item =
  logger { slContext = slContext logger <> liftPayload item }

escapeNewlines :: LogStr -> LogStr
escapeNewlines = K.ls . escapeText . T.pack . show . unLogStr
  where
    escapeText :: Text -> Text
    escapeText = T.replace "\n" "\\n" . T.replace "\r" "\\r"
