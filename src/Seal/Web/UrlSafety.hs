{-# LANGUAGE OverloadedStrings #-}
module Seal.Web.UrlSafety
  ( isSafeUrl
  , isAlwaysBlockedUrl
  , UrlSafetyError (..)
  , renderUrlSafetyError
  ) where

import Control.Exception (IOException, try)
import Data.Bits ((.&.), shiftR)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Word (Word32)
import Network.Socket
  ( AddrInfo (..), Family (..), HostAddress6, SockAddr (..)
  , SocketType (..), getAddrInfo, defaultHints, hostAddressToTuple )
import Text.Read (readMaybe)

data UrlSafetyError
  = UseInvalidScheme Text
  | UseNoHost
  | UseBlockedHost Text
  | UseBlockedIp Text
  | UseDnsFailed Text
  | UseParseError Text
  deriving stock (Eq, Show)

renderUrlSafetyError :: UrlSafetyError -> Text
renderUrlSafetyError = \case
  UseInvalidScheme s -> "invalid scheme '" <> s <> "' (only http/https allowed)"
  UseNoHost          -> "no host in URL"
  UseBlockedHost h   -> "blocked hostname: " <> h
  UseBlockedIp h     -> "blocked IP (private/internal/metadata): " <> h
  UseDnsFailed h     -> "DNS resolution failed for: " <> h
  UseParseError msg  -> "URL parse error: " <> msg

blockedHostnames :: [Text]
blockedHostnames =
  [ "metadata.google.internal"
  , "metadata.goog"
  ]

alwaysBlockedIps :: [Text]
alwaysBlockedIps =
  [ "169.254.169.254"
  , "169.254.170.2"
  , "169.254.169.253"
  , "fd00:ec2::254"
  , "100.100.100.200"
  ]

isSafeUrl :: Text -> IO (Either UrlSafetyError ())
isSafeUrl url =
  case preCheck url of
    Left err   -> pure (Left err)
    Right host -> isSafeHost host

preCheck :: Text -> Either UrlSafetyError Text
preCheck url = do
  let (scheme, afterScheme) = breakScheme url
  if scheme /= "http" && scheme /= "https"
    then Left (UseInvalidScheme scheme)
    else case extractHost afterScheme of
      Nothing -> Left UseNoHost
      Just host
        | host `elem` blockedHostnames -> Left (UseBlockedHost host)
        | isAlwaysBlockedIpLiteral host -> Left (UseBlockedIp host)
        | isIpv4Literal host ->
            if isIpv4Private host then Left (UseBlockedIp host) else Right host
        | isIpv6Literal host ->
            if isIpv6Private host then Left (UseBlockedIp host) else Right host
        | otherwise -> Right host

isAlwaysBlockedUrl :: Text -> Bool
isAlwaysBlockedUrl url =
  case extractHost (snd (breakScheme url)) of
    Nothing -> False
    Just host ->
      host `elem` blockedHostnames
      || host `elem` alwaysBlockedIps

isSafeHost :: Text -> IO (Either UrlSafetyError ())
isSafeHost host = do
  let hints = defaultHints { addrFamily = AF_UNSPEC, addrSocketType = Stream }
  eResult <- try (getAddrInfo (Just hints) (Just (T.unpack host)) Nothing)
                :: IO (Either IOException [AddrInfo])
  pure $ case eResult of
    Left _ioErr -> Left (UseDnsFailed host)
    Right addrInfos -> checkAddrs host addrInfos

checkAddrs :: Text -> [AddrInfo] -> Either UrlSafetyError ()
checkAddrs _ [] = Right ()
checkAddrs host (ai : rest) =
  case addrAddress ai of
    SockAddrInet _ ha ->
      let ipText = word32ToIp ha
      in if ipText `elem` alwaysBlockedIps || isIpv4Private ipText
           then Left (UseBlockedIp host)
           else checkAddrs host rest
    SockAddrInet6 _ _ ha6 _ ->
      let ipText = host6ToIp ha6
      in if ipText `elem` alwaysBlockedIps || isIpv6Private ipText
           then Left (UseBlockedIp host)
           else checkAddrs host rest
    _ -> checkAddrs host rest

word32ToIp :: Word32 -> Text
word32ToIp w =
  let (a, b, c, d) = hostAddressToTuple w
  in T.pack (show a <> "." <> show b <> "." <> show c <> "." <> show d)

host6ToIp :: HostAddress6 -> Text
host6ToIp (w1, w2, w3, w4) =
  T.intercalate ":" (concatMap toGroups [w1, w2, w3, w4])
  where
    toGroups w = [ word32ToHex16 (fromIntegral (w `shiftR` 16) :: Int)
                 , word32ToHex16 (fromIntegral (w .&. 0xFFFF) :: Int) ]

word32ToHex16 :: Int -> Text
word32ToHex16 n = T.pack (showHex n "")
  where
    showHex 0 s = s
    showHex x s = showHex (x `div` 16) (hexDigit (x `mod` 16) : s)
    hexDigit d | d < 10 = toEnum (fromEnum '0' + d)
               | otherwise = toEnum (fromEnum 'a' + d - 10)

isIpv4Literal :: Text -> Bool
isIpv4Literal t =
  case T.splitOn "." t of
    [a, b, c, d] ->
      all (\part -> case readMaybe (T.unpack part) :: Maybe Int of
                      Just n -> n >= 0 && n <= 255
                      Nothing -> False)
          [a, b, c, d]
    _ -> False

isIpv6Literal :: Text -> Bool
isIpv6Literal t = T.any (== ':') t && T.any (/= ':') t

isAlwaysBlockedIpLiteral :: Text -> Bool
isAlwaysBlockedIpLiteral ipText = ipText `elem` alwaysBlockedIps

isIpv4Private :: Text -> Bool
isIpv4Private ipText =
  case T.splitOn "." ipText of
    [a, b, _, _] ->
      case (readMaybe (T.unpack a) :: Maybe Int, readMaybe (T.unpack b) :: Maybe Int) of
        (Just a', Just b') ->
          a' == 10
          || (a' == 172 && b' >= 16 && b' <= 31)
          || (a' == 192 && b' == 168)
          || a' == 127
          || (a' == 169 && b' == 254)
          || a' == 0
          || (a' >= 224 && a' <= 239)
          || a' >= 240
          || (a' == 100 && b' >= 64 && b' <= 127)
        _ -> False
    _ -> False

isIpv6Private :: Text -> Bool
isIpv6Private ipText =
  ipText == "::1"
  || ipText == "::"
  || T.isPrefixOf "fe80:" ipText
  || T.isPrefixOf "fe9" ipText
  || T.isPrefixOf "fea" ipText
  || T.isPrefixOf "feb" ipText
  || T.isPrefixOf "fc" ipText
  || T.isPrefixOf "fd" ipText
  || T.isPrefixOf "ff" ipText

breakScheme :: Text -> (Text, Text)
breakScheme url =
  case T.breakOn "://" url of
    (_, rest) | T.null rest -> ("", url)
    (sch, _) -> (T.toLower sch, T.drop 3 (snd (T.breakOn "://" url)))

extractHost :: Text -> Maybe Text
extractHost afterScheme =
  let authority = T.takeWhile (\c -> c /= '/' && c /= '?' && c /= '#') afterScheme
      afterUserinfo = case T.breakOnEnd "@" authority of
        ("", rest) -> rest
        (_, rest)  -> rest
      host = case T.uncons afterUserinfo of
        Just ('[', rest) ->
          case T.breakOn "]" rest of
            (inner, close)
              | not (T.null close) -> inner
              | otherwise          -> T.takeWhile (/= ':') afterUserinfo
        _ -> T.takeWhile (/= ':') afterUserinfo
  in if T.null host then Nothing else Just (T.toLower host)
