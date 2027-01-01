{-# LANGUAGE OverloadedStrings #-}
module Seal.Harness.Tmux
  ( TmuxIdent (..)
  , mkTmuxIdent
  , tmuxIdentText
  , validateTmuxIdent
  , sendKeysNamedArgs
  , sendEnterNamedArgs
  , pasteBufferNamedArgs
  , captureNamedArgs
  , killWindowNamedArgs
  , renameWindowNamedArgs
  , newWindowNamedArgs
  , setWindowMarkerArgs
  , clearWindowMarkerArgs
  , setRemainOnExitArgs
  , TmuxRunner (..)
  , mkRealTmuxRunner
  , startTmuxSessionStatus
  , addHarnessWindowNamed
  , sendToWindowNamed
  , captureWindowNamed
  , stopHarnessWindowNamed
  , readMarkers
  , setWindowMarker
  ) where

import Control.Exception (IOException, try)
import Data.ByteString qualified as BS
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Exit (ExitCode (..))
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess, withCreateProcess )

import Seal.Handles.Harness (HarnessError (..))
import Seal.Harness.Id (HarnessId, harnessIdToText)

newtype TmuxIdent = TmuxIdent Text
  deriving stock (Eq, Show)

tmuxIdentChars :: Set Char
tmuxIdentChars = Set.fromList
  $ ['A'..'Z'] <> ['a'..'z'] <> ['0'..'9'] <> "_.%-"

mkTmuxIdent :: Text -> Either Text TmuxIdent
mkTmuxIdent t = case validateTmuxIdent t of
  Left err -> Left err
  Right _  -> Right (TmuxIdent t)

validateTmuxIdent :: Text -> Either Text ()
validateTmuxIdent t
  | T.null t              = Left "tmux ident is empty"
  | T.head t == '-'       = Left "tmux ident must not start with '-' (option injection)"
  | T.any (== ':') t      = Left "tmux ident must not contain ':' (tmux separator)"
  | not (T.all validChar t) = Left "tmux ident has invalid characters"
  | otherwise             = Right ()
  where
    validChar c = c `Set.member` tmuxIdentChars

tmuxIdentText :: TmuxIdent -> Text
tmuxIdentText (TmuxIdent t) = t

sendKeysNamedArgs :: TmuxIdent -> Text -> [String]
sendKeysNamedArgs target text =
  [ "send-keys", "-t", T.unpack (tmuxIdentText target), "-l", "--", T.unpack text ]

sendEnterNamedArgs :: TmuxIdent -> [String]
sendEnterNamedArgs target =
  [ "send-keys", "-t", T.unpack (tmuxIdentText target), "Enter" ]

pasteBufferNamedArgs :: TmuxIdent -> Text -> [String]
pasteBufferNamedArgs target _bufName =
  [ "paste-buffer", "-t", T.unpack (tmuxIdentText target), "-d", "seal-paste" ]

captureNamedArgs :: TmuxIdent -> [String]
captureNamedArgs target =
  [ "capture-pane", "-t", T.unpack (tmuxIdentText target), "-p" ]

killWindowNamedArgs :: TmuxIdent -> [String]
killWindowNamedArgs target =
  [ "kill-window", "-t", T.unpack (tmuxIdentText target) ]

renameWindowNamedArgs :: TmuxIdent -> TmuxIdent -> [String]
renameWindowNamedArgs target newName =
  [ "rename-window", "-t", T.unpack (tmuxIdentText target), T.unpack (tmuxIdentText newName) ]

newWindowNamedArgs :: TmuxIdent -> TmuxIdent -> [String]
newWindowNamedArgs target name =
  [ "new-window", "-t", T.unpack (tmuxIdentText target), "-n", T.unpack (tmuxIdentText name) ]

setWindowMarkerArgs :: TmuxIdent -> Text -> Text -> [String]
setWindowMarkerArgs target marker value =
  [ "set-option", "-t", T.unpack (tmuxIdentText target)
  , T.unpack ("@" <> marker), T.unpack value ]

clearWindowMarkerArgs :: TmuxIdent -> Text -> [String]
clearWindowMarkerArgs target marker =
  [ "set-option", "-t", T.unpack (tmuxIdentText target), "-u", T.unpack ("@" <> marker) ]

setRemainOnExitArgs :: TmuxIdent -> [String]
setRemainOnExitArgs target =
  [ "set-option", "-t", T.unpack (tmuxIdentText target), "remain-on-exit", "on" ]

newtype TmuxRunner = TmuxRunner { runTmux :: [String] -> IO (Either HarnessError Text) }

mkRealTmuxRunner :: IO TmuxRunner
mkRealTmuxRunner = do
  ok <- probeTmux
  pure (TmuxRunner (if ok then runReal else const (pure (Left HeTmuxMissing))))
  where
    runReal args = do
      res <- try @IOException (readTmuxNoInput args)
      case res of
        Right (ExitSuccess, out, _err) -> pure (Right (TE.decodeUtf8Lenient out))
        Right (ExitFailure 127, _, _) -> pure (Left HeTmuxMissing)
        Right (ExitFailure n, _, err) -> pure (Left (HeCaptureFailed ("tmux exited " <> T.pack (show n) <> ": " <> TE.decodeUtf8Lenient err)))
        Left _e                        -> pure (Left HeTmuxMissing)

readTmuxNoInput :: [String] -> IO (ExitCode, BS.ByteString, BS.ByteString)
readTmuxNoInput args =
  withCreateProcess
    ( (proc "tmux" args)
        { std_in = NoStream, std_out = CreatePipe, std_err = CreatePipe }
    ) $ \_ mOut mErr ph -> do
      (hOut, hErr) <- case (mOut, mErr) of
        (Just a, Just b) -> pure (a, b)
        _ -> error "readTmuxNoInput: pipe creation failed (unreachable)"
      out <- BS.hGetContents hOut
      err <- BS.hGetContents hErr
      ec  <- waitForProcess ph
      let !_ = BS.length out
          !_ = BS.length err
      pure (ec, out, err)

probeTmux :: IO Bool
probeTmux = do
  r <- try @IOException (readTmuxNoInput ["--version"])
  case r of
    Right (ExitSuccess, _, _) -> pure True
    _                         -> pure False

runVoid :: TmuxRunner -> [String] -> IO (Either HarnessError ())
runVoid runner args = either Left (const (Right ())) <$> runTmux runner args

startTmuxSessionStatus :: TmuxRunner -> TmuxIdent -> IO (Either HarnessError ())
startTmuxSessionStatus runner session =
  runVoid runner ["new-session", "-d", "-s", T.unpack (tmuxIdentText session)]

addHarnessWindowNamed
  :: TmuxRunner -> TmuxIdent -> TmuxIdent -> HarnessId -> IO (Either HarnessError ())
addHarnessWindowNamed runner session name hid = do
  r1 <- runVoid runner (newWindowNamedArgs session name)
  case r1 of
    Left e -> pure (Left e)
    Right _ -> runVoid runner (setWindowMarkerArgs name "seal_id" (harnessIdToText hid))

sendToWindowNamed :: TmuxRunner -> TmuxIdent -> Text -> IO (Either HarnessError ())
sendToWindowNamed runner target text =
  runVoid runner (sendKeysNamedArgs target text)

captureWindowNamed :: TmuxRunner -> TmuxIdent -> IO (Either HarnessError [Text])
captureWindowNamed runner target = do
  r <- runTmux runner (captureNamedArgs target)
  pure $ case r of
    Left e  -> Left e
    Right t -> Right (filter (not . T.null) (T.lines (T.strip t)))

stopHarnessWindowNamed :: TmuxRunner -> TmuxIdent -> IO (Either HarnessError ())
stopHarnessWindowNamed runner target =
  runVoid runner (killWindowNamedArgs target)

readMarkers :: TmuxRunner -> TmuxIdent -> IO (Either HarnessError (Map Text Text))
readMarkers runner target = do
  r <- runTmux runner ["show-options", "-t", T.unpack (tmuxIdentText target)]
  pure $ case r of
    Left e  -> Left e
    Right t -> Right (parseMarkers t)

parseMarkers :: Text -> Map Text Text
parseMarkers = Map.fromList . mapMaybe parseLine . T.lines
  where
    parseLine ln =
      case T.words ln of
        [k, v] -> case T.uncons k of
          Just ('@', rest) -> Just (rest, unquote v)
          _                -> Nothing
        _ -> Nothing
    unquote v = fromMaybe v (T.stripSuffix "\"" (fromMaybe v (T.stripPrefix "\"" v)))

setWindowMarker :: TmuxRunner -> TmuxIdent -> Text -> Text -> IO (Either HarnessError ())
setWindowMarker runner target marker value =
  runVoid runner (setWindowMarkerArgs target marker value)

fromMaybe :: a -> Maybe a -> a
fromMaybe d Nothing  = d
fromMaybe _ (Just x) = x

mapMaybe :: (a -> Maybe b) -> [a] -> [b]
mapMaybe _ []     = []
mapMaybe f (x:xs) = case f x of
  Just y  -> y : mapMaybe f xs
  Nothing -> mapMaybe f xs