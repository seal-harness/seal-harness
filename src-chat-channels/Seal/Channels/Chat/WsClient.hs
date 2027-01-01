{-# LANGUAGE OverloadedStrings #-}
module Seal.Channels.Chat.WsClient
  ( WsClient (..)
  , startWsClient
  , WsEventCallback
  ) where

import Control.Concurrent (forkIO)
import Control.Monad (void)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (SomeException, finally, try)
import Data.Aeson qualified as A
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef (IORef, newIORef, readIORef, writeIORef)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.X509.CertificateStore
  (CertificateStore, listCertificates, makeCertificateStore, readCertificateStore)
import Network.Connection
  ( ConnectionParams (..), TLSSettings (..), connectTo, connectionClose
  , connectionGet, connectionPut, initConnectionContext )
import Network.TLS (ClientParams (..), Shared (..), defaultParamsClient)
import Network.WebSockets
  ( ClientApp, Connection, defaultConnectionOptions, receiveData
  , runClientWith, runClientWithStream, sendClose, sendTextData )
import Network.WebSockets.Stream (makeStream)
import System.Timeout (timeout)
import System.X509 (getSystemCertificateStore)

import Seal.Gateway.Types.Core (SessionId, sessionIdText)
import Seal.Gateway.Types.Stream
  (FocusOp (..), ServerEvent, decodeServerEvent)

type WsEventCallback = ServerEvent -> IO ()

data WsClient = WsClient
  { wcFocus      :: SessionId -> IO ()
  , wcFocusSince :: SessionId -> Maybe Text -> IO ()
  , wcClose      :: IO ()
  }

startWsClient
  :: Bool
  -> Maybe Text
  -> Maybe Text
  -> Text
  -> Int
  -> WsEventCallback
  -> IO (Either Text WsClient)
startWsClient secure mCert mToken host port callback = do
  connRef <- newIORef Nothing
  readyVar <- newEmptyMVar
  let headers =
        maybe [] (\tok -> [("Authorization", "Bearer " <> TE.encodeUtf8 tok)]) mToken
      app :: ClientApp ()
      app conn = do
        writeIORef connRef (Just conn)
        putMVar readyVar ()
        readerLoop conn callback
      connect :: IO ()
      connect
        | secure = void (runSecureTls app)
        | otherwise = runClientWith (T.unpack host) port "/"
                        defaultConnectionOptions headers app
      runSecureTls wsApp = do
        settings <- secureTlsSettings mCert host
        ctx <- initConnectionContext
        conn <- connectTo ctx ConnectionParams
          { connectionHostname = T.unpack host
          , connectionPort = fromIntegral port
          , connectionUseSecure = Just settings
          , connectionUseSocks = Nothing
          }
        stream <- makeStream
          (connectionGet conn 32768 >>= \bs ->
             pure (if BS.null bs then Nothing else Just bs))
          (maybe (pure ()) (connectionPut conn . BL.toStrict))
        runClientWithStream stream (T.unpack host) "/"
          defaultConnectionOptions headers wsApp
          `finally` connectionClose conn
  _ <- forkIO $ void (try connect :: IO (Either SomeException ()))
  mReady <- timeout 5000000 (takeMVar readyVar)
  case mReady of
    Nothing -> pure (Left ("WS connect timeout: " <> host <> ":" <> T.pack (show port)))
    Just () -> do
      let client = WsClient
            { wcFocus = \sid -> sendFocusOpRef connRef sid Nothing
            , wcFocusSince = sendFocusOpRef connRef
            , wcClose = closeConnRef connRef
            }
      pure (Right client)

secureTlsSettings :: Maybe Text -> Text -> IO TLSSettings
secureTlsSettings Nothing _ =
  ioError (userError "gateway TLS certificate path is not configured")
secureTlsSettings (Just certPath) host = do
  mPinned <- readCertificateStore (T.unpack certPath)
  case mPinned of
    Nothing -> ioError (userError ("cannot read gateway TLS certificate: " <> T.unpack certPath))
    Just pinned -> do
      eSystem <- try getSystemCertificateStore
        :: IO (Either SomeException CertificateStore)
      let systemCerts = either (const []) listCertificates eSystem
          store = makeCertificateStore (systemCerts <> listCertificates pinned)
          base = defaultParamsClient (T.unpack host) BS.empty
          params = base
            { clientShared = (clientShared base) { sharedCAStore = store } }
      pure (TLSSettings params)

readerLoop :: Connection -> WsEventCallback -> IO ()
readerLoop conn callback = go
  where
    go = do
      eData <- try (receiveData conn) :: IO (Either SomeException BL.ByteString)
      case eData of
        Left _ -> pure ()
        Right bs ->
          case decodeServerEvent bs of
            Just ev -> callback ev >> go
            Nothing -> go

sendFocusOpRef :: IORef (Maybe Connection) -> SessionId -> Maybe Text -> IO ()
sendFocusOpRef ref sid mSince = do
  mConn <- readIORef ref
  case mConn of
    Nothing -> pure ()
    Just conn -> sendFocusOp conn sid mSince

closeConnRef :: IORef (Maybe Connection) -> IO ()
closeConnRef ref = do
  mConn <- readIORef ref
  case mConn of
    Nothing -> pure ()
    Just conn -> do
      _ <- try (sendClose conn ("client closed" :: Text)) :: IO (Either SomeException ())
      writeIORef ref Nothing

sendFocusOp :: Connection -> SessionId -> Maybe Text -> IO ()
sendFocusOp conn sid mSince =
  sendTextData conn (A.encode (FocusOp (sessionIdText sid) mSince))
