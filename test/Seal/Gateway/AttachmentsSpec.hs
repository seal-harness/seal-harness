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
import Seal.Config.File (AttachmentsFileConfig (..), RuntimeConfig (..), emptyAttachmentsFileConfig, updateRuntimeConfig)
import Seal.Config.Paths (configFilePath, sessionConversationPath, sessionWorkdir)
import Seal.Core.Types (mkSessionId)
import Seal.Gateway.API (ApiDeps (..), apiApp)
import Seal.SourceControl.Repo (RepoCredential (..))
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

-- | Run a request; the status, the headers and the raw body.
runRaw :: Application -> Request -> IO (Int, [Header], BL.ByteString)
runRaw app req = do
  mv <- newEmptyMVar
  void $ app req $ \resp -> do
    putMVar mv $ case resp of
      ResponseBuilder s h b -> (statusCode s, h, BSB.toLazyByteString b)
      ResponseFile s h _ _ -> (statusCode s, h, BL.empty)
      ResponseStream s h _ -> (statusCode s, h, BL.empty)
      ResponseRaw _ _ -> (0, [], BL.empty)
    pure ResponseReceived
  takeMVar mv

getAttachment :: ApiTestEnv -> Text -> Text -> [(ByteString, Maybe ByteString)] -> IO (Int, [Header], BL.ByteString)
getAttachment env sid aid query =
  runRaw (ateApp env) defaultRequest
    { pathInfo = ["api", "sessions", sid, "attachments", aid], queryString = query }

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

attachmentIdText :: A.Value -> Text
attachmentIdText = \case
  A.String t -> t
  _ -> ""

-- | Write the @[attachments]@ settings, as a person would.
setLimits :: ApiTestEnv -> AttachmentsFileConfig -> IO ()
setLimits env afc =
  updateRuntimeConfig (configFilePath (atePaths env)) (\c -> c { rcAttachments = Just afc })
    >>= either (fail . T.unpack) pure

-- | Remote mode reaches the execution machine (localhost) over SSH, which
-- needs a key and a pinned host key; the harness makes both only for a test
-- repo. Without them every remote write fails before it starts.
withSshKey :: Maybe DummyRepoConfig
withSshKey = Just DummyRepoConfig
  { drcRepoId = "attachments-test"
  , drcCredential = CredDeployKey "seal-deploy-key-passphrase:attachments-test"
  }

newSession :: ApiTestEnv -> IO Text
newSession env = callApiNewTab env "ollama" "llama3.2"

spec :: Spec
spec = describe "Seal.Gateway.Attachments (routes)" $ do
  describe "upload a file" $ runApiTest withSshKey $ \env -> do
    sid <- newSession env
    (st, body) <- upload env sid "notes (draft).txt" "u1" "hello"
    st `shouldBe` 200
    field "kind" body `shouldBe` Just "file"
    field "name" body `shouldBe` Just "notes (draft).txt"
    field "size" body `shouldBe` Just (A.Number 5)
    field "path" body `shouldSatisfy` \case
      Just (A.String p) -> "uploads/" `T.isPrefixOf` p && "-notes_draft_.txt" `T.isSuffixOf` p
      _ -> False

  describe "image bytes make an image, whatever the declared type" $ runApiTest withSshKey $ \env -> do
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

  describe "unsent uploads are capped per session from the settings; sent ones do not count" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    setLimits env emptyAttachmentsFileConfig { afcMaxUnsentMbPerSession = Just 1 }
    let part = BS.replicate (600 * 1024) 0x61
        up = upload env sid "a.txt"
    (st1, first) <- up "u1" part
    st1 `shouldBe` 200
    (st2, over) <- up "u2" part
    st2 `shouldBe` 413
    field "reason" over `shouldBe` Just "session-upload-limit"
    field "code" over `shouldBe` Just "bad_request"
    -- Declared too large for what is left: refused before reading.
    declared <- postChunks ["api", "sessions", sid, "attachments"]
      [("name", Just "c.txt"), ("uploadId", Just "u3")] [] [part]
    (st3, b3) <- run (ateApp env) declared { requestBodyLength = KnownLength (600 * 1024) }
    st3 `shouldBe` 413
    field "reason" b3 `shouldBe` Just "session-upload-limit"
    -- A repeat of an earlier uploadId still gets its first answer.
    (st4, again) <- up "u1" part
    st4 `shouldBe` 200
    field "attachmentId" again `shouldBe` field "attachmentId" first
    -- Once the first is sent, its bytes no longer count.
    aid <- maybe (fail "no attachmentId") pure (field "attachmentId" first)
    fmap fst (sendWith env sid "read it" [aid]) `shouldReturn` 200
    _ <- waitForTranscript env sid (\es -> "done" `T.isInfixOf` T.pack (show es))
    fmap fst (up "u2" part) `shouldReturn` 200
    -- A changed setting applies to the next upload, without a restart.
    fmap fst (up "u4" part) `shouldReturn` 413
    setLimits env emptyAttachmentsFileConfig { afcMaxUnsentMbPerSession = Just 2 }
    fmap fst (up "u4" part) `shouldReturn` 200

  describe "the largest file and the files per message come from the settings" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    setLimits env emptyAttachmentsFileConfig { afcMaxFileMb = Just 1, afcMaxFilesPerMessage = Just 1 }
    (st, big) <- upload env sid "big.bin" "u1" (BS.replicate (1024 * 1024 + 1) 0)
    st `shouldBe` 413
    field "reason" big `shouldBe` Just "too-large"
    (_, a) <- upload env sid "a.txt" "u2" "a"
    (_, b) <- upload env sid "b.txt" "u3" "b"
    ids <- maybe (fail "no ids") pure (traverse (field "attachmentId") [a, b])
    (st2, many) <- sendWith env sid "hi" ids
    st2 `shouldBe` 400
    field "reason" many `shouldBe` Just "too-many"

  describe "an out-of-range setting falls back to the default" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    setLimits env emptyAttachmentsFileConfig { afcMaxUnsentMbPerSession = Just 0, afcMaxFileMb = Just 999 }
    fmap fst (upload env sid "a.txt" "u1" "hello") `shouldReturn` 200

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
    -- The transcript shows it as a file attachment, not as text.
    entries <- getTranscript env sid
    T.pack (show entries) `shouldSatisfy` T.isInfixOf "(\"type\",String \"file\")"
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
    -- The stored reference keeps the image's size.
    sId <- either (fail . T.unpack) pure (mkSessionId sid)
    conv <- BS.readFile (sessionConversationPath (atePaths env) sId)
    conv `shouldSatisfy` BS.isInfixOf "\"width\":2"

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

  describe "previews an image inline and downloads files" $ runApiTestLocal Nothing defaultApiTestOptions $ \env -> do
    sid <- newSession env
    (_, img) <- upload env sid "cat.png" "u1" pngBytes
    (_, file) <- upload env sid "page.html" "u2" "<script>alert(1)</script>"
    imgId <- maybe (fail "no id") (pure . attachmentIdText) (field "attachmentId" img)
    fileId <- maybe (fail "no id") (pure . attachmentIdText) (field "attachmentId" file)
    (st, hdrs, body) <- getAttachment env sid imgId []
    st `shouldBe` 200
    lookup "Content-Type" hdrs `shouldBe` Just "image/png"
    lookup "X-Content-Type-Options" hdrs `shouldBe` Just "nosniff"
    fmap (BS.isPrefixOf "inline") (lookup "Content-Disposition" hdrs) `shouldBe` Just True
    body `shouldBe` BL.fromStrict pngBytes
    (_, dl, _) <- getAttachment env sid imgId [("download", Just "1")]
    lookup "Content-Type" dl `shouldBe` Just "application/octet-stream"
    (st2, fh, fbody) <- getAttachment env sid fileId []
    st2 `shouldBe` 200
    lookup "Content-Type" fh `shouldBe` Just "application/octet-stream"
    lookup "X-Content-Type-Options" fh `shouldBe` Just "nosniff"
    fmap (BS.isPrefixOf "attachment") (lookup "Content-Disposition" fh) `shouldBe` Just True
    fbody `shouldBe` "<script>alert(1)</script>"
    -- Another session cannot fetch it; a changed stored file is refused.
    (st3, _, _) <- getAttachment env "no-such-session" imgId []
    st3 `shouldBe` 404
    sId <- either (fail . T.unpack) pure (mkSessionId sid)
    path <- case field "path" img of
      Just (A.String p) -> pure (sessionWorkdir (atePaths env) sId </> T.unpack p)
      _ -> fail "no path"
    BS.writeFile path "changed"
    (st4, _, _) <- getAttachment env sid imgId []
    st4 `shouldBe` 410
