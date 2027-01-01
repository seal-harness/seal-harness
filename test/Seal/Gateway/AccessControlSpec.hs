{-# LANGUAGE OverloadedStrings #-}
module Seal.Gateway.AccessControlSpec (spec) where

import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Monad (unless)
import Data.Aeson (Value (..), object, (.=))
import Data.Aeson qualified as A
import Data.Aeson.Key qualified as Key
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Bits (shiftR, (.&.))
import Data.ByteString.Builder (toLazyByteString)
import Data.IORef (atomicModifyIORef', modifyIORef', newIORef, readIORef)
import Data.ByteString (ByteString)
import Data.ByteString qualified as BS
import Data.ByteString.Base64.URL qualified as B64Url
import Data.ByteString.Lazy qualified as BL
import Data.CaseInsensitive (mk)
import Data.Foldable (for_, toList)
import Data.Map.Strict qualified as Map
import Data.Text (Text)
import Data.Text qualified as T
import Data.Text.Encoding qualified as TE
import Network.HTTP.Types
  ( Header, Status, methodDelete, methodGet, methodPost, methodPut, status409 )
import Network.HTTP.Types.Header (hSetCookie)
import Network.Wai
  ( Application, Request, Response, defaultRequest, pathInfo
  , requestHeaders, requestMethod, responseLBS, responseToStream
  , setRequestBodyChunks )
import Network.Wai.Internal (ResponseReceived (..))
import System.Directory (createDirectoryIfMissing, doesFileExist)
import System.FilePath ((</>))
import System.IO.Temp (withSystemTempDirectory)
import Test.Hspec

import Crypto.Hash (Digest, SHA256 (..), hash)
import Crypto.PubKey.ECC.ECDSA (PrivateKey, PublicKey (..), Signature (..), sign)
import Crypto.PubKey.ECC.Generate (generate)
import Crypto.PubKey.ECC.Types (CurveName (SEC_p256r1), Point (..), getCurveByName)
import Data.ByteArray (convert)

import Seal.Config.BootPlan
  ( BindCoordinates (..), BootInputs (..), BootPlan (..), CredentialsPresence (..)
  , bootPlan )
import Seal.Config.Credentials
  ( CredentialsFile (..), credentialsVersion, loadCredentials, saveCredentials )
import Seal.Config.Paths
  ( SealPaths (..), credentialsFilePath, enrollmentGrantPath, enrollmentTokenPath
  , securityFilePath )
import Seal.Config.Security
  ( AccessControlFileConfig (..), CredentialFileConfig (..), SecurityConfig (..)
  , WriteMode (PreserveCredentials), defaultSecurityConfig
  , loadSecurityConfig, saveSecurityConfig )
import Seal.Gateway.AccessControl
import Seal.Gateway.Audit (auditLogPath)
import Seal.Security.EnrollmentGrant
  ( Grant (..), GrantSource (..), MintedGrant (..), enrollGrant, loadGrantFile
  , tokenDigest )
import Seal.Gateway.Config (GatewayConfig (..), defaultGatewayConfig)
import Seal.Security.AccessControl (credentialFromFile)
import Seal.Security.WebAuthn.Types (AccessMode (..), Credential)

spec :: Spec
spec = describe "Seal.Gateway.AccessControl" $ do
  describe "the handle is built from its BootPlan" $ do
    it "serves a credential that is absent from disk, and ignores the file afterwards" $
      withHome Nothing $ \paths -> do
        let plan = BootPlan
              { bpMode      = AccessPasskey
              , bpOrigin    = Just "http://localhost:8787"
              , bpRpId      = Just "localhost"
              , bpCreds     = runtimeCreds (BS.replicate 16 0x11) (BS.replicate 64 0x02)
              , bpMintGrant = Nothing
              }
        na <- newAccessControlHandle paths plan
        accessControlMode (naHandle na) `shouldReturn` AccessPasskey
        accessControlCredentialCount (naHandle na) `shouldReturn` 1
        -- Replace the store with a different credential; the handle must not
        -- notice, in either direction.
        saveCredentials (credentialsFilePath paths)
          (CredentialsFile credentialsVersion
             (credMap (BS.replicate 16 0x22) (BS.replicate 64 0x03)))
        accessControlCredentialCount (naHandle na) `shouldReturn` 1
        (st, _, _) <- runApp (gated na) (getReq ["api", "sessions"])
        st `shouldBe` status401'

  -- Design §7.3 / §16.9: a restart must not invalidate a token the operator is
  -- holding *when a registered key can still sign in*. With nothing enrolled
  -- there is no such authority and no way back to a code that scrolled past —
  -- only the digest is stored, so a preserved grant's token can never be
  -- printed again. Boot therefore replaces it (issue #417).
  describe "boot and an outstanding grant" $ do
    it "replaces it on every boot while nothing is enrolled, and prints the new code" $
      withHome Nothing $ \paths -> do
        Right previous <- enrollGrant paths CliToken (10 * 60) False
        na <- bootHandle paths Nothing Map.empty
        token <- setupCodeOf na
        case naGrant na of
          Nothing -> expectationFailure "boot reported no grant"
          Just banner -> gbFresh banner `shouldBe` True
        loaded <- loadGrantFile (enrollmentGrantPath paths)
        (grId <$> loaded) `shouldSatisfy` (/= Just (grId (mgGrant previous)))
        (grTokenSha <$> loaded) `shouldBe` Just (Just (tokenDigest token))

    it "prints a fresh code again after a restart, at the banner" $
      withHome Nothing $ \paths -> do
        first <- bootHandle paths Nothing Map.empty
        firstToken <- setupCodeOf first
        second <- bootHandle paths Nothing Map.empty
        secondToken <- setupCodeOf second
        secondToken `shouldSatisfy` (/= firstToken)
        lines' <- captureBanner True paths second
        T.concat lines' `shouldSatisfy` T.isInfixOf secondToken

    -- The preserved case that remains: credentials exist but none can sign in
    -- here (rp_mismatch), so a token the operator minted is still the authority
    -- and must not be invalidated by a restart.
    it "preserves a grant minted by the CLI once credentials are enrolled" $
      withHome (Just foreignSection) $ \paths -> do
        Right minted <- enrollGrant paths CliToken (10 * 60) False
        na <- bootHandle paths (Just foreignSection) passkeyCreds
        naToken na `shouldBe` Nothing
        case naGrant na of
          Nothing -> expectationFailure "boot reported no grant"
          Just banner -> do
            gbFresh banner `shouldBe` False
            gbSource banner `shouldBe` CliToken
            gbRemaining banner `shouldSatisfy` (> 0)
        loaded <- loadGrantFile (enrollmentGrantPath paths)
        (grId <$> loaded) `shouldBe` Just (grId (mgGrant minted))

    it "a healthy passkey boot mints nothing and reports no grant" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        naToken na `shouldBe` Nothing
        naGrant na `shouldBe` Nothing
        doesFileExist (enrollmentGrantPath paths) `shouldReturn` False

  describe "rp_mismatch is derived" $ do
    it "is true when every credential is registered for another address" $
      withHome (Just foreignSection) $ \paths -> do
        na <- bootHandle paths (Just foreignSection) passkeyCreds
        (_, _, body) <- runApp (gated na) (getReq ["api", "auth", "status"])
        jsonField body "rp_mismatch" `shouldBe` Just (Bool True)
        jsonField body "usable_credentials" `shouldBe` Just (Number 0)
        jsonField body "orphaned_credentials" `shouldBe` Just (Number 1)

    it "stays false after a deletion while a usable credential remains" $
      withHome Nothing $ \paths -> do
        let store = Map.union orphanCred passkeyCreds
        na <- bootHandle paths (Just openSection) store
        code <- setupCodeOf na
        (st, _, _) <- runApp (gated na)
          (deleteReq ["api", "auth", "credentials", b64 (BS.replicate 16 0x77)]
                     [("X-Seal-Enroll-Token", code)])
        st `shouldBe` status200'
        (_, _, statusAfter) <- runApp (gated na) (getReq ["api", "auth", "status"])
        jsonField statusAfter "rp_mismatch" `shouldBe` Just (Bool False)

    it "refuses to delete the last usable credential while an orphan remains" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths (Just openSection) (Map.union orphanCred passkeyCreds)
        code <- setupCodeOf na
        (st, _, body) <- runApp (gated na)
          (deleteReq ["api", "auth", "credentials", b64 (BS.replicate 16 0x11)]
                     [("X-Seal-Enroll-Token", code)])
        st `shouldBe` toEnum 409
        jsonField body "code" `shouldBe` Just (String "last_credential")

  describe "unconfigured" $ do
    it "refuses the service token on the person-only setup path" $ withHome Nothing $ \paths -> do
      na <- bootHandle paths Nothing passkeyCreds
      (st, _, body) <- runApp (gated na)
        (postReqWith ["api", "setup", "local-execution"]
           [("Authorization", "Bearer " <> naServiceToken na)])
      st `shouldBe` status403'
      jsonField body "code" `shouldBe` Just (String "forbidden")

    it "closes the API" $ withHome Nothing $ \paths -> do
      na <- bootHandle paths Nothing Map.empty
      (st, _, _) <- runApp (gated na) (getReq ["api", "sessions"])
      st `shouldBe` status403'

    it "serves the status endpoint" $ withHome Nothing $ \paths -> do
      na <- bootHandle paths Nothing Map.empty
      (st, _, body) <- runApp (gated na) (getReq ["api", "auth", "status"])
      st `shouldBe` status200'
      jsonField body "state" `shouldBe` Just (String "unconfigured")
      jsonField body "setup_required" `shouldBe` Just (Bool True)

    it "lets the health probe and the static bundle through" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        (st1, _, _) <- runApp (gated na) (getReq ["api", "health"])
        st1 `shouldBe` status200'
        (st2, _, _) <- runApp (gated na) (getReq ["assets", "index.js"])
        st2 `shouldBe` status200'

    it "rejects enrollment with no grant token" $ withHome Nothing $ \paths -> do
      na <- bootHandle paths Nothing Map.empty
      (st, _, body) <- runApp (gated na)
        (postReq ["api", "auth", "register", "options"] [])
      st `shouldBe` status403'
      jsonField body "code" `shouldBe` Just (String "grant_required")

    it "rejects enrollment with a token that matches no grant" $ withHome Nothing $ \paths -> do
      na <- bootHandle paths Nothing Map.empty
      (st, _, body) <- runApp (gated na)
        (postReq ["api", "auth", "register", "options"] [("X-Seal-Enroll-Token", "nope")])
      st `shouldBe` status403'
      jsonField body "code" `shouldBe` Just (String "grant_invalid")

    it "returns registration options with the right grant token" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        code <- setupCodeOf na
        (st, _, body) <- runApp (gated na)
          (postReq ["api", "auth", "register", "options"] [("X-Seal-Enroll-Token", code)])
        st `shouldBe` status200'
        jsonField body "challenge" `shouldSatisfy` isNonEmptyValue
        jsonField body "attestation" `shouldBe` Just (String "none")

    it "accepts the setup code lowercased, as the browser sends it" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        code <- setupCodeOf na
        (st, _, body) <- runApp (gated na)
          (postReq ["api", "auth", "register", "options"]
                   [("X-Seal-Enroll-Token", T.toLower code)])
        st `shouldBe` status200'
        jsonField body "challenge" `shouldSatisfy` isNonEmptyValue

  describe "status payload" $ do
    it "reports the three states with the UI's vocabulary" $ do
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        (_, _, body) <- runApp (gated na) (getReq ["api", "auth", "status"])
        jsonField body "state" `shouldBe` Just (String "unconfigured")
      withHome (Just openSection) $ \paths -> do
        na <- bootHandle paths (Just openSection) Map.empty
        (_, _, body) <- runApp (gated na) (getReq ["api", "auth", "status"])
        jsonField body "state" `shouldBe` Just (String "open")
        jsonField body "authenticated" `shouldBe` Just (Bool True)
        jsonField body "setup_required" `shouldBe` Just (Bool False)
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        (_, _, body) <- runApp (gated na) (getReq ["api", "auth", "status"])
        jsonField body "state" `shouldBe` Just (String "passkey")
        jsonField body "authenticated" `shouldBe` Just (Bool False)
        jsonField body "setup_required" `shouldBe` Just (Bool False)
        jsonField body "rp_id" `shouldBe` Just (String "localhost")

  describe "waive" $ do
    it "writes mode = none with a valid enrollment token" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        code <- setupCodeOf na
        (st, _, body) <- runApp (gated na)
          (postReq ["api", "auth", "waive"] [("X-Seal-Enroll-Token", code)])
        st `shouldBe` status200'
        jsonField body "ok" `shouldBe` Just (Bool True)
        loaded <- loadSecurityConfig (securityFilePath paths)
        case loaded of
          Right cfg -> (scAccessControl cfg >>= acfcMode) `shouldBe` Just "none"
          Left _    -> expectationFailure "security.toml did not parse after waive"
        accessControlMode (naHandle na) `shouldReturn` AccessOpen

    it "refuses waive without an enrollment token" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        (st, _, _) <- runApp (gated na) (postReq ["api", "auth", "waive"] [])
        st `shouldBe` toEnum 403
        accessControlMode (naHandle na) `shouldReturn` AccessUnconfigured

    it "refuses waive with a wrong enrollment token" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        (st, _, _) <- runApp (gated na)
          (postReq ["api", "auth", "waive"] [("X-Seal-Enroll-Token", "wrong")])
        st `shouldBe` toEnum 403
        accessControlMode (naHandle na) `shouldReturn` AccessUnconfigured

  describe "passkey mode" $ do
    it "rejects an unauthenticated API request" $ withHome (Just passkeySection) $ \paths -> do
      na <- bootHandle paths (Just passkeySection) passkeyCreds
      (st, _, body) <- runApp (gated na) (getReq ["api", "sessions"])
      st `shouldBe` status401'
      jsonField body "code" `shouldBe` Just (String "unauthenticated")

    it "accepts the in-process service token on non-auth paths" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        (st, _, _) <- runApp (gated na)
          (getReqWith ["api", "sessions"]
             [("Authorization", "Bearer " <> naServiceToken na)])
        st `shouldBe` status200'

    it "names who asked from how the request was authenticated" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        let req = postReqWith ["api", "problems", "p", "resolve"]
        accessControlCaller (naHandle na) (req []) `shouldReturn` CallerUnknown
        accessControlCaller (naHandle na) (req [("Cookie", "seal_session=made-up")]) `shouldReturn` CallerUnknown
        accessControlCaller (naHandle na) (req [("Authorization", "Bearer " <> naServiceToken na)])
          `shouldReturn` CallerService
        accessControlCaller (naHandle na)
          (req [("Authorization", "Bearer " <> naServiceToken na), ("Cookie", "seal_session=x")])
          `shouldReturn` CallerService
        callerIsPerson CallerService `shouldBe` False
        callerIsPerson CallerUnknown `shouldBe` False

    it "counts the local app as a person only while access control is off" $
      withHome Nothing $ \paths -> do
        let plan = BootPlan
              { bpMode = AccessOpen, bpOrigin = Just "http://localhost:8787", bpRpId = Nothing
              , bpCreds = Map.empty, bpMintGrant = Nothing }
        na <- newAccessControlHandle paths plan
        let req = postReqWith ["api", "problems", "p", "resolve"]
        accessControlCaller (naHandle na) (req []) `shouldReturn` CallerLocalOpen
        accessControlCaller (naHandle na) (req [("Authorization", "Bearer " <> naServiceToken na)])
          `shouldReturn` CallerService
        callerIsPerson CallerLocalOpen `shouldBe` True
        callerIsPerson CallerSignedIn `shouldBe` True

    it "refuses the service token on auth paths" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        (st, _, body) <- runApp (gated na)
          (getReqWith ["api", "auth", "credentials"]
             [("Authorization", "Bearer " <> naServiceToken na)])
        st `shouldBe` status403'
        jsonField body "code" `shouldBe` Just (String "grant_required")

    -- The setup wizard's one-time local-execution choice is the operator's
    -- alone: the per-run service token must not make it (D6).
    it "refuses the service token on the person-only setup path" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        (st, _, body) <- runApp (gated na)
          (postReqWith ["api", "setup", "local-execution"]
             [("Authorization", "Bearer " <> naServiceToken na)])
        st `shouldBe` status403'
        jsonField body "code" `shouldBe` Just (String "forbidden")

    it "authenticates a full WebAuthn login ceremony" $
      withHome Nothing $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let credId = BS.replicate 16 0x5a
            key64 = pointBytes (public_q pub)
            section = AccessControlFileConfig
              { acfcMode = Just "passkey"
              , acfcOrigin = Nothing
              , acfcRpId = Nothing
              }
        writeSection paths section
        na <- bootHandle paths (Just section) (credMap credId key64)
        accessControlMode (naHandle na) `shouldReturn` AccessPasskey

        (stOpts, _, opts) <- runApp (gated na)
          (postReq ["api", "auth", "login", "options"] [])
        stOpts `shouldBe` status200'
        challenge <- case jsonField opts "challenge" of
          Just (String c) -> pure c
          _               -> expectationFailure "no challenge" >> pure ""

        let clientData = clientDataJSON "webauthn.get" challenge "http://localhost:8080"
            authData = assertionAuthData 2
            message = authData <> sha256Raw clientData
        sig <- sign priv SHA256 message
        let body = object
              [ "clientDataJSON" .= b64 clientData
              , "authenticatorData" .= b64 authData
              , "signature" .= b64 (encodeDerSig sig)
              , "rawId" .= b64 credId
              ]

        verifyReq <- postJson ["api", "auth", "login", "verify"] body
        (stVerify, headers', resp) <- runApp (gated na) verifyReq
        stVerify `shouldBe` status200'
        jsonField resp "ok" `shouldBe` Just (Bool True)
        let mCookie = cookieToken <$> lookup hSetCookie headers'
        mCookie `shouldSatisfy` isNonEmptyString
        case mCookie of
          Nothing -> expectationFailure "no session cookie"
          Just c -> do
            (stAuth, _, _) <- runApp (gated na)
              (getReqWith ["api", "sessions"] [("Cookie", "seal_session=" <> c)])
            stAuth `shouldBe` status200'
            accessControlCaller (naHandle na)
              (postReqWith ["api", "problems", "p", "resolve"] [("Cookie", "seal_session=" <> c)])
              `shouldReturn` CallerSignedIn
            accessControlCaller (naHandle na)
              (postReqWith ["api", "problems", "p", "resolve"] [("Authorization", "Bearer " <> c)])
              `shouldReturn` CallerUnknown

        case mCookie of
          Nothing -> expectationFailure "no session cookie"
          Just c -> do
            (stOut, outHeaders, _) <- runApp (gated na)
              (postReqWith ["api", "auth", "logout"] [("Cookie", "seal_session=" <> c)])
            stOut `shouldBe` status200'
            let mSet = lookup hSetCookie outHeaders
            mSet `shouldSatisfy` isJustText
            case mSet of
              Just raw -> TE.decodeUtf8 raw `shouldSatisfy` T.isInfixOf "Max-Age=0"
              Nothing  -> pure ()
            (stAfterOut, _, bodyAfterOut) <- runApp (gated na)
              (getReqWith ["api", "sessions"] [("Cookie", "seal_session=" <> c)])
            stAfterOut `shouldBe` status401'
            jsonField bodyAfterOut "code" `shouldBe` Just (String "unauthenticated")

        replayReq <- postJson ["api", "auth", "login", "verify"] body
        (stReplay, _, replayBody) <- runApp (gated na) replayReq
        stReplay `shouldBe` status400'
        jsonField replayBody "code" `shouldBe` Just (String "challenge_invalid")


  describe "enroll/* (step-up)" $ do
    it "refuses enroll/options without a session" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        (st, _, body) <- runApp (gated na) (postReq ["api", "auth", "enroll", "options"] [])
        st `shouldBe` status403'
        jsonField body "code" `shouldBe` Just (String "grant_required")

    it "refuses enroll/options in open mode" $
      withHome (Just openSection) $ \paths -> do
        na <- bootHandle paths (Just openSection) Map.empty
        (st, _, _) <- runApp (gated na) (postReq ["api", "auth", "enroll", "options"] [])
        st `shouldBe` status403'

    it "offers only usable credentials and needs a session that can sign in" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            store = Map.fromList
              [ (b64 usableId, credFor usableId (pointBytes (public_q pub)))
              , (b64 (BS.replicate 16 0x77), orphanCfg (BS.replicate 16 0x77))
              ]
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (st, _, opts) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"]
                       [("Cookie", "seal_session=" <> cookie)])
        st `shouldBe` status200'
        let offered = case jsonField opts "allowCredentials" of
              Just (Array xs) ->
                [ i | Object o <- toList xs, Just (String i) <- [jsonField' o "id"] ]
              _               -> []
        offered `shouldBe` [b64 usableId]

    it "mints an assertion grant that authorizes credentials/options" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            store = Map.singleton (b64 usableId) (credFor usableId (pointBytes (public_q pub)))
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (stOpts, _, opts) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"] [("Cookie", "seal_session=" <> cookie)])
        stOpts `shouldBe` status200'
        challenge <- challengeOf opts
        body <- assertionBody challenge usableId priv 6
        verifyReq <- postJsonWith ["api", "auth", "enroll", "verify"] body
          [("Cookie", "seal_session=" <> cookie)]
        (stVer, _, granted) <- runApp (gated na) verifyReq
        stVer `shouldBe` status200'
        grantToken <- case jsonField granted "grant_token" of
          Just (String t) -> pure t
          _               -> expectationFailure "no grant_token" >> pure ""
        jsonField granted "grant_expires_at" `shouldSatisfy` isNonEmptyValue
        -- The token alone, without the session, is not authority (invariant 2).
        (stNoCookie, _, _) <- runApp (gated na)
          (postReq ["api", "auth", "credentials", "options"]
                   [("X-Seal-Enroll-Token", grantToken)])
        stNoCookie `shouldBe` status403'
        (stBound, _, _) <- runApp (gated na)
          (postReqWith ["api", "auth", "credentials", "options"]
                       [("X-Seal-Enroll-Token", grantToken),
                        ("Cookie", "seal_session=" <> cookie)])
        stBound `shouldBe` status200'

    it "mints a portable grant that a client with no cookie can redeem" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            store = Map.singleton (b64 usableId) (credFor usableId (pointBytes (public_q pub)))
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (stOpts, _, opts) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"]
                       [("Cookie", "seal_session=" <> cookie)])
        stOpts `shouldBe` status200'
        challenge <- challengeOf opts
        body <- assertionBody challenge usableId priv 6
        verifyReq <- postJsonWith ["api", "auth", "enroll", "verify"]
          (withGrant body "portable" Nothing)
          [("Cookie", "seal_session=" <> cookie)]
        (stVer, _, granted) <- runApp (gated na) verifyReq
        stVer `shouldBe` status200'
        grantToken <- case jsonField granted "grant_token" of
          Just (String t) -> pure t
          _               -> expectationFailure "no grant_token" >> pure ""
        jsonField granted "enroll_url" `shouldBe`
          Just (String ("http://localhost:8080/#enroll=" <> grantToken))
        (stOther, _, _) <- runApp (gated na)
          (postReq ["api", "auth", "credentials", "options"]
                   [("X-Seal-Enroll-Token", grantToken)])
        stOther `shouldBe` status200'
        (stRetry, _, _) <- runApp (gated na)
          (postReq ["api", "auth", "credentials", "options"]
                   [("X-Seal-Enroll-Token", grantToken)])
        stRetry `shouldBe` status200'

    it "refuses a second portable mint with 409 grant_outstanding, and force replaces it" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            store = Map.singleton (b64 usableId) (credFor usableId (pointBytes (public_q pub)))
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (_, _, opts1) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"]
                       [("Cookie", "seal_session=" <> cookie)])
        challenge1 <- challengeOf opts1
        body1 <- assertionBody challenge1 usableId priv 6
        (_, _, granted1) <- runApp (gated na) =<<
          postJsonWith ["api", "auth", "enroll", "verify"]
            (withGrant body1 "portable" Nothing)
            [("Cookie", "seal_session=" <> cookie)]
        firstToken <- case jsonField granted1 "grant_token" of
          Just (String t) -> pure t
          _               -> expectationFailure "no first grant_token" >> pure ""
        (_, _, opts2) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"]
                       [("Cookie", "seal_session=" <> cookie)])
        challenge2 <- challengeOf opts2
        body2 <- assertionBody challenge2 usableId priv 7
        (stBusy, _, refused) <- runApp (gated na) =<<
          postJsonWith ["api", "auth", "enroll", "verify"]
            (withGrant body2 "portable" Nothing)
            [("Cookie", "seal_session=" <> cookie)]
        stBusy `shouldBe` status409
        jsonField refused "code" `shouldBe` Just (String "grant_outstanding")
        jsonField refused "minted_via" `shouldBe` Just (String "ui_token")
        jsonField refused "expires_at" `shouldSatisfy` isNonEmptyValue
        (stForced, _, replaced) <- runApp (gated na) =<<
          postJsonWith ["api", "auth", "enroll", "verify"]
            (withGrant body2 "portable" (Just True))
            [("Cookie", "seal_session=" <> cookie)]
        stForced `shouldBe` status200'
        secondToken <- case jsonField replaced "grant_token" of
          Just (String t) -> pure t
          _               -> expectationFailure "no replacement grant_token" >> pure ""
        secondToken `shouldNotBe` firstToken

    it "a cookie-only client cannot redeem a live assertion grant" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            store = Map.singleton (b64 usableId) (credFor usableId (pointBytes (public_q pub)))
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (stOpts, _, opts) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"] [("Cookie", "seal_session=" <> cookie)])
        stOpts `shouldBe` status200'
        challenge <- challengeOf opts
        body <- assertionBody challenge usableId priv 6
        verifyReq <- postJsonWith ["api", "auth", "enroll", "verify"] body
          [("Cookie", "seal_session=" <> cookie)]
        (stVer, _, _) <- runApp (gated na) verifyReq
        stVer `shouldBe` status200'
        (st, _, refusal) <- runApp (gated na)
          (postReqWith ["api", "auth", "credentials", "options"]
                       [("Cookie", "seal_session=" <> cookie)])
        st `shouldBe` status403'
        jsonField refusal "code" `shouldBe` Just (String "step_up_required")
        accessControlCredentialCount (naHandle na) `shouldReturn` 1

    it "refuses a step-up assertion that names an orphaned credential" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            store = Map.fromList
              [ (b64 usableId, credFor usableId (pointBytes (public_q pub)))
              , (b64 (BS.replicate 16 0x77), orphanCfg (BS.replicate 16 0x77))
              ]
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (stOpts, _, opts) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"] [("Cookie", "seal_session=" <> cookie)])
        stOpts `shouldBe` status200'
        challenge <- challengeOf opts
        body <- assertionBody challenge (BS.replicate 16 0x77) priv 6
        verifyReq <- postJsonWith ["api", "auth", "enroll", "verify"] body
          [("Cookie", "seal_session=" <> cookie)]
        (st, _, refusal) <- runApp (gated na) verifyReq
        st `shouldBe` status403'
        jsonField refusal "code" `shouldBe` Just (String "grant_invalid")

    it "registers a credential with the assertion grant and consumes it" $
      withHome (Just passkeySection) $ \paths -> do
        (pub, priv) <- generate (getCurveByName SEC_p256r1)
        (newPub, _) <- generate (getCurveByName SEC_p256r1)
        let usableId = BS.replicate 16 0x11
            newId = BS.replicate 16 0x33
            store = Map.singleton (b64 usableId) (credFor usableId (pointBytes (public_q pub)))
        na <- bootHandle paths (Just passkeySection) store
        cookie <- loginSession na usableId priv
        (_, _, opts) <- runApp (gated na)
          (postReqWith ["api", "auth", "enroll", "options"] [("Cookie", "seal_session=" <> cookie)])
        challenge <- challengeOf opts
        assertion <- assertionBody challenge usableId priv 6
        verifyReq <- postJsonWith ["api", "auth", "enroll", "verify"] assertion
          [("Cookie", "seal_session=" <> cookie)]
        (_, _, granted) <- runApp (gated na) verifyReq
        grantToken <- case jsonField granted "grant_token" of
          Just (String t) -> pure t
          _               -> expectationFailure "no grant_token" >> pure ""
        (stOpts, _, regOpts) <- runApp (gated na)
          (postReqWith ["api", "auth", "credentials", "options"]
                       [("X-Seal-Enroll-Token", grantToken),
                        ("Cookie", "seal_session=" <> cookie)])
        stOpts `shouldBe` status200'
        regChallenge <- challengeOf regOpts
        regReq <- postJsonWith ["api", "auth", "credentials", "verify"]
          (registrationBody regChallenge "http://localhost:8080" newId (public_q newPub))
          [("X-Seal-Enroll-Token", grantToken), ("Cookie", "seal_session=" <> cookie)]
        (stReg, _, _) <- runApp (gated na) regReq
        stReg `shouldBe` status200'
        accessControlCredentialCount (naHandle na) `shouldReturn` 2
        replay <- postJsonWith ["api", "auth", "credentials", "verify"]
          (registrationBody regChallenge "http://localhost:8080" newId (public_q newPub))
          [("X-Seal-Enroll-Token", grantToken), ("Cookie", "seal_session=" <> cookie)]
        (stReplay, _, _) <- runApp (gated na) replay
        stReplay `shouldBe` status403'
        accessControlCredentialCount (naHandle na) `shouldReturn` 2

  describe "CredentialAdmin" $ do
    it "lets open mode list and delete without a session" $
      withHome (Just openSection) $ \paths -> do
        na <- bootHandle paths (Just openSection)
          (Map.union orphanCred passkeyCreds)
        (stList, _, body) <- runApp (gated na) (getReq ["api", "auth", "credentials"])
        stList `shouldBe` status200'
        case A.decode body of
          Just (Array xs) -> length xs `shouldBe` 2
          _               -> expectationFailure "credential list is not a JSON array"
        (stDel, _, _) <- runApp (gated na)
          (deleteReq ["api", "auth", "credentials", b64 (BS.replicate 16 0x77)] [])
        stDel `shouldBe` status200'
        (stLast, _, _) <- runApp (gated na)
          (deleteReq ["api", "auth", "credentials", b64 (BS.replicate 16 0x11)] [])
        stLast `shouldBe` toEnum 409

    it "refuses a sessionless client in passkey mode" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        (st, _, body) <- runApp (gated na) (getReq ["api", "auth", "credentials"])
        st `shouldBe` status403'
        jsonField body "code" `shouldBe` Just (String "grant_required")

    it "a window grant is enrollment-only, not credential admin" $
      withHome Nothing $ \paths -> do
        Right _ <- enrollGrant paths CliWindow (5 * 60) False
        na <- bootHandle paths Nothing Map.empty
        (st, _, body) <- runApp (gated na) (getReq ["api", "auth", "credentials"])
        st `shouldBe` status403'
        jsonField body "code" `shouldBe` Just (String "grant_required")

    it "removing a passkey signs out every browser that signed in with it" $
      withHome (Just passkeySection) $ \paths -> do
        (pubA, privA) <- generate (getCurveByName SEC_p256r1)
        (pubB, privB) <- generate (getCurveByName SEC_p256r1)
        let idA = BS.replicate 16 0x11
            idB = BS.replicate 16 0x22
            store = Map.fromList
              [ (b64 idA, credFor idA (pointBytes (public_q pubA)))
              , (b64 idB, credFor idB (pointBytes (public_q pubB)))
              ]
        na <- bootHandle paths (Just passkeySection) store
        cookieA <- loginSession na idA privA
        cookieB <- loginSession na idB privB
        let asA = [("Cookie", "seal_session=" <> cookieA)]
            asB = [("Cookie", "seal_session=" <> cookieB)]
        (stDel, _, _) <- runApp (gated na)
          (deleteReq ["api", "auth", "credentials", b64 idB] asA)
        stDel `shouldBe` status200'
        (stB, _, _) <- runApp (gated na) (getReqWith ["api", "sessions"] asB)
        stB `shouldBe` status401'
        (stA, _, _) <- runApp (gated na) (getReqWith ["api", "sessions"] asA)
        stA `shouldBe` status200'

  describe "credential rename" $ do
    it "renames a credential, persists it, and audits the change" $
      withHome (Just openSection) $ \paths -> do
        na <- bootHandle paths (Just openSection)
          (Map.union orphanCred passkeyCreds)
        let cid = b64 (BS.replicate 16 0x77)
        req <- putJson ["api", "auth", "credentials", cid]
                 (object ["label" .= ("  my phone " :: Text)])
        (st, _, body) <- runApp (gated na) req
        st `shouldBe` status200'
        jsonField body "label" `shouldBe` Just (String "my phone")

        (stList, _, listed) <- runApp (gated na) (getReq ["api", "auth", "credentials"])
        stList `shouldBe` status200'
        credentialLabelOf cid listed `shouldBe` Just "my phone"

        saved <- loadCredentials (credentialsFilePath paths)
        case saved of
          Right (Just file) ->
            (cfcLabel <$> Map.lookup cid (crdCredentials file))
              `shouldBe` Just "my phone"
          _ -> expectationFailure "the credential store did not load"

        logged <- BS.readFile (auditLogPath paths)
        logged `shouldSatisfy` BS.isInfixOf "event=credential_relabeled"
        logged `shouldSatisfy` BS.isInfixOf ("credential_id=" <> TE.encodeUtf8 cid)
        logged `shouldSatisfy` BS.isInfixOf "label=my%20phone"

    it "refuses an empty label without touching the store" $
      withHome (Just openSection) $ \paths -> do
        na <- bootHandle paths (Just openSection) passkeyCreds
        let cid = b64 (BS.replicate 16 0x11)
        req <- putJson ["api", "auth", "credentials", cid]
                 (object ["label" .= ("   " :: Text)])
        (st, _, body) <- runApp (gated na) req
        st `shouldBe` status400'
        jsonField body "code" `shouldBe` Just (String "invalid_label")
        saved <- loadCredentials (credentialsFilePath paths)
        case saved of
          Right (Just file) ->
            (cfcLabel <$> Map.lookup cid (crdCredentials file))
              `shouldBe` Just "test key"
          _ -> expectationFailure "the credential store did not load"

    it "reports an unknown credential id as not found" $
      withHome (Just openSection) $ \paths -> do
        na <- bootHandle paths (Just openSection) passkeyCreds
        req <- putJson ["api", "auth", "credentials", b64 (BS.replicate 16 0x99)]
                 (object ["label" .= ("ghost" :: Text)])
        (st, _, body) <- runApp (gated na) req
        st `shouldBe` status404'
        jsonField body "code" `shouldBe` Just (String "not_found")

    it "refuses a sessionless client in passkey mode" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        req <- putJson ["api", "auth", "credentials", b64 (BS.replicate 16 0x11)]
                 (object ["label" .= ("my laptop" :: Text)])
        (st, _, body) <- runApp (gated na) req
        st `shouldBe` status403'
        jsonField body "code" `shouldBe` Just (String "grant_required")

  describe "boot banner" $ do
    it "prints the enrollment URL and the token on a TTY" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        lines' <- captureBanner True paths na
        let printed = T.concat lines'
        token <- setupCodeOf na
        printed `shouldSatisfy` T.isInfixOf token
        printed `shouldSatisfy` T.isInfixOf "#enroll="
        doesFileExist (enrollmentTokenPath paths) `shouldReturn` False

    it "prints the token's path, never the token, off a TTY" $
      withHome Nothing $ \paths -> do
        na <- bootHandle paths Nothing Map.empty
        lines' <- captureBanner False paths na
        let printed = T.concat lines'
        token <- setupCodeOf na
        printed `shouldSatisfy` (not . T.isInfixOf token)
        printed `shouldSatisfy` T.isInfixOf (T.pack (enrollmentTokenPath paths))
        doesFileExist (enrollmentTokenPath paths) `shouldReturn` True

    it "prints neither a token nor a URL for a healthy passkey boot" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        lines' <- captureBanner True paths na
        let printed = T.concat lines'
        printed `shouldSatisfy` T.isInfixOf "passkey"
        printed `shouldSatisfy` (not . T.isInfixOf "#enroll=")
        printed `shouldSatisfy` (not . T.isInfixOf "enroll --force")

    it "reports a preserved grant's minted_via and remaining TTL" $
      withHome (Just foreignSection) $ \paths -> do
        Right _ <- enrollGrant paths CliToken (10 * 60) False
        na <- bootHandle paths (Just foreignSection) passkeyCreds
        lines' <- captureBanner True paths na
        let printed = T.concat lines'
        printed `shouldSatisfy` T.isInfixOf "cli_token"
        printed `shouldSatisfy` T.isInfixOf "still valid"
        printed `shouldSatisfy` T.isInfixOf "enroll --force"

  describe "status authority fields" $ do
    it "reports enrollment_via, usable and orphaned counts" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) (Map.union orphanCred passkeyCreds)
        (_, _, body) <- runApp (gated na) (getReq ["api", "auth", "status"])
        jsonField body "enrollment_via" `shouldBe` Just (String "none")
        jsonField body "usable_credentials" `shouldBe` Just (Number 1)
        jsonField body "orphaned_credentials" `shouldBe` Just (Number 1)

  describe "rate limiting" $
    it "returns 429 once the challenge budget is spent" $
      withHome (Just passkeySection) $ \paths -> do
        na <- bootHandle paths (Just passkeySection) passkeyCreds
        statuses <- mapM (\_ -> do
            (st, _, _) <- runApp (gated na)
              (postReq ["api", "auth", "login", "options"] [])
            pure st) ([1 .. 25] :: [Int])
        length (filter (== status200') statuses) `shouldBe` 20
        length (filter (== status429') statuses) `shouldBe` 5

status200', status400', status401', status403', status404', status429' :: Status
status200' = toEnum 200
status400' = toEnum 400
status401' = toEnum 401
status403' = toEnum 403
status404' = toEnum 404
status429' = toEnum 429

gated :: NewAccess -> Application
gated na req respond =
  case pathInfo req of
    ("api" : _) -> accessControlMiddleware (naHandle na) okApp req respond
    _           -> okApp req respond

okApp :: Application
okApp _ respond = respond (responseLBS status200' [] "ok")

runApp :: Application -> Request -> IO (Status, [Header], BL.ByteString)
runApp app req = do
  mv <- newEmptyMVar
  _ <- app req $ \resp -> do
    triple <- drainResponse resp
    putMVar mv triple
    pure ResponseReceived
  takeMVar mv

drainResponse :: Response -> IO (Status, [Header], BL.ByteString)
drainResponse resp = do
  let (st, hs, withBody) = responseToStream resp
  body <- withBody $ \streamingBody -> do
    builderRef <- newIORef mempty
    streamingBody (\builder -> modifyIORef' builderRef (<> builder)) (pure ())
    toLazyByteString <$> readIORef builderRef
  pure (st, hs, body)

jsonField :: BL.ByteString -> Text -> Maybe Value
jsonField raw k = case A.decode raw of
  Just (Object o) -> KeyMap.lookup (Key.fromText k) o
  _               -> Nothing

isJustText :: Maybe BS.ByteString -> Bool
isJustText (Just _) = True
isJustText Nothing  = False

isNonEmptyString :: Maybe Text -> Bool
isNonEmptyString (Just t) = not (T.null t)
isNonEmptyString Nothing  = False

isNonEmptyValue :: Maybe Value -> Bool
isNonEmptyValue (Just (String t)) = not (T.null t)
isNonEmptyValue _                 = False

cookieToken :: BS.ByteString -> Text
cookieToken raw =
  let t = TE.decodeUtf8 raw
  in case T.stripPrefix "seal_session=" t of
       Just rest -> T.takeWhile (/= ';') rest
       Nothing   -> ""

setupCodeOf :: NewAccess -> IO Text
setupCodeOf na = case naToken na of
  Just c  -> pure c
  Nothing -> expectationFailure "expected a setup code" >> pure ""

getReq :: [Text] -> Request
getReq segs = getReqWith segs []

getReqWith :: [Text] -> [(Text, Text)] -> Request
getReqWith segs hs = setRequestBodyChunks (pure BS.empty) defaultRequest
  { requestMethod = methodGet
  , pathInfo = segs
  , requestHeaders = [(mk (TE.encodeUtf8 k), TE.encodeUtf8 v) | (k, v) <- hs]
  }

postReq :: [Text] -> [(Text, Text)] -> Request
postReq = postReqWith

postReqWith :: [Text] -> [(Text, Text)] -> Request
postReqWith segs hs = (getReqWith segs hs) { requestMethod = methodPost }

deleteReq :: [Text] -> [(Text, Text)] -> Request
deleteReq segs hs = (getReqWith segs hs) { requestMethod = methodDelete }

postJson :: [Text] -> Value -> IO Request
postJson segs body = do
  ref <- newIORef [BL.toStrict (A.encode body)]
  let nextChunk = atomicModifyIORef' ref $ \case
        []     -> ([], BS.empty)
        (c:cs) -> (cs, c)
  pure (setRequestBodyChunks nextChunk (postReq segs [("Content-Type", "application/json")]))

putJson :: [Text] -> Value -> IO Request
putJson segs body = do
  req <- postJson segs body
  pure (req { requestMethod = methodPut })

credentialLabelOf :: Text -> BL.ByteString -> Maybe Text
credentialLabelOf cid raw = case A.decode raw of
  Just (Array xs) -> case
    [ label
    | Object o <- toList xs
    , KeyMap.lookup (Key.fromText "id") o == Just (String cid)
    , Just (String label) <- [KeyMap.lookup (Key.fromText "label") o]
    ] of
      (label : _) -> Just label
      []          -> Nothing
  _ -> Nothing

bootHandle
  :: SealPaths -> Maybe AccessControlFileConfig
  -> Map.Map Text CredentialFileConfig -> IO NewAccess
bootHandle paths mSection creds = do
  unless (Map.null creds) $
    saveCredentials (credentialsFilePath paths)
      (CredentialsFile credentialsVersion creds)
  let coords = BindCoordinates (gcHost defaultGatewayConfig) (gcPort defaultGatewayConfig)
      presence
        | Map.null creds = CredentialsAbsent
        | otherwise      = CredentialsPresent credentialsVersion creds
  case bootPlan coords (BootInputs "" mSection presence) of
    Left refusal -> fail ("boot plan refused: " <> show refusal)
    Right plan   -> newAccessControlHandle paths plan

withHome :: Maybe AccessControlFileConfig -> (SealPaths -> IO a) -> IO a
withHome mSection action = withSystemTempDirectory "seal-ac-gw" $ \dir -> do
  let paths = SealPaths { spHome = dir
                        , spState = dir </> "state"
                        , spConfig = dir </> "config"
                        , spKeys = dir </> "keys"
                        , spCache = dir </> "cache"
                        }
  for_ mSection (writeSection paths)
  action paths

writeSection :: SealPaths -> AccessControlFileConfig -> IO ()
writeSection paths section = do
  createDirectoryIfMissing True (spConfig paths)
  saveSecurityConfig (securityFilePath paths)
    defaultSecurityConfig { scAccessControl = Just section } PreserveCredentials
    `shouldReturn` Right ()

foreignSection :: AccessControlFileConfig
foreignSection = AccessControlFileConfig
  { acfcMode = Just "passkey"
  , acfcOrigin = Just "https://seal.example.com"
  , acfcRpId = Just "seal.example.com"
  }

openSection :: AccessControlFileConfig
openSection = AccessControlFileConfig
  { acfcMode = Just "none"
  , acfcOrigin = Nothing
  , acfcRpId = Nothing
  }

passkeySection :: AccessControlFileConfig
passkeySection = AccessControlFileConfig
  { acfcMode = Just "passkey"
  , acfcOrigin = Nothing
  , acfcRpId = Nothing
  }

passkeyCreds :: Map.Map Text CredentialFileConfig
passkeyCreds = credMap (BS.replicate 16 0x11) (BS.replicate 64 0x02)

orphanCred :: Map.Map Text CredentialFileConfig
orphanCred = Map.singleton (b64 (BS.replicate 16 0x77)) CredentialFileConfig
  { cfcPublicKey = b64 (BS.replicate 64 0x04)
  , cfcSignCount = 0
  , cfcLabel = "old key"
  , cfcCreatedAt = "2026-10-30T14:00:00Z"
  , cfcRpId = "old.example.com"
  , cfcAddedVia = Just "cli_token"
  }

runtimeCreds :: ByteString -> ByteString -> Map.Map Text Credential
runtimeCreds credId key64 =
  case traverse credentialFromFile (Map.toList (credMap credId key64)) of
    Right kvs -> Map.fromList kvs
    Left e    -> error ("fixture credential must decode: " <> T.unpack e)

credMap :: ByteString -> ByteString -> Map.Map Text CredentialFileConfig
credMap credId key64 = Map.singleton (b64 credId) CredentialFileConfig
  { cfcPublicKey = b64 key64
  , cfcSignCount = 1
  , cfcLabel = "test key"
  , cfcCreatedAt = "2026-10-30T14:00:00Z"
  , cfcRpId = "localhost"
  , cfcAddedVia = Nothing
  }




captureBanner :: Bool -> SealPaths -> NewAccess -> IO [Text]
captureBanner stderrIsTTY paths na = do
  ref <- newIORef []
  printAccessControlBannerTo stderrIsTTY
    (\line -> modifyIORef' ref (<> [line])) paths na
  readIORef ref

credFor :: ByteString -> ByteString -> CredentialFileConfig
credFor _credId key64 = CredentialFileConfig
  { cfcPublicKey = b64 key64
  , cfcSignCount = 0
  , cfcLabel = "test key"
  , cfcCreatedAt = "2026-10-30T14:00:00Z"
  , cfcRpId = "localhost"
  , cfcAddedVia = Nothing
  }

orphanCfg :: ByteString -> CredentialFileConfig
orphanCfg credId = (credFor credId (BS.replicate 64 0x04))
  { cfcLabel = "old key"
  , cfcRpId = "old.example.com"
  }

jsonField' :: KeyMap.KeyMap Value -> Text -> Maybe Value
jsonField' o k = KeyMap.lookup (Key.fromText k) o

postJsonWith :: [Text] -> Value -> [(Text, Text)] -> IO Request
postJsonWith segs value hs = do
  ref <- newIORef [BL.toStrict (A.encode value)]
  let nextChunk = atomicModifyIORef' ref $ \case
        []     -> ([], BS.empty)
        (c:cs) -> (cs, c)
  pure (setRequestBodyChunks nextChunk (postReq segs hs))

assertionBody :: Text -> ByteString -> PrivateKey -> Int -> IO Value
assertionBody challenge credId priv counter = do
  let clientData = clientDataJSON "webauthn.get" challenge "http://localhost:8080"
      authData = assertionAuthData counter
  sig <- sign priv SHA256 (authData <> sha256Raw clientData)
  pure (object
    [ "clientDataJSON" .= b64 clientData
    , "authenticatorData" .= b64 authData
    , "signature" .= b64 (encodeDerSig sig)
    , "rawId" .= b64 credId
    ])

withGrant :: Value -> Text -> Maybe Bool -> Value
withGrant body grant mForce = case body of
  Object o -> Object $ case mForce of
    Nothing  -> KeyMap.insert (Key.fromText "grant") (String grant) o
    Just f   -> KeyMap.insert (Key.fromText "force") (Bool f)
                  (KeyMap.insert (Key.fromText "grant") (String grant) o)
  other -> other

loginSession :: NewAccess -> ByteString -> PrivateKey -> IO Text
loginSession na credId priv = do
  (stOpts, _, opts) <- runApp (gated na) (postReq ["api", "auth", "login", "options"] [])
  stOpts `shouldBe` status200'
  challenge <- challengeOf opts
  body <- assertionBody challenge credId priv 5
  req <- postJson ["api", "auth", "login", "verify"] body
  (st, headers, _) <- runApp (gated na) req
  st `shouldBe` status200'
  pure (maybe "" cookieToken (lookup hSetCookie headers))

challengeOf :: BL.ByteString -> IO Text
challengeOf raw = case jsonField raw "challenge" of
  Just (String c) -> pure c
  _               -> expectationFailure "no challenge" >> pure ""

registrationBody :: Text -> Text -> ByteString -> Point -> Value
registrationBody challenge origin credId point = object
  [ "clientDataJSON" .= b64 clientData
  , "attestationObject" .= b64 attestation
  , "rawId" .= b64 credId
  ]
  where
    clientData = clientDataJSON "webauthn.create" challenge origin
    attestation = cborMap 3
      <> cborText "fmt" <> cborText "none"
      <> cborText "attStmt" <> cborMap 0
      <> cborText "authData" <> cborBytes authData
    authData = sha256Raw "localhost"
      <> BS.singleton 0x45
      <> beN 4 0
      <> BS.replicate 16 0
      <> beN 2 (toInteger (BS.length credId)) <> credId
      <> coseKey
    (xc, yc) = BS.splitAt 32 (pointBytes point)
    coseKey = cborMap 5
      <> cborInt 1 <> cborInt 2
      <> cborInt 3 <> cborInt (-7)
      <> cborInt (-1) <> cborInt 1
      <> cborInt (-2) <> cborBytes xc
      <> cborInt (-3) <> cborBytes yc

cborHeader :: Int -> Int -> ByteString
cborHeader major n
  | n < 24 = BS.singleton (fromIntegral (major * 32 + n))
  | n < 256 = BS.pack [fromIntegral (major * 32 + 24), fromIntegral n]
  | otherwise = BS.pack [ fromIntegral (major * 32 + 25)
                        , fromIntegral (n `div` 256), fromIntegral (n `mod` 256) ]

cborBytes :: ByteString -> ByteString
cborBytes b = cborHeader 2 (BS.length b) <> b

cborText :: ByteString -> ByteString
cborText t = cborHeader 3 (BS.length t) <> t

cborMap :: Int -> ByteString
cborMap = cborHeader 5

cborInt :: Int -> ByteString
cborInt n
  | n >= 0 = cborHeader 0 n
  | otherwise = cborHeader 1 (negate n - 1)

pointBytes :: Point -> ByteString
pointBytes (Point x y) = be32 x <> be32 y
pointBytes PointO       = BS.replicate 64 0

beN :: Int -> Integer -> ByteString
beN width n =
  BS.pack [fromIntegral ((n `shiftR` (8 * i)) .&. 0xff) | i <- [width - 1, width - 2 .. 0]]

be32 :: Integer -> ByteString
be32 = beN 32

clientDataJSON :: Text -> Text -> Text -> ByteString
clientDataJSON typ challenge origin = BL.toStrict (A.encode (object
  [ "type" .= typ
  , "challenge" .= challenge
  , "origin" .= origin
  , "crossOrigin" .= False
  ]))

assertionAuthData :: Int -> ByteString
assertionAuthData counter =
  sha256Raw "localhost" <> BS.singleton 0x05 <> beN 4 (fromIntegral counter)

sha256Raw :: ByteString -> ByteString
sha256Raw = convert . (hash :: ByteString -> Digest SHA256)

encodeDerSig :: Signature -> ByteString
encodeDerSig (Signature r s) =
  let body = encInt r <> encInt s
  in BS.singleton 0x30 <> encLen (BS.length body) <> body
  where
    encInt n =
      let raw = unsigned n
          padded = case BS.uncons raw of
            Just (b, _) | b >= 0x80 -> BS.cons 0x00 raw
            _                       -> raw
      in BS.singleton 0x02 <> encLen (BS.length padded) <> padded
    unsigned n
      | n < 256 = BS.singleton (fromIntegral n)
      | otherwise = unsigned (n `div` 256) <> BS.singleton (fromIntegral (n `mod` 256))
    encLen n
      | n < 0x80 = BS.singleton (fromIntegral n)
      | otherwise =
          let b = unsigned (toInteger n)
          in BS.singleton (0x80 + fromIntegral (BS.length b)) <> b

b64 :: ByteString -> Text
b64 = TE.decodeUtf8 . B64Url.encodeUnpadded
