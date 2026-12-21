{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE OverloadedStrings #-}
-- | Transport-level tests for the Telegram attachment download:
-- 'tgFetchAttachment' (the two-step @getFile@ + download) and
-- 'tgDownloadCapped' (the bounded read).
--
-- These run against a real socket on @127.0.0.1@ rather than a stubbed
-- manager, because the things under test ARE the request shapes, the transfer
-- of a @file_path@ into a URL, and the byte ceiling. That is also why the
-- fetch takes its origin as a parameter.
--
-- The token tests (DoD 5) live here because this is where the token is in the
-- request. They assert absence, which is the only assertion that actually
-- covers the constraint.
module Seal.Channels.Chat.TelegramFetchSpec (spec) where

import Control.Concurrent (forkIO, killThread)
import Control.Exception (bracket, finally)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (toLower)
import Numeric (showHex)
import Data.Text (Text)
import Data.Text qualified as T
import Network.HTTP.Client (defaultManagerSettings, newManager)
import Network.Socket
  ( AddrInfo (addrAddress, addrFamily, addrProtocol, addrSocketType), Socket
  , SocketOption (ReuseAddr), SocketType (Stream), accept, bind, close
  , defaultHints, getAddrInfo, listen, setSocketOption, socket, socketPort )
import Network.Socket.ByteString (recv, sendAll)
import Test.Hspec
  (Spec, describe, expectationFailure, it, shouldBe, shouldSatisfy )

import Seal.Channels.Chat.Telegram
  ( redactToken, tgDownloadCapped, tgDownloadCeiling, tgFetchAttachment )

-- | A distinctive token, so a substring search cannot collide with anything
-- else that might appear in a response or an error message.
testToken :: Text
testToken = "123456789:AAHtestTOKENvalueXYZ_do_not_log"

-- | One scripted response.
data Reply = Reply
  { rStatus  :: ByteString
  , rHeaders :: [(ByteString, ByteString)]
  , rBody    :: ByteString
  }

jsonReply :: ByteString -> Reply
jsonReply = Reply "200 OK" [("Content-Type", "application/json")]

okReply :: ByteString -> Reply
okReply = Reply "200 OK" []

notFound :: Reply
notFound = Reply "404 Not Found" [] "not here"

-- | Serve @replies@ in order on a fresh port, then run @client@ against the
-- origin. The server thread is joined before returning, so a scenario that
-- makes fewer requests than scripted cannot leak a blocked thread.
--
-- A scenario that makes MORE requests than scripted blocks on @accept@; Hspec's
-- per-example timeout turns that into a failure rather than a hang.
withServer :: [Reply] -> (Text -> IO a) -> IO a
withServer replies client =
  bracket listener close $ \lsock -> do
    port <- (fromIntegral <$> socketPort lsock) :: IO Int
    -- The server thread is KILLED when the client returns, not joined: a
    -- scenario that makes fewer requests than it scripted (a refusal that
    -- correctly never downloads) would otherwise leave the thread blocked in
    -- 'accept' and hang the suite. Killing it is correct here because the
    -- remaining scripted replies are, by construction, ones that must NOT be
    -- requested.
    tid <- forkIO (serve lsock replies)
    client ("http://127.0.0.1:" <> T.pack (show port))
      `finally` killThread tid
  where
    serve _ [] = pure ()
    serve lsock (r : rs) = do
      (conn, _) <- accept lsock
      _ <- recv conn 4096
      sendReply conn r `finally` close conn
      serve lsock rs

listener :: IO Socket
listener = do
  addr : _ <- getAddrInfo (Just defaultHints { addrSocketType = Stream })
                          (Just "127.0.0.1") (Just "0")
  s <- socket (addrFamily addr) (addrSocketType addr) (addrProtocol addr)
  setSocketOption s ReuseAddr 1
  bind s (addrAddress addr)
  listen s 4
  pure s

sendReply :: Socket -> Reply -> IO ()
sendReply conn r = do
  sendAll conn $
    "HTTP/1.1 " <> rStatus r <> "\r\n"
      <> mconcat [ k <> ": " <> v <> "\r\n" | (k, v) <- rHeaders r ]
      -- A chunked reply must NOT carry Content-Length: sending both is
      -- malformed and http-client rejects it.
      <> (if chunked r then "" else
            "Content-Length: " <> BC.pack (show (BS.length (rBody r))) <> "\r\n")
      <> "Connection: close\r\n\r\n"
      <> rBody r
  where
    chunked = any (\(k, v) -> BC.map toLower k == "transfer-encoding"
                            && "chunked" `BS.isInfixOf` v) . rHeaders

-- | A chunked reply with NO Content-Length: the case where only the reader's
-- own ceiling bounds the bytes.
chunkedReply :: [ByteString] -> Reply
chunkedReply parts =
  Reply "200 OK" [("Transfer-Encoding", "chunked")]
        (mconcat (map chunkOf parts) <> "0\r\n\r\n")

chunkOf :: ByteString -> ByteString
chunkOf b =
  -- Chunk sizes are HEXADECIMAL. Using 'show' here is the classic way to
  -- write a chunked reply that a real client rejects.
  BC.pack (showHex (BS.length b) "") <> "\r\n" <> b <> "\r\n"

spec :: Spec
spec = do
  describe "tgFetchAttachment" $ do
    it "does getFile then downloads the exact bytes" $ do
      -- The whole two-step shape. The bytes must come back unchanged: that is
      -- what makes an image an image downstream.
      mgr <- newManager defaultManagerSettings
      let replies =
            [ jsonReply "{\"ok\":true,\"result\":{\"file_id\":\"f1\",\"file_path\":\"photos/file_1.jpg\"}}"
            , okReply "JPEGBYTES"
            ]
      bytes <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "f1"
      bytes `shouldBe` Right "JPEGBYTES"

    it "transfers a file_path with URL-special characters without truncating" $ do
      -- An unencoded '?' or '#' would turn the rest of the file_path into a
      -- query string or fragment and the download would 404.
      mgr <- newManager defaultManagerSettings
      let replies =
            [ jsonReply "{\"ok\":true,\"result\":{\"file_path\":\"docs/a?b#c.txt\"}}"
            , okReply "BYTES"
            ]
      bytes <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "f1"
      bytes `shouldBe` Right "BYTES"

    it "surfaces Telegram's own description from a getFile error" $ do
      -- A stale file_id and a wrong account must stay distinguishable, so the
      -- description is carried rather than collapsed into one string.
      mgr <- newManager defaultManagerSettings
      let replies =
            [ Reply "400 Bad Request" [("Content-Type", "application/json")]
                "{\"ok\":false,\"error_code\":400,\"description\":\"Bad Request: invalid file_id\"}"
            , notFound
            ]
      r <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "stale"
      r `shouldBe` Left "Telegram getFile failed: Bad Request: invalid file_id"

    it "reports a 2xx getFile answer with no file_path as such" $ do
      mgr <- newManager defaultManagerSettings
      let replies =
            [ jsonReply "{\"ok\":true,\"result\":{\"file_id\":\"f1\"}}"
            , notFound
            ]
      r <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "f1"
      r `shouldBe` Left "Telegram getFile failed: the response had no file_path"

    it "refuses before downloading when Telegram declares a size over 20 MB" $ do
      -- The declared size is a hint, not a check — but when it already says
      -- the bot cannot fetch the file, paying for the transfer is pointless.
      -- Only ONE reply is scripted, so a second request would block: this
      -- test also proves no download was attempted.
      mgr <- newManager defaultManagerSettings
      let replies =
            [ jsonReply "{\"ok\":true,\"result\":{\"file_path\":\"v.mp4\",\"file_size\":31457280}}"
            ]
      r <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "big"
      r `shouldBe` Left "Telegram reports this file is larger than the 20 MB a bot can download"

    it "reports a failed download with the HTTP status and never the body" $ do
      mgr <- newManager defaultManagerSettings
      let replies =
            [ jsonReply "{\"ok\":true,\"result\":{\"file_path\":\"photos/x.jpg\"}}"
            , Reply "404 Not Found" [] "internal-detail-that-must-not-escape"
            ]
      r <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "f1"
      r `shouldBe` Left "Telegram download failed: HTTP 404"
      case r of
        Left e  -> e `shouldSatisfy` (not . T.isInfixOf "internal-detail-that-must-not-escape")
        Right _ -> expectationFailure "expected the download to fail"

    it "refuses an unusable file_path instead of splicing it" $ do
      -- Telegram's value, but still remote input: '..' would climb out of the
      -- /file/bot<token>/ prefix.
      mgr <- newManager defaultManagerSettings
      let replies =
            [ jsonReply "{\"ok\":true,\"result\":{\"file_path\":\"../../etc/passwd\"}}"
            , notFound
            ]
      r <- withServer replies $ \origin ->
        tgFetchAttachment mgr origin testToken "f1"
      r `shouldBe` Left "Telegram getFile failed: the response had an unusable file_path"

  describe "tgDownloadCapped" $ do
    it "returns a body exactly at the cap" $ do
      mgr <- newManager defaultManagerSettings
      let exact = BS.replicate 1024 66
      bytes <- withServer [okReply exact] $ \origin ->
        tgDownloadCapped 1024 mgr origin testToken "photos/x.jpg"
      bytes `shouldBe` Right exact

    it "refuses a chunked body that runs over the cap" $ do
      -- This is the case that actually needs the ceiling: a chunked response
      -- has no Content-Length, so nothing but the reader bounds it. http-client
      -- already honours a DECLARED length, which is why this test uses chunked
      -- framing rather than a lying header.
      mgr <- newManager defaultManagerSettings
      let parts = replicate 8 (BS.replicate 4096 67)
      bytes <- withServer [chunkedReply parts] $ \origin ->
        tgDownloadCapped 4096 mgr origin testToken "photos/x.jpg"
      bytes `shouldBe` Left "Telegram stopped the download at the 4096 bytes limit"

    it "returns a chunked body under the cap whole" $ do
      mgr <- newManager defaultManagerSettings
      let parts = [BS.replicate 1000 68, BS.replicate 1000 69]
      bytes <- withServer [chunkedReply parts] $ \origin ->
        tgDownloadCapped 65536 mgr origin testToken "photos/x.jpg"
      bytes `shouldBe` Right (BS.replicate 1000 68 <> BS.replicate 1000 69)

    it "pins the production ceiling at Telegram's 20 MB" $ do
      tgDownloadCeiling `shouldBe` 20 * 1024 * 1024

  describe "redactToken" $ do
    it "removes the token from a text that contains it" $ do
      redactToken testToken ("failed at /file/bot" <> testToken <> "/x")
        `shouldBe` "failed at /file/bot[redacted]/x"

    it "leaves a text without the token untouched" $ do
      redactToken testToken "Telegram getFile failed: Bad Request"
        `shouldBe` "Telegram getFile failed: Bad Request"

  describe "DoD 5 — the bot token must never appear" $ do
    -- The download URL embeds the token. Verified in http-client 0.7.19 that
    -- Show Request renders the request path (which IS the token) and that
    -- InvalidUrlException carries the raw URL — so this cannot be achieved by
    -- being careful; nothing on the path is shown.
    it "stays out of every reachable getFile and download failure" $ do
      mgr <- newManager defaultManagerSettings
      let scenarios =
            [ [ Reply "400 Bad Request" [("Content-Type", "application/json")]
                  "{\"ok\":false,\"description\":\"Bad Request: invalid file_id\"}"
              , notFound ]
            , [ jsonReply "{\"ok\":true,\"result\":{\"file_id\":\"f1\"}}" , notFound ]
            , [ jsonReply "{\"ok\":true,\"result\":{\"file_path\":\"photos/x.jpg\"}}"
              , Reply "500 Internal Server Error" [] "boom" ]
            , [ jsonReply "{\"ok\":true,\"result\":{\"file_path\":\"..\"}}" , notFound ]
            ]
      results <- mapM (\replies -> withServer replies $ \origin ->
                          tgFetchAttachment mgr origin testToken "f1") scenarios
      -- Non-vacuity: every scenario must really have produced a failure.
      map (either (const True) (const False)) results `shouldBe` replicate 4 True
      mapM_ (\case
              Left e  -> e `shouldSatisfy` (not . T.isInfixOf testToken)
              Right _ -> pure ()) results

    it "stays out of a connection failure, whose exception carries the URL" $ do
      -- Port 1 on localhost: nothing listens, so this is a real
      -- HttpExceptionRequest carrying the token-bearing Request.
      mgr <- newManager defaultManagerSettings
      r <- tgFetchAttachment mgr "http://127.0.0.1:1" testToken "f1"
      case r of
        Left e  -> e `shouldSatisfy` (not . T.isInfixOf testToken)
        Right _ -> expectationFailure "expected the fetch to fail on a dead port"
