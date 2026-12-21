{-# LANGUAGE OverloadedStrings #-}
-- | Per-session tool-output log files on the harness machine.
module Seal.Tools.OutputLog
  ( OutputLogDir (..)
  , CallLog (..)
  , OutputSink (..)
  , allocateCallLog
  , callLogName
  , referenceLine
  , loggedOpcode
  , isLogFileName
  ) where

import Control.Exception (IOException, catch, try)
import Data.Aeson (Value, withObject, (.:))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString qualified as BS
import Data.Char (isDigit)
import Data.IORef (modifyIORef', newIORef, readIORef)
import Data.Text (Text)
import Data.Text qualified as T
import System.Directory (createDirectoryIfMissing, listDirectory)
import System.FilePath ((</>))
import System.IO (hClose)
import System.IO.Error (isAlreadyExistsError)
import System.Posix.Files (getSymbolicLinkStatus, isDirectory, setFileMode)
import System.Posix.IO (OpenFileFlags (creat, exclusive, nofollow), OpenMode (..), defaultFileFlags, fdToHandle, openFd)

import Seal.Core.Types (OpName (..))

newtype OutputLogDir = OutputLogDir FilePath
  deriving stock (Eq, Show)

data CallLog = CallLog
  { clName   :: !Text
  , clPath   :: !FilePath
  , clWrite  :: BS.ByteString -> IO ()
  , clFinish :: IO Integer
  }

newtype OutputSink = OutputSink { sinkWrite :: BS.ByteString -> IO () }

allocateCallLog :: OutputLogDir -> IO (Either Text CallLog)
allocateCallLog (OutputLogDir dir) = do
  eDir <- try @IOException $ do
    createDirectoryIfMissing True dir
    setFileMode dir 0o700
    st <- getSymbolicLinkStatus dir
    pure (isDirectory st)
  case eDir of
    Left ioErr -> pure (Left ("could not create tool-output directory: " <> T.pack (show ioErr)))
    Right False -> pure (Left ("tool-output path is not a directory: " <> T.pack dir))
    Right True -> go 8
  where
    go :: Int -> IO (Either Text CallLog)
    go 0 = pure (Left "could not allocate a tool-output log file after 8 attempts")
    go attempts = do
      eNext <- nextNumber dir
      case eNext of
        Left err -> pure (Left err)
        Right n -> do
          let name = callLogName n
              path = dir </> T.unpack name
              flags = defaultFileFlags { exclusive = True, nofollow = True, creat = Just 0o600 }
          eOpen <- try @IOException $ do
            fd <- openFd path WriteOnly flags
            fdToHandle fd
          case eOpen of
            Left ioErr
              | isAlreadyExistsError ioErr -> go (attempts - 1)
              | otherwise ->
                  pure (Left ("could not create tool-output log file: " <> T.pack (show ioErr)))
            Right h -> Right <$> mkCallLog name path h

    nextNumber d = do
      eNames <- try @IOException (listDirectory d)
      case eNames of
        Left ioErr -> pure (Left ("could not list tool-output directory: " <> T.pack (show ioErr)))
        Right names ->
          let ns = [ n | name <- names, Just n <- [parseLogNumber (T.pack name)] ]
          in pure (Right (maximum (0 : ns) + 1))

    mkCallLog name path h = do
      countRef <- newIORef (0 :: Integer)
      pure CallLog
        { clName = name
        , clPath = path
        , clWrite = \bs -> do
            BS.hPut h bs
            modifyIORef' countRef (+ fromIntegral (BS.length bs))
        , clFinish = do
            hClose h `catch` \(_ :: IOException) -> pure ()
            readIORef countRef
        }

parseLogNumber :: Text -> Maybe Int
parseLogNumber t
  | isLogFileName t =
      let digits = T.unpack (T.take 6 t)
      in if all isDigit digits then Just (read digits) else Nothing
  | otherwise = Nothing

isLogFileName :: Text -> Bool
isLogFileName t =
  T.length t == 10
  && T.all isDigit (T.take 6 t)
  && T.drop 6 t == ".log"

callLogName :: Int -> Text
callLogName n = T.justifyRight 6 '0' (T.pack (show n)) <> ".log"

referenceLine :: Text -> Integer -> Text
referenceLine name bytes =
  "[output \x2192 " <> name <> ", " <> T.pack (show bytes) <> " bytes]"

loggedOpcode :: OpName -> Value -> Bool
loggedOpcode (OpName nm) input
  | nm `elem` ["SECRET_MANAGE", "ASK_HUMAN", "SHOW_HUMAN"] = False
  | nm == "SKILL_LOAD" = False
  | nm == "SKILL_MANAGE" && parseAction input == Just ("load" :: Text) = False
  | otherwise = True
  where
    parseAction = parseMaybe (withObject "input" (.: "action"))
