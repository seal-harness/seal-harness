module Seal.AppMain
  ( appMain
  , reorderGlobalArgs
  , withDefaultArgs
  , raisedOpenFileLimits
  ) where

import Control.Exception (IOException, catch)
import Control.Monad.IO.Class (liftIO)
import Control.Lens (view)
import System.Environment (getArgs, withArgs)
import qualified Configuration.Utils as CUtils
import System.Exit (exitWith)
import System.Posix.Resource
  ( ResourceLimits (..), Resource (ResourceOpenFiles)
  , getResourceLimit, setResourceLimit )

import Seal.Logging.Logger (withSealLogger, logIO)
import Seal.Logging.Global (setGlobalLogger)
import Seal.Types.Config
import Seal.Types.Command
import Seal.Types.Env
import Seal.Types.App
import qualified Seal.Tui
import qualified Seal.Command.AccessControl
import qualified Seal.Command.Analyze
import qualified Seal.Command.Serve
import qualified Seal.Gateway.OpenApi

import Data.ByteString.Lazy qualified as BL
import Data.Text qualified as T
import Katip (Severity (..), ls)
import System.IO (stdout)

programInfo :: CUtils.ProgramInfo Config
programInfo = CUtils.programInfo "seal — secure AI agent execution around the SealOp ISA"
  pConfig defaultConfig

dispatch :: Config -> IO ()
dispatch cfg =
  withSealLogger (view config_logLevel cfg) (Just "seal.log") $ \logger -> do
    setGlobalLogger logger
    limits <- getResourceLimit ResourceOpenFiles
    logIO logger DebugS
      (ls (T.pack ("open-file limit: " <> show limits)))
    env <- mkEnv logger cfg
    runApp env $ case _config_command cfg of
      CommandNoOp   -> pure ()
      CommandTui autonomy -> liftIO (Seal.Tui.runTui autonomy logger)
      CommandServe autonomy mStaticDir noEnrollToken -> liftIO (Seal.Command.Serve.runServeMain autonomy mStaticDir noEnrollToken logger)
      CommandAccessControl action -> do
        code <- liftIO (Seal.Command.AccessControl.runAccessControl action)
        liftIO (exitWith code)
      CommandGenOpenApi -> liftIO (BL.hPutStr stdout Seal.Gateway.OpenApi.encodeOpenApi)
      CommandAnalyze opts -> do
        code <- liftIO (Seal.Command.Analyze.runAnalyze opts)
        liftIO (exitWith code)

withDefaultArgs :: [String] -> [String]
withDefaultArgs [] = ["--help"]
withDefaultArgs as = as

raisedOpenFileLimits :: ResourceLimits -> Maybe ResourceLimits
raisedOpenFileLimits limits
  | softLimit limits == hardLimit limits = Nothing
  | otherwise = Just limits { softLimit = hardLimit limits }

raiseFdLimit :: IO ()
raiseFdLimit = do
  limits <- getResourceLimit ResourceOpenFiles
  case raisedOpenFileLimits limits of
    Nothing -> pure ()
    Just raised ->
      setResourceLimit ResourceOpenFiles raised
        `catch` \(_ :: IOException) -> pure ()

appMain :: IO ()
appMain = do
  raiseFdLimit
  args <- getArgs
  withArgs (withDefaultArgs (reorderGlobalArgs args)) (CUtils.runWithConfiguration programInfo dispatch)

reorderGlobalArgs :: [String] -> [String]
reorderGlobalArgs args =
  case break isSubcommand args of
    (_, []) -> args
    (pre, cmd : post) -> pre ++ hoistGlobals post ++ [cmd] ++ stripGlobals post
  where
    subcommands = ["serve", "tui", "access-control", "gen-openapi", "analyze"]
    isSubcommand s = s `elem` subcommands

    globalOpts = ["--log-level"]
    isGlobalOpt s = s `elem` globalOpts

    hoistGlobals = go []
      where
        go acc [] = reverse acc
        go acc (f : v : rest) | isGlobalOpt f = go (v : f : acc) rest
        go acc (_ : rest) = go acc rest

    stripGlobals = go
      where
        go [] = []
        go (f : _v : rest) | isGlobalOpt f = go rest
        go (x : rest) = x : go rest
