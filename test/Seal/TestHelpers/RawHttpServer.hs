{-# LANGUAGE OverloadedStrings #-}
-- | A one-request HTTP server on a raw socket, for tests that need to see
-- what a client does with a broken answer: a body cut off midway, a body
-- that ends when the connection closes, a status with an error body. A
-- framework server would finish the response properly; this one writes
-- exactly the bytes the test gives it, then closes the connection.
module Seal.TestHelpers.RawHttpServer
  ( Answer
  , serveOnce
  , freePort
  , chunked
  , chunkedCut
  , closeDelimited
  , withLength
  , lengthCut
  , status
  ) where

import Control.Concurrent (forkIO, killThread)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar)
import Control.Exception (bracket, finally)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Char8 qualified as BC
import Data.Char (toLower)
import Network.Socket
  ( AddrInfo (addrAddress, addrFamily, addrProtocol, addrSocketType), Socket, SocketOption (ReuseAddr)
  , SocketType (Stream), accept, bind, close, defaultHints, getAddrInfo, listen, setSocketOption
  , socket, socketPort )
import Network.Socket.ByteString (recv, sendAll)
import Numeric (showHex)
import System.Timeout (timeout)
import Test.Hspec (expectationFailure)

-- | Answers a request by writing raw bytes to the socket; the socket is
-- closed afterwards.
type Answer = Socket -> IO ()

-- | A whole chunked body.
chunked :: ByteString -> [ByteString] -> Answer
chunked ctype parts s = do
  sendAll s (headers "200 OK" ctype "Transfer-Encoding: chunked\r\n")
  mapM_ (sendAll s . chunkOf) parts
  sendAll s "0\r\n\r\n"

-- | A chunked body that stops without its last chunk.
chunkedCut :: ByteString -> ByteString -> Answer
chunkedCut ctype part s = do
  sendAll s (headers "200 OK" ctype "Transfer-Encoding: chunked\r\n")
  sendAll s (chunkOf part)

-- | A body with no length that ends when the connection closes.
closeDelimited :: ByteString -> ByteString -> Answer
closeDelimited ctype part s = sendAll s (headers "200 OK" ctype "Connection: close\r\n" <> part)

withLength :: ByteString -> ByteString -> Answer
withLength ctype body s = sendAll s (headers "200 OK" ctype (contentLength (BS.length body)) <> body)

-- | A body shorter than its Content-Length.
lengthCut :: ByteString -> ByteString -> Answer
lengthCut ctype body s = sendAll s (headers "200 OK" ctype (contentLength (BS.length body * 2)) <> body)

status :: Int -> ByteString -> Answer
status code body s =
  sendAll s (headers (BC.pack (show code) <> " Error") "application/json" (contentLength (BS.length body)) <> body)

contentLength :: Int -> ByteString
contentLength n = "Content-Length: " <> BC.pack (show n) <> "\r\n"

headers :: ByteString -> ByteString -> ByteString -> ByteString
headers st ctype extra = "HTTP/1.1 " <> st <> "\r\nContent-Type: " <> ctype <> "\r\n" <> extra <> "\r\n"

chunkOf :: ByteString -> ByteString
chunkOf b = BC.pack (showHex (BS.length b) "") <> "\r\n" <> b <> "\r\n"

-- | Serve one request with @answer@ while @client@ runs against the port;
-- returns the request body and the client's result. Bounded by a timeout so
-- a reader that never stops fails the test instead of hanging the suite.
serveOnce :: Answer -> (Int -> IO a) -> IO (ByteString, a)
serveOnce answer client =
  bracket listener close $ \lsock -> do
    port <- fromIntegral <$> socketPort lsock
    got <- newEmptyMVar
    tid <- forkIO $ do
      (conn, _) <- accept lsock
      (readRequest conn >>= putMVar got >> answer conn) `finally` close conn
    r <- timeout 5_000_000 (client port) `finally` killThread tid
    case r of
      Nothing -> expectationFailure "the client did not finish within 5 s" >> fail "timeout"
      Just a -> (,) <$> readMVar got <*> pure a

listener :: IO Socket
listener = do
  addr : _ <- getAddrInfo (Just defaultHints { addrSocketType = Stream }) (Just "127.0.0.1") (Just "0")
  s <- socket (addrFamily addr) (addrSocketType addr) (addrProtocol addr)
  setSocketOption s ReuseAddr 1
  bind s (addrAddress addr)
  listen s 1
  pure s

-- | A port nothing listens on: one that was free a moment ago.
freePort :: IO Int
freePort = bracket listener close (fmap fromIntegral . socketPort)

-- | Read a request's head and its Content-Length body; returns the body.
readRequest :: Socket -> IO ByteString
readRequest conn = go BS.empty
  where
    go acc = case BS.breakSubstring "\r\n\r\n" acc of
      (hd, rest) | not (BS.null rest) -> do
        let n = lengthOf hd
        body <- readMore (BS.drop 4 rest) n
        pure (BS.take n body)
      _ -> recv conn 4096 >>= \b -> if BS.null b then pure BS.empty else go (acc <> b)
    readMore acc n
      | BS.length acc >= n = pure acc
      | otherwise = recv conn 4096 >>= \b -> if BS.null b then pure acc else readMore (acc <> b) n
    lengthOf hd = case [ BC.readInt (BC.dropWhile (== ' ') v)
                       | l <- BC.lines hd
                       , let (k, v0) = BC.break (== ':') l
                       , BC.map toLower k == "content-length"
                       , let v = BS.drop 1 v0 ] of
      (Just (n, _) : _) -> n
      _ -> 0
