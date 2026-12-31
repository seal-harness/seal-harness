{-# LANGUAGE OverloadedStrings #-}
-- | The I/O half of Ollama readiness: the HTTP probe, the TTL cache, the
-- single-flight gate, the binary lookup and the RAM reader.
--
-- == The rules this module exists to enforce
--
-- 1. /Keyless./ Every request comes from
--    'Seal.Providers.OllamaReadiness.probeTargetFor', never through
--    @withHeaders@. The vault key cannot reach an operator-set @base_url@
--    because no code path here can read the vault at all — there is no
--    'Seal.Security.Vault.VaultHandle' anywhere in this module's interface.
--
-- 2. /The provider manager, never the gateway manager./ The manager is a
--    parameter ('pcManager'). @gatewayManager@ installs a
--    @managerModifyRequest@ that stamps @Authorization: Bearer \<service
--    token\>@ onto every request; building the probe on it would ship that
--    token to an operator-set URL. The wiring site passes the provider
--    manager, and a test constructs the factory over a manager that stamps a
--    sentinel header to prove the factory honours whatever it is given.
--
-- 3. /Bounded, twice./ A short per-request timeout (default 2 s) and a 256 KiB
--    accumulating body cap. The timeout is a liveness requirement, not a
--    nicety: a probe refused by the concurrency ceiling is simply retried on
--    the next TTL tick, but a probe that never returns would hold its (name,
--    url) slot forever and starve that instance's later refreshes.
--
-- 4. /Never inline./ A request handler reads the cached 'IORef' and returns; it
--    never performs the outbound call. Refreshes happen out of band.
--
-- All seams are fields of 'ProbesConfig' rather than positional arguments:
-- production calls 'defaultProbesConfig' and tests override only the field
-- under test. That is what makes the timeout, TTL, clock, PATH lookup and RAM
-- reader hermetically testable — no real network, no real PATH, no 30 s sleeps.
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

-- | The seam record. Every field is a seam so each rule above is testable in
-- isolation; 'defaultProbesConfig' fills in production values.
data ProbesConfig = ProbesConfig
  { pcManager      :: Manager
    -- ^ The PROVIDER manager (the @mgr@ from @Serve.hs@), never @gatewayManager@.
  , pcReadConfig   :: IO RuntimeConfig
    -- ^ Re-read on every refresh (D2.10), so an edited @base_url@ takes effect
    --   without a restart.
  , pcTimeoutMicro :: Int
    -- ^ Per-request timeout (D2.7), default two seconds.
  , pcTtlMicro     :: Int
    -- ^ Cache TTL (D2.5), default 30 s. Injectable so a test never sleeps.
  , pcNow          :: IO UTCTime
    -- ^ Injectable clock, so TTL expiry is a unit under test, not a wait.
  , pcIsExecutable :: Text -> IO (Maybe FilePath)
    -- ^ @findExecutable@ seam: tests must not consult the real PATH.
  , pcTotalRam     :: IO (Maybe Word64)
    -- ^ RAM reader seam (WU-B's fit predicate consumes it; WU-A stores it).
  , pcOnChange     :: IO ()
    -- ^ Run after a probe whose answer differs from the stored one (the
    --   readiness or the names of the models), so open pages can be told.
  }

-- | Production seams: the only place a real manager, a real clock and a real
-- PATH lookup are wired in.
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

-- | The cache TTL: 30 s (design D2.5).
defaultTtlMicro :: Int
defaultTtlMicro = 30_000_000

-- | The read side of the seam, plus the actions behind it.
data OllamaProbes = OllamaProbes
  { oprReadiness :: Text -> IO OllamaReadiness
    -- ^ The readiness of ONE instance, by NAME. Returns the cached value
    --   /immediately/, kicking an async refresh when the entry is older than
    --   the TTL. Blocks on the network only for the first read after that
    --   instance's address changed (one probe, bounded by its timeout), so an
    --   answer about the old address is never given. A name whose kind is not
    --   Ollama answers 'RdPending' with no probe and no cache entry.
  , oprRefresh   :: IO ()
    -- ^ Forks one probe per Ollama section and returns immediately. The
    --   startup warm and the TTL tick.
  , oprTotalRam  :: IO (Maybe Word64)
    -- ^ Memoised on success (WU-B).
  }

-- | One instance's cached answer.
data Entry = Entry
  { eReadiness :: !OllamaReadiness
  , eFetchedAt :: !(Maybe UTCTime)
  , eModels    :: ![Text]        -- ^ the model names the stored answer saw
  }

-- | The cache's mutable state. Every transition goes through
-- 'atomicModifyIORef'' — never read-then-write, the race this repo has already
-- been bitten by once (@claimToolCallIds@).
--
-- The entry is keyed by NAME (with the URL kept beside it), never by URL:
-- keying purely by URL deletes the only state that tells "this name's address
-- changed" apart from "never probed".
data CacheState = CacheState
  { csEntries   :: !(Map Text Entry)   -- ^ keyed by instance name
  , csProbedUrl :: !(Map Text Text)    -- ^ name -> the URL its entry came from
  , csInFlight  :: !(Set Text)         -- ^ the (name, url) keys probing NOW
  }

-- | The global ceiling on concurrent probes. Per-key slots let two different
-- instances probe independently; this bounds the total so the per-TTL fan-out
-- cannot turn into N simultaneous outbound requests.
maxConcurrentProbes :: Int
maxConcurrentProbes = 4

-- | Build the seam. The returned actions close over one cache, so two sessions
-- observing one daemon cannot disagree, and the startup warm and the handlers
-- share it.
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

-- | The URL an instance name probes, or 'Nothing' when the name is not an
-- Ollama instance at all (wrong kind, or a custom one with no address).
--
-- The built-in @ollama@ keeps 'defaultOllamaBaseUrl' when its section is
-- absent (a fresh install has @rcProviders = Map.empty@), and only a CUSTOM
-- Ollama-kind name with no @base_url@ is 'Nothing'.
instanceUrl :: RuntimeConfig -> Text -> Maybe Text
instanceUrl cfg name
  | resolvedKind cfg name /= Just OllamaProvider = Nothing
  | otherwise = case providerBaseUrl cfg name of
      Just u | not (T.null u) -> Just u
      _ -> if name == "ollama" then Just defaultOllamaBaseUrl else Nothing

-- | Every provider name whose readiness is Ollama's: the literal plus every
-- custom name whose kind is Ollama.
ollamaSectionNames :: RuntimeConfig -> [Text]
ollamaSectionNames cfg =
  "ollama" : [ name
             | name <- customProviderNames cfg
             , resolvedKind cfg name == Just OllamaProvider
             ]

-- | Read one instance's cache; kick a refresh when stale or never probed.
-- The value returned is whatever the cache holds /now/, so the caller never
-- waits — except right after that instance's address changed: the stored
-- answer is about the old address, so the new one is probed before the read
-- replies (once, bounded by the probe timeout). Otherwise a saved dead address
-- would still read as running until the TTL ran out and a second read came.
readWithRefresh :: ProbesConfig -> IORef CacheState -> Text -> IO OllamaReadiness
readWithRefresh cfg cache name = do
  runtimeCfg <- pcReadConfig cfg
  case instanceUrl runtimeCfg name of
    -- not an Ollama instance: no probe, no cache entry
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

-- | Serve the cached entry, kicking an async refresh when it is missing or
-- stale (nothing is awaited).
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

-- | Microseconds in a 'Data.Time.Clock.NominalDiffTime' (which is a
-- 'Data.Fixed.Pico'). Exact, no floating point.
micros :: RealFrac a => a -> Integer
micros d = round (d * 1_000_000)

-- | One probe pass for one instance: take the (name,url) slot atomically,
-- probe, store, release. The slot is released in both the success and the
-- failure path — a leaked slot would starve every later refresh permanently.
-- An answer that differs from the stored one runs 'pcOnChange'.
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

-- | Warm every Ollama section: one forked probe each, bounded by
-- 'maxConcurrentProbes' through the per-key slots.
refreshAll :: ProbesConfig -> IORef CacheState -> IO ()
refreshAll cfg cache = do
  runtimeCfg <- pcReadConfig cfg
  forM_ [ (n, u) | n <- ollamaSectionNames runtimeCfg, Just u <- [instanceUrl runtimeCfg n] ] $ \(n, u) ->
    void (forkIO (refreshOne cfg cache n u))

-- | Atomically take one (name,url) slot, but only when it is free AND the
-- global ceiling is not reached. A re-entry for the SAME key is a no-op.
claimSlot :: IORef CacheState -> Text -> IO Bool
claimSlot cache slot = atomicModifyIORef' cache $ \st ->
  if Set.member slot (csInFlight st) || Set.size (csInFlight st) >= maxConcurrentProbes
    then (st, False)
    else (st { csInFlight = Set.insert slot (csInFlight st) }, True)

-- | One probe: URL-shape/floor validation, then the HTTP round-trip.
probeOnce :: ProbesConfig -> Text -> IO OllamaReadiness
probeOnce cfg baseUrl = fst <$> probeWithModels cfg baseUrl

-- | One probe, with the names of the models the daemon listed (none when it
-- listed none or could not be asked).
probeWithModels :: ProbesConfig -> Text -> IO (OllamaReadiness, [Text])
probeWithModels cfg baseUrl = case hostKindFor baseUrl of
  -- ollama.com is never probed (D3.2): there is nothing local to observe.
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

-- | D3.3: PATH is only meaningful for a loopback URL. Consulting it for a LAN
-- or remote host would label a Docker-hosted daemon on another machine "not
-- installed" on the strength of /our/ PATH.
binaryPresent :: ProbesConfig -> OllamaHostKind -> IO Bool
binaryPresent cfg kind = case kind of
  OhDefaultLoopback -> isJustPath <$> pcIsExecutable cfg "ollama"
  OhLoopback        -> isJustPath <$> pcIsExecutable cfg "ollama"
  _                 -> pure False
  where
    isJustPath (Just _) = True
    isJustPath Nothing  = False

-- | Run the validated request and decode the tag list. The timeout is applied
-- here from 'pcTimeoutMicro' so a test can shorten it without rebuilding the
-- request.
probeTagsWith :: ProbesConfig -> Request -> IO (Either OllamaProbeError [OllamaTag])
probeTagsWith cfg req0 = do
  let req = req0 { responseTimeout = responseTimeoutMicro (pcTimeoutMicro cfg) }
  result <- try (readCapped (pcManager cfg) req) :: IO (Either HttpException (Int, ByteString))
  pure $ case result of
    Left e                    -> Left (classifyProbeFailure e)
    Right (code, body)        -> decodeStatus code body

-- | One GET, with the body read as an /accumulating/ loop until 'BS.empty' or
-- 'bodyCapBytes'. A single 'brReadSome' may return short and would truncate a
-- healthy remote daemon into a permanent @unknown@; reading past the cap is
-- 'HttpException'→'OpeBadResponse' territory, so the cap is signalled by
-- returning the over-long body and letting 'decodeStatus' reject it.
--
-- http-client's 'withResponse' plus a manual loop is what makes the cap
-- enforceable; 'httpLbs' would read the whole body first.
readCapped :: Manager -> Request -> IO (Int, ByteString)
readCapped mgr req = withResponse req mgr $ \resp -> do
  let code = statusCode (responseStatus resp)
  if code < 200 || code > 299
    then do
      -- A non-2xx body is still bounded, but only its presence matters: the
      -- status is the payload.
      _ <- drainCapped (responseBody resp)
      pure (code, BS.empty)
    else do
      body <- drainCapped (responseBody resp)
      pure (code, BL.toStrict body)

-- | Accumulate until end-of-body or the cap, whichever comes first. Stops one
-- chunk past the cap so 'decodeStatus' can tell "exactly at the cap" (fine)
-- from "over it" (reject).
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

-- | Decide from the status and the (already bounded) body.
decodeStatus :: Int -> ByteString -> Either OllamaProbeError [OllamaTag]
decodeStatus code body
  | code < 200 || code > 299  = Left (OpeHttp code)
  | BS.length body > bodyCapBytes = Left OpeBadResponse
  | otherwise = case parseTagsBody body of
      Left _  -> Left OpeBadResponse
      Right t -> Right t

-- | The 256 KiB body cap (D2.3). A hostile or broken daemon cannot make the
-- gateway allocate without bound.
bodyCapBytes :: Int
bodyCapBytes = 256 * 1024

-- | Decode @{"models":[{"name":"..."}]}@. Pure, so the wire shape is testable
-- without a listener. An absent @models@ key is an empty list (a daemon with
-- nothing pulled is a real, reportable state); an entry without a @name@ makes
-- the whole body malformed, because a tag list we cannot fully trust is worse
-- than "unknown".
parseTagsBody :: ByteString -> Either Text [OllamaTag]
parseTagsBody raw = do
  value <- either (Left . T.pack) Right (eitherDecodeStrict' raw)
  either (Left . T.pack) Right (parseEither parseTags value)

parseTags :: Value -> Parser [OllamaTag]
parseTags = withObject "tags" $ \o -> do
  models <- o .:? "models" .!= []
  traverse parseOne models
  where
    -- `size` and `remote_host` are both optional: a daemon build may omit
    -- either, and an absent field must become `Nothing` (no evidence) rather
    -- than a decode failure, or a single odd model would collapse the whole
    -- list into "unknown" (design D5.3).
    parseOne = withObject "model" $ \m ->
      OllamaTag <$> m .: "name" <*> m .:? "size" <*> m .:? "remote_host"

-- | Memoise the RAM reader, but /only/ on success: a transient PATH miss must
-- not permanently disable the judgement (WU-B DoD 9).
--
-- The "only on success" half is guaranteed by the representation, which is
-- worth stating so the missing guard does not read as an oversight: the cache
-- is a @Maybe Word64@, so there is no way to record "I fetched this and got
-- Nothing". A miss simply leaves the ref empty and the next call retries. The
-- test below therefore pins the /observed/ behaviour (a miss does not
-- short-circuit) rather than an unreachable branch.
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

-- | Total RAM in bytes. macOS reads @sysctl -n hw.memsize@ (absolute path
-- first, because @\/usr\/sbin@ is often absent from a launchd or GUI gateway's
-- PATH; then a plain-PATH retry); Linux reads @MemTotal@ from @\/proc\/meminfo@.
-- Any failure is 'Nothing', which degrades safely to "assume usable".
readTotalRam :: IO (Maybe Word64)
readTotalRam
  | os == "darwin" = readSysctlMem
  | otherwise = readProcMemTotal

-- | @\/usr\/sbin\/sysctl -n hw.memsize@, falling back to a plain-PATH
-- @sysctl@. 'readProcess' is a fixed-argv invocation of a specific trusted
-- binary (no shell, no operator-supplied argument), matching the precedent of
-- 'Seal.Tls.Cert' and friends.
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

-- | Linux: @MemTotal@ from @\/proc\/meminfo@.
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

