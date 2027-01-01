{-# LANGUAGE OverloadedStrings #-}
module Seal.Memory.EngramBackend
  ( engramEmbeddingBackend
  , resolveEmbeddingBackend
  ) where

import Data.Aeson (FromJSON (..), decode, withObject, (.:))
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Foldable (for_)
import Data.Maybe (mapMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import System.Directory (doesFileExist)
import System.Exit (ExitCode (..))
import System.FilePath ((</>))
import System.IO (hClose)
import System.Process
  ( CreateProcess (..), StdStream (..), proc, waitForProcess
  , withCreateProcess )

import Seal.Config.File (EmbeddingConfig (..))
import Seal.Memory.Embedding

engramEmbeddingBackend :: Text -> FilePath -> EmbeddingBackend
engramEmbeddingBackend binaryPath indexPath = EmbeddingBackend
  { ebIndex = \filePath content -> do
      BS.writeFile filePath (TE.encodeUtf8 content)
      _ <- runEngram binaryPath indexPath ["add", filePath, "--no-progress"]
      pure ()
  , ebUnindex = \filePath -> do
      _ <- runEngram binaryPath indexPath ["remove", filePath]
      pure ()
  , ebSearch = \query limit -> do
      let limitStr = show limit
          queryStr = T.unpack query
      result <- runEngram binaryPath indexPath
        ["search", queryStr, "--limit", limitStr, "--json"]
      case result of
        Left _ -> pure []
        Right output -> pure (parseEngramResults output)
  , ebBackendName = "engram"
  }

runEngram :: Text -> FilePath -> [String] -> IO (Either Text BS.ByteString)
runEngram binaryPath indexPath args = do
  let binStr = T.unpack binaryPath
      fullArgs = args <> ["--index", indexPath]
      cp = (proc binStr fullArgs)
        { std_in = CreatePipe, std_out = CreatePipe, std_err = CreatePipe }
  withCreateProcess cp $ \mIn mOut mErr ph -> do
    for_ mIn hClose
    out <- maybe (pure BS.empty) BS.hGetContents mOut
    _err <- maybe (pure BS.empty) BS.hGetContents mErr
    ec <- waitForProcess ph
    let !_ = BS.length out
    case ec of
      ExitSuccess -> pure (Right out)
      ExitFailure _ -> pure (Left ("engram command failed: " <> T.pack (unwords (binStr : fullArgs))))

data EngramResult = EngramResult
  { erPath     :: Text
  , erSnippet  :: Text
  , erDistance :: Double
  }

instance FromJSON EngramResult where
  parseJSON = withObject "EngramResult" $ \o ->
    EngramResult
      <$> o .: "path"
      <*> o .: "snippet"
      <*> o .: "distance"

parseEngramResults :: BS.ByteString -> [SearchResult]
parseEngramResults output =
  case decode (BL.fromStrict output) :: Maybe [EngramResult] of
    Just results -> mapMaybe toSearchResult results
    Nothing      -> []
  where
    toSearchResult er =
      Just SearchResult
        { srPath = erPath er
        , srContent = erSnippet er
        , srScore = 1.0 - erDistance er
        }

resolveEmbeddingBackend
  :: Maybe EmbeddingConfig
  -> FilePath
  -> IO EmbeddingBackend
resolveEmbeddingBackend mCfg sealHome =
  case mCfg of
    Nothing -> pure nullEmbeddingBackend
    Just cfg -> case ecBackend cfg of
      Just b | b == "engram" -> do
        let binPath = maybe "~/.local/bin/engram" T.unpack (ecBinaryPath cfg)
            indexPath = maybe (sealHome </> "memory" </> "engram.db")
                             T.unpack (ecIndexPath cfg)
        exists <- doesFileExist binPath
        if exists
          then pure (engramEmbeddingBackend (T.pack binPath) indexPath)
          else pure nullEmbeddingBackend
      _ -> pure nullEmbeddingBackend