{-# LANGUAGE OverloadedStrings #-}
-- | The attachment routes, end to end through the gateway app: upload,
-- idempotency, limits, wrong session and the cross-site guard.
module Seal.Gateway.AttachmentsSpec (spec) where

import Control.Concurrent (threadDelay)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (void)
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Builder qualified as BSB
import Data.ByteString.Lazy qualified as BL
import Data.IORef
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Types (Header, methodPost, statusCode)
import Network.Wai
  ( Application, Request (..), RequestBodyLength (..), defaultRequest, setRequestBodyChunks )
import Network.Wai.Internal (Response (..), ResponseReceived (..))
import System.Directory (listDirectory)
import System.FilePath ((</>))
import Test.Hspec

import Seal.Attachment (maxAttachmentBytes)
import Seal.Config.Paths (sessionConversationPath, sessionWorkdir)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.TestHelpers.ApiTestHarness

-- | A tiny PNG header (signature + IHDR, 2x2).
pngBytes :: ByteString
pngBytes = BS.concat
  [ BS.pack [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13], "IHDR"
  , BS.pack [0, 0, 0, 2, 0, 0, 0, 2, 8, 6, 0, 0, 0] ]

-- | A POST whose body arrives in the given chunks.
postChunks :: [Text] -> [(ByteString, Maybe ByteString)] -> [Header] -> [ByteString] -> IO Request
postChunks path query headers chunks = do
  rest <- newIORef chunks
  let next = atomicModifyIORef' rest $ \case
        (c : cs) -> (cs, c)
        [] -> ([], BS.empty)
  pure (setRequestBodyChunks next defaultRequest
    { requestMethod = methodPost, pathInfo = path, queryString = query, requestHeaders = headers })

run :: Application -> Request -> IO (Int, Maybe A.Value)
run app req = do
  mv <- newEmptyMVar
  void $ app req $ \resp -> do
    let body = case resp of
          ResponseBuilder _ _ b -> BSB.toLazyByteString b
          _ -> BL.empty
    putMVar mv (statusCode (responseStatusOf resp), A.decode body)
    pure ResponseReceived
  takeMVar mv
  where
    responseStatusOf = \case
      ResponseBuilder s _ _ -> s
      ResponseFile s _ _ _ -> s
      ResponseStream s _ _ -> s
      ResponseRaw _ r -> responseStatusOf r

upload :: ApiTestEnv -> Text -> Text -> Text -> ByteString -> IO (Int, Maybe A.Value)
upload env sid name uploadId bytes = do
  req <- postChunks ["api", "sessions", sid, "attachments"]
    [("name", Just (TE.encodeUtf8 name)), ("uploadId", Just (TE.encodeUtf8 uploadId))]
    [("Content-Type", "text/plain")] [bytes]
  run (ateApp env) req

field :: Text -> Maybe A.Value -> Maybe A.Value
field k (Just (A.Object o)) = KeyMap.lookup (Key.fromText k) o
field _ _ = Nothing

sendWith :: ApiTestEnv -> Text -> Text -> [A.Value] -> IO (Int, Maybe A.Value)
sendWith env sid msg ids = do
  req <- postChunks ["api", "sessions", sid, "send"] [] []
    [BL.toStrict (A.encode (A.object ["message" A..= msg, "attachments" A..= ids]))]
  run (ateApp env) req

newSession :: ApiTestEnv -> IO Text
newSession env = callApiNewTab env "ollama" "llama3.2"

spec :: Spec
spec = describe "Seal.Gateway.Attachments (routes)" $ do
  describe "upload a file" $ runApiTest Nothing $ \env -> do
    sid <- newSession env
    (st, body) <- upload env sid "notes (draft).txt" "u1" "hello"
    st `shouldBe` 200
    field "kind" body `shouldBe` Just "file"
    field "name" body `shouldBe` Just "notes (draft).txt"
    field "size" body `shouldBe` Just (A.Number 5)
    field "path" body `shouldSatisfy` \case
      Just (A.String p) -> "uploads/" `T.isPrefixOf` p && "-notes_draft_.txt" `T.isSuffixOf` p
      _ -> False

  describe "image bytes make an image, whatever the declared type" $ runApiTest Nothing $ \env -> do
    sid <- newSession env
    (st, body) <- upload env sid "photo" "u1" pngBytes
    st `shouldBe` 200
    field "kind" body `shouldBe` Just "image"
    field "mediaType" body `shouldBe` Just "image/png"
    field "path" body `shouldSatisfy` \case
      Just (A.String p) -> ".png" `T.isSuffixOf` p
      _ -> False

  describe "a repeated uploadId gets the first answer and stores once" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    (_, first) <- upload env sid "a.txt" "same" "one"
    (st, again) <- upload env sid "b.txt" "same" "two"
    st `shouldBe` 200
    field "attachmentId" again `shouldBe` field "attachmentId" first
    sId <- either (fail . T.unpack) pure (mkSessionId sid)
    listDirectory (sessionWorkdir (atePaths env) sId </> "uploads") >>= (`shouldBe` 1) . length

  describe "limits and refusals" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    -- Declared too large: refused before reading.
    big <- postChunks ["api", "sessions", sid, "attachments"]
      [("name", Just "big.bin"), ("uploadId", Just "u-big")] [] ["x"]
    (st1, b1) <- run (ateApp env) big { requestBodyLength = KnownLength (fromIntegral maxAttachmentBytes + 1) }
    st1 `shouldBe` 413
    field "reason" b1 `shouldBe` Just "too-large"
    -- Streamed too large: reading stops at the limit.
    let chunk = BS.replicate (1024 * 1024) 0
    streamed <- postChunks ["api", "sessions", sid, "attachments"]
      [("name", Just "big.bin"), ("uploadId", Just "u-big2")] []
      (replicate (maxAttachmentBytes `div` BS.length chunk + 1) chunk)
    fmap fst (run (ateApp env) streamed) `shouldReturn` 413
    -- Missing uploadId, unknown session.
    noId <- postChunks ["api", "sessions", sid, "attachments"] [("name", Just "a.txt")] [] ["x"]
    fmap fst (run (ateApp env) noId) `shouldReturn` 400
    fmap fst (upload env "no-such-session" "a.txt" "u2" "x") `shouldReturn` 404

  describe "a cross-site upload is refused" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    let guarded = apiApp (ateDeps env) { adCanonicalOrigin = Just "https://seal.example" }
    req <- postChunks ["api", "sessions", sid, "attachments"]
      [("name", Just "a.txt"), ("uploadId", Just "u1")] [("Origin", "https://evil.example")] ["x"]
    fmap fst (run guarded req) `shouldReturn` 403

  describe "send a file with a message" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    (_, up) <- upload env sid "notes.txt" "u1" "hello"
    aid <- maybe (fail "no attachmentId") pure (field "attachmentId" up)
    (st, _) <- sendWith env sid "please read" [aid]
    st `shouldBe` 200
    sId <- either (fail . T.unpack) pure (mkSessionId sid)
    _ <- waitForTranscript env sid (\es -> "done" `T.isInfixOf` T.pack (show es))
    conv <- BS.readFile (sessionConversationPath (atePaths env) sId)
    conv `shouldSatisfy` BS.isInfixOf "CbAttachment"
    conv `shouldSatisfy` BS.isInfixOf (TE.encodeUtf8 (attachmentIdText aid))
    -- Sent once only.
    (st2, again) <- sendWith env sid "again" [aid]
    st2 `shouldBe` 409
    field "reason" again `shouldBe` Just "already-sent"

  describe "an image to a model that takes none fails the turn clearly" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    (_, up) <- upload env sid "cat.png" "u1" pngBytes
    aid <- maybe (fail "no attachmentId") pure (field "attachmentId" up)
    (st, _) <- sendWith env sid "what is this" [aid]
    st `shouldBe` 200
    assertTranscriptContains env sid "images-not-supported"

  describe "attachments are refused for another session, in bulk, or with a command" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sidA <- newSession env
    -- Session ids are minted per millisecond.
    threadDelay 5000
    (_, made) <- postApiJson env ["api", "sessions", "new"] (A.object [])
    sidB <- case field "session_id" made of
      Just (A.String t) -> pure t
      _ -> fail "no session_id"
    sidB `shouldNotBe` sidA
    (_, up) <- upload env sidA "a.txt" "u1" "x"
    aid <- maybe (fail "no attachmentId") pure (field "attachmentId" up)
    (st, body) <- sendWith env sidB "hi" [aid]
    st `shouldBe` 404
    field "reason" body `shouldBe` Just "unknown-attachment"
    (st2, body2) <- sendWith env sidA "hi" (replicate 11 aid)
    st2 `shouldBe` 400
    field "reason" body2 `shouldBe` Just "too-many"
    fmap fst (sendWith env sidA "/help" [aid]) `shouldReturn` 400
    -- Still unsent after the refusals: it can go with a plain message.
    fmap fst (sendWith env sidA "hi" [aid]) `shouldReturn` 200
  where
    attachmentIdText = \case
      A.String t -> t
      _ -> ""
