module Seal.Util.StrictIO
  ( readFileStrict
  , readFileTextStrict
  , streamFirstMatch
  , streamDecodeLines
  , streamDecodeAfter
  , decodeFileStrict
  ) where

import Conduit ( await, runConduitRes, sinkLazy, sourceFile, (.|) )
import Data.Aeson (FromJSON, decode)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.Text (Text)
import Data.Text.Encoding qualified as TE

readFileStrict :: FilePath -> IO BL.ByteString
readFileStrict path = runConduitRes (sourceFile path .| sinkLazy)

readFileTextStrict :: FilePath -> IO Text
readFileTextStrict path = TE.decodeUtf8 . BL.toStrict <$> readFileStrict path

streamFirstMatch :: (ByteString -> Maybe a) -> FilePath -> IO (Maybe a)
streamFirstMatch test path = runConduitRes
  (sourceFile path .| lineLoop BS.empty)
  where
    lineLoop acc = do
      mChunk <- await
      case mChunk of
        Nothing -> processRemaining acc
        Just chunk -> do
          let combined = acc <> chunk
          case BS.elemIndex 10 combined of
            Nothing -> lineLoop combined
            Just idx ->
              let line = BS.take idx combined
                  rest = BS.drop (idx + 1) combined
              in case test line of
                Just a  -> pure (Just a)
                Nothing -> lineLoop rest

    processRemaining bs
      | BS.null bs = pure Nothing
      | otherwise = case BS.elemIndex 10 bs of
          Nothing -> case test bs of
            Just a  -> pure (Just a)
            Nothing -> pure Nothing
          Just idx ->
            let line = BS.take idx bs
                rest = BS.drop (idx + 1) bs
            in case test line of
              Just a  -> pure (Just a)
              Nothing -> processRemaining rest

decodeFileStrict :: FromJSON a => FilePath -> IO (Maybe a)
decodeFileStrict path = decode <$> readFileStrict path
streamDecodeLines :: FromJSON a => FilePath -> IO [a]
streamDecodeLines path = runConduitRes
  (sourceFile path .| lineDecodeLoop BS.empty)
  where
    lineDecodeLoop acc = do
      mChunk <- await
      case mChunk of
        Nothing -> processRemaining acc
        Just chunk -> splitLines (acc <> chunk)
    splitLines bs =
      case BS.elemIndex 10 bs of
        Nothing -> lineDecodeLoop bs
        Just idx ->
          let line = BS.take idx bs
              rest = BS.drop (idx + 1) bs
          in decodeLine line (splitLines rest)
    processRemaining bs
      | BS.null bs = pure []
      | otherwise = decodeLine bs (pure [])
    decodeLine line cont =
      if BS.null line
        then cont
        else case decode (BL.fromStrict line) of
               Just a  -> fmap (a :) cont
               Nothing -> cont

streamDecodeAfter :: FromJSON a => Int -> FilePath -> IO [a]
streamDecodeAfter skipCount path = runConduitRes
  (sourceFile path .| skipThenDecode BS.empty skipCount)
  where
    skipThenDecode acc skip
      | skip <= 0 = decodeLoop acc
      | otherwise = do
          mChunk <- await
          case mChunk of
            Nothing -> processRemainingSkip acc skip
            Just chunk -> splitSkip (acc <> chunk) skip
    splitSkip bs skip
      | skip <= 0 = splitDecode bs
      | otherwise =
          case BS.elemIndex 10 bs of
            Nothing -> skipThenDecode bs skip
            Just idx ->
              let line = BS.take idx bs
                  rest = BS.drop (idx + 1) bs
              in if BS.null line
                   then splitSkip rest skip
                   else splitSkip rest (skip - 1)
    processRemainingSkip bs skip
      | skip <= 0 = processRemainingDecode bs
      | BS.null bs = pure []
      | otherwise =
          case BS.elemIndex 10 bs of
            Nothing -> pure []
            Just idx ->
              let line = BS.take idx bs
                  rest = BS.drop (idx + 1) bs
              in if BS.null line
                   then processRemainingSkip rest skip
                   else processRemainingSkip rest (skip - 1)
    decodeLoop acc = do
      mChunk <- await
      case mChunk of
        Nothing -> processRemainingDecode acc
        Just chunk -> splitDecode (acc <> chunk)
    splitDecode bs =
      case BS.elemIndex 10 bs of
        Nothing -> decodeLoop bs
        Just idx ->
          let line = BS.take idx bs
              rest = BS.drop (idx + 1) bs
          in decodeLine line (splitDecode rest)
    processRemainingDecode bs
      | BS.null bs = pure []
      | otherwise = decodeLine bs (pure [])
    decodeLine line cont =
      if BS.null line
        then cont
        else case decode (BL.fromStrict line) of
               Just a  -> fmap (a :) cont
               Nothing -> cont
