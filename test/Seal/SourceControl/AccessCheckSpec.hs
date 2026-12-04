{-# LANGUAGE OverloadedStrings #-}
-- | The repository access check: the pure classifier, the probe target, the
-- request it sends, and how every answer and failure becomes a fixed cause.
-- No test reaches the network: the send function is a fake.
module Seal.SourceControl.AccessCheckSpec (spec) where

import Control.Concurrent (forkIO, myThreadId, threadDelay, yield)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, readMVar, takeMVar)
import Control.Exception (toException)
import Control.Monad (forM_, replicateM)
import Data.Aeson (encode, object, (.=))
import GHC.Conc (ThreadStatus (..), threadStatus)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64 qualified as B64
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Lazy qualified as BL
import Data.CaseInsensitive qualified as CI
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.List (nub)
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Client
  ( HttpException (..), HttpExceptionContent (..), Request, defaultRequest
  , host, method, path, port, queryString, redirectCount, requestHeaders
  , responseTimeout, secure )
import Network.HTTP.Client.Internal (ResponseTimeout (..))
import Network.HTTP.Types (ResponseHeaders)
import Test.Hspec
import Test.Hspec.QuickCheck (prop)
import Test.QuickCheck
import Text.Printf (printf)

import Seal.Security.Vault (VaultHandle)
import Seal.Security.Vault.Age (VaultError (..))
import Seal.SourceControl.AccessCheck
import Seal.SourceControl.Clone (CloneError (..), renderPatHeader)
import Seal.SourceControl.RefAdvert (RefAdvert (..))
import Seal.SourceControl.Repo (RepoCredential (..), SourceRepo (..), VcsKind (..), mkRepoId)
import Seal.TestHelpers.FakeVault (makeFakeVault, makeLockedVault)
import Seal.Tools.Args (branchNameText)

-- ---------------------------------------------------------------------------
-- Fixtures
-- ---------------------------------------------------------------------------

repoWith :: Text -> RepoCredential -> SourceRepo
repoWith url cred = SourceRepo
  { srId = either (error . T.unpack) id (mkRepoId "demo")
  , srUrl = url
  , srVcsKind = VcsGitHub
  , srCredential = cred
  , srDeployKeyPublic = Nothing
  , srKeyfilePath = Nothing
  }

patRepo :: SourceRepo
patRepo = repoWith "https://github.com/acme/widgets.git" (CredPat "seal-pat-demo")

botRepo :: SourceRepo
botRepo = repoWith "https://github.com/acme/widgets.git" (CredMachineUser "seal-bot-demo" "acme-bot")

deployRepo :: SourceRepo
deployRepo = repoWith "git@github.com:acme/widgets.git" (CredDeployKey "seal-deploy_key-demo")

sentinel :: ByteString
sentinel = "SENTINEL-ghp-0123456789abcdef"

advertisement :: ByteString
advertisement = "001e# service=git-upload-pack\n0000"

-- | One pkt-line: its length in four hex digits, then the line.
pkt :: ByteString -> ByteString
pkt b = BC.pack (printf "%04x" (BS.length b + 4)) <> b

reply :: Int -> ResponseHeaders -> ByteString -> ProbeReply
reply s hs b = ProbeReply { _probeReply_status = s, _probeReply_headers = hs, _probeReply_body = b }

gitHeaders :: ResponseHeaders
gitHeaders = [("Content-Type", "application/x-git-upload-pack-advertisement")]

-- | Deps whose vault holds the sentinel token and whose send answers with
-- the given function. The clock counts 7 ms per read.
depsWith :: VaultHandle -> (Request -> IO (Either HttpException ProbeReply)) -> IO AccessCheckDeps
depsWith vh send = do
  tick <- newIORef (0 :: Integer)
  pure AccessCheckDeps
    { _accessCheck_send = const send
    , _accessCheck_vault = pure (Just vh)
    , _accessCheck_lsRemote = \_ -> pure (Left (CloneGitFailed 128))
    , _accessCheck_clockMs = fromIntegral <$> atomicModifyIORef' tick (\t -> (t + 7, t))
    , _accessCheck_timeoutMicros = 2000000
    }

tokenVault :: IO VaultHandle
tokenVault = makeFakeVault [("seal-pat-demo", sentinel), ("seal-bot-demo", sentinel)]

answering :: ProbeReply -> Request -> IO (Either HttpException ProbeReply)
answering r _ = pure (Right r)

failing :: HttpExceptionContent -> Request -> IO (Either HttpException ProbeReply)
failing c req = pure (Left (HttpExceptionRequest req c))

-- | Everything a check result can show: the JSON the browser gets and the
-- log line the gateway writes.
outputs :: SourceRepo -> AccessResult -> [BL.ByteString]
outputs r a = [encode (accessResultJson a), BL.fromStrict (TE.encodeUtf8 (accessLogLine r a))]

containsBytes :: ByteString -> BL.ByteString -> Bool
containsBytes needle hay = not (BS.null needle) && needle `BS.isInfixOf` BL.toStrict hay

allCauses :: [AccessCause]
allCauses = [minBound .. maxBound]

-- ---------------------------------------------------------------------------
-- Generators (bounded)
-- ---------------------------------------------------------------------------

genHeaderValue :: Gen ByteString
genHeaderValue = BC.pack <$> resize 40 (listOf (elements (['a' .. 'z'] <> ['0' .. '9'] <> "-/;= ")))

genHeaders :: Gen ResponseHeaders
genHeaders = do
  n <- chooseInt (0, 5)
  replicateM n $ do
    name <- elements ["Content-Type", "X-GitHub-SSO", "x-ratelimit-remaining", "Location", "Server", "X-Other"]
    v <- oneof [genHeaderValue, pure "0", pure "application/x-git-upload-pack-advertisement"]
    pure (CI.mk name, v)

genBody :: Gen ByteString
genBody = oneof
  [ pure advertisement
  , BS.pack <$> resize 200 (listOf arbitrary)
  , pure "<html>sign in</html>"
  ]

-- ---------------------------------------------------------------------------
-- Spec
-- ---------------------------------------------------------------------------

spec :: Spec
spec = describe "Seal.SourceControl.AccessCheck" $ do

  describe "classifyProbe (status table)" $ do
    it "200 with a git upload-pack advertisement can read" $
      classifyProbe (reply 200 gitHeaders advertisement) `shouldBe` Right ()
    it "200 with HTML is an unexpected answer" $
      classifyProbe (reply 200 [("Content-Type", "text/html")] "<html>login</html>") `shouldBe` Left AccessUnexpected
    it "200 with the git content type but another body is an unexpected answer" $
      classifyProbe (reply 200 gitHeaders "<html>") `shouldBe` Left AccessUnexpected
    it "401 is a rejected token" $
      classifyProbe (reply 401 [] "") `shouldBe` Left AccessTokenRejected
    it "403 with X-GitHub-SSO needs single sign-on" $
      classifyProbe (reply 403 [("X-GitHub-SSO", "required; url=https://github.com/orgs/x/sso")] "") `shouldBe` Left AccessSsoRequired
    it "403 with no requests left is rate limited" $
      classifyProbe (reply 403 [("X-RateLimit-Remaining", "0")] "") `shouldBe` Left AccessRateLimited
    it "plain 403 is forbidden" $
      classifyProbe (reply 403 [] "") `shouldBe` Left AccessForbidden
    it "429 is rate limited" $
      classifyProbe (reply 429 [] "") `shouldBe` Left AccessRateLimited
    it "404 is not found" $
      classifyProbe (reply 404 [] "") `shouldBe` Left AccessNotFound
    forM_ [301, 302, 307, 308] $ \s ->
      it (show s <> " is moved (redirects are not followed)") $
        classifyProbe (reply s [("Location", "https://github.com/acme/other.git/info/refs")] "") `shouldBe` Left AccessMoved
    forM_ [500, 502, 503] $ \s ->
      it (show s <> " is a host error") $
        classifyProbe (reply s [] "") `shouldBe` Left AccessHostError
    it "another 4xx is an unexpected answer" $
      classifyProbe (reply 418 [] "") `shouldBe` Left AccessUnexpected

  describe "classifyProbe (properties)" $ do
    prop "is total over every status with bounded headers and body" $
      forAll (chooseInt (100, 599)) $ \s -> forAll genHeaders $ \hs -> forAll genBody $ \b ->
        classifyProbe (reply s hs b) `elem` (Right () : map Left allCauses)
    prop "only a 200 can read" $
      forAll (chooseInt (100, 599)) $ \s -> forAll genHeaders $ \hs -> forAll genBody $ \b ->
        s /= 200 ==> classifyProbe (reply s hs b) =/= Right ()

  describe "cause codes" $ do
    it "wire names are distinct" $
      length (nub (map accessCauseWire allCauses)) `shouldBe` length allCauses
    it "wire names are the documented ones" $
      map accessCauseWire allCauses `shouldBe`
        [ "token-rejected", "not-found", "forbidden", "sso-required", "rate-limited", "moved"
        , "host-error", "unexpected-answer", "unreachable", "timed-out", "secret-missing"
        , "key-not-accepted", "unsupported" ]
    it "every cause has a headline" $
      forM_ allCauses $ \c -> accessHeadline c `shouldNotBe` ""

  describe "mkProbeTarget" $ do
    it "accepts a token repository on github.com and builds the info/refs address" $
      fmap probeUrl (mkProbeTarget patRepo)
        `shouldBe` Right "https://github.com/acme/widgets.git/info/refs?service=git-upload-pack"
    it "accepts an address without .git" $
      fmap probeUrl (mkProbeTarget (patRepo { srUrl = "https://github.com/acme/widgets" }))
        `shouldBe` Right "https://github.com/acme/widgets.git/info/refs?service=git-upload-pack"
    it "rewrites an SSH-form address of a token repository to HTTPS, as the clone does" $
      fmap probeUrl (mkProbeTarget (patRepo { srUrl = "git@github.com:acme/widgets.git" }))
        `shouldBe` Right "https://github.com/acme/widgets.git/info/refs?service=git-upload-pack"
    it "refuses plain http" $
      mkProbeTarget (patRepo { srUrl = "http://github.com/acme/widgets.git" }) `shouldBe` Left AccessUnsupported
    it "refuses a host outside the allow-list" $
      mkProbeTarget (patRepo { srUrl = "https://gitlab.com/acme/widgets.git" }) `shouldBe` Left AccessUnsupported
    it "refuses a plain git server" $
      mkProbeTarget (patRepo { srVcsKind = VcsGit }) `shouldBe` Left AccessUnsupported
    it "refuses a deploy-key repository (it is checked over SSH)" $
      mkProbeTarget deployRepo `shouldBe` Left AccessUnsupported
    forM_ [ "https://github.com/-x/widgets.git", "https://github.com/acme/../widgets.git"
          , "https://github.com/acme/wid@gets.git", "https://github.com/acme/widgets?x=1"
          , "https://github.com/acme/widgets#frag", "https://github.com/acme/wid%2fgets.git"
          , "https://user:pw@github.com/acme/widgets.git", "https://github.com/acme/.hidden.git"
          , "https://github.com/acme/widgets/extra.git", "https://github.com:8443/acme/widgets.git"
          , "https://github.com/acme/" ] $ \u ->
      it ("refuses " <> T.unpack u) $
        mkProbeTarget (patRepo { srUrl = u }) `shouldBe` Left AccessUnsupported
    prop "the probe address never carries credentials or a token" $
      forAll (elements ["acme", "a-b", "x9"]) $ \o -> forAll (elements ["w", "w.x", "w_y-z"]) $ \n ->
        case mkProbeTarget (patRepo { srUrl = "https://github.com/" <> o <> "/" <> n <> ".git" }) of
          Left _ -> property False
          Right t -> property (not (T.isInfixOf "@" (probeUrl t)) && not (T.isInfixOf (TE.decodeUtf8 sentinel) (probeUrl t)))

  describe "the request it sends" $ do
    let captureFor r = do
          vh <- tokenVault
          seen <- newIORef []
          deps <- depsWith vh (\req -> modifyIORef' seen (req :) >> pure (Right (reply 200 gitHeaders advertisement)))
          res <- checkRepoAccess deps r
          reqs <- readIORef seen
          pure (res, reqs)
    it "uses exactly the clone's Authorization header (token sign-in)" $ do
      (_, reqs) <- captureFor patRepo
      [ "Authorization: " <> TE.decodeUtf8 v | req <- reqs, (k, v) <- requestHeaders req, k == "Authorization" ]
        `shouldBe` [renderPatHeader patRepo sentinel]
    it "uses exactly the clone's Authorization header (bot account)" $ do
      (_, reqs) <- captureFor botRepo
      [ "Authorization: " <> TE.decodeUtf8 v | req <- reqs, (k, v) <- requestHeaders req, k == "Authorization" ]
        `shouldBe` [renderPatHeader botRepo sentinel]
    it "is one HTTPS GET to github.com that follows no redirect and has a timeout" $ do
      (_, reqs) <- captureFor patRepo
      length reqs `shouldBe` 1
      forM_ reqs $ \req -> do
        method req `shouldBe` "GET"
        secure req `shouldBe` True
        host req `shouldBe` "github.com"
        port req `shouldBe` 443
        path req `shouldBe` "/acme/widgets.git/info/refs"
        queryString req `shouldBe` "?service=git-upload-pack"
        redirectCount req `shouldBe` 0
        responseTimeout req `shouldBe` ResponseTimeoutMicro probeTimeoutMicros
    it "puts the token nowhere but the Authorization header" $ do
      (_, reqs) <- captureFor patRepo
      forM_ reqs $ \req -> do
        BS.isInfixOf sentinel (host req <> path req <> queryString req) `shouldBe` False
        [ k | (k, v) <- requestHeaders req, k /= "Authorization", BS.isInfixOf sentinel v ] `shouldBe` []
    it "reports how and how long on success" $ do
      (res, _) <- captureFor patRepo
      res `shouldBe` Right (AccessOk AccessOverHttps 7)

  describe "checkRepoAccess (token)" $ do
    let run send = do
          vh <- tokenVault
          deps <- depsWith vh send
          checkRepoAccess deps patRepo
    it "maps a 401 to token-rejected" $
      run (answering (reply 401 [] "Bad credentials")) `shouldReturn` Right (AccessFailed AccessTokenRejected)
    it "maps a response timeout to timed-out" $
      run (failing ResponseTimeout) `shouldReturn` Right (AccessFailed AccessTimedOut)
    it "maps a connect timeout to timed-out" $
      run (failing ConnectionTimeout) `shouldReturn` Right (AccessFailed AccessTimedOut)
    it "maps a connection failure to unreachable" $
      run (failing (ConnectionFailure (toException (userError "dns")))) `shouldReturn` Right (AccessFailed AccessUnreachable)
    it "maps a TLS or socket failure to unreachable" $
      run (failing (InternalException (toException (userError "tls")))) `shouldReturn` Right (AccessFailed AccessUnreachable)
    it "maps a send that never answers to timed-out" $ do
      vh <- tokenVault
      deps <- depsWith vh (\_ -> threadDelay 5000000 >> pure (Right (reply 200 gitHeaders advertisement)))
      checkRepoAccess deps { _accessCheck_timeoutMicros = 20000 } patRepo `shouldReturn` Right (AccessFailed AccessTimedOut)
    it "maps a send that throws to unreachable, without showing the exception" $ do
      vh <- tokenVault
      deps <- depsWith vh (\_ -> ioError (userError (BC.unpack sentinel)))
      res <- checkRepoAccess deps patRepo
      res `shouldBe` Right (AccessFailed AccessUnreachable)
    it "a locked vault checks nothing" $ do
      vh <- makeLockedVault
      deps <- depsWith vh (answering (reply 200 gitHeaders advertisement))
      checkRepoAccess deps patRepo `shouldReturn` Left VaultLocked
    it "a vault that is not open checks nothing" $ do
      vh <- tokenVault
      deps <- depsWith vh (answering (reply 200 gitHeaders advertisement))
      checkRepoAccess deps { _accessCheck_vault = pure Nothing } patRepo `shouldReturn` Left VaultLocked
    it "a token missing from the vault is secret-missing, and nothing is sent" $ do
      vh <- makeFakeVault []
      sent <- newIORef (0 :: Int)
      deps <- depsWith vh (\_ -> modifyIORef' sent (+ 1) >> pure (Right (reply 200 gitHeaders advertisement)))
      checkRepoAccess deps patRepo `shouldReturn` Right (AccessFailed AccessSecretMissing)
      readIORef sent `shouldReturn` 0
    it "an address it can't check is unsupported, and nothing is sent" $ do
      vh <- tokenVault
      sent <- newIORef (0 :: Int)
      deps <- depsWith vh (\_ -> modifyIORef' sent (+ 1) >> pure (Right (reply 200 gitHeaders advertisement)))
      checkRepoAccess deps (patRepo { srUrl = "http://github.com/acme/widgets.git" }) `shouldReturn` Right (AccessFailed AccessUnsupported)
      readIORef sent `shouldReturn` 0

  describe "the token never appears in any output" $ do
    let b64 = B64.encode ("x-access-token:" <> sentinel)
        noToken r a = forM_ (outputs r a) $ \o -> do
          containsBytes sentinel o `shouldBe` False
          containsBytes b64 o `shouldBe` False
    it "for every cause's JSON and log line" $
      forM_ (AccessOk AccessOverHttps 12 : AccessOk AccessOverSsh 9 : map AccessFailed allCauses) (noToken patRepo)
    prop "whatever the host answers, even when it echoes the token" $
      forAll (chooseInt (100, 599)) $ \s -> forAll genHeaders $ \hs -> forAll genBody $ \b -> ioProperty $ do
        vh <- tokenVault
        deps <- depsWith vh (answering (reply s (("X-Echo", sentinel) : hs) (b <> sentinel)))
        res <- checkRepoAccess deps patRepo
        pure $ case res of
          Left _ -> property False
          Right a -> property (not (any (\o -> containsBytes sentinel o || containsBytes b64 o) (outputs patRepo a)))
    it "when the failure carries the token in its request and message" $ do
      vh <- tokenVault
      let leaky = defaultRequest { requestHeaders = [("Authorization", sentinel)] }
      forM_ [ InternalException (toException (userError (BC.unpack sentinel)))
            , ConnectionFailure (toException (userError (BC.unpack sentinel)))
            , InvalidHeader sentinel, ResponseTimeout ] $ \c -> do
        deps <- depsWith vh (\_ -> pure (Left (HttpExceptionRequest leaky c)))
        res <- checkRepoAccess deps patRepo
        either (const (expectationFailure "vault error")) (noToken patRepo) res

  describe "checkRepoAccess (deploy key)" $ do
    let runLs ls = do
          vh <- tokenVault
          deps <- depsWith vh (\_ -> expectationFailure "deploy keys send no HTTP request" >> pure (Right (reply 500 [] "")))
          checkRepoAccess deps { _accessCheck_lsRemote = const ls } deployRepo
    it "a key git accepts can read, over SSH" $
      runLs (pure (Right "abc\tHEAD")) `shouldReturn` Right (AccessOk AccessOverSsh 7)
    it "a key git refuses is key-not-accepted" $
      runLs (pure (Left (CloneGitFailed 128))) `shouldReturn` Right (AccessFailed AccessKeyNotAccepted)
    it "an ssh-agent failure is key-not-accepted" $
      runLs (pure (Left (CloneAgentError "no agent"))) `shouldReturn` Right (AccessFailed AccessKeyNotAccepted)
    it "a git that gave up in time is timed-out" $
      runLs (pure (Left CloneTimedOut)) `shouldReturn` Right (AccessFailed AccessTimedOut)
    it "a throwing ls-remote is key-not-accepted" $
      runLs (ioError (userError "agent died")) `shouldReturn` Right (AccessFailed AccessKeyNotAccepted)
    it "a locked vault checks nothing" $
      runLs (pure (Left (CloneVaultError VaultLocked))) `shouldReturn` Left VaultLocked
    it "a missing passphrase is secret-missing" $
      runLs (pure (Left (CloneVaultError (VaultKeyNotFound "k")))) `shouldReturn` Right (AccessFailed AccessSecretMissing)
    it "an unsupported host is unsupported" $
      runLs (pure (Left (CloneHostNotSupported "gitlab.com"))) `shouldReturn` Right (AccessFailed AccessUnsupported)
    it "an ls-remote that hangs is timed-out" $ do
      vh <- tokenVault
      deps <- depsWith vh (\_ -> pure (Right (reply 500 [] "")))
      let slow _ = threadDelay 5000000 >> pure (Right "late")
      checkRepoAccess deps { _accessCheck_lsRemote = slow, _accessCheck_timeoutMicros = 20000 } deployRepo
        `shouldReturn` Right (AccessFailed AccessTimedOut)

  describe "accessResultJson" $ do
    it "a pass is {ok, how, latencyMs}" $
      encode (accessResultJson (AccessOk AccessOverHttps 42)) `shouldBe` "{\"how\":\"https\",\"latencyMs\":42,\"ok\":true}"
    it "a failure is {ok, cause, error} and nothing else" $
      accessResultJson (AccessFailed AccessNotFound) `shouldBe` object
        [ "ok" .= False, "cause" .= ("not-found" :: Text), "error" .= accessHeadline AccessNotFound ]

  describe "listRepoBranches" $ do
    let refsAdvert extra =
          advertisement
            <> pkt (BC.replicate 40 'a' <> " HEAD\0multi_ack symref=HEAD:refs/heads/main\n")
            <> pkt (BC.replicate 40 'a' <> " refs/heads/dev\n")
            <> pkt (BC.replicate 40 'a' <> " refs/heads/main\n")
            <> mconcat [ pkt (BC.replicate 40 'a' <> " refs/heads/" <> e <> "\n") | e <- extra ]
            <> pkt (BC.replicate 40 'a' <> " refs/tags/v1\n")
            <> "0000"
        withSend send = do
          vh <- tokenVault
          deps <- depsWith vh (\_ -> pure (Right (reply 500 [] "")))
          limits <- newIORef []
          reqs <- newIORef []
          let deps' = deps { _accessCheck_send = \n req -> modifyIORef' limits (n :) >> modifyIORef' reqs (req :) >> send req }
          pure (deps', limits, reqs)
        namesOf = \case
          Right (BranchesOk a) -> Just (map branchNameText (_refAdvert_branches a), fmap branchNameText (_refAdvert_default a))
          _ -> Nothing
    it "lists the branches and the default from the same probe, reading up to its own limit" $ do
      (deps, limits, reqs) <- withSend (answering (reply 200 gitHeaders (refsAdvert [])))
      res <- listRepoBranches deps patRepo
      namesOf res `shouldBe` Just (["dev", "main"], Just "main")
      readIORef limits `shouldReturn` [branchesReadLimit]
      sent <- readIORef reqs
      map path sent `shouldBe` ["/acme/widgets.git/info/refs"]
      map redirectCount sent `shouldBe` [0]
      [ "Authorization: " <> TE.decodeUtf8 v | req <- sent, (k, v) <- requestHeaders req, k == "Authorization" ]
        `shouldBe` [renderPatHeader patRepo sentinel]
    it "the access check still reads only its own limit" $ do
      (deps, limits, _) <- withSend (answering (reply 200 gitHeaders advertisement))
      _ <- checkRepoAccess deps patRepo
      readIORef limits `shouldReturn` [probeReadLimit]
    it "uses the access check's causes when the host refuses" $ do
      (deps, _, _) <- withSend (answering (reply 401 [] "Bad credentials"))
      listRepoBranches deps patRepo `shouldReturn` Right (BranchesFailed AccessTokenRejected)
    it "an answer that is not an advertisement is unexpected-answer" $ do
      (deps, _, _) <- withSend (answering (reply 200 [("Content-Type", "text/html")] "<html>"))
      listRepoBranches deps patRepo `shouldReturn` Right (BranchesFailed AccessUnexpected)
    it "a locked vault lists nothing" $ do
      (deps, _, _) <- withSend (answering (reply 200 gitHeaders (refsAdvert [])))
      listRepoBranches deps { _accessCheck_vault = pure Nothing } patRepo `shouldReturn` Left VaultLocked
    it "a deploy-key repository has no list, and nothing is sent" $ do
      (deps, _, reqs) <- withSend (answering (reply 200 gitHeaders (refsAdvert [])))
      listRepoBranches deps deployRepo `shouldReturn` Right (BranchesFailed AccessUnsupported)
      length <$> readIORef reqs `shouldReturn` 0
    it "a branch named with the token is left out" $ do
      let b64 = B64.encode ("x-access-token:" <> sentinel)
      (deps, _, _) <- withSend (answering (reply 200 gitHeaders (refsAdvert [sentinel, "x" <> b64, "ok"])))
      res <- listRepoBranches deps patRepo
      namesOf res `shouldBe` Just (["dev", "main", "ok"], Just "main")
    prop "the token never appears in the JSON or the log line, whatever the host answers" $
      forAll (chooseInt (100, 599)) $ \s -> forAll genHeaders $ \hs -> forAll (elements [refsAdvert [sentinel], advertisement, "junk"]) $ \b -> ioProperty $ do
        (deps, _, _) <- withSend (answering (reply s (("X-Echo", sentinel) : hs) (b <> sentinel)))
        res <- listRepoBranches deps patRepo
        let b64 = B64.encode ("x-access-token:" <> sentinel)
        pure $ case res of
          Left _ -> property False
          Right r -> property (not (any (\o -> containsBytes sentinel o || containsBytes b64 o)
            [encode (branchesResultJson r), BL.fromStrict (TE.encodeUtf8 (branchesLogLine patRepo r))]))

  describe "branchesResultJson" $ do
    it "a list is {ok, branches, default, truncated}" $ do
      vh <- tokenVault
      deps <- depsWith vh (answering (reply 200 gitHeaders
        (advertisement <> pkt (BC.replicate 40 'a' <> " refs/heads/main\0symref=HEAD:refs/heads/main\n") <> "0000")))
      res <- listRepoBranches deps patRepo
      fmap (encode . branchesResultJson) res `shouldBe` Right "{\"branches\":[\"main\"],\"default\":\"main\",\"ok\":true,\"truncated\":false}"
    it "a failure is the access check's {ok, cause, error}" $
      branchesResultJson (BranchesFailed AccessNotFound) `shouldBe` accessResultJson (AccessFailed AccessNotFound)

  describe "singleFlight" $ do
    it "a second call while one runs shares its result instead of running again" $ do
      gate <- newSingleFlight
      runs <- newIORef (0 :: Int)
      release <- newEmptyMVar
      started <- newEmptyMVar
      let act = do
            modifyIORef' runs (+ 1)
            putMVar started ()
            readMVar release
            pure (42 :: Int)
      first <- newEmptyMVar
      _ <- forkIO (singleFlight gate ("demo" :: Text) act >>= putMVar first)
      takeMVar started
      -- Release the first call only once this thread waits on it.
      me <- myThreadId
      let releaseWhenWaiting = threadStatus me >>= \case
            ThreadBlocked _ -> putMVar release ()
            _ -> yield >> releaseWhenWaiting
      _ <- forkIO releaseWhenWaiting
      singleFlight gate "demo" (expectationFailure "ran twice" >> pure 0) `shouldReturn` 42
      takeMVar first `shouldReturn` 42
      readIORef runs `shouldReturn` 1
    it "runs again once the first call is over" $ do
      gate <- newSingleFlight
      runs <- newIORef (0 :: Int)
      let act = modifyIORef' runs (+ 1)
      singleFlight gate ("demo" :: Text) act
      singleFlight gate "demo" act
      readIORef runs `shouldReturn` 2
