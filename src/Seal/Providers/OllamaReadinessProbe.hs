{-# LANGUAGE OverloadedStrings #-}
module Seal.Providers.OllamaReadinessProbe
  ( OllamaProbes (..)
  , ProbesConfig (..)
  , defaultProbesConfig
  , defaultTtlMicro
  , maxConcurrentProbes
  , ollamaSectionNames
  , mkOllamaProbes
  , bodyCapBytes
  , parseTagsBody
  , probeOnce
  , readTotalRam
  , memTotalPath
  ) where

import Control.Concurrent (forkIO)
import Control.Exception (SomeException, try)
import Control.Monad (forM_, void, when)
import Data.Aeson (Value, eitherDecodeStrict', withObject, (.!=), (.:), (.:?))
import Data.Aeson.Types (Parser, parseEither)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Lazy qualified as BL
import Data.IORef
  ( IORef, atomicModifyIORef', newIORef, readIORef, writeIORef )
import Data.Either (fromRight)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Set (Set)
import Data.Set qualified as Set
import Data.Text (Text)
import Data.Text qualified as T
import Data.Time.Clock (UTCTime, diffUTCTime, getCurrentTime)
import Data.Word (Word64)
import Network.HTTP.Client
  ( BodyReader, HttpException, Manager, Request (..), brReadSome
  , responseBody, responseStatus, responseTimeoutMicro, withResponse )
import Network.HTTP.Types.Status (statusCode)
import System.Directory (findExecutable)
import System.Info (os)
import System.Process (readProcess)

import Seal.Config.File (RuntimeConfig, providerBaseUrl)
import Seal.Providers.Ollama (defaultOllamaBaseUrl)
import Seal.Providers.Registry
  ( KnownProvider (..), customProviderNames, resolvedKind )
import Seal.Providers.OllamaReadiness
  ( OllamaHostKind (..), OllamaProbe (..), OllamaProbeError (..)
  , OllamaReadiness (..), OllamaTag (..), classifyOllamaReadiness
  , classifyProbeFailure, hostKindFor, parseMemTotal, probeTargetFor
  , probeTimeoutMicro, singleFlightKey )

data ProbesConfig = ProbesConfig
  { pcManager      :: Manager
  , pcReadConfig   :: IO RuntimeConfig
  , pcTimeoutMicro :: Int
  , pcTtlMicro     :: Int
  , pcNow          :: IO UTCTime
  , pcIsExecutable :: Text -> IO (Maybe FilePath)
    -- ^ @findExecutable@ seam: tests must not consult the real PATH.
  , pcTotalRam     :: IO (Maybe Word64)
  , pcOnChange     :: IO ()
  }

defaultProbesConfig :: Manager -> IO RuntimeConfig -> ProbesConfig
defaultProbesConfig mgr loadCfg = ProbesConfig
  { pcManager      = mgr
  , pcReadConfig   = loadCfg
  , pcTimeoutMicro = probeTimeoutMicro
  , pcTtlMicro     = defaultTtlMicro
  , pcNow          = getCurrentTime
  , pcIsExecutable = findExecutable . T.unpack
  , pcTotalRam     = readTotalRam
  , pcOnChange     = pure ()
  }

defaultTtlMicro :: Int
defaultTtlMicro = 30_000_000

data OllamaProbes = OllamaProbes
  { oprReadiness :: Text -> IO OllamaReadiness
  , oprRefresh   :: IO ()
  , oprTotalRam  :: IO (Maybe Word64)
  }

data Entry = Entry
  { eReadiness :: !OllamaReadiness
  , eFetchedAt :: !(Maybe UTCTime)
  , eModels    :: ![Text]
  }

data CacheState = CacheState
  { csEntries   :: !(Map Text Entry)
  , csProbedUrl :: !(Map Text Text)
  , csInFlight  :: !(Set Text)
  }

maxConcurrentProbes :: Int
maxConcurrentProbes = 4

mkOllamaProbes :: ProbesConfig -> IO OllamaProbes
mkOllamaProbes cfg = do
  cache    <- newIORef CacheState
    { csEntries = Map.empty, csProbedUrl = Map.empty, csInFlight = Set.empty }
  ramCache <- newIORef Nothing
  pure OllamaProbes
    { oprReadiness = readWithRefresh cfg cache
    , oprRefresh   = refreshAll cfg cache
    , oprTotalRam  = memoisedRam cfg ramCache
    }

instanceUrl :: RuntimeConfig -> Text -> Maybe Text
instanceUrl cfg name
  | resolvedKind cfg name /= Just OllamaProvider = Nothing
  | otherwise = case providerBaseUrl cfg name of
      Just u | not (T.null u) -> Just u
      _ -> if name == "ollama" then Just defaultOllamaBaseUrl else Nothing

ollamaSectionNames :: RuntimeConfig -> [Text]
ollamaSectionNames cfg =
  "ollama" : [ name
             | name <- customProviderNames cfg
             , resolvedKind cfg name == Just OllamaProvider
             ]

readWithRefresh :: ProbesConfig -> IORef CacheState -> Text -> IO OllamaReadiness
readWithRefresh cfg cache name = do
  runtimeCfg <- pcReadConfig cfg
  case instanceUrl runtimeCfg name of
    Nothing -> pure RdPending
    Just url -> do
      st0 <- readIORef cache
      let key = singleFlightKey url
      case Map.lookup name (csProbedUrl st0) of
        Just probed | probed /= key -> do
          refreshOne cfg cache name url
          st <- readIORef cache
          pure $ case Map.lookup name (csProbedUrl st) of
            Just u | u == key -> maybe RdPending eReadiness (Map.lookup name (csEntries st))
            _                 -> RdPending
        _ -> readCached cfg cache name url st0

readCached :: ProbesConfig -> IORef CacheState -> Text -> Text -> CacheState -> IO OllamaReadiness
readCached cfg cache name url st = do
  now <- pcNow cfg
  let entry = Map.lookup name (csEntries st)
      ageMicro = fmap (micros . diffUTCTime now) (entry >>= eFetchedAt)
      stale = case ageMicro of
        Nothing   -> True
        Just age  -> age >= fromIntegral (pcTtlMicro cfg)
      current = maybe RdPending eReadiness entry
  when stale (void (forkIO (refreshOne cfg cache name url)))
  pure current

micros :: RealFrac a => a -> Integer
micros d = round (d * 1_000_000)

refreshOne :: ProbesConfig -> IORef CacheState -> Text -> Text -> IO ()
refreshOne cfg cache name url = do
  let key = singleFlightKey url
      slot = name <> "\0" <> key
  claimed <- claimSlot cache slot
  when claimed $ do
    result <- try (probeWithModels cfg url) :: IO (Either SomeException (OllamaReadiness, [Text]))
    now <- pcNow cfg
    let (readiness, models) = fromRight (RdUnknown, []) result
    changed <- atomicModifyIORef' cache $ \old ->
      let prev = Map.lookup name (csEntries old)
          entry = Entry { eReadiness = readiness, eFetchedAt = Just now, eModels = models }
          was = maybe (RdPending, []) (\e -> (eReadiness e, eModels e)) prev
      in ( old { csEntries   = Map.insert name entry (csEntries old)
               , csProbedUrl = Map.insert name key (csProbedUrl old)
               , csInFlight  = Set.delete slot (csInFlight old)
               }
         , was /= (readiness, models) )
    when changed (pcOnChange cfg)

refreshAll :: ProbesConfig -> IORef CacheState -> IO ()
refreshAll cfg cache = do
  runtimeCfg <- pcReadConfig cfg
  forM_ [ (n, u) | n <- ollamaSectionNames runtimeCfg, Just u <- [instanceUrl runtimeCfg n] ] $ \(n, u) ->
    void (forkIO (refreshOne cfg cache n u))

claimSlot :: IORef CacheState -> Text -> IO Bool
claimSlot cache slot = atomicModifyIORef' cache $ \st ->
  if Set.member slot (csInFlight st) || Set.size (csInFlight st) >= maxConcurrentProbes
    then (st, False)
    else (st { csInFlight = Set.insert slot (csInFlight st) }, True)

probeOnce :: ProbesConfig -> Text -> IO OllamaReadiness
probeOnce cfg baseUrl = fst <$> probeWithModels cfg baseUrl

probeWithModels :: ProbesConfig -> Text -> IO (OllamaReadiness, [Text])
probeWithModels cfg baseUrl = case hostKindFor baseUrl of
  OhCloud -> pure (RdCloud, [])
  kind -> do
    binary <- binaryPresent cfg kind
    ram    <- pcTotalRam cfg
    tags   <- case probeTargetFor baseUrl of
      Left _    -> pure (Left OpeBlocked)
      Right req -> probeTagsWith cfg req
    pure ( classifyOllamaReadiness OllamaProbe
             { opHostKind      = kind
             , opTags          = tags
             , opBinaryPresent = binary
             , opTotalRam      = ram
             }
         , either (const []) (map otName) tags )

binaryPresent :: ProbesConfig -> OllamaHostKind -> IO Bool
binaryPresent cfg kind = case kind of
  OhDefaultLoopback -> isJustPath <$> pcIsExecutable cfg "ollama"
  OhLoopback        -> isJustPath <$> pcIsExecutable cfg "ollama"
  _                 -> pure False
  where
    isJustPath (Just _) = True
    isJustPath Nothing  = False

probeTagsWith :: ProbesConfig -> Request -> IO (Either OllamaProbeError [OllamaTag])
probeTagsWith cfg req0 = do
  let req = req0 { responseTimeout = responseTimeoutMicro (pcTimeoutMicro cfg) }
  result <- try (readCapped (pcManager cfg) req) :: IO (Either HttpException (Int, ByteString))
  pure $ case result of
    Left e                    -> Left (classifyProbeFailure e)
    Right (code, body)        -> decodeStatus code body

readCapped :: Manager -> Request -> IO (Int, ByteString)
readCapped mgr req = withResponse req mgr $ \resp -> do
  let code = statusCode (responseStatus resp)
  if code < 200 || code > 299
    then do
      _ <- drainCapped (responseBody resp)
      pure (code, BS.empty)
    else do
      body <- drainCapped (responseBody resp)
      pure (code, BL.toStrict body)

drainCapped :: BodyReader -> IO BL.ByteString
drainCapped br = go BL.empty
  where
    go acc
      | BL.length acc > fromIntegral bodyCapBytes = pure acc
      | otherwise = do
          chunk <- brReadSome br 32768
          if BL.null chunk
            then pure acc
            else go (acc <> chunk)

decodeStatus :: Int -> ByteString -> Either OllamaProbeError [OllamaTag]
decodeStatus code body
  | code < 200 || code > 299  = Left (OpeHttp code)
  | BS.length body > bodyCapBytes = Left OpeBadResponse
  | otherwise = case parseTagsBody body of
      Left _  -> Left OpeBadResponse
      Right t -> Right t

bodyCapBytes :: Int
bodyCapBytes = 256 * 1024

parseTagsBody :: ByteString -> Either Text [OllamaTag]
parseTagsBody raw = do
  value <- either (Left . T.pack) Right (eitherDecodeStrict' raw)
  either (Left . T.pack) Right (parseEither parseTags value)

parseTags :: Value -> Parser [OllamaTag]
parseTags = withObject "tags" $ \o -> do
  models <- o .:? "models" .!= []
  traverse parseOne models
  where
    parseOne = withObject "model" $ \m ->
      OllamaTag <$> m .: "name" <*> m .:? "size" <*> m .:? "remote_host"

memoisedRam :: ProbesConfig -> IORef (Maybe Word64) -> IO (Maybe Word64)
memoisedRam cfg ref = do
  cached <- readIORef ref
  case cached of
    Just r  -> pure (Just r)
    Nothing -> do
      r <- pcTotalRam cfg
      case r of
        Just v  -> writeIORef ref (Just v)
        Nothing -> pure ()
      pure r

readTotalRam :: IO (Maybe Word64)
readTotalRam
  | os == "darwin" = readSysctlMem
  | otherwise = readProcMemTotal

readSysctlMem :: IO (Maybe Word64)
readSysctlMem = do
  r <- try (readProcess "/usr/sbin/sysctl" ["-n", "hw.memsize"] "")
  case r of
    Right out -> pure (parseWord64 out)
    Left (_ :: SomeException) -> do
      r2 <- try (readProcess "sysctl" ["-n", "hw.memsize"] "")
      case r2 of
        Right out -> pure (parseWord64 out)
        Left (_ :: SomeException) -> pure Nothing

parseWord64 :: String -> Maybe Word64
parseWord64 s = case reads (filter (`notElem` ("\r\n " :: String)) s) of
  [(n, "")] -> Just n
  _         -> Nothing

readProcMemTotal :: IO (Maybe Word64)
readProcMemTotal = do
  r <- try (readFile memTotalPath)
  pure $ case r of
    Left (_ :: SomeException) -> Nothing
    Right contents -> firstMatch (map (parseMemTotal . T.pack) (lines contents))

firstMatch :: [Maybe Word64] -> Maybe Word64
firstMatch [] = Nothing
firstMatch (Just v : _) = Just v
firstMatch (Nothing : rest) = firstMatch rest

memTotalPath :: FilePath
memTotalPath = "/proc/meminfo"

