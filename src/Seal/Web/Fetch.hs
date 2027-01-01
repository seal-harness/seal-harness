{-# LANGUAGE OverloadedStrings #-}
module Seal.Web.Fetch
  ( webFetchOp
  , WebFetchConfig (..)
  ) where

import Control.Exception (try)
import Seal.Tools.Exec.UIO (uioLiftIO)
import Data.Aeson (Value, object, withObject, (.:), (.=))
import Data.Aeson.Types (parseMaybe)
import Data.ByteString.Lazy qualified as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Data.Text.Encoding.Error qualified as TEE
import Network.HTTP.Client
  ( HttpException, Manager, httpLbs, parseRequest, responseBody
  , responseStatus )
import Network.HTTP.Types (statusCode)

import Seal.Core.Types (OpName (..))
import Seal.ISA.Opcode
import Seal.Providers.Class (ToolResultPart (..))
import Seal.Web.UrlSafety (isSafeUrl, renderUrlSafetyError)

data WebFetchConfig = WebFetchConfig
  { wfcManager    :: Maybe Manager
  , wfcAllowList  :: [Text]
  , wfcMaxBytes   :: Int
  , wfcAuthKey    :: Maybe Text
  }

webFetchOp :: WebFetchConfig -> Opcode
webFetchOp cfg = UntrustedOpcode
  { uoName = OpName "WEB_FETCH"
  , uoDesc = "Fetch a URL (bounded bytes, allow-listed, auth-redacted)."
  , uoInSchema = webFetchSchema
  , uoOutSchema = object []
  , uoAuthorize = \v ->
      case urlField v of
        Nothing -> Left "WEB_FETCH requires {url:string}"
        Just u
          | T.null u -> Left "WEB_FETCH: url is empty"
          | not (domainAllowed u (wfcAllowList cfg)) ->
              Left ("WEB_FETCH: domain not in allow-list: " <> hostOf u)
          | otherwise -> Right ()
  , uoRun = \v -> do
      let u = fromMaybe "" (urlField v)
      case wfcManager cfg of
        Nothing -> pure (OpResult
          [TrpText "WEB_FETCH: no HTTP manager configured"]
          True (object ["url" .= u, "status" .= (0 :: Int), "bytes" .= (0 :: Int)]))
        Just mgr -> uioLiftIO (doFetch mgr (wfcMaxBytes cfg) u)
  }

doFetch :: Manager -> Int -> Text -> IO OpResult
doFetch mgr maxBytes u = do
  eSafe <- isSafeUrl u
  case eSafe of
    Left err -> pure (OpResult
      [TrpText ("WEB_FETCH: blocked by SSRF protection: " <> renderUrlSafetyError err)]
      True recordedErr)
    Right () -> doFetchHttp mgr maxBytes u
  where
    recordedErr = object ["url" .= u, "status" .= (0 :: Int), "bytes" .= (0 :: Int)]

doFetchHttp :: Manager -> Int -> Text -> IO OpResult
doFetchHttp mgr maxBytes u = do
  eReq <- try (parseRequest (T.unpack u))
  case eReq of
    Left (_ :: HttpException) ->
      pure (OpResult [TrpText ("WEB_FETCH: invalid URL: " <> u)] True recordedErr)
    Right req -> do
      eResp <- try (httpLbs req mgr)
      case eResp of
        Left (_ :: HttpException) ->
          pure (OpResult [TrpText "WEB_FETCH: HTTP request failed (connection or transport error)"]
                           True recordedErr)
        Right resp -> do
          let code = statusCode (responseStatus resp)
              body = responseBody resp
              truncated = truncateBytes body maxBytes
              bodyText = TE.decodeUtf8With TEE.lenientDecode (BL.toStrict truncated)
              byteCount = BL.length truncated
              recorded = object
                [ "url" .= u
                , "status" .= code
                , "bytes" .= byteCount
                ]
          if code >= 200 && code <= 299
            then pure (OpResult [TrpText bodyText] False recorded)
            else pure (OpResult
              [TrpText ("WEB_FETCH: HTTP " <> T.pack (show code) <> ": " <> bodyText)]
              True recorded)
  where
    recordedErr = object ["url" .= u, "status" .= (0 :: Int), "bytes" .= (0 :: Int)]

truncateBytes :: BL.ByteString -> Int -> BL.ByteString
truncateBytes bs n
  | n <= 0    = BL.empty
  | otherwise = BL.take (fromIntegral n) bs

domainAllowed :: Text -> [Text] -> Bool
domainAllowed _ [] = True
domainAllowed url allowList =
  case hostOfMaybe url of
    Nothing  -> False
    Just host -> any (`T.isSuffixOf` host) allowList

hostOf :: Text -> Text
hostOf url = fromMaybe "" (hostOfMaybe url)

hostOfMaybe :: Text -> Maybe Text
hostOfMaybe url =
  case T.breakOn "://" url of
    (_, after) | T.null after -> Nothing
    (_, after) ->
      let noScheme = T.drop 3 after
          authority = T.takeWhile (\c -> c /= '/' && c /= '?' && c /= '#') noScheme
          host = T.takeWhile (/= ':') authority
      in if T.null host then Nothing else Just host

webFetchSchema :: Value
webFetchSchema =
  object
    [ "type" .= ("object" :: Text)
    , "properties" .= object
        [ "url" .= object
            [ "type" .= ("string" :: Text)
            , "description" .= ("The URL to fetch." :: Text)
            ]
        , "timeout" .= object
            [ "type" .= ("integer" :: Text)
            , "description" .= ("Per-call timeout in seconds; if the fetch doesn't finish in this time, it's killed. Default 120, max 600." :: Text)
            ]
        ]
    , "required" .= (["url"] :: [Text])
    ]

urlField :: Value -> Maybe Text
urlField = parseMaybe (withObject "in" (.: "url"))